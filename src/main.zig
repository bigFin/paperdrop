// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const cli = @import("cli.zig");
const pm = @import("projectm.zig");
const gl = @import("compositor.zig");
const live = @import("live.zig");
const dna = @import("mashup.zig");
const milk2 = @import("milk2.zig");
const Wav = @import("wav.zig").Wav;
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
    if (opts.list_bundled_presets_json) {
        listBundledPresetsJson(opts.mood) catch |err| {
            std.log.err("{s}", .{@errorName(err)});
            return 1;
        };
        return 0;
    }
    if (opts.export_mashup) |path| {
        exportMashup(opts, path) catch |err| {
            std.log.err("mashup export '{s}': {s}", .{ path, @errorName(err) });
            return 1;
        };
        return 0;
    }
    if (opts.export_milk2) |path| {
        exportMilk2(opts, path) catch |err| {
            std.log.err("milk2 export '{s}': {s}", .{ path, @errorName(err) });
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
    if (opts.preview_live or opts.render_frames) posix.sigaddset(&mask, posix.SIG.PIPE);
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

fn exportMashup(opts: cli.Options, path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    // Only resolve Deck A: compositor options cannot affect the exported DNA.
    var source = opts;
    source.deck_b = null;
    source.deck_b_bundled = null;
    const library = try pm.Library.load(arena.allocator(), source);
    defer library.deinit();
    try dna.writeAtomic(path, library.splice.?);
}

fn loadMilk2(a: std.mem.Allocator, opts: *cli.Options) !?milk2.Pair {
    const path = opts.milk2 orelse return null;
    const pair = try milk2.parse(try milk2.read(a, path));
    if (!opts.blend_override) opts.fx.blend = pair.blend;
    if (!opts.weight_override) opts.fx.weight = pair.weight;
    return pair;
}

fn exportMilk2(original: cli.Options, path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var opts = original;
    const input = try loadMilk2(a, &opts);
    const library = try pm.Library.loadPair(a, opts, input);
    defer library.deinit();
    const data = try milk2.encode(a, .{
        .presets = try library.exportPair(a),
        .blend = opts.fx.blend,
        .weight = opts.fx.weight,
        .random = if (input) |pair| pair.random else @splat(0),
    });
    try dna.writeAtomic(path, data);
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

fn listBundledPresetsJson(mood: ?pm.Mood) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const catalog = try pm.bundled(arena.allocator());
    defer catalog.close();
    const json = try formatCatalogJson(arena.allocator(), catalog.names, mood);
    try writeAll(posix.STDOUT_FILENO, json);
}

fn formatCatalogJson(a: std.mem.Allocator, names: []const [:0]const u8, filter_mood: ?pm.Mood) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "[\n");
    var emitted: usize = 0;
    for (names, 0..) |name, i| {
        const mood = pm.presetMood(name);
        if (filter_mood) |want| if (mood != want) continue;
        if (emitted != 0) try out.appendSlice(a, ",\n");
        try out.writer(a).print("  {{\"index\": {d}, \"name\": \"", .{i});
        try appendJsonEscaped(a, &out, name);
        try out.writer(a).print("\", \"mood\": \"{s}\"}}", .{@tagName(mood)});
        emitted += 1;
    }
    try out.appendSlice(a, "\n]\n");
    return out.toOwnedSlice(a);
}

