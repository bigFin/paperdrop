//! Test companion for `src/mashup.zig`.
//!
//! The preset round-trip tests must `@embedFile` the bundled `.milk` files,
//! and Zig resolves embed paths relative to the root module's directory, so
//! they cannot live in `src/mashup.zig`.

const std = @import("std");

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
    "07-kaleido-lotus",
    "08-liquid-chrome",
    "09-acid-bloom",
    "10-aurora-warp",
    "11-hyper-tunnel",
    "12-prism-fracture",
    "13-bioluminescent-abyss",
    "14-molten-amber",
    "15-retro-oscilloscope",
    "16-velvet-horizon",
    "17-fractal-bloom",
    "18-starlight-warp",
    "19-everforest-canopy",
    "20-plasma-lotus",
    "21-synth-canyon",
    "22-liquid-mercury",
    "23-golden-spiral",
    "24-midnight-rain",
    "25-holo-tunnel",
    "26-orbital-rings",
    "27-acid-kaleidoscope",
    "28-aurora-waves",
    "29-crt-lissajous",
    "30-stained-cathedral",
    "31-magnetic-torus",
    "32-coral-caustics",
    "33-fractal-fern",
    "34-synthwave-horizon",
    "35-bioluminescent-reef",
    "36-chrome-helix",
    "37-solar-prominence",
    "38-neon-origami",
    "39-warp-core",
    "40-prism-lattice",
    "41-sacred-mandala",
    "42-liquid-plasma",
    "43-cyber-vector",
    "44-hadal-jelly",
    "45-solar-corona",
    "46-moss-canopy",
    "47-op-art-moire",
    "48-quantum-tunnel",
};
const preset_sources: [preset_names.len][]const u8 = sources: {
    var sources: [preset_names.len][]const u8 = undefined;
    for (preset_names, 0..) |name, i| sources[i] = @embedFile(name ++ ".milk");
    break :sources sources;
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

    // The modular sum covers every combination in any three domains, and every
    // preset in each domain, in 48^3 = 110,592 cases rather than 5,308,416.
    // Reuse arena capacity across iterations so DebugAllocator tracking does
    // not dominate runtime while still checking for leaks on exit.
    var loop_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer loop_arena.deinit();
    const scratch = loop_arena.allocator();
    for (&parsed, 0..) |*motion, m| {
        for (&parsed, 0..) |*overlays, o| {
            for (&parsed, 0..) |*warp, w| {
                _ = loop_arena.reset(.retain_capacity);
                const comp = &parsed[(m + o + w) % parsed.len];
                const out = try mashup.splice(scratch, .{
                    .motion = motion,
                    .overlays = overlays,
                    .warp = warp,
                    .comp = comp,
                });

                const merged = try mashup.parse(scratch, out);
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

test "presets: warp and comp shader blocks are well formed" {
    for (preset_names, preset_sources) |name, source| {
        var parsed = try mashup.parse(testing.allocator, source);
        defer parsed.deinit(testing.allocator);
        checkShaderBlock(parsed.warp_lines, "warp_") catch |err| {
            std.debug.print("{s}: invalid warp shader block\n", .{name});
            return err;
        };
        checkShaderBlock(parsed.comp_lines, "comp_") catch |err| {
            std.debug.print("{s}: invalid composite shader block\n", .{name});
            return err;
        };
    }
}

/// Verifies one shader section: starts at `<prefix>1=` with `shader_body`,
/// has exactly one balanced brace pair, assigns `ret`, and contains no
/// external sampler use.
fn checkShaderBlock(lines: []const []const u8, prefix: []const u8) !void {
    try testing.expect(lines.len >= 4);
    var depth: i32 = 0;
    var has_ret = false;
    for (lines, 1..) |line, index| {
        var key_buf: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "{s}{d}=`", .{ prefix, index });
        try testing.expect(std.mem.startsWith(u8, line, key));
        const code = std.mem.trim(u8, line[key.len..], " \t");
        if (index == 1) try testing.expectEqualStrings("shader_body", code);
        if (index == 2) try testing.expectEqualStrings("{", code);
        if (index == lines.len) try testing.expectEqualStrings("}", code);
        if (depth == 1 and std.mem.startsWith(u8, code, "ret =")) has_ret = true;
        var tokens = std.mem.tokenizeAny(u8, code, " \t=;+-*/(),.{}[]<>?:");
        while (tokens.next()) |token| {
            try testing.expect(!std.mem.startsWith(u8, token, "sampler_"));
            try testing.expect(!std.mem.eql(u8, token, "ang") and !std.mem.eql(u8, token, "mix"));
        }
        for (code) |c| switch (c) {
            '{' => depth += 1,
            '}' => depth -= 1,
            else => {},
        };
        if (index > 1 and index < lines.len) try testing.expectEqual(@as(i32, 1), depth);
    }
    try testing.expectEqual(@as(i32, 0), depth);
    try testing.expect(has_ret);
}

test "starter overlay equations use numbered projectM keys and variables" {
    for (preset_sources) |source| {
        var lines = std.mem.splitScalar(u8, source, '\n');
        var equations: std.StringHashMapUnmanaged(usize) = .empty;
        defer equations.deinit(testing.allocator);
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "wave_") and !std.mem.startsWith(u8, line, "shape_")) continue;
            const equal = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = line[0..equal];
            if (std.mem.indexOf(u8, key, "_per_") == null) continue;
            const digits = std.mem.trimEnd(u8, key, "0123456789").len;
            const number = try std.fmt.parseUnsigned(usize, key[digits..], 10);
            const series = try equations.getOrPut(testing.allocator, key[0..digits]);
            if (!series.found_existing) series.value_ptr.* = 0;
            series.value_ptr.* += 1;
            try testing.expectEqual(series.value_ptr.*, number);
            var tokens = std.mem.tokenizeAny(u8, line[equal + 1 ..], " \t=;+-*/(),");
            while (tokens.next()) |token| {
                try testing.expect(!std.mem.eql(u8, token, "alf") and !std.mem.eql(u8, token, "value"));
            }
        }
        try testing.expect(equations.contains("shape_0_per_frame"));
        try testing.expect(equations.contains("wave_0_per_frame"));
    }
    try testing.expectEqual(@as(usize, 48), preset_names.len);
    for (preset_sources[6..]) |source| {
        try testing.expect(std.mem.indexOf(u8, source, "SPDX-License-Identifier: GPL-3.0-only") != null);
        try testing.expect(std.mem.indexOf(u8, source, "\nwave_0_per_frame1=a =") != null);
        const start = std.mem.indexOf(u8, source, "\nwave_0_per_point1=") orelse return error.MissingPointEquation;
        const end = std.mem.indexOfScalarPos(u8, source, start + 1, '\n') orelse source.len;
        const point = source[start + 1 .. end];
        try testing.expect(std.mem.indexOf(u8, point, "value1") != null and std.mem.indexOf(u8, point, "value2") != null);
    }
}
