// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const posix = std.posix;
const helper = @import("helper.zig");
const beat_clock = @import("beat_clock.zig");
const app_capture = @import("audio_app.zig");
pub const validAppName = app_capture.validName;
pub const Source = enum { desktop, mic };
const rate = 48000;
const max_frames = rate;

pub const Chunks = struct {
    pcm: []const f32,
    max_frames: usize,

    pub fn next(self: *Chunks) ?[]const f32 {
        const frames = @min(self.pcm.len / 2, self.max_frames);
        if (frames == 0) return null;
        const chunk = self.pcm[0 .. frames * 2];
        self.pcm = self.pcm[chunk.len..];
        return chunk;
    }
};

pub const Frame = struct {
    pcm: []const f32,
    energy: f32,
    beat_clock_weight: f32 = 0,
    beat_clock_mix: f32 = 0,
};

const Envelope = struct {
    value: f32 = 0,
    last: ?u64 = null,

    fn update(self: *Envelope, pcm: []const f32, now: u64, fps: u32) f32 {
        var squares: f32 = 0;
        for (pcm) |sample| squares += sample * sample;
        // Normalize RMS so ordinary music levels can drive the whole effect.
        const target = if (pcm.len == 0) 0 else @min(1, 3.5 * @sqrt(squares / @as(f32, @floatFromInt(pcm.len))));
        const dt = now -| (self.last orelse now);
        self.last = now;
        const seconds = @as(f32, @floatFromInt(if (dt == 0) std.time.ns_per_s / fps else dt)) / std.time.ns_per_s;
        const tau: f32 = if (target > self.value) 0.035 else 0.13;
        self.value += (target - self.value) * (1 - @exp(-seconds / tau));
        if (self.value < 0.001) self.value = 0;
        return self.value;
    }
};

