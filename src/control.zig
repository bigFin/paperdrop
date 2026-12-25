// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const effects = @import("effects.zig");
const cli = @import("cli.zig");
const motion = @import("motion.zig");

pub const max_line = 4096;
pub const read_size = 512;
const separators = " \t\r";

pub const Line = struct {
    text: []const u8,
    overflow: bool = false,

    // A malformed command still receives a reply if its second token is an
    // integer. Echo its spelling without imposing an application counter size.
    pub fn sequence(self: Line) ?[]const u8 {
        var words = std.mem.tokenizeAny(u8, self.text, separators);
        _ = words.next() orelse return null;
        const seq = words.next() orelse return null;
        if (self.overflow and words.index == self.text.len) return null;
        const digits = if (seq[0] == '+' or seq[0] == '-') seq[1..] else seq;
        return if (decimal(digits)) seq else null;
    }
};

pub const Reader = struct {
    // One extra byte lets sequence() distinguish a complete token right at
    // the limit from a clipped one. Never buffer the rest of a rejected line.
    bytes: [max_line + 1]u8 = undefined,
    len: usize = 0,

    pub fn push(self: *Reader, byte: u8) ?Line {
        if (byte == '\n') {
            defer self.len = 0;
            return .{ .text = self.bytes[0..self.len], .overflow = self.len > max_line };
        }
        if (self.len < self.bytes.len) {
            self.bytes[self.len] = byte;
            self.len += 1;
        }
        return null;
    }
};

pub const Fx = struct {
    settings: effects.Settings,
    beat: f32,
    speed: f32 = 1,
    hardcut: motion.Hardcut = .off,
};

pub const Command = union(enum) { fx: Fx, blend: effects.Blend, next, prev, mashup: u64, preset: []const u8, deck_b: ?[]const u8, color_roll: u64, color_undo, undo };
const Key = enum { blend, weight, kaleido, mirror, bloom, vignette, chromatic, hue, sat, bright, beat, speed, hardcut };