fn appendJsonEscaped(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        0x08 => try out.appendSlice(a, "\\b"),
        0x0c => try out.appendSlice(a, "\\f"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        '\t' => try out.appendSlice(a, "\\t"),
        0x00...0x07, 0x0b, 0x0e...0x1f => try out.writer(a).print("\\u{x:0>4}", .{ch}),
        else => try out.append(a, ch),
    };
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

fn run(original: cli.Options, status: *live.Status) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var opts = original;
    try pm.requireSpeed(opts.speed);
    const pair = try loadMilk2(arena.allocator(), &opts);
    const library = try pm.Library.loadPair(arena.allocator(), opts, pair);
    defer library.deinit();
    var input: Audio = .{ .beat = opts.test_beat };
    defer input.deinit();
    if (opts.render_frames) return renderFrames(opts, library, &input, status.signal);
    if (opts.beat_clock) |port| try input.startBeatClock(port);
    if (opts.preview_live) return preview(opts, library, &input, status.signal);
    if (opts.audio) {
        // A launcher can inherit SIG_IGN or SA_NOCLDWAIT across process
        // setup. Paperdrop owns and waits for both capture helpers itself.
        posix.sigaction(posix.SIG.CHLD, &.{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 }, null);
        if (opts.audio_app) |name| try input.startApp(name) else input.start(opts.audio_source, status.signal) catch |err| switch (err) {
            error.Shutdown => return,
            else => return err,
        };
    }
    if (opts.still) |name| {
        const path = try arena.allocator().dupeZ(u8, name);
        try still(opts, path, library, &input, status.signal);
    } else try live.run(opts, library, &input, status);
}

const Headless = struct {
    egl: gl.Egl,
    surface: gl.Surface,
    size: gl.Size,
    scene: gl.Scene,

    fn init(opts: cli.Options, library: pm.Library) !Headless {
        const egl = try gl.Egl.init(null);
        errdefer egl.deinit();
        const size: gl.Size = .{ .w = opts.width, .h = opts.height };
        const surface = try egl.pbuffer(size);
        errdefer egl.release(surface);
        try egl.current(surface);
        return .{ .egl = egl, .surface = surface, .size = size, .scene = try gl.Scene.init(opts, library) };
    }

    fn deinit(self: Headless) void {
        self.scene.deinit();
        self.egl.release(self.surface);
        self.egl.deinit();
    }
};

fn still(opts: cli.Options, path: [:0]const u8, library: pm.Library, input: *Audio, signal: i32) !void {
    var renderer = try Headless.init(opts, library);
    defer renderer.deinit();
    var timer = try std.time.Timer.start();
    for (0..(opts.frames orelse 30)) |frame| {
        const elapsed = @as(u64, @intCast(frame)) * std.time.ns_per_s / opts.fps;
        // Real capture needs time to arrive; silent and synthetic previews can run offline.
        while (true) {
            const capture = input.pollfds();
            var fds = [_]posix.pollfd{ .{ .fd = signal, .events = posix.POLL.IN, .revents = 0 }, capture[0], capture[1] };
            const timeout: i32 = if (opts.audio or opts.beat_clock != null) @intCast((elapsed -| timer.read() + 999999) / 1000000) else 0;
            _ = try posix.poll(&fds, input.limitWait(timeout));
            if (fds[0].revents != 0) return;
            input.checkChild(fds[1].revents);
            if (timeout == 0 or timer.read() >= elapsed) break;
        }
        try renderer.scene.draw(renderer.size, input.frame(opts.fps, elapsed), elapsed, null);
    }
    try gl.exportPng(path, renderer.size);
}

