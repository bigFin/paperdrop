//! Test companion for `src/mashup.zig`.
//!
//! The preset round-trip tests must `@embedFile` the bundled `.milk` files,
//! and Zig resolves embed paths relative to the root module's directory, so
//! they cannot live in `src/mashup.zig`.

const std = @import("std");

// ---------------------------------------------------------------------------
// Tests that exercise the six bundled presets. They live next to the preset
// directory so `@embedFile` stays inside the test module's package directory.
// ---------------------------------------------------------------------------

const mashup = @import("mashup");
const testing = std.testing;

fn expectLines(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual, 0..) |want, got, i| {
        testing.expectEqualStrings(want, got) catch |err| {
            std.debug.print("line {d} differs\nexpected: {s}\nfound:    {s}\n", .{ i, want, got });
            return err;
        };
    }
}

const preset_names = [_][]const u8{
    "01-everforest-pulse",
    "02-neon-vortex",
    "03-solar-flare",
    "04-jade-ribbons",
    "05-cyber-grid",
    "06-deep-nebula",
};
const preset_sources = [_][]const u8{
    @embedFile("01-everforest-pulse.milk"),
    @embedFile("02-neon-vortex.milk"),
    @embedFile("03-solar-flare.milk"),
    @embedFile("04-jade-ribbons.milk"),
    @embedFile("05-cyber-grid.milk"),
    @embedFile("06-deep-nebula.milk"),
};

test "presets: every bundled preset parses and splices cleanly" {
    var parsed: [preset_sources.len]mashup.PresetDna = undefined;
    var parsed_count: usize = 0;
    defer for (parsed[0..parsed_count]) |*dna| dna.deinit(testing.allocator);

    for (preset_sources, 0..) |source, i| {
        try testing.expect(std.mem.indexOf(u8, source, mashup.preset_section) != null);
        try testing.expect(std.mem.indexOf(u8, source, "MILKDROP_PRESET_VERSION=201") != null);
        try testing.expect(std.mem.indexOf(u8, source, "PSVERSION=3") != null);
        try testing.expect(std.mem.indexOf(u8, source, "PSVERSION_WARP=3") != null);
        try testing.expect(std.mem.indexOf(u8, source, "PSVERSION_COMP=3") != null);
        // No external textures: the engine only ships idle textures anyway.
        try testing.expect(std.mem.indexOf(u8, source, "sampler_rand") == null);
        try testing.expect(std.mem.indexOf(u8, source, "sampler_noise") == null);
        try testing.expect(std.mem.indexOf(u8, source, "_image=") == null);
        try testing.expect(std.mem.indexOf(u8, source, "GetMain(") != null);

        // Preset names match the file names listed above.
        const name_line = try std.fmt.allocPrint(testing.allocator, "preset_name={s}", .{preset_names[i]});
        defer testing.allocator.free(name_line);
        try testing.expect(std.mem.indexOf(u8, source, name_line) != null);

        parsed[parsed_count] = try mashup.parse(testing.allocator, source);
        parsed_count += 1;
        const check = &parsed[parsed_count - 1];

        try testing.expect(check.motion_lines.len > 20);
        try testing.expect(check.overlay_lines.len > 0);
        try testing.expect(check.hasWarpShader());
        try testing.expect(check.hasCompShader());
        try testing.expectEqual(@as(u32, 201), check.preset_version);
        try testing.expectEqual(@as(u32, 3), check.ps_version);
        try testing.expectEqual(@as(u32, 3), check.ps_version_warp);
        try testing.expectEqual(@as(u32, 3), check.ps_version_comp);
        try testing.expectEqual(@as(u32, @max(check.ps_version_warp, check.ps_version_comp)), check.ps_version);
        try testing.expect(!std.mem.startsWith(u8, source, "\xEF\xBB\xBF"));
        try testing.expect(std.mem.indexOfScalar(u8, source, '\r') == null);

        // Each preset survives a parse/splice/parse round trip.
        const round = try mashup.splice(testing.allocator, .{
            .motion = check,
            .overlays = check,
            .warp = check,
            .comp = check,
        });
        defer testing.allocator.free(round);
        var again = try mashup.parse(testing.allocator, round);
        defer again.deinit(testing.allocator);
        try expectLines(check.motion_lines, again.motion_lines);
        try expectLines(check.overlay_lines, again.overlay_lines);
        try expectLines(check.warp_lines, again.warp_lines);
        try expectLines(check.comp_lines, again.comp_lines);
    }

    // Splice every preset's layers onto every other preset's layers (6^4 = 1296).
    for (parsed[0..parsed_count]) |*motion| {
        for (parsed[0..parsed_count]) |*overlays| {
            for (parsed[0..parsed_count]) |*warp| {
                for (parsed[0..parsed_count]) |*comp| {
                    const out = try mashup.splice(testing.allocator, .{
                        .motion = motion,
                        .overlays = overlays,
                        .warp = warp,
                        .comp = comp,
                    });
                    defer testing.allocator.free(out);

                    var merged = try mashup.parse(testing.allocator, out);
                    defer merged.deinit(testing.allocator);
                    try expectLines(motion.motion_lines, merged.motion_lines);
                    try expectLines(overlays.overlay_lines, merged.overlay_lines);
                    try expectLines(warp.warp_lines, merged.warp_lines);
                    try expectLines(comp.comp_lines, merged.comp_lines);
                    try testing.expectEqual(@as(u32, 3), merged.ps_version);
                    try testing.expectEqual(@as(u32, 3), merged.ps_version_warp);
                    try testing.expectEqual(@as(u32, 3), merged.ps_version_comp);
                }
            }
        }
    }
}

