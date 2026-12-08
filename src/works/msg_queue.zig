const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const discord = @import("../discord.zig");
const Formatter = @import("../formatter/Formatter.zig");

const global = @import("../global.zig");
const config = @import("../config.zig");

const albumart_get = @import("albumart.zig").get;

pub const MainError =
    error{ UnsupportedClock, FormatterInitFailed } ||
    Allocator.Error;
pub fn main(
    ally: Allocator,
    io: Io,
    client: *discord.Client,
    signal_queue: *Io.Queue(?global.Signal),
    msg_queue: *Io.Queue(discord.MsgQueueItem),
) MainError!void {
    var details: Formatter, var state: Formatter, var state_l2: ?Formatter = blk: {
        var stderr_buf: [512]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(io, &stderr_buf);

        var first = Formatter.init(ally, config.get().details, &global.songinfo, &stderr.interface) catch |err| switch (err) {
            error.BufTooLong, error.ParseError => null,
            error.OutOfMemory => return MainError.OutOfMemory,
        };
        errdefer if (first != null) first.?.deinit(ally);
        var second = Formatter.init(ally, config.get().state, &global.songinfo, &stderr.interface) catch |err| switch (err) {
            error.BufTooLong, error.ParseError => null,
            error.OutOfMemory => return MainError.OutOfMemory,
        };
        errdefer if (second != null) second.?.deinit(ally);
        var third = if (config.get().state_line2) |state_line2|
            Formatter.init(ally, state_line2, &global.songinfo, &stderr.interface) catch |err| switch (err) {
                error.BufTooLong, error.ParseError => return MainError.FormatterInitFailed,
                error.OutOfMemory => return MainError.OutOfMemory,
            } else null;
        errdefer if (third != null) third.?.deinit(ally);

        stderr.interface.flush() catch {};
        if (first == null or second == null) return MainError.FormatterInitFailed;
        break :blk .{ first.?, second.?, third };
    };
    defer details.deinit(ally);
    defer state.deinit(ally);
    defer if (state_l2 != null) state_l2.?.deinit(ally);

    const state_line2: ?*Formatter = if (state_l2 != null) &state_l2.? else null;

    while (true) {
        innerMain(ally, io, client, &details, &state, state_line2, signal_queue, msg_queue) catch |err| switch (err) {
            QueueingError.UnsupportedClock, QueueingError.Unexpected => return MainError.UnsupportedClock,
            QueueingError.NoSpaceLeft => {
                std.log.warn("activity too long to write, skipped", .{});
                continue;
            },
        };
        return; // no error, is peaceful return
    }
}

const QueueingError =
    error{ UnsupportedClock, Unexpected } ||
    std.fmt.BufPrintError;
fn innerMain(
    ally: Allocator,
    io: Io,
    client: *discord.Client,
    details: *Formatter,
    state: *Formatter,
    state_line2: ?*Formatter,
    signal_queue: *Io.Queue(?global.Signal),
    msg_queue: *Io.Queue(discord.MsgQueueItem),
) QueueingError!void {
    var details_buf: [1024]u8 = undefined;
    var state_buf: [1024]u8 = undefined;
    var state_line2_buf: [1024]u8 = undefined;
    var large_img_buf: [512]u8 = undefined;

    const do_search_albumart = config.get().search_albumart;
    var albumart_work: ?Io.Future(void) = null;
    defer if (albumart_work) |*work| work.cancel(io);
    var albumart_searching_id: ?u32 = null;

    var start_timestamp: u64 = undefined;
    var end_timestamp: u64 = undefined;

    while (signal_queue.getOne(io) catch return) |signal| {
        const playinfo = blk: {
            global.playinfoLock(io) catch return;
            defer global.playinfoUnlock(io);

            break :blk global.playinfo;
        };
        global.songinfoLock(io) catch return;
        defer global.songinfoUnlock(io);

        if (playinfo.state == .stop) {
            client.clearActivity(io, msg_queue);
            continue;
        }

        // Album Art
        if (do_search_albumart and global.songinfo.musicbrainz == null) search_albumart: {
            if (albumart_work != null) std.debug.assert(albumart_searching_id != null);
            // Searching
            if (albumart_work != null and albumart_searching_id.? == playinfo.song_id) break :search_albumart;
            // Searching other song
            if (albumart_work != null and albumart_searching_id.? != playinfo.song_id) {
                albumart_work.?.cancel(io);
                albumart_work = null;
                albumart_searching_id = null;
            }

            albumart_work = albumart_get(ally, io, signal_queue);
            albumart_searching_id = playinfo.song_id;
        }

        if (signal == .mpd) {
            const now: u64 = @bitCast(std.Io.Timestamp.now(io, .real).toMilliseconds());
            start_timestamp = @intCast(now - playinfo.elapsed);
            end_timestamp = start_timestamp + playinfo.duration;
        }

        details.evaluate();
        const details_str = try std.fmt.bufPrint(&details_buf, "{f}", .{details});
        state.evaluate();
        const state_str = try std.fmt.bufPrint(&state_buf, "{f}", .{state});
        const state_line2_str = if (state_line2) |state_l2| blk: {
            state_l2.evaluate();
            break :blk try std.fmt.bufPrint(&state_line2_buf, "{f}", .{state_l2});
        } else null;

        const activity: discord.Activity = .{
            .details = details_str,
            .state = state_str,
            .state_line2 = state_line2_str,
            .activity_type = .listening,
            .status_display_type = .state,
            .timestamps = .{ .start = start_timestamp, .end = end_timestamp },
            .large_image = if (global.songinfo.musicbrainz) |mbz| switch (mbz) {
                .release => |id| std.fmt.bufPrint(&large_img_buf, "https://coverartarchive.org/release/{s}/front-250", .{id}) catch unreachable,
                .release_group => |id| std.fmt.bufPrint(&large_img_buf, "https://coverartarchive.org/release-group/{s}/front-250", .{id}) catch unreachable,
            } else null,
        };

        try client.updateActivity(io, activity, msg_queue);
    }
}
