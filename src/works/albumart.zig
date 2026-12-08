const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const bufPrint = std.fmt.bufPrint;

const global = @import("../global.zig");
pub var client: std.http.Client = undefined;

const mbz_rg = "https://musicbrainz.org/ws/2/release-group/?";
const MBZ_RGID_LEN = 32 + 4; // 32 digits + 4 hiphens

var history_pool: HistoryPool = .{};

const HistoryPool = struct {
    album_start: [POOL_SIZE][8]u8 = @splat(@splat(0)),
    album_hash:  [POOL_SIZE]u64 = undefined, //todo
    album_len:   [POOL_SIZE]u32 = @splat(0),
    album_id:    [POOL_SIZE][MBZ_RGID_LEN]u8 = undefined,
    end: u8 = 0,
    const POOL_SIZE = 4;

    pub fn append(self: *HistoryPool, album_start: [8]u8, album_hash: u64, album_len: u32, album_id: [MBZ_RGID_LEN]u8) void {
        self.album_start[self.end] = album_start;
        self.album_len[self.end]   = album_len;
        self.album_hash[self.end]  = album_hash;
        self.album_id[self.end]    = album_id;

        self.end = (self.end + 1) % POOL_SIZE;
    }

    pub fn getID(self: *HistoryPool, album_name: []const u8, album_artist: []const u8) ?[MBZ_RGID_LEN]u8 {
        for (0..POOL_SIZE) |i| {
            if (self.album_len[i] != album_name.len) continue;
            if (!std.mem.eql(u8, self.album_start[i][0..@min(album_name.len, 8)], album_name[0..@min(album_name.len, 8)]))
                continue;
            if (self.album_hash[i] == fnv1a(album_name, album_artist)) return self.album_id[i];
        }
        return null;
    }

    pub fn fnv1a(album_name: []const u8, album_artist: []const u8) u64 {
        const fnv_prime: u64 = 1099511628211;
        var hash: u64 = 14695981039346656037;
        for (album_name) |byte| {
            hash ^= byte;
            hash *%= fnv_prime;
        }
        for (album_artist) |byte| {
            hash ^= byte;
            hash *%= fnv_prime;
        }
        return hash;
    }
};

/// Assert the thread already locked songingo
pub fn get(ally: Allocator, io: Io, signal_queue: *Io.Queue(?global.Signal)) ?Io.Future(void) {
    var album_start: [8]u8 = @splat(0);
    const album_hash: u64, const album_len: u32 = history_fetch: {
        const album_name  : []const u8 = global.songinfo.album orelse return null;
        const album_artist: []const u8 = global.songinfo.albumArtistFallback() orelse "";

        @memcpy(album_start[0..@min(album_name.len, 8)], album_name.ptr);

        const mbz_id = history_pool.getID(album_name, album_artist)
            orelse break :history_fetch .{
                HistoryPool.fnv1a(album_name, album_artist),
                @truncate(album_name.len),
            };

        global.addMusicBrainzReleaseGroup_Locked(ally, &mbz_id) catch return null;
        return null;
    };
    return io.concurrent(search, .{ally, io, signal_queue, album_start, album_hash, album_len}) catch null;
}

