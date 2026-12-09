const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const global = @import("global.zig");
const config = @import("config.zig");

const discord = @import("discord.zig");

const mpd_main = @import("works/mpd.zig").main;
const msg_queue_main = @import("works/msg_queue.zig").main;
const rpc_main = @import("works/rpc.zig").main;

const albumart_client = &@import("works/albumart.zig").client;

pub fn main(init: std.process.Init) void {
    const gpa = init.gpa;
    const io = init.io;

    var arena_allocator: std.heap.ArenaAllocator = .init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    // Global
    defer global.deinit(gpa, io);

    // Config
    config.init(gpa, arena, io, init.environ_map) catch
        std.log.warn("unable to read/get config file, default is used instead.", .{});

    if (config.get().search_albumart) albumart_client.* = .{ .allocator = gpa, .io = io };
    defer if (config.get().search_albumart) albumart_client.deinit();

    // Actual code start here
    innerMain(gpa, io, init.environ_map) catch |err| {
        if (err == JuicyError.ConcurrencyUnavailable)
            std.log.err("failed to spawn thread, lets wait for zig evented io :)", .{});
        std.process.exit(1);
    };
    std.log.info("exit peacefully", .{});
}

pub const MainSelectResult = union(enum) {
    mpd: @typeInfo(@TypeOf(mpd_main)).@"fn".return_type.?,
    msg_queue: @typeInfo(@TypeOf(msg_queue_main)).@"fn".return_type.?,
    rpc_sender: @typeInfo(@TypeOf(discord.Client.sender)).@"fn".return_type.?,
};

const JuicyError = error{OtherError} || Io.ConcurrentError;
fn innerMain(ally: Allocator, io: Io, envmap: *std.process.Environ.Map) JuicyError!void {
    var signal_queue: Io.Queue(?global.Signal) = .init(&.{});
    var msg_queue: Io.Queue(discord.MsgQueueItem) = .init(&.{});

    var select_buf: [4]MainSelectResult = undefined;
    var select: Io.Select(MainSelectResult) = .init(io, &select_buf);
    defer _ = select.cancel();

    var client: discord.Client = .new(config.get().client_id);

    try select.concurrent(.mpd, mpd_main, .{ ally, io, &signal_queue });
    try select.concurrent(.msg_queue, msg_queue_main, .{ ally, io, &client, &signal_queue, &msg_queue });

    while (true) {
        // The only one spawn to works from one connection, so handle it here
        rpc_main(io, &select, envmap, &client, &msg_queue) catch |err| switch (err) {
            Io.ConcurrentError.ConcurrencyUnavailable => |e| return e,
            else => |e| {
                std.log.err("mpd exits with error {t}", .{e});
                return JuicyError.OtherError;
            },
        };
        defer client.end(io); // defer .end here because client .start in rpc_main

        switch (select.await() catch unreachable) {
            .rpc_sender => |ret| ret catch continue, // the reason to handle them here is they fail softly
            // Following 2 fail hardly
            .mpd => |ret| return ret catch |err| {
                std.log.err("mpd exits with error {t}", .{err});
                return JuicyError.OtherError;
            },
            .msg_queue => |ret| return ret catch |err| {
                std.log.err("msg_queue exits with error {t}", .{err});
                return JuicyError.OtherError;
            },
        }
    }
}

test {
    _ = @import("formatter/Formatter.zig");
    _ = @import("formatter/parser.zig");
}
