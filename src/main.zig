// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const cli = @import("cli.zig");
const pm = @import("projectm.zig");
const gl = @import("compositor.zig");
const live = @import("live.zig");
const Audio = @import("audio.zig").Input;
const posix = std.posix;
const alloc = std.heap.c_allocator;

pub fn main() !u8 {
    const argv = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, argv);
    const opts = cli.Options.parse(argv[1..]) catch |err| {
        switch (err) {
            error.Help => try writeAll(posix.STDOUT_FILENO, cli.usage),
            error.Version => try writeAll(posix.STDOUT_FILENO, "paperdrop 0.1.0\n"),
            else => {
                std.log.err("{s}; see --help", .{@errorName(err)});
                return 2;
            },
        }
        return 0;
    };
    if (opts.list_bundled_presets) {
        listBundledPresets() catch |err| {
            std.log.err("{s}", .{@errorName(err)});
            return 1;
        };
        return 0;
    }
    if (opts.status_fd) |fd| {
        const flags = std.os.linux.fcntl(fd, posix.F.GETFL, 0);
        const access = flags & 3;
        if (std.os.linux.E.init(flags) != .SUCCESS or (access != 1 and access != 2)) {
            std.log.err("invalid or non-writable status fd: {d}", .{fd});
            return 2;
        }
        _ = try posix.fcntl(fd, posix.F.SETFD, posix.FD_CLOEXEC);
        posix.sigaction(posix.SIG.PIPE, &.{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, null);
    }
    defer if (opts.status_fd) |fd| posix.close(fd);
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, posix.SIG.TERM);
    posix.sigaddset(&mask, posix.SIG.INT);
    posix.sigprocmask(posix.SIG.BLOCK, &mask, null);
    const signal = try posix.signalfd(-1, &mask, std.os.linux.SFD.CLOEXEC);
    defer posix.close(signal);
    var status: live.Status = .{ .fd = opts.status_fd, .signal = signal };
    run(opts, &status) catch |err| {
        std.log.err("{s}", .{@errorName(err)});
        if (status.fd) |fd| notifyError(fd, err);
        return 1;
    };
    return 0;
}

fn listBundledPresets() !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const catalog = try pm.bundled(arena.allocator());
    defer catalog.close();
    for (catalog.names) |name| {
        try writeAll(posix.STDOUT_FILENO, name);
        try writeAll(posix.STDOUT_FILENO, "\n");
    }
}

fn writeAll(fd: i32, text: []const u8) !void {
    var rest = text;
    while (rest.len > 0) {
        const n = try posix.write(fd, rest);
        if (n == 0) return error.WriteZero;
        rest = rest[n..];
    }
}

fn notifyError(fd: i32, err: anyerror) void {
    // Never block shutdown on an error notification to a stalled supervisor.
    const flags = posix.fcntl(fd, posix.F.GETFL, 0) catch return;
    _ = posix.fcntl(fd, posix.F.SETFL, flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true }))) catch return;
    defer _ = posix.fcntl(fd, posix.F.SETFL, flags) catch {};
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "ERROR {s}\n", .{@errorName(err)}) catch return;
    _ = posix.write(fd, line) catch {};
}

fn run(opts: cli.Options, status: *live.Status) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const library = try pm.Library.load(arena.allocator(), opts);
    defer library.deinit();
    var input: Audio = .{ .beat = opts.test_beat };
    defer input.deinit();
    if (opts.audio) input.start(opts.audio_source, status.signal) catch |err| switch (err) {
        error.Shutdown => return,
        else => return err,
    };
    if (opts.still) |name| {
        const path = try arena.allocator().dupeZ(u8, name);
        try still(opts, path, library, &input, status.signal);
    } else try live.run(opts, library, &input, status);
}

fn still(opts: cli.Options, path: [:0]const u8, library: pm.Library, input: *Audio, signal: i32) !void {
    const egl = try gl.Egl.init(null);
    defer egl.deinit();
    const size: gl.Size = .{ .w = opts.width, .h = opts.height };
    const surface = try egl.pbuffer(size);
    defer egl.release(surface);
    try egl.current(surface);
    var scene = try gl.Scene.init(opts, library);
    defer scene.deinit();
    var timer = try std.time.Timer.start();
    for (0..opts.frames) |frame| {
        const elapsed = @as(u64, @intCast(frame)) * std.time.ns_per_s / opts.fps;
        // Real capture needs time to arrive; silent and synthetic previews can run offline.
        while (true) {
            const capture = input.pollfds();
            var fds = [_]posix.pollfd{ .{ .fd = signal, .events = posix.POLL.IN, .revents = 0 }, capture[0], capture[1] };
            const timeout: i32 = if (opts.audio) @intCast((elapsed -| timer.read() + 999999) / 1000000) else 0;
            _ = try posix.poll(&fds, input.limitWait(timeout));
            if (fds[0].revents != 0) return;
            input.checkChild(fds[1].revents);
            if (timeout == 0 or timer.read() >= elapsed) break;
        }
        try scene.draw(size, input.read(opts.fps), elapsed);
    }
    try gl.exportPng(path, size);
}

test {
    _ = @import("mashup.zig");
    _ = @import("cli.zig");
    _ = @import("audio.zig");
    _ = @import("effects.zig");
    _ = @import("live.zig");
}