pub fn search(ally: Allocator, io: Io, signal_queue: *Io.Queue(?global.Signal), album_start: [8]u8, album_hash: u64, album_len: u32) void {
    var uri_buf: [1024]u8 = undefined;
    var buffer: [1024]u8 = undefined;

    var redirect_buf: [1024]u8 = undefined;
    var decompress_buf: [1024]u8 = undefined;

    // Simply avoid musicbrainz rate limit
    io.sleep(.fromSeconds(1), .boot) catch return;

    var writer: FillingWriter = .init(&buffer);

    const url = blk: {
        global.songinfoLock(io) catch return;
        defer global.songinfoUnlock(io);

        if (global.songinfo.album == null) return;

        break :blk bufPrint(
            &uri_buf,
            mbz_rg ++ "query=\"{f}\"+artist%3A\"{f}\"&limit=1&fmt=json",
            .{
                PercentEncoder{ .str = global.songinfo.album },
                PercentEncoder{ .str = global.songinfo.albumArtistFallback() },
            }
        ) catch return;
    };

    // At most 8 search attempts
    for (0..8) |_| {
        const id_fetch: std.http.Client.FetchResult = client.fetch(.{
            .method = .GET,
            .response_writer = &writer.interface,
            .redirect_buffer = &redirect_buf,
            .decompress_buffer = &decompress_buf,
            .location = .{ .url = url },
        }) catch .{ .status = .bad_request };

        const res = writer.written();
        if (id_fetch.status.class() == .client_error or id_fetch.status.class() == .server_error) {
            if (id_fetch.status == .service_unavailable and std.mem.startsWith(u8, res, "{\"error\":")) {
                writer.end = 0;
                io.sleep(.fromSeconds(10), .boot) catch return;
                continue;
            } else if (writer.end == 0) {
                io.sleep(.fromSeconds(1), .boot) catch return;
                continue;
            }
        }

        if (std.mem.findPosLinear(u8, res, 0, "\"id\":")) |idx| {
            // hardcoded release-id position after "id":
            // "id":" is len 6, while uuid is 32 + 4 (32 digits + 4 dashes '-')
            const mbz_id: []const u8 = res[idx + 6..][0..32 + 4];

            history_pool.append(album_start, album_hash, album_len, mbz_id[0..MBZ_RGID_LEN].*);

            global.addMusicBrainzReleaseGroup(ally, io, mbz_id) catch return;
            signal_queue.putOne(io, .albumart) catch return;
            break;
        } else io.sleep(.fromSeconds(1), .boot) catch return;
    }
}

const PercentEncoder = struct {
    str: ?[]const u8,

    pub fn format(self: @This(), w: *Io.Writer) Io.Writer.Error!void {
        if (self.str == null) return;
        for (self.str.?) |c| {
            if (std.mem.containsAtLeastScalar(u8, "+-!(){}[]^\"~*?:\\/", c, 1))
                try w.writeAll("%5c");
            switch (c) {
                'a'...'z',
                'A'...'Z',
                '0'...'9',
                '-',
                '_',
                '.',
                '~',
                => |char| try w.writeByte(char),
                ' ' => try w.writeByte('+'),
                else => try w.print("%{x:0>2}", .{c}),
            }
        }
    }
};

const MbzResult = struct {
    @"release-groups": []const struct {
        id: []const u8,
    },

    pub fn deinit(self: @This(), ally: Allocator) void {
        for (self.@"release-group") |rg| {
            ally.free(rg.id);
        }
        ally.free(self.@"release-group");
    }
};

const FillingWriter = struct {
    buffer: []u8,
    end: usize = 0,
    interface: Io.Writer = .{
        .buffer = &.{},
        .vtable = &.{
            .drain = drain,
        },
    },

    pub fn init(buf: []u8) FillingWriter {
        return .{ .buffer = buf };
    }

    pub fn written(self: FillingWriter) []const u8 {
        return self.buffer[0..self.end];
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const filling: *FillingWriter = @alignCast(@fieldParentPtr("interface", w));

        if (filling.end != filling.buffer.len) {
            // w.buffer.len is always 0, so dont care
            // data
            for (data[0 .. data.len - 1]) |line| {
                if (filling.buffer.len >= filling.end + line.len) {
                    @memcpy(filling.buffer[filling.end..][0..line.len], line);
                    filling.end += line.len;
                } else {
                    @memcpy(filling.buffer[filling.end..], line[0 .. filling.buffer.len - filling.end]);
                    filling.end = filling.buffer.len;
                }
            }
                // splat
            const line = data[data.len - 1];
                for (0..splat) |_| {
                    if (filling.buffer.len >= filling.end + line.len) {
                        @memcpy(filling.buffer[filling.end..][0..line.len], line);
                        filling.end += line.len;
                    } else {
                        @memcpy(filling.buffer[filling.end..], line[0 .. filling.buffer.len - filling.end]);
                        filling.end = filling.buffer.len;
                    }
            }
        }

        var size: usize = 0;
        for (data[0..data.len - 1]) |line| {
            size += line.len;
        }
        size += data[data.len - 1].len * splat;
        return size;
    }
};