pub const Input = struct {
    child: ?helper.Child = null,
    app: ?*app_capture.Capture = null,
    clear_pending: bool = false,
    beat: bool = false,
    clock: ?beat_clock.Receiver = null,
    last_clock: beat_clock.Sample = .{},
    clock_was_active: bool = false,
    sample: u64 = 0,
    remainder: u32 = 0,
    pcm: [max_frames * 2]f32 = undefined,
    carry: [4]u8 = undefined,
    carry_len: usize = 0,
    envelope: Envelope = .{},

    pub fn start(self: *Input, source: Source, signal: posix.fd_t) !void {
        self.child = startCapture(source, signal) catch |err| {
            if (err == error.Shutdown) return err;
            std.log.warn("{s} capture unavailable ({s}); continuing without audio", .{ @tagName(source), @errorName(err) });
            return;
        };
    }

    pub fn startBeatClock(self: *Input, port: u16) !void {
        self.clock = try beat_clock.Receiver.init(port);
        std.log.info("PAPERBEAT/1 beat clock listening on 127.0.0.1:{d}", .{port});
    }

    pub fn startApp(self: *Input, name: []const u8) !void {
        self.app = try app_capture.Capture.start(name);
    }

    fn stopCapture(self: *Input) void {
        if (self.child) |*child| child.deinit();
        self.child = null;
        self.carry_len = 0;
    }

    pub fn deinit(self: *Input) void {
        self.stopCapture();
        if (self.app) |app| app.stop();
        if (self.clock) |clock| clock.deinit();
        self.clock = null;
    }

    pub fn pollfds(self: *const Input) [2]posix.pollfd {
        const child = self.child orelse return .{ helper.watched(-1, 0), helper.watched(-1, 0) };
        // POLLHUP is reported even with no requested events. PCM availability
        // alone must not wake a client blocked on a compositor frame.
        return .{ helper.watched(child.stdout, 0), helper.watched(child.pidfd, posix.POLL.IN) };
    }

    pub fn limitWait(self: *const Input, timeout: i32) i32 {
        const child = self.child orelse return timeout;
        if (child.pidfd < 0 and (timeout < 0 or timeout > 100)) return 100;
        return timeout;
    }

    pub fn checkChild(self: *Input, stdout_events: i16) void {
        if (self.child) |*child| {
            child.reap();
            if (child.status != null or stdout_events != 0) self.captureEnded();
        }
    }

    fn captureEnded(self: *Input) void {
        std.log.warn("PipeWire capture stopped; continuing without audio", .{});
        self.stopCapture();
        self.clear_pending = true;
    }

    fn silence(self: *Input) []const f32 {
        self.clear_pending = false;
        @memset(self.pcm[0 .. rate / 10 * 2], 0);
        return self.pcm[0 .. rate / 10 * 2];
    }

    fn nextFrameCount(self: *Input, fps: u32) usize {
        self.remainder += rate;
        const count = self.remainder / fps;
        self.remainder %= fps;
        return count;
    }

    pub fn read(self: *Input, fps: u32) []const f32 {
        if (self.beat) {
            const count = self.nextFrameCount(fps);
            for (0..count) |i| {
                self.pcm[2 * i ..][0..2].* = beatFrame(self.sample);
                self.sample += 1;
            }
            return self.pcm[0 .. 2 * count];
        }
        if (self.clear_pending) return self.silence();
        const child = if (self.child) |*p| p else return &.{};
        const fd = child.stdout;
        var out: usize = 0;
        var bytes: [4096]u8 = undefined;
        while (out + bytes.len / 2 <= self.pcm.len) {
            const n = posix.read(fd, &bytes) catch |err| switch (err) {
                error.WouldBlock => break,
                else => 0,
            };
            if (n == 0) {
                self.captureEnded();
                return self.silence();
            }
            // Reads need not end on a stereo frame boundary.
            for (bytes[0..n]) |byte| {
                self.carry[self.carry_len] = byte;
                self.carry_len += 1;
                if (self.carry_len == 4) {
                    for (0..2) |ch| self.pcm[out + ch] = @as(f32, @floatFromInt(std.mem.readInt(i16, self.carry[ch * 2 ..][0..2], .little))) / 32768;
                    out += 2;
                    self.carry_len = 0;
                }
            }
        }
        return self.pcm[0..out];
    }

    fn readWithClock(self: *Input, fps: u32, clock_sample: beat_clock.Sample, clock_active: bool) []const f32 {
        if (self.beat) return self.read(fps);
        if (self.app) |app| {
            var streaming = false;
            const live_pcm = app.read(&self.pcm, &streaming);
            if (live_pcm.len != 0) return live_pcm;
            if (!streaming) self.envelope = .{};
            const count = self.nextFrameCount(fps);
            @memset(self.pcm[0 .. 2 * count], 0);
            return self.pcm[0 .. 2 * count];
        }
        if (self.child != null) {
            const live = self.read(fps);
            if (self.child != null) {
                if (clock_active and live.len > 0) {
                    beat_clock.synthesize(self.pcm[0..live.len], clock_sample, rate, true);
                    self.clock_was_active = true;
                } else if (!clock_active) {
                    self.clock_was_active = false;
                }
                return live;
            }
            // PipeWire capture just ended; if the beat clock is locked, keep
            // driving projectM smoothly instead of emitting a silence gap.
            if (!clock_active) return live;
        }
        if (clock_active) {
            self.clear_pending = false;
            self.clock_was_active = true;
            const count = self.nextFrameCount(fps);
            beat_clock.synthesize(self.pcm[0 .. 2 * count], clock_sample, rate, false);
            return self.pcm[0 .. 2 * count];
        }
        if (self.clock_was_active) {
            self.clock_was_active = false;
            self.clear_pending = true;
        }
        if (self.clear_pending) return self.silence();
        return &.{};
    }

    pub fn frame(self: *Input, fps: u32, now: u64) Frame {
        const clock_sample: beat_clock.Sample = if (self.clock) |*clock| clock.sampleNow() catch |err| blk: {
            std.log.warn("beat clock read failed ({s}); continuing", .{@errorName(err)});
            break :blk .{};
        } else .{};
        self.last_clock = clock_sample;
        const clock_active = clock_sample.playing and clock_sample.weight > 0;
        const pcm = self.readWithClock(fps, clock_sample, clock_active);
        if (!self.beat and self.child == null and self.app == null and !clock_active) self.envelope = .{};
        const live_energy = self.envelope.update(pcm, now, fps);
        if (clock_active) {
            return .{
                .pcm = pcm,
                .energy = if (self.app != null) live_energy else @max(live_energy, clock_sample.energy * clock_sample.weight),
                .beat_clock_weight = clock_sample.weight,
                .beat_clock_mix = clock_sample.crossfade,
            };
        }
        return .{ .pcm = pcm, .energy = live_energy };
    }
};

