// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const effects = @import("effects.zig");

pub const Hardcut = enum { off, soft, medium, punchy };

pub fn parseHardcut(value: []const u8) !Hardcut {
    return std.meta.stringToEnum(Hardcut, value) orelse error.InvalidHardcut;
}

pub fn parseSpeed(value: []const u8) !f32 {
    return effects.bounded(f32, value, 0.25, 3);
}

pub fn effectiveFps(fps: u32, speed: f32) i32 {
    return @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(fps)) / speed))));
}

pub const Clock = struct {
    speed: f32 = 1,
    origin: u64 = 0,
    base: f64 = 0,

    fn at(self: Clock, now: u64) f64 {
        return self.base + @as(f64, @floatFromInt(now -| self.origin)) / std.time.ns_per_s * self.speed;
    }

    pub fn time(self: Clock, now: u64) f32 {
        // Retain the existing float conversion on the original 1x path.
        if (self.origin == 0 and self.base == 0 and self.speed == 1) return @as(f32, @floatFromInt(now)) / std.time.ns_per_s;
        return @floatCast(self.at(now));
    }

    pub fn set(self: *Clock, now: u64, speed: f32) void {
        if (speed == self.speed) return;
        self.base = self.at(now);
        self.origin = now;
        self.speed = speed;
    }
};

pub const Onsets = struct {
    baseline: f32 = 0,
    last_sample: ?u64 = null,
    latched: bool = false,
    last_switch: ?u64 = null,

    pub fn update(self: *Onsets, mode: Hardcut, cooldown: ?f64, energy: f32, now: u64) bool {
        const previous = self.last_sample orelse {
            self.last_sample = now;
            self.baseline = energy;
            return false;
        };
        if (now <= previous) return false;
        self.last_sample = now;
        const dt = @as(f32, @floatFromInt(now - previous)) / std.time.ns_per_s;
        const rise = energy - self.baseline;
        self.baseline += rise * (1 - @exp(-dt / 0.32));
        const sensitivity: struct { minimum: f32, rise: f32, delay: f64 } = switch (mode) {
            .off => {
                self.latched = false;
                return false;
            },
            .soft => .{ .minimum = 0.32, .rise = 0.23, .delay = 4 },
            .medium => .{ .minimum = 0.22, .rise = 0.15, .delay = 2 },
            .punchy => .{ .minimum = 0.14, .rise = 0.08, .delay = 1 },
        };
        if (rise < sensitivity.rise * 0.45 or energy < sensitivity.minimum * 0.65) self.latched = false;
        if (self.latched or rise < sensitivity.rise or energy < sensitivity.minimum) return false;
        self.latched = true;
        const delay: u64 = @intFromFloat((cooldown orelse sensitivity.delay) * std.time.ns_per_s);
        return now -| (self.last_switch orelse 0) >= delay;
    }
};

pub fn History(comptime T: type) type {
    return struct {
        const Self = @This();
        const capacity = 16;
        entries: [capacity]T = undefined,
        start: usize = 0,
        len: usize = 0,

        pub fn push(self: *Self, value: T) ?T {
            const i = (self.start + self.len) % capacity;
            const dropped = if (self.len == capacity) self.entries[i] else null;
            self.entries[i] = value;
            if (dropped != null) self.start = (self.start + 1) % capacity else self.len += 1;
            return dropped;
        }

        pub fn peek(self: *const Self) ?T {
            return if (self.len == 0) null else self.entries[(self.start + self.len - 1) % capacity];
        }

        pub fn pop(self: *Self) ?T {
            const value = self.peek() orelse return null;
            self.len -= 1;
            return value;
        }
    };
}

pub const Grade = struct {
    hue: f32,
    sat: f32,
    bright: f32,

    pub fn get(fx: effects.Settings) Grade {
        return .{ .hue = fx.hue, .sat = fx.saturation, .bright = fx.brightness };
    }

    pub fn apply(self: Grade, fx: *effects.Settings) void {
        fx.hue = self.hue;
        fx.saturation = self.sat;
        fx.brightness = self.bright;
    }

    pub fn roll(seed: u64) Grade {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        const sat = 0.82 + random.float(f32) * 0.55;
        // Slightly lower exposure as saturation rises, avoiding washed-out
        // highlights while the global hue rotation preserves color spacing.
        return .{ .hue = 360 * random.float(f32), .sat = sat, .bright = 1.08 - (sat - 1) * 0.24 + 0.10 * (random.float(f32) - 0.5) };
    }
};

test "scaled time and effective fps, including continuous live speed changes" {
    const s = std.time.ns_per_s;
    var clock: Clock = .{ .speed = 0.5 };
    try std.testing.expectEqual(@as(f32, 1), clock.time(2 * s));
    clock.set(2 * s, 2);
    try std.testing.expectEqual(@as(f32, 1), clock.time(2 * s));
    try std.testing.expectEqual(@as(f32, 3), clock.time(3 * s));
    clock.set(3 * s, 1);
    try std.testing.expectEqual(@as(f32, 4), clock.time(4 * s));
    try std.testing.expectEqual(@as(i32, 120), effectiveFps(60, 0.5));
    try std.testing.expectEqual(@as(i32, 30), effectiveFps(60, 2));
    try std.testing.expectEqual(@as(i32, 1), effectiveFps(1, 3));
}

test "hardcut rejects steady energy, requires a fresh onset and respects monotonic cooldown" {
    var state: Onsets = .{};
    const ms = std.time.ns_per_ms;
    try std.testing.expect(!state.update(.punchy, 0.5, 0, 0));
    try std.testing.expect(state.update(.punchy, 0.5, 0.5, 500 * ms));
    state.last_switch = 500 * ms;
    try std.testing.expect(!state.update(.punchy, 0.5, 0.5, 490 * ms));
    try std.testing.expect(!state.update(.punchy, 0.5, 0, 700 * ms));
    try std.testing.expect(!state.update(.punchy, 0.5, 0.8, 999 * ms));
    try std.testing.expect(!state.update(.punchy, 0.5, 0.8, 1000 * ms));
    try std.testing.expect(!state.update(.punchy, 0.5, 0, 1300 * ms));
    try std.testing.expect(state.update(.punchy, 0.5, 0.7, 1400 * ms));
    try std.testing.expect(!state.update(.off, 0.5, 1, 1500 * ms));
    var soft: Onsets = .{ .last_sample = 0 };
    try std.testing.expect(!soft.update(.soft, null, 0.21, 4 * std.time.ns_per_s));
}

test "color rolls are deterministic, preserve unrelated effects, and undo is bounded" {
    var fx: effects.Settings = .{ .hue = 30, .bloom = 0.67 };
    const original = Grade.get(fx);
    var undo: History(Grade) = .{};
    try std.testing.expect(undo.push(original) == null);
    const grade = Grade.roll(123);
    try std.testing.expectEqual(grade, Grade.roll(123));
    try std.testing.expect(!std.meta.eql(grade, Grade.roll(124)));
    grade.apply(&fx);
    try std.testing.expectEqual(grade, Grade.get(fx));
    undo.pop().?.apply(&fx);
    try std.testing.expectEqual(original, Grade.get(fx));
    try std.testing.expectEqual(@as(f32, 0.67), fx.bloom);
    for (0..20) |i| _ = undo.push(Grade.roll(i));
    for (0..16) |i| try std.testing.expectEqual(Grade.roll(19 - i), undo.pop().?);
    try std.testing.expect(undo.pop() == null);
}