const Stream = struct {
    const fd = posix.STDOUT_FILENO;
    signal: i32,

    fn makeNonblocking() !usize {
        const flags = try posix.fcntl(fd, posix.F.GETFL, 0);
        _ = try posix.fcntl(fd, posix.F.SETFL, flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
        return flags;
    }

    fn wait(self: Stream, events: i16, timeout_ms: i32) !bool {
        var fds = [_]posix.pollfd{
            .{ .fd = self.signal, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = fd, .events = events, .revents = 0 },
        };
        _ = try posix.poll(&fds, timeout_ms);
        if (fds[0].revents != 0 or fds[1].revents & (posix.POLL.ERR | posix.POLL.HUP) != 0) return false;
        if (fds[1].revents & posix.POLL.NVAL != 0) return error.InvalidStdout;
        return true;
    }

    fn write(self: Stream, bytes: []const u8) !bool {
        var rest = bytes;
        while (rest.len > 0) {
            if (!try self.wait(posix.POLL.OUT, -1)) return false;
            const n = posix.write(fd, rest) catch |err| switch (err) {
                error.BrokenPipe => return false,
                error.WouldBlock => continue,
                else => return err,
            };
            if (n == 0) return error.WriteZero;
            rest = rest[n..];
        }
        return true;
    }
};

fn preview(opts: cli.Options, library: pm.Library, input: *Audio, signal: i32) !void {
    const stream: Stream = .{ .signal = signal };
    // A reader that stops consuming must not block signal-driven shutdown.
    const flags = try Stream.makeNonblocking();
    defer _ = posix.fcntl(Stream.fd, posix.F.SETFL, flags) catch {};
    if (!try stream.wait(0, 0)) return;

    var renderer = try Headless.init(opts, library);
    defer renderer.deinit();
    const pixels = try alloc.alloc(u8, renderer.size.rgbaBytes());
    defer alloc.free(pixels);
    const row = try alloc.alloc(u8, @as(usize, @intCast(renderer.size.w)) * 4);
    defer alloc.free(row);
    var buf: [64]u8 = undefined;
    const header = try std.fmt.bufPrint(&buf, "paperdrop-live/1 {d} {d} rgba8\n", .{ opts.width, opts.height });
    if (!try stream.write(header)) return;

    var timer = try std.time.Timer.start();
    const period = std.time.ns_per_s / opts.fps;
    var next: u64 = 0;
    var now: u64 = 0;
    var remaining = opts.frames;
    while (true) {
        while (true) {
            now = timer.read();
            const timeout_ms: i32 = @intCast((next -| now + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
            if (!try stream.wait(0, timeout_ms)) return;
            if (now >= next) break;
        }
        try renderer.scene.draw(renderer.size, input.frame(opts.fps, now), now, null);
        try gl.readRgba(renderer.size, pixels);
        gl.flipRgba(renderer.size, pixels, row);
        if (!try stream.write(pixels)) return;
        if (remaining) |*frames| {
            frames.* -= 1;
            if (frames.* == 0) return;
        }
        // Cap output rate, but never try to catch up in bursts after backpressure.
        next = now + period;
    }
}

fn durationFrames(seconds: f64, fps: u32) u64 {
    const rate: f64 = @floatFromInt(fps);
    const exact = seconds * rate;
    const nearest = @round(exact);
    // Avoid an extra frame for e.g. 0.07 s at 100 fps due to float rounding.
    return @intFromFloat(if (nearest > 0 and nearest / rate == seconds) nearest else @ceil(exact));
}

fn sampleBoundary(frame: u64, rate: u32, fps: u32) u64 {
    return frame * rate / fps;
}

fn renderFrames(opts: cli.Options, library: pm.Library, input: *Audio, signal: i32) !void {
    const stream: Stream = .{ .signal = signal };
    const flags = try Stream.makeNonblocking();
    defer _ = posix.fcntl(Stream.fd, posix.F.SETFL, flags) catch {};
    if (!try stream.wait(0, 0)) return;

    const wav = if (opts.audio_wav) |path| try Wav.open(path) else null;
    defer if (wav) |file| file.close();
    const frames = if (opts.duration) |seconds| durationFrames(seconds, opts.fps) else wav.?.videoFrameCount(opts.fps);
    const rate = if (wav) |file| file.sampleRate() else 0;
    const samples = try alloc.alloc([2]f32, (rate + opts.fps - 1) / opts.fps);
    defer alloc.free(samples);

    var renderer = try Headless.init(opts, library);
    defer renderer.deinit();
    const pixels = try alloc.alloc(u8, renderer.size.rgbaBytes());
    defer alloc.free(pixels);
    const row = try alloc.alloc(u8, @as(usize, @intCast(renderer.size.w)) * 4);
    defer alloc.free(row);
    if (!opts.raw_rgba) {
        var header: [96]u8 = undefined;
        if (!try stream.write(try std.fmt.bufPrint(&header, "paperdrop-render/1 {d} {d} {d} {d} rgba8\n", .{ opts.width, opts.height, opts.fps, frames }))) return;
    }
    for (0..frames) |frame| {
        if (!try stream.wait(0, 0)) return;
        // Divide before scaling to avoid overflow for very long renders.
        const now = (frame / opts.fps) * std.time.ns_per_s + (frame % opts.fps) * std.time.ns_per_s / opts.fps;
        const time: f32 = @floatCast(@as(f64, @floatFromInt(frame)) / @as(f64, @floatFromInt(opts.fps)));
        const audio = if (wav) |file| blk: {
            const start = sampleBoundary(frame, rate, opts.fps);
            const end = sampleBoundary(frame + 1, rate, opts.fps);
            const stereo = samples[0 .. end - start];
            const peak = try file.readStereo(start, stereo);
            const pcm: [*]const f32 = @ptrCast(stereo.ptr);
            break :blk @import("audio.zig").Frame{ .pcm = pcm[0 .. stereo.len * 2], .energy = peak };
        } else input.frame(opts.fps, now);
        try renderer.scene.drawTimed(renderer.size, audio, now, time, null);
        try gl.readRgba(renderer.size, pixels);
        gl.flipRgba(renderer.size, pixels, row);
        if (!try stream.write(pixels)) return;
    }
}

test "offline timing has gapless fractional-rate PCM chunks and whole-frame duration rounding" {
    for ([_]u64{ 0, 747, 1494, 2242 }, 0..) |want, frame| {
        try std.testing.expectEqual(want, sampleBoundary(frame, 44100, 59));
    }
    try std.testing.expectEqual(44100, sampleBoundary(59, 44100, 59));
    try std.testing.expectEqual(7, durationFrames(0.07, 100));
    try std.testing.expectEqual(8, durationFrames(0.071, 100));
    try std.testing.expectEqual(1, durationFrames(0.00001, 60));
}

test "catalog JSON formatting escapes special characters and produces valid JSON" {
    const a = std.testing.allocator;
    const names = [_][:0]const u8{
        "01-everforest-pulse.milk",
        "quoted\"name\\test.milk",
    };
    const raw = try formatCatalogJson(a, &names, null);
    defer a.free(raw);
    const Entry = struct { index: usize, name: []const u8, mood: []const u8 };
    const parsed = try std.json.parseFromSlice([]Entry, a, raw, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.value[0].index);
    try std.testing.expectEqualStrings("01-everforest-pulse.milk", parsed.value[0].name);
    try std.testing.expectEqualStrings("organic", parsed.value[0].mood);
    try std.testing.expectEqual(@as(usize, 1), parsed.value[1].index);
    try std.testing.expectEqualStrings("quoted\"name\\test.milk", parsed.value[1].name);
    try std.testing.expectEqualStrings("ambient", parsed.value[1].mood);

    const filtered_raw = try formatCatalogJson(a, &names, .ambient);
    defer a.free(filtered_raw);
    const filtered = try std.json.parseFromSlice([]Entry, a, filtered_raw, .{});
    defer filtered.deinit();
    try std.testing.expectEqual(@as(usize, 1), filtered.value.len);
    try std.testing.expectEqual(@as(usize, 1), filtered.value[0].index);
    try std.testing.expectEqualStrings("quoted\"name\\test.milk", filtered.value[0].name);
    try std.testing.expectEqualStrings("ambient", filtered.value[0].mood);

    const empty_raw = try formatCatalogJson(a, &names, .cyber);
    defer a.free(empty_raw);
    const empty = try std.json.parseFromSlice([]Entry, a, empty_raw, .{});
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.value.len);
}

test {
    _ = @import("mashup.zig");
    _ = @import("cli.zig");
    _ = @import("compositor.zig");
    _ = @import("audio.zig");
    _ = @import("beat_clock.zig");
    _ = @import("effects.zig");
    _ = @import("live.zig");
    _ = @import("control.zig");
    _ = @import("wav.zig");
    _ = @import("milk2.zig");
    _ = @import("motion.zig");
}