test "presets: warp and comp shader blocks are well formed" {
    inline for (.{
        .{ "01", @embedFile("01-everforest-pulse.milk") },
        .{ "02", @embedFile("02-neon-vortex.milk") },
        .{ "03", @embedFile("03-solar-flare.milk") },
        .{ "04", @embedFile("04-jade-ribbons.milk") },
        .{ "05", @embedFile("05-cyber-grid.milk") },
        .{ "06", @embedFile("06-deep-nebula.milk") },
    }) |preset| {
        try checkShaderBlock(preset[1], "warp_", preset[0]);
        try checkShaderBlock(preset[1], "comp_", preset[0]);
    }
}

/// Verifies one shader section: starts at `<prefix>1=` with `shader_body`,
/// has exactly one balanced brace pair, assigns `ret`, and contains no
/// external sampler use.
fn checkShaderBlock(source: []const u8, comptime prefix: []const u8, comptime label: []const u8) !void {
    var opens: isize = 0;
    var closes: isize = 0;
    var has_shader_body = false;
    var has_ret = false;
    var line_count: usize = 0;

    var index: usize = 1;
    while (index <= 512) : (index += 1) {
        var key_buf: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "\n{s}{d}=", .{ prefix, index });
        const at = std.mem.indexOf(u8, source, key) orelse break;
        const start = at + 1;
        const end = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
        const line = source[start + key.len - 1 .. end];
        line_count += 1;

        if (index == 1 and std.mem.indexOf(u8, line, "shader_body") == null) {
            std.debug.print("preset {s}: {s}1 must start with shader_body, got: {s}\n", .{ label, prefix, line });
            return error.ShaderBlock;
        }
        if (std.mem.indexOf(u8, line, "shader_body") != null) has_shader_body = true;
        if (std.mem.indexOf(u8, line, "ret") != null) has_ret = true;
        if (std.mem.indexOf(u8, line, "sampler_rand") != null or
            std.mem.indexOf(u8, line, "sampler_noise") != null)
        {
            std.debug.print("preset {s}: {s} section references an external sampler: {s}\n", .{ label, prefix, line });
            return error.ShaderBlock;
        }
        for (line) |c| switch (c) {
            '{' => opens += 1,
            '}' => closes += 1,
            else => {},
        };
    }

    if (line_count < 3) {
        std.debug.print("preset {s}: {s} section too short ({d} lines)\n", .{ label, prefix, line_count });
        return error.ShaderBlock;
    }
    if (opens != closes or opens != 1) {
        std.debug.print("preset {s}: {s} braces unbalanced ({d} open, {d} close)\n", .{ label, prefix, opens, closes });
        return error.ShaderBlock;
    }
    if (!has_shader_body or !has_ret) {
        std.debug.print("preset {s}: {s} section missing shader_body or ret\n", .{ label, prefix });
        return error.ShaderBlock;
    }
}

test "starter overlay equations use numbered projectM keys and variables" {
    for (preset_sources) |source| {
        var lines = std.mem.splitScalar(u8, source, '\n');
        var equations: usize = 0;
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "wave_") and !std.mem.startsWith(u8, line, "shape_")) continue;
            const equal = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = line[0..equal];
            if (std.mem.indexOf(u8, key, "_per_") == null) continue;
            try testing.expect(std.ascii.isDigit(key[key.len - 1]));
            var tokens = std.mem.tokenizeAny(u8, line[equal + 1 ..], " \t=;+-*/(),");
            while (tokens.next()) |token| {
                try testing.expect(!std.mem.eql(u8, token, "alf") and !std.mem.eql(u8, token, "value"));
            }
            equations += 1;
        }
        try testing.expect(equations > 0);
    }
}
