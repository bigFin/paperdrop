// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const dna = @import("mashup.zig");
const Blend = @import("effects.zig").Blend;
const trim = std.mem.trim;
const eq = std.ascii.eqlIgnoreCase;
const space = " \t\r";
pub const max_bytes = 2 * dna.max_preset_bytes + 64 * 1024;

pub const Pair = struct {
    presets: [2][]const u8,
    blend: Blend = .mix,
    weight: f32 = 0.5,
    random: [5]f64 = @splat(0),
};

pub fn pattern(name: []const u8) Blend {
    inline for (std.meta.fields(Blend)) |field| {
        if (eq(name, field.name)) return @enumFromInt(field.value);
    }
    inline for (.{
        .{ Blend.@"radial-split", .{"zoom"} },
        .{ Blend.wipe, .{ "side", "horizontal", "vertical", "curtain", "lineshorizontal", "linesvertical" } },
        .{ Blend.@"spiral-wipe", .{ "snail", "snail2", "snail3", "clock" } },
        .{ Blend.@"wave-wipe", .{"wave"} },
        .{ Blend.@"ring-burst", .{ "cercle", "donuts", "bubbles", "nuclear" } },
        .{ Blend.@"kaleido-merge", .{ "stars", "stars2", "cross", "cross2", "triangle", "arrow", "square" } },
        .{ Blend.@"luma-mask", .{ "plasma", "plasma2", "plasma3", "patches", "checkerboard", "corner", "cisor" } },
    }) |entry| {
        inline for (entry[1]) |alias| if (eq(alias, name)) return entry[0];
    }
    return .mix;
}

const begins = [_][]const u8{ "[PRESET1_BEGIN]", "[PRESET2_BEGIN]" };
const ends = [_][]const u8{ "[PRESET1_END]", "[PRESET2_END]" };
const Header = enum { blending_pattern, blending_progress, blending_direction, random_1, random_2, random_3, random_4, random_5 };

fn sprite(line: []const u8, suffix: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(line, "[SPRITE") or !std.ascii.endsWithIgnoreCase(line, suffix)) return null;
    const tag = line["[SPRITE".len .. line.len - suffix.len];
    if (!eq(tag, "s")) for (tag) |ch| if (!std.ascii.isDigit(ch)) return null;
    return tag;
}

fn number(comptime T: type, text: []const u8) !T {
    const value = std.fmt.parseFloat(T, text) catch return error.InvalidMilk2Header;
    if (!std.math.isFinite(value)) return error.InvalidMilk2Header;
    return value;
}

fn marker(line: []const u8) bool {
    for (begins ++ ends) |tag| if (eq(line, tag)) return true;
    return sprite(line, "_BEGIN]") != null or sprite(line, "_END]") != null;
}

fn validatePreset(data: []const u8) !void {
    if (data.len > dna.max_preset_bytes) return error.Milk2TooLarge;
    if (std.mem.indexOfScalar(u8, data, 0) != null) return error.InvalidMilk2Preset;
    var lines = std.mem.splitScalar(u8, data, '\n');
    var section = false;
    var assignment = false;
    while (lines.next()) |raw| {
        const line = trim(u8, raw, space);
        if (marker(line)) return error.InvalidMilk2Preset;
        if (line.len > 0 and line[0] == '[') section = eq(line, "[preset00]");
        if (section and line.len > 0 and line[0] != ';' and line[0] != '#' and !std.mem.startsWith(u8, line, "//")) {
            if (std.mem.indexOfScalar(u8, line, '=')) |i| {
                if (i > 0 and trim(u8, line[i + 1 ..], space).len > 0) assignment = true;
            }
        }
    }
    if (!assignment) return error.InvalidMilk2Preset;
}