const Target = struct { name: []const u8, serial: []const u8 };
const pin_policy = "node.dont-fallback = true node.dont-move = true node.dont-reconnect = true";
const pin_properties = "{ " ++ pin_policy ++ " }";

fn inspectTarget(output: []const u8, source: Source) !Target {
    var lines = std.mem.tokenizeAny(u8, output, "\n\r");
    var name: ?[]const u8 = null;
    var serial: ?[]const u8 = null;
    var sink = false;
    while (lines.next()) |line| {
        const s = std.mem.trim(u8, line, " \t*");
        if (std.mem.eql(u8, s, "media.class = \"Audio/Sink\"")) sink = true;
        inline for (.{ "node.name", "object.serial" }, .{ &name, &serial }) |key, dest| {
            const prefix = key ++ " = \"";
            if (std.mem.startsWith(u8, s, prefix) and std.mem.endsWith(u8, s, "\"") and s.len > prefix.len + 1) {
                dest.* = s[prefix.len .. s.len - 1];
            }
        }
    }
    if (source == .desktop and !sink) return error.NotAnAudioSink;
    const selected = serial orelse return error.NoTargetSerial;
    for (selected) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidTargetSerial;
    const number = std.fmt.parseInt(u64, selected, 10) catch return error.InvalidTargetSerial;
    if (number == 0) return error.InvalidTargetSerial;
    return .{ .name = name orelse "(unnamed)", .serial = selected };
}

fn startCapture(source: Source, signal: posix.fd_t) !helper.Child {
    const object: [:0]const u8 = if (source == .desktop) "@DEFAULT_AUDIO_SINK@" else "@DEFAULT_AUDIO_SOURCE@";
    var output: [64 * 1024 + 1]u8 = undefined;
    const target = try inspectTarget(try helper.inspect(object, signal, &output), source);
    var stop = [_]posix.pollfd{helper.watched(signal, posix.POLL.IN)};
    if (try posix.poll(&stop, 0) != 0) return error.Shutdown;
    const serial = try std.heap.c_allocator.dupeZ(u8, target.serial);
    defer std.heap.c_allocator.free(serial);
    // WirePlumber must not move this stream or fall back if the sink goes away.
    const properties = if (source == .desktop)
        "{ stream.capture.sink = true " ++ pin_policy ++ " }"
    else
        pin_properties;
    const args = [_][:0]const u8{ "pw-record", "--target", serial, "-P", properties, "--raw", "--rate", "48000", "--channels", "2", "--format", "s16", "-" };
    const child = try helper.Child.spawn(&args, false);
    std.log.info("PipeWire {s} capture: {s}", .{ @tagName(source), target.name });
    return child;
}

fn beatFrame(sample: u64) [2]f32 {
    const tau: f32 = 2 * std.math.pi;
    const beat: f32 = @as(f32, @floatFromInt((sample *% 124) % (rate * 60))) / (rate * 124);
    const half: f32 = @as(f32, @floatFromInt((sample *% 248) % (rate * 60))) / (rate * 248);
    const kick = 0.63 * @exp(-beat * 15) * @sin(tau * (49 * beat + 2.1 * (1 - @exp(-beat * 38))));
    const sub = 0.20 * @exp(-beat * 3.4) * @sin(tau * 38 * beat);
    const hash: u32 = @truncate((sample ^ (sample >> 11)) *% 0x9e3779b97f4a7c15);
    const noise = @as(f32, @floatFromInt(hash >> 8)) / 8388608 - 1;
    const hat = 0.13 * @exp(-half * 85) * noise * @sin(tau * 7600 * half);
    return .{ kick + sub + hat, kick + sub - 0.8 * hat };
}