fn decimal(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

pub fn parse(line: Line, current: Fx) !Command {
    if (line.overflow or line.text.len > max_line) return error.LineTooLong;
    const text = if (std.mem.endsWith(u8, line.text, "\r")) line.text[0 .. line.text.len - 1] else line.text;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    for (text) |byte| {
        if ((byte < 0x20 and byte != '\t') or byte == 0x7f) return error.InvalidCharacter;
    }
    if (line.sequence() == null) return error.InvalidSequence;
    var words = std.mem.tokenizeAny(u8, text, separators);
    const verb = words.next().?;
    _ = words.next().?;
    if (std.mem.eql(u8, verb, "FX")) {
        var fx = current;
        var seen: std.EnumSet(Key) = .initEmpty();
        while (words.next()) |word| {
            const split = std.mem.indexOfScalar(u8, word, '=') orelse return error.InvalidAssignment;
            const key = std.meta.stringToEnum(Key, word[0..split]) orelse return error.UnknownKey;
            const value = word[split + 1 ..];
            if (value.len == 0 or std.mem.indexOfScalar(u8, value, '=') != null) return error.InvalidAssignment;
            if (seen.contains(key)) return error.DuplicateKey;
            seen.insert(key);
            switch (key) {
                .blend => fx.settings.blend = std.meta.stringToEnum(effects.Blend, value) orelse return error.InvalidBlendMode,
                .mirror => fx.settings.mirror = std.meta.stringToEnum(effects.Mirror, value) orelse return error.InvalidMirror,
                .hardcut => fx.hardcut = try motion.parseHardcut(value),
                .kaleido => {
                    if (!decimal(value)) return error.InvalidKaleidoscope;
                    fx.settings.sectors = try effects.parseSectors(value);
                },
                .weight, .bloom, .vignette, .chromatic, .sat, .bright, .hue, .beat, .speed => {
                    const n = switch (key) {
                        .hue => try effects.hue(value),
                        .beat => try effects.beat(value),
                        .speed => try motion.parseSpeed(value),
                        .sat, .bright => try effects.bounded(f32, value, 0, 2),
                        else => try effects.bounded(f32, value, 0, 1),
                    };
                    for (value) |ch| if (std.mem.indexOfScalar(u8, "0123456789.eE+-", ch) == null) return error.InvalidCharacter;
                    switch (key) {
                        .weight => fx.settings.weight = n,
                        .bloom => fx.settings.bloom = n,
                        .vignette => fx.settings.vignette = n,
                        .chromatic => fx.settings.chromatic = n,
                        .sat => fx.settings.saturation = n,
                        .bright => fx.settings.brightness = n,
                        .hue => fx.settings.hue = n,
                        .beat => fx.beat = n,
                        .speed => fx.speed = n,
                        else => unreachable,
                    }
                },
            }
        }
        return .{ .fx = fx };
    }
    if (std.mem.eql(u8, verb, "BLEND")) {
        const name = words.next() orelse return error.InvalidBlendMode;
        if (words.next() != null) return error.ExtraArguments;
        return .{ .blend = std.meta.stringToEnum(effects.Blend, name) orelse return error.InvalidBlendMode };
    }
    const color_roll = std.mem.eql(u8, verb, "COLOR_ROLL");
    if (color_roll or std.mem.eql(u8, verb, "MASHUP")) {
        const seed = words.next() orelse return error.InvalidSeed;
        if (!decimal(seed)) return error.InvalidSeed;
        if (words.next() != null) return error.ExtraArguments;
        const n = std.fmt.parseUnsigned(u64, seed, 10) catch return error.InvalidSeed;
        return if (color_roll) .{ .color_roll = n } else .{ .mashup = n };
    }
    const deck_b = std.mem.eql(u8, verb, "DECK_B");
    if (deck_b or std.mem.eql(u8, verb, "PRESET")) {
        const name = words.next() orelse return error.InvalidBundledBasename;
        if (words.next() != null) return error.ExtraArguments;
        if (deck_b and std.mem.eql(u8, name, "off")) return .{ .deck_b = null };
        if (!cli.validBundledBasename(name)) return error.InvalidBundledBasename;
        return if (deck_b) .{ .deck_b = name } else .{ .preset = name };
    }
    const cmd: Command = if (std.mem.eql(u8, verb, "NEXT")) .next else if (std.mem.eql(u8, verb, "PREV")) .prev else if (std.mem.eql(u8, verb, "COLOR_UNDO")) .color_undo else if (std.mem.eql(u8, verb, "UNDO")) .undo else return error.UnknownCommand;
    if (words.next() != null) return error.ExtraArguments;
    return cmd;
}

const initial: Fx = .{ .settings = .{}, .beat = 1 };

test "control parses speed, hardcut, and color/preset undo with exact arity" {
    const fx = (try parse(.{ .text = "FX 1 speed=0.25 hardcut=punchy" }, initial)).fx;
    try std.testing.expect(fx.speed == 0.25 and fx.hardcut == .punchy);
    try std.testing.expect((try parse(.{ .text = "FX 2 hardcut=off" }, fx)).fx.speed == 0.25);
    try std.testing.expect((try parse(.{ .text = "COLOR_UNDO 3" }, fx)) == .color_undo);
    try std.testing.expect((try parse(.{ .text = "UNDO 4" }, fx)) == .undo);
    try std.testing.expectEqual(std.math.maxInt(u64), (try parse(.{ .text = "COLOR_ROLL 5 18446744073709551615" }, fx)).color_roll);
    try std.testing.expectError(error.ExtraArguments, parse(.{ .text = "UNDO 6 42" }, fx));
    try std.testing.expectError(error.InvalidSeed, parse(.{ .text = "COLOR_ROLL 7 -1" }, fx));
    try std.testing.expectError(error.InvalidHardcut, parse(.{ .text = "FX 8 speed=2 hardcut=invalid" }, fx));
    try std.testing.expectError(error.OutOfRange, parse(.{ .text = "FX 9 speed=3.01" }, fx));
}

test "control parses bundled Deck A and B selections and rejects unsafe names" {
    try std.testing.expectEqualStrings("23-golden-spiral.milk", (try parse(.{ .text = "PRESET 10 23-golden-spiral.milk" }, initial)).preset);
    try std.testing.expectEqualStrings("19-everforest-canopy.milk", (try parse(.{ .text = "DECK_B 11 19-everforest-canopy.milk\r" }, initial)).deck_b.?);
    try std.testing.expect((try parse(.{ .text = "DECK_B 13 off" }, initial)).deck_b == null);
    for ([_][]const u8{ "PRESET 1 off", "PRESET 14 ../escape.milk", "DECK_B 1 a\\b.milk", "DECK_B 1 a\u{85}.milk", "DECK_B 1", "DECK_B 1 OFF" }) |text| {
        try std.testing.expectError(error.InvalidBundledBasename, parse(.{ .text = text }, initial));
    }
    try std.testing.expectError(error.ExtraArguments, parse(.{ .text = "DECK_B 1 off a.milk" }, initial));
}

test "control accepts all FX keys atomically, keeps unset keys, and echoes decimal sequences" {
    const line: Line = .{ .text = "FX -004 blend=screen weight=0.6 kaleido=4 mirror=quad bloom=.7 vignette=0.5 chromatic=0.4 hue=-90 sat=2 bright=0 beat=1.4\r" };
    try std.testing.expectEqualStrings("-004", line.sequence().?);
    const result = (try parse(line, initial)).fx;
    try std.testing.expectEqual(Fx{ .settings = .{ .blend = .screen, .weight = 0.6, .sectors = 4, .mirror = .quad, .bloom = 0.7, .vignette = 0.5, .chromatic = 0.4, .hue = 270, .saturation = 2, .brightness = 0 }, .beat = 1.4 }, result);
    try std.testing.expectEqual(result, (try parse(.{ .text = "FX 2" }, result)).fx);
    try std.testing.expectEqual(@as(f32, 0.7), (try parse(.{ .text = "FX 3 beat=0" }, result)).fx.settings.bloom);
    for ([_][]const u8{ "weight", "bloom", "vignette", "chromatic", "sat", "bright", "beat", "hue" }) |key| {
        var b: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&b, "FX 7 {s}=nan", .{key});
        try std.testing.expectError(error.OutOfRange, parse(.{ .text = text }, initial));
    }
    for ([_][]const u8{ "FX 1 bloom=0.2 vignette=1.1", "FX 1 chromatic=-0.1", "FX 1 bright=2.1", "FX 1 beat=-1" }) |text| {
        try std.testing.expectError(error.OutOfRange, parse(.{ .text = text }, initial));
    }
    try std.testing.expectError(error.InvalidKaleidoscope, parse(.{ .text = "FX 1 kaleido=3" }, initial));
    try std.testing.expectError(error.DuplicateKey, parse(.{ .text = "FX 1 bloom=0 bloom=1" }, initial));
    try std.testing.expectError(error.UnknownKey, parse(.{ .text = "FX 1 exposure=1" }, initial));
}