// Preset bytes are slices into the input. In particular, shader lines and
// original line endings are not reinterpreted as container headers.
pub fn parse(raw: []const u8) !Pair {
    if (raw.len > max_bytes) return error.Milk2TooLarge;
    if (std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidMilk2;
    const input = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    var result: Pair = .{ .presets = undefined };
    var seen = std.EnumSet(Header).initEmpty();
    var inverted = false;
    var sprite_tag: ?[]const u8 = null;
    var count: usize = 0;
    var from: ?usize = null;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (true) {
        const offset = lines.index orelse break;
        const line = trim(u8, lines.next().?, space);
        if (from) |start| {
            if (eq(line, ends[count])) {
                result.presets[count] = input[start..offset];
                try validatePreset(result.presets[count]);
                count += 1;
                from = null;
            } else if (marker(line)) return error.InvalidMilk2Blocks;
            continue;
        }
        if (sprite_tag) |tag| {
            if (sprite(line, "_END]")) |end| {
                if (!eq(end, tag)) return error.InvalidMilk2Blocks;
                sprite_tag = null;
            } else if (marker(line)) return error.InvalidMilk2Blocks;
            continue;
        }
        if (sprite(line, "_BEGIN]")) |tag| {
            sprite_tag = tag;
            continue;
        }
        if (count < 2 and eq(line, begins[count])) {
            from = lines.index orelse return error.InvalidMilk2Blocks;
            continue;
        }
        if (marker(line)) return error.InvalidMilk2Blocks;
        if (line.len == 0 or line[0] == ';' or line[0] == '#' or std.mem.startsWith(u8, line, "//")) continue;
        if (count != 0) return error.InvalidMilk2Blocks;
        // Optional container/version sections and unknown header assignments
        // are forward compatible, but unstructured text is not.
        if (line[0] == '[' and line[line.len - 1] == ']') continue;
        const i = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidMilk2Header;
        const key = trim(u8, line[0..i], space);
        const value = trim(u8, line[i + 1 ..], space);
        const header = for (std.enums.values(Header)) |tag| {
            if (eq(key, @tagName(tag))) break tag;
        } else continue;
        if (value.len == 0 or seen.contains(header)) return error.InvalidMilk2Header;
        seen.insert(header);
        switch (header) {
            .blending_pattern => result.blend = pattern(value),
            .blending_progress => result.weight = @floatCast(std.math.clamp(try number(f64, value), 0, 1)),
            .blending_direction => inverted = if (eq(value, "inverted") or eq(value, "reverse")) true else if (eq(value, "forward") or eq(value, "normal")) false else (try number(f64, value)) < 0,
            else => result.random[@intFromEnum(header) - @intFromEnum(Header.random_1)] = try number(f64, value),
        }
    }
    if (count != 2 or sprite_tag != null) return error.InvalidMilk2Blocks;
    if (inverted) result.weight = 1 - result.weight;
    return result;
}

pub fn read(a: std.mem.Allocator, path: []const u8) ![]u8 {
    const file: std.fs.File = .{ .handle = try std.posix.open(path, .{ .NONBLOCK = true, .CLOEXEC = true }, 0) };
    defer file.close();
    const stat = try file.stat();
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.size > max_bytes) return error.Milk2TooLarge;
    return file.readToEndAlloc(a, max_bytes);
}

pub fn encode(a: std.mem.Allocator, pair: Pair) ![]u8 {
    if (!std.math.isFinite(pair.weight) or pair.weight < 0 or pair.weight > 1) return error.InvalidMilk2Header;
    for (pair.random) |value| if (!std.math.isFinite(value)) return error.InvalidMilk2Header;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const w = out.writer(a);
    const name = switch (pair.blend) {
        .wipe => "side",
        .@"radial-split" => "zoom",
        .@"spiral-wipe" => "snail",
        .@"luma-mask" => "plasma",
        .@"kaleido-merge" => "stars",
        .@"wave-wipe" => "wave",
        .@"ring-burst" => "cercle",
        else => @tagName(pair.blend),
    };
    try w.print("blending_pattern={s}\nblending_progress={d}\nblending_direction=1\n", .{ name, pair.weight });
    for (pair.random, 1..) |value, i| try w.print("random_{d}={e}\n", .{ i, value });
    var separators: [2][]const u8 = undefined;
    var total = out.items.len;
    for (pair.presets, begins, ends, &separators) |data, begin, end, *sep| {
        try validatePreset(data);
        sep.* = if (std.mem.endsWith(u8, data, "\n")) "" else "\n";
        const payload = data.len + sep.len;
        if (payload > dna.max_preset_bytes) return error.Milk2TooLarge;
        total += payload + begin.len + end.len + 3;
    }
    if (total > max_bytes) return error.Milk2TooLarge;
    try out.ensureTotalCapacityPrecise(a, total);
    for (pair.presets, begins, ends, separators) |data, begin, end, sep| {
        try w.print("\n{s}\n{s}{s}{s}\n", .{ begin, data, sep, end });
    }
    std.debug.assert(out.items.len == total);
    return out.toOwnedSlice(a);
}

const blocks = "[PRESET1_BEGIN]\n[preset00]\nzoom=1\n[PRESET1_END]\n[PRESET2_BEGIN]\n[preset00]\nzoom=2\n[PRESET2_END]\n";