test "stereo chunks cap frames per channel without skipping PCM" {
    var buf: [2400]f32 = undefined;
    for (&buf, 0..) |*x, i| x.* = @floatFromInt(i);
    var chunks: Chunks = .{ .pcm = &buf, .max_frames = 576 };
    var offset: usize = 0;
    for ([_]usize{ 576, 576, 48 }) |size| {
        const data = chunks.next().?;
        try std.testing.expectEqual(size * 2, data.len);
        try std.testing.expectEqualSlices(f32, buf[offset..][0 .. size * 2], data);
        offset += data.len;
    }
    try std.testing.expect(chunks.next() == null);
}

test "test beat is bounded, stereo and paced exactly at 48000 Hz" {
    var input: Input = .{ .beat = true };
    var frames: usize = 0;
    var different = false;
    for (0..59) |_| {
        const pcm = input.read(59);
        frames += pcm.len / 2;
        for (0..pcm.len / 2) |i| {
            const a, const b = pcm[i * 2 ..][0..2].*;
            try std.testing.expect(@abs(a) <= 1 and @abs(b) <= 1);
            different = different or a != b;
        }
    }
    try std.testing.expect(frames == rate and different);
    try std.testing.expectEqual(beatFrame(1000), beatFrame(1000));
}

test "synthetic PCM consistently drives hardcuts at all three sensitivities without bypassing cooldown" {
    const motion = @import("motion.zig");
    for ([_]motion.Hardcut{ .soft, .medium, .punchy }, [_]u64{ 4, 2, 1 }) |mode, delay| {
        var input: Input = .{ .beat = true };
        var detector: motion.Onsets = .{};
        var count: usize = 0;
        for (0..30 * 12) |i| {
            const now = i * std.time.ns_per_s / 30;
            if (detector.update(mode, null, input.frame(30, now).energy, now)) {
                try std.testing.expect(now - (detector.last_switch orelse 0) >= delay * std.time.ns_per_s);
                detector.last_switch = now;
                count += 1;
            }
        }
        try std.testing.expect(count >= 2);
    }
}

test "desktop pins a sink serial and never resolves an input source as a fallback" {
    const target = try inspectTarget("  * node.name = \"monitorable\"\n  * media.class = \"Audio/Sink\"\n  * object.serial = \"782\"\n", .desktop);
    try std.testing.expectEqualStrings("monitorable", target.name);
    try std.testing.expectEqualStrings("782", target.serial);
    try std.testing.expectError(error.NotAnAudioSink, inspectTarget("  * media.class = \"Audio/Source\"\n  * object.serial = \"2\"\n", .desktop));
    try std.testing.expectError(error.NoTargetSerial, inspectTarget("  * media.class = \"Audio/Sink\"\n", .desktop));
}

test "PCM energy attacks, releases to exact silence, and is driven by the test beat" {
    var env: Envelope = .{};
    const first = env.update(&.{ 1, -1 }, 0, 60);
    try std.testing.expect(first > 0 and first < 1);
    const second = env.update(&.{ 1, -1 }, 16 * std.time.ns_per_ms, 60);
    try std.testing.expect(second > first and second <= 1);
    const decay = env.update(&.{ 0, 0 }, 32 * std.time.ns_per_ms, 60);
    try std.testing.expect(decay < second and decay > 0);
    try std.testing.expectEqual(@as(f32, 0), env.update(&.{}, 2 * std.time.ns_per_s, 60));

    var silent: Input = .{};
    try std.testing.expectEqual(@as(f32, 0), silent.frame(24, 0).energy);
    var beat: Input = .{ .beat = true };
    const kick = beat.frame(24, 0).energy;
    try std.testing.expect(kick > 0.1 and kick <= 1);
    var min_energy = kick;
    for (1..12) |i| min_energy = @min(min_energy, beat.frame(24, i * std.time.ns_per_s / 24).energy);
    try std.testing.expect(min_energy < kick * 0.6);
}

