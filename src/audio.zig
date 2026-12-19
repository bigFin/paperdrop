// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const posix = std.posix;
const helper = @import("helper.zig");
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

pub const Input = struct {
    child: ?helper.Child = null,
    clear_pending: bool = false,
    beat: bool = false,
    sample: u64 = 0,
    remainder: u32 = 0,
    pcm: [max_frames * 2]f32 = undefined,
    carry: [4]u8 = undefined,
    carry_len: usize = 0,

    pub fn start(self: *Input, source: Source, signal: posix.fd_t) !void {
        self.child = startCapture(source, signal) catch |err| {
            if (err == error.Shutdown) return err;
            std.log.warn("{s} capture unavailable ({s}); continuing without audio", .{ @tagName(source), @errorName(err) });
            return;
        };
    }

    pub fn deinit(self: *Input) void {
        if (self.child) |*child| child.deinit();
        self.child = null;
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
        self.deinit();
        self.clear_pending = true;
    }

    fn silence(self: *Input) []const f32 {
        self.clear_pending = false;
        @memset(self.pcm[0 .. rate / 10 * 2], 0);
        return self.pcm[0 .. rate / 10 * 2];
    }

    pub fn read(self: *Input, fps: u32) []const f32 {
        if (self.beat) {
            self.remainder += rate;
            const count = self.remainder / fps;
            self.remainder %= fps;
            for (0..count) |i| {
                const frame = beatFrame(self.sample);
                self.pcm[2 * i ..][0..2].* = frame;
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
};

const Target = struct { name: []const u8, serial: []const u8 };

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
        "{ stream.capture.sink = true node.dont-fallback = true node.dont-move = true node.dont-reconnect = true }"
    else
        "{ node.dont-fallback = true node.dont-move = true node.dont-reconnect = true }";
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

test "desktop pins a sink serial and never resolves an input source as a fallback" {
    const target = try inspectTarget("  * node.name = \"monitorable\"\n  * media.class = \"Audio/Sink\"\n  * object.serial = \"782\"\n", .desktop);
    try std.testing.expectEqualStrings("monitorable", target.name);
    try std.testing.expectEqualStrings("782", target.serial);
    try std.testing.expectError(error.NotAnAudioSink, inspectTarget("  * media.class = \"Audio/Source\"\n  * object.serial = \"2\"\n", .desktop));
    try std.testing.expectError(error.NoTargetSerial, inspectTarget("  * media.class = \"Audio/Sink\"\n", .desktop));
}