test "milk2 headers, CRLF, direction, sprites and random values round trip" {
    const raw = "\xef\xbb\xbfblending_pattern=ZOOM\r\nblending_progress=1.2\r\nblending_direction=-1\r\nrandom_5=-0.21\r\n[SPRITES_BEGIN]\r\nsprite data\r\n[SPRITES_END]\r\n" ++
        "[PRESET1_BEGIN]\r\n[preset00]\r\nzoom=1\r\n[PRESET1_END]\r\n[PRESET2_BEGIN]\r\n[preset00]\r\nzoom=2\r\n[PRESET2_END]";
    const loaded = try parse(raw);
    try std.testing.expectEqual(Blend.@"radial-split", loaded.blend);
    try std.testing.expectEqual(@as(f32, 0), loaded.weight);
    try std.testing.expectEqual(@as(f64, -0.21), loaded.random[4]);
    try std.testing.expectEqualStrings("[preset00]\r\nzoom=1\r\n", loaded.presets[0]);
    const a = std.testing.allocator;
    for (std.enums.values(Blend)) |blend| {
        var pair = loaded;
        pair.blend = blend;
        pair.weight = 0.37;
        const encoded = try encode(a, pair);
        defer a.free(encoded);
        const decoded = try parse(encoded);
        try std.testing.expectEqual(blend, decoded.blend);
        try std.testing.expectEqual(pair.weight, decoded.weight);
        try std.testing.expectEqual(pair.random, decoded.random);
        for (pair.presets, decoded.presets) |want, got| try std.testing.expectEqualStrings(want, got);
    }
}

test "milk2 rejects incomplete, repeated, empty, oversized and invalid content" {
    for ([_][]const u8{ "", blocks ++ blocks, "[PRESET1_BEGIN]\n[PRESET1_END]\n", "[PRESET2_BEGIN]\n", "[PRESET1_BEGIN]", "[SPRITE_BEGIN]\n" ++ blocks, blocks ++ "\x00" }) |bad| {
        if (parse(bad)) |_| return error.UnexpectedSuccess else |_| {}
    }
    try std.testing.expectError(error.InvalidMilk2Header, parse("blending_progress=NaN\n" ++ blocks));
    try std.testing.expectError(error.InvalidMilk2Header, parse("random_1=1\nrandom_1=2\n" ++ blocks));
    try std.testing.expectError(error.InvalidMilk2Blocks, parse(blocks ++ "[SPRITE1_BEGIN]\n[SPRITE2_END]\n"));
    _ = try parse(blocks ++ "[SPRITE2_BEGIN]\nalpha=1\n[SPRITE2_END]\n");
    const a = std.testing.allocator;
    const large = try a.alloc(u8, max_bytes + 1);
    defer a.free(large);
    try std.testing.expectError(error.Milk2TooLarge, parse(large));
    try std.testing.expectEqual(@as(f32, 1), (try parse("blending_progress=-3\nblending_direction=inverted\n" ++ blocks)).weight);
}

test "milk2 maps all named alias groups and falls back to mix" {
    for ([_][]const u8{ "zoom", "side", "clock", "wave", "cercle", "stars2", "cisor", "future-mode" }, [_]Blend{ .@"radial-split", .wipe, .@"spiral-wipe", .@"wave-wipe", .@"ring-burst", .@"kaleido-merge", .@"luma-mask", .mix }) |name, blend| {
        try std.testing.expectEqual(blend, pattern(name));
    }
}

test "milk2 measures the serialized preset boundary in both deck positions" {
    const a = std.testing.allocator;
    const limit = try a.alloc(u8, dna.max_preset_bytes);
    defer a.free(limit);
    const prefix = "[preset00]\nzoom=1\n;";
    @memcpy(limit[0..prefix.len], prefix);
    @memset(limit[prefix.len..], 'p');
    limit[limit.len - 1] = '\n';
    const encoded = try encode(a, .{ .presets = .{ limit, limit } });
    defer a.free(encoded);
    const decoded = try parse(encoded);
    for (decoded.presets) |preset| try std.testing.expectEqualSlices(u8, limit, preset);

    limit[limit.len - 1] = 'p';
    const small = "[preset00]\nzoom=2\n";
    try std.testing.expectError(error.Milk2TooLarge, encode(a, .{ .presets = .{ limit, small } }));
    try std.testing.expectError(error.Milk2TooLarge, encode(a, .{ .presets = .{ small, limit } }));
}