test "control checks verb arity, seeds, UTF-8, and control characters" {
    try std.testing.expect((try parse(.{ .text = "NEXT 3" }, initial)) == .next);
    try std.testing.expect((try parse(.{ .text = "PREV +3" }, initial)) == .prev);
    try std.testing.expectEqual(std.math.maxInt(u64), (try parse(.{ .text = "MASHUP 9 18446744073709551615" }, initial)).mashup);
    for ([_][]const u8{ "-1", "1_0", "18446744073709551616" }) |seed| {
        var b: [64]u8 = undefined;
        try std.testing.expectError(error.InvalidSeed, parse(.{ .text = try std.fmt.bufPrint(&b, "MASHUP 7 {s}", .{seed}) }, initial));
    }
    try std.testing.expectError(error.ExtraArguments, parse(.{ .text = "PREV 4 5" }, initial));
    try std.testing.expectError(error.UnknownCommand, parse(.{ .text = "ROLL 4" }, initial));
    try std.testing.expectError(error.InvalidUtf8, parse(.{ .text = "FX 4 \xff" }, initial));
    try std.testing.expectError(error.InvalidCharacter, parse(.{ .text = "FX 4\r bloom=0" }, initial));
    try std.testing.expectError(error.InvalidSequence, parse(.{ .text = "FX 1_0" }, initial));
}

test "control framing accepts exactly 4096 bytes, drains oversize lines and recovers" {
    var reader: Reader = .{};
    for ("FX 11" ++ " " ** (max_line - 5)) |ch| try std.testing.expect(reader.push(ch) == null);
    try std.testing.expect((try parse(reader.push('\n').?, initial)) == .fx);
    for ("FX 12 " ++ "x" ** (max_line * 2)) |ch| try std.testing.expect(reader.push(ch) == null);
    const rejected = reader.push('\n').?;
    try std.testing.expectEqualStrings("12", rejected.sequence().?);
    try std.testing.expectError(error.LineTooLong, parse(rejected, initial));
    for ("NEXT 13") |ch| try std.testing.expect(reader.push(ch) == null);
    try std.testing.expect((try parse(reader.push('\n').?, initial)) == .next);
}

test "control parses BLEND for all 14 modes and enforces framing, UTF-8, control-char, and arity validation" {
    for (std.enums.values(effects.Blend)) |mode| {
        var buf: [96]u8 = undefined;
        const line: Line = .{ .text = try std.fmt.bufPrint(&buf, "BLEND +07 {s}\r", .{@tagName(mode)}) };
        try std.testing.expectEqualStrings("+07", line.sequence().?);
        try std.testing.expectEqual(mode, (try parse(line, initial)).blend);
    }
    for ([_][]const u8{ "BLEND 1", "BLEND 1 ", "BLEND 1 unknown", "BLEND 1 MIX", "BLEND 1 luma_mask" }) |bad| {
        try std.testing.expectError(error.InvalidBlendMode, parse(.{ .text = bad }, initial));
    }
    try std.testing.expectError(error.ExtraArguments, parse(.{ .text = "BLEND 1 screen mix" }, initial));
    try std.testing.expectError(error.ExtraArguments, parse(.{ .text = "BLEND 1 bogus extra" }, initial));
    try std.testing.expectError(error.InvalidSequence, parse(.{ .text = "BLEND abc screen" }, initial));
    try std.testing.expectError(error.InvalidUtf8, parse(.{ .text = "BLEND 2 \xff" }, initial));
    try std.testing.expectError(error.InvalidCharacter, parse(.{ .text = "BLEND 2 \x07screen" }, initial));
    try std.testing.expectError(error.InvalidCharacter, parse(.{ .text = "BLEND 2\r screen" }, initial));
    try std.testing.expectError(error.LineTooLong, parse(.{ .text = "BLEND 2 screen", .overflow = true }, initial));
}
