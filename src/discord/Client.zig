//! The rpc client
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;

const Activity = @import("Activity.zig");
const Stream = if (builtin.os.tag == .windows) Io.File else Io.net.Stream;

const Client = @This();

/// io stream to rpc server
conn: ?Stream = null,
/// Process id
pid: if (builtin.os.tag == .windows) usize else std.posix.pid_t,
/// Discord Application ID
client_id: u64,
/// buffer for msg
last_msg: MsgQueueItem = .{ .msg = undefined, .len = 0 },

/// Initialize Client members and connection
pub fn new(client_id: u64) Client {
    return .{
        .pid = if (builtin.os.tag == .windows)
            @intFromPtr(std.posix.system.getpid()) >> 2
        else
            std.posix.system.getpid(),
        .client_id = client_id,
    };
}

pub const StartError =
    error{HandshakeFailed} ||
    ConnectError;
pub fn start(self: *Client, io: Io, envmap: *std.process.Environ.Map) StartError!void {
    self.conn = try connectRpc(io, envmap);
    errdefer self.end(io);
    self.handshake(io) catch return StartError.HandshakeFailed;
}

pub fn end(self: *Client, io: Io) void {
    if (self.conn != null) self.conn.?.close(io);
    self.conn = null;
}

/// Queue an activity update
pub fn updateActivity(self: Client, io: Io, activity: Activity, msg_queue: *Io.Queue(MsgQueueItem)) error{NoSpaceLeft}!void {
    var msg: [4096]u8 = undefined;
    std.mem.writeInt(u32, msg[0..4], 1, .little);
    const slice = try std.fmt.bufPrint(msg[8..],
        \\{{"cmd":"SET_ACTIVITY","nonce":"{b:032}","args":{{"pid":{d},"activity":{f}}}}}
    , .{ nonce(io), self.pid, activity });
    std.mem.writeInt(u32, msg[4..8], @intCast(slice.len), .little);
    msg_queue.putOne(io, .{ .msg = msg, .len = @intCast(slice.len + 8) }) catch {};
}

/// Queue an activity clear
pub fn clearActivity(self: Client, io: Io, msg_queue: *Io.Queue(MsgQueueItem)) void {
    var msg: [4096]u8 = undefined;
    std.mem.writeInt(u32, msg[0..4], 1, .little);
    const slice = std.fmt.bufPrint(msg[8..],
        \\{{"cmd":"SET_ACTIVITY","nonce":"{b:032}","args":{{"pid":{d}}}}}
    , .{ nonce(io), self.pid }) catch unreachable;
    std.mem.writeInt(u32, msg[4..8], @intCast(slice.len), .little);
    msg_queue.putOne(io, .{ .msg = msg, .len = @intCast(slice.len + 8) }) catch {};
}

/// Message sending loop on receiving msg from queue
pub fn sender(client: *Client, io: Io, msg_queue: *Io.Queue(MsgQueueItem)) (Writer.Error || Reader.Error)!void {
    std.debug.assert(client.conn != null);
    errdefer std.log.info("discord rpc disconnected", .{});

    var w_buf: [1024]u8 = undefined;
    var conn_writer = client.conn.?.writer(io, &w_buf);
    const w = &conn_writer.interface;

    var r_buf: [1024]u8 = undefined;
    var conn_reader = client.conn.?.reader(io, &r_buf);
    const r = &conn_reader.interface;

    // clean up pending msg
    try w.writeAll(client.last_msg.msg[0..client.last_msg.len]);
    try w.flush();

    while (true) {
        client.last_msg = msg_queue.getOne(io) catch return;
        try w.writeAll(client.last_msg.msg[0..client.last_msg.len]);
        try w.flush();

        const op = try r.takeInt(u32, .little); // opcode
        const msg_len = try r.takeInt(u32, .little);
        const msg = try r.take(@min(1024, msg_len));
        if (op > 4) std.log.err("discord: {s}", .{msg});
        if (msg_len -| 1024 > 0) _ = try r.discardRemaining();
    }
}

/// Used when discord did not connect and need to discard incoming msg queue
pub fn idler(client: *Client, io: Io, msg_queue: *Io.Queue(MsgQueueItem)) void {
    while (true) {
        client.last_msg = msg_queue.getOne(io) catch return;
    }
}

pub const ConnectError =
    error{FileNotFound} ||
    Allocator.Error ||
    Io.net.UnixAddress.InitError;
/// Find the file descriptor and connect
fn connectRpc(io: Io, envmap: *std.process.Environ.Map) ConnectError!Stream {
    if (builtin.os.tag == .windows) {
        var pipe =
            \\\\.\pipe\discord-ipc-0
        .*;
        while (pipe[pipe.len - 1] <= '9') : (pipe[pipe.len - 1] += 1) {
            return std.Io.Dir.openFileAbsolute(
                io,
                &pipe,
                .{ .mode = .read_write },
            ) catch continue;
        }
        return ConnectError.FileNotFound;
    }

    const tmp = envmap.get("XDG_RUNTIME_DIR") orelse
        envmap.get("TMPDIR") orelse
        envmap.get("TMP") orelse
        envmap.get("TEMP") orelse
        "/tmp";

    var path_buffer: [108]u8 = undefined;
    for (0..10) |i| {
        const ua = Io.net.UnixAddress.init(
            std.fmt.bufPrint(&path_buffer, "{s}/discord-ipc-{d}", .{ tmp, i }) catch
                return Io.net.UnixAddress.InitError.NameTooLong,
        ) catch unreachable;
        return ua.connect(io) catch continue;
    }
    return ConnectError.FileNotFound;
}

/// Handshake with discord ipc (right after connection)
fn handshake(self: Client, io: Io) (Writer.Error || Reader.Error)!void {
    std.debug.assert(self.conn != null);

    var buf: [128]u8 = undefined;
    var conn_writer = self.conn.?.writer(io, &buf);
    const w = &conn_writer.interface;

    var r_buf: [1024]u8 = undefined;
    var conn_reader = self.conn.?.reader(io, &r_buf);
    const r = &conn_reader.interface;

    try w.writeInt(u32, 0, .little);
    try w.writeInt(
        u32,
        @intCast(
            \\{"v":1,"client_id":""}

            .len + (if (self.client_id == 0) 1 else (std.math.log10(self.client_id) + 1))),
        .little,
    );
    try w.print(
        \\{{"v":1,"client_id":"{d}"}}
    , .{self.client_id});
    try w.flush();

    const op = try r.takeInt(u32, .little); // opcode
    const msg_len = try r.takeInt(u32, .little);
    const msg = try r.take(@min(1024, msg_len));
    if (op > 4) std.log.info("discord handshake failed with response: {s}", .{msg});
    if (msg_len -| 1024 > 0) _ = try r.discardRemaining();
}

fn nonce(io: Io) u32 {
    const Static = struct {
        var nonce: u32 = 0;
        var mutex: Io.Mutex = .init;
    };

    Static.mutex.lock(io) catch {};
    defer Static.mutex.unlock(io);

    const result = Static.nonce;
    Static.nonce += 1;
    return result;
}

pub const MsgQueueItem = struct { msg: [4096]u8, len: u16 };