test "beat clock input synthesizes PCM and crossfade without PipeWire and clears on stop" {
    var input: Input = .{};
    try input.startBeatClock(0);
    defer input.deinit();
    try std.testing.expect(input.child == null);
    const idle = input.frame(60, 0);
    try std.testing.expectEqual(@as(usize, 0), idle.pcm.len);
    try std.testing.expectEqual(@as(f32, 0), idle.beat_clock_weight);

    var addr: std.net.Address = undefined;
    var addr_len: posix.socklen_t = @sizeOf(std.net.Address);
    try posix.getsockname(input.clock.?.fd, &addr.any, &addr_len);
    const sender = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    defer posix.close(sender);
    try posix.connect(sender, &addr.any, addr_len);

    _ = try posix.send(sender, "PAPERBEAT/1 120 64 4 1 0 test", 0);
    var fds = [_]posix.pollfd{.{ .fd = input.clock.?.fd, .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try posix.poll(&fds, 1000));
    const active = input.frame(60, 16 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, rate / 60 * 2), active.pcm.len);
    try std.testing.expectEqual(@as(f32, 1), active.beat_clock_weight);
    try std.testing.expect(active.beat_clock_mix > 0.4 and active.energy > 0.3);

    _ = try posix.send(sender, "PAPERBEAT/1 120 64 4 0 0 test", 0);
    try std.testing.expectEqual(@as(usize, 1), try posix.poll(&fds, 1000));
    const stopped = input.frame(60, 32 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(f32, 0), stopped.beat_clock_weight);
    try std.testing.expect(stopped.pcm.len > 0);
    for (stopped.pcm) |s| try std.testing.expectEqual(@as(f32, 0), s);
    try std.testing.expectEqual(@as(usize, 0), input.frame(60, 48 * std.time.ns_per_ms).pcm.len);
}

test "PipeWire capture teardown keeps beat clock socket open and synthesizing" {
    var input: Input = .{};
    try input.startBeatClock(0);
    defer input.deinit();

    var addr: std.net.Address = undefined;
    var addr_len: posix.socklen_t = @sizeOf(std.net.Address);
    try posix.getsockname(input.clock.?.fd, &addr.any, &addr_len);
    const sender = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    defer posix.close(sender);
    try posix.connect(sender, &addr.any, addr_len);

    // Attach a capture pipe whose writer has closed so read() hits EOF and tears down capture.
    const pipe1 = try posix.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    posix.close(pipe1[1]);
    input.child = .{ .pid = -1, .stdout = pipe1[0], .pidfd = -1, .status = 0 };

    _ = try posix.send(sender, "PAPERBEAT/1 120 64 4 1 0 test", 0);
    var fds = [_]posix.pollfd{.{ .fd = input.clock.?.fd, .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try posix.poll(&fds, 1000));

    const after_eof = input.frame(60, 16 * std.time.ns_per_ms);
    try std.testing.expect(input.child == null);
    try std.testing.expect(input.clock != null);
    try std.testing.expectEqual(@as(usize, rate / 60 * 2), after_eof.pcm.len);
    try std.testing.expectEqual(@as(f32, 1), after_eof.beat_clock_weight);
    try std.testing.expect(after_eof.beat_clock_mix > 0.4);

    // Also verify checkChild() teardown preserves the open UDP socket for subsequent ticks.
    const pipe2 = try posix.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    posix.close(pipe2[1]);
    input.child = .{ .pid = -1, .stdout = pipe2[0], .pidfd = -1, .status = 0 };
    input.checkChild(posix.POLL.HUP);
    try std.testing.expect(input.child == null);
    try std.testing.expect(input.clock != null);

    _ = try posix.send(sender, "PAPERBEAT/1 128 80 4 1 0 test", 0);
    try std.testing.expectEqual(@as(usize, 1), try posix.poll(&fds, 1000));
    const after_tick = input.frame(60, 32 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, rate / 60 * 2), after_tick.pcm.len);
    try std.testing.expectEqual(@as(f32, 1), after_tick.beat_clock_weight);
    try std.testing.expectEqual(@as(f64, 128), input.clock.?.oscillator.anchor.?.bpm);
    try std.testing.expectEqual(@as(f64, 80), input.clock.?.oscillator.anchor.?.beat);
}
