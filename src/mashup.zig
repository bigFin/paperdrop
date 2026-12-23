//! Pure Zig `.milk` preset parser and "DNA" splicer for paperdrop.
//!
//! A MilkDrop preset is a line-based INI document: a few header lines
//! (`MILKDROP_PRESET_VERSION=...`, `PSVERSION=...`, `PSVERSION_WARP=...`,
//! `PSVERSION_COMP=...`) followed by a `[preset00]` section whose `key=value`
//! lines describe four independent visual layers, which this module calls the
//! preset's *DNA domains*:
//!
//!   * `motion`   - scalar parameters (`decay`, `nWaveMode`, `ob_*`, `mv_*`, ...)
//!                  and the per-frame / per-pixel equation lines.
//!   * `overlays` - custom waveforms (`wavecode_*`, `wave_*`) and custom
//!                  shapes (`shapecode_*`, `shape_*`), plus the drawing
//!                  leftovers that follow the shaders (`bTexWrap`, `fAlphaHelp`,
//!                  `fRr`, `nBorder`, ...).
//!   * `warp`     - the warp shader source lines (`warp_lang=`, `warp_1=` ...).
//!   * `comp`     - the composite shader source lines (`comp_lang=`, `comp_1=` ...).
//!
//! `parse` splits one preset into those four lists without copying the line
//! text; `splice` re-assembles a new, valid preset out of four parsed presets.
//! This is the core of paperdrop's preset mashup feature.

const std = @import("std");

pub const Error = error{
    /// Empty input, no `[preset00]` section, or a malformed section header.
    InvalidPreset,
};

/// Section name that holds every preset parameter.
pub const preset_section = "[preset00]";

/// Header value written for `MILKDROP_PRESET_VERSION`.
pub const milkdrop_preset_version = 201;

const bom = "\xEF\xBB\xBF";

/// One `.milk` preset, split into its four DNA domains.
///
/// The line slices point into the `source` passed to `parse` and stay valid for
/// as long as it does. Each slice is one complete `key=value` line without the
/// trailing line terminator, in original file order. Header lines and the
/// `[preset00]` marker itself are not stored per domain: their versions are
/// kept in the `*_version` fields.
pub const PresetDna = struct {
    motion_lines: []const []const u8 = &.{},
    overlay_lines: []const []const u8 = &.{},
    warp_lines: []const []const u8 = &.{},
    comp_lines: []const []const u8 = &.{},

    /// `MILKDROP_PRESET_VERSION` (0 when absent).
    preset_version: u32 = 0,
    /// `PSVERSION`, the single shader level used by MilkDrop 2.0 presets
    /// (`MILKDROP_PRESET_VERSION=200`). 0 when absent.
    ps_version: u32 = 0,
    /// `PSVERSION_WARP` (`MILKDROP_PRESET_VERSION>=201`). 0 when absent.
    ps_version_warp: u32 = 0,
    /// `PSVERSION_COMP` (`MILKDROP_PRESET_VERSION>=201`). 0 when absent.
    ps_version_comp: u32 = 0,
    has_ps_version: bool = false,
    has_ps_version_warp: bool = false,
    has_ps_version_comp: bool = false,

    /// Frees all line arrays. The line text itself is borrowed from the source
    /// and is never touched.
    pub fn deinit(self: *PresetDna, allocator: std.mem.Allocator) void {
        allocator.free(self.motion_lines);
        allocator.free(self.overlay_lines);
        allocator.free(self.warp_lines);
        allocator.free(self.comp_lines);
        self.* = .{};
    }

    pub fn lineCount(self: PresetDna) usize {
        return self.motion_lines.len + self.overlay_lines.len +
            self.warp_lines.len + self.comp_lines.len;
    }

    /// True when the warp stage has the first numbered shader line.
    pub fn hasWarpShader(self: PresetDna) bool {
        return hasShader(self.warp_lines, "warp_1");
    }

    /// True when the composite stage has the first numbered shader line.
    pub fn hasCompShader(self: PresetDna) bool {
        return hasShader(self.comp_lines, "comp_1");
    }
};

/// Which of the four DNA domains a preset line belongs to.
pub const Domain = enum { motion, overlays, warp, comp };

/// Sources for a four-way splice. Any of the four may be the same preset or
/// may come from the same preset as another.
pub const MashupSpec = struct {
    motion: *const PresetDna,
    overlays: *const PresetDna,
    warp: *const PresetDna,
    comp: *const PresetDna,
};

/// Shader level libprojectM compiles as HLSL-through-GLSL.
const hlsl_shader_level: u32 = 3;
/// Shader level for GLSL shaders (`warp_lang=glsl_330` / `comp_lang=glsl_330`).
const glsl_shader_level: u32 = 2;

/// Splits `source` into a `PresetDna`. The returned line slices borrow from
/// `source`; only the four line arrays are allocated.
///
/// Handles LF and CRLF line endings, a leading UTF-8 BOM, blank lines, comments
/// (`//`, `;`, `#`) and `[section]` headers. Every other `key=value` line inside
/// `[preset00]` lands in exactly one domain.
pub fn parse(allocator: std.mem.Allocator, source: []const u8) (Error || std.mem.Allocator.Error)!PresetDna {
    var text = source;
    if (std.mem.startsWith(u8, text, bom)) text = text[bom.len..];

    var motion: std.ArrayList([]const u8) = .empty;
    errdefer motion.deinit(allocator);
    var overlays: std.ArrayList([]const u8) = .empty;
    errdefer overlays.deinit(allocator);
    var warp: std.ArrayList([]const u8) = .empty;
    errdefer warp.deinit(allocator);
    var comp: std.ArrayList([]const u8) = .empty;
    errdefer comp.deinit(allocator);

    var dna: PresetDna = .{};
    var saw_section = false;
    var in_preset = false;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, std.mem.trimRight(u8, raw_line, "\r"), " \t");
        if (line.len == 0) continue;

        if (line[0] == '[') {
            if (line[line.len - 1] != ']') return error.InvalidPreset;
            const name = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (std.ascii.eqlIgnoreCase(name, "preset00")) {
                saw_section = true;
                in_preset = true;
            } else {
                in_preset = false;
            }
            continue;
        }

        switch (line[0]) {
            '/', ';', '#' => continue,
            else => {},
        }

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            // Not a header and not key=value: nothing we can place.
            if (!in_preset) continue;
            return error.InvalidPreset;
        };
        const key = std.mem.trim(u8, line[0..eq], " \t");

        if (!in_preset) {
            try applyHeader(&dna, key, line[eq + 1 ..]);
            continue;
        }
        if (key.len == 0) return error.InvalidPreset;

        const target = switch (classify(key)) {
            .motion => &motion,
            .overlays => &overlays,
            .warp => &warp,
            .comp => &comp,
        };
        try target.append(allocator, line);
    }

    if (!saw_section) return error.InvalidPreset;

    dna.motion_lines = try motion.toOwnedSlice(allocator);
    errdefer allocator.free(dna.motion_lines);
    dna.overlay_lines = try overlays.toOwnedSlice(allocator);
    errdefer allocator.free(dna.overlay_lines);
    dna.warp_lines = try warp.toOwnedSlice(allocator);
    errdefer allocator.free(dna.warp_lines);
    dna.comp_lines = try comp.toOwnedSlice(allocator);
    return dna;
}

fn applyHeader(dna: *PresetDna, key: []const u8, value_raw: []const u8) (Error || std.mem.Allocator.Error)!void {
    const value = std.mem.trim(u8, value_raw, " \t");
    const slot: *u32 = if (std.ascii.eqlIgnoreCase(key, "MILKDROP_PRESET_VERSION"))
        &dna.preset_version
    else if (std.ascii.eqlIgnoreCase(key, "PSVERSION_WARP"))
        &dna.ps_version_warp
    else if (std.ascii.eqlIgnoreCase(key, "PSVERSION_COMP"))
        &dna.ps_version_comp
    else if (std.ascii.eqlIgnoreCase(key, "PSVERSION"))
        &dna.ps_version
    else
        return;
    if (slot == &dna.ps_version) dna.has_ps_version = true;
    if (slot == &dna.ps_version_warp) dna.has_ps_version_warp = true;
    if (slot == &dna.ps_version_comp) dna.has_ps_version_comp = true;
    slot.* = std.fmt.parseUnsigned(u32, value, 10) catch return error.InvalidPreset;
}

/// Maps a `[preset00]` key to its DNA domain. Keys are matched
/// case-insensitively, like MilkDrop's INI reader does.
pub fn classify(key: []const u8) Domain {
    if (startsWithIgnoreCase(key, "warp_")) return .warp;
    if (startsWithIgnoreCase(key, "comp_")) return .comp;
    if (startsWithIgnoreCase(key, "wave") or
        startsWithIgnoreCase(key, "shape") or
        isOverlayDrawingKey(key))
    {
        // wavecode_N_*, wave_N_*, shapecode_N_*, shape_N_*, nWaveMode,
        // wave_r/g/b/x/y, fWave*, bWave* and the drawing leftovers MilkDrop
        // writes after the shader blocks.
        return .overlays;
    }
    return .motion;
}

/// Keys that change how custom waves and shapes are drawn rather than how the
/// whole frame warps.
const overlay_drawing_keys = [_][]const u8{
    "ntexwrap",
    "btexwrap",
    "falphahelp",
    "frr",
    "nborder",
    "nbordersize",
    "nborderhue",
};

fn isOverlayDrawingKey(key: []const u8) bool {
    for (overlay_drawing_keys) |candidate| {
        if (std.ascii.eqlIgnoreCase(key, candidate)) return true;
    }
    return false;
}
/// True when haystack begins with needle, ignoring ASCII case.
fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i < needle.len) : (i += 1) {
        if (std.ascii.toLower(haystack[i]) != std.ascii.toLower(needle[i])) return false;
    }
    return true;
}

// projectM reads consecutive lines beginning at 1. Later lines alone,
// line 0 and language metadata do not activate a shader.
fn hasShader(lines: []const []const u8, first_key: []const u8) bool {
    for (lines) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (std.ascii.eqlIgnoreCase(key, first_key)) return true;
    }
    return false;
}

/// A section-specific _lang declaration is metadata, never shader source.
fn declaresLang(lines: []const []const u8, section: []const u8) bool {
    // `section` is `warp` or `comp`; the marker key is `<section>_lang`.
    for (lines) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (key.len < section.len) continue;
        if (!startsWithIgnoreCase(key, section)) continue;
        const rest = key[section.len..];
        if (!std.ascii.eqlIgnoreCase(rest, "_lang")) continue;
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (startsWithIgnoreCase(value, "glsl")) return true;
    }
    return false;
}

fn writeHeader(out: *std.ArrayList(u8), allocator: std.mem.Allocator, key: []const u8, value: ?u32) std.mem.Allocator.Error!void {
    if (value) |v| try out.print(allocator, "{s}={d}\n", .{ key, v });
}

/// Builds a complete `.milk` document from four DNA sources.
///
/// Header versions are recomputed so libprojectM accepts the result:
///   * `MILKDROP_PRESET_VERSION` is always `201`.
///   * `PSVERSION_WARP` / `PSVERSION_COMP` are `0` when that shader is absent,
///     `2` when the shader source is GLSL and `3` when it is HLSL (MilkDrop 2
///     shader level). The source preset's own level is used when it is higher,
///     so a hand-written level is never downgraded. A v200 preset without a
///     stage-specific entry keeps its shared PSVERSION for that stage.
///   * `PSVERSION` is the larger of the two shader levels.
///
/// Output layout: header lines, a blank line, `[preset00]`, then the motion,
/// overlay, warp and comp lines in that order, each domain keeping its source
/// order. Caller owns the returned slice.
pub fn splice(allocator: std.mem.Allocator, spec: MashupSpec) std.mem.Allocator.Error![]u8 {
    const warp_level = shaderLevel(spec.warp.*, .warp);
    const comp_level = shaderLevel(spec.comp.*, .comp);
    const ps_version = @max(warp_level, comp_level);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.print(allocator, "MILKDROP_PRESET_VERSION={d}\n", .{milkdrop_preset_version});
    try writeHeader(&out, allocator, "PSVERSION", ps_version);
    try writeHeader(&out, allocator, "PSVERSION_WARP", warp_level);
    try writeHeader(&out, allocator, "PSVERSION_COMP", comp_level);
    try out.appendSlice(allocator, "\n" ++ preset_section ++ "\n");

    try appendLines(&out, allocator, spec.motion.motion_lines);
    try appendLines(&out, allocator, spec.overlays.overlay_lines);
    try appendShaderLines(&out, allocator, spec.warp.warp_lines, "warp_");
    try appendShaderLines(&out, allocator, spec.comp.comp_lines, "comp_");

    return out.toOwnedSlice(allocator);
}

fn appendLines(out: *std.ArrayList(u8), allocator: std.mem.Allocator, lines: []const []const u8) std.mem.Allocator.Error!void {
    for (lines) |line| {
        try out.appendSlice(allocator, line);
        try out.append(allocator, '\n');
    }
}

fn appendShaderLines(out: *std.ArrayList(u8), allocator: std.mem.Allocator, lines: []const []const u8, prefix: []const u8) !void {
    for (lines) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trimEnd(u8, line[0..eq], " \t");
        // The DNA parser accepts mixed case, but 4.1.8 GetCode looks up
        // literal lowercase keys. Normalize code keys only, not the values.
        if (startsWithIgnoreCase(key, prefix) and key.len > prefix.len and
            std.mem.indexOfNone(u8, key[prefix.len..], "0123456789") == null)
        {
            try out.print(allocator, "{s}{s}{s}\n", .{ prefix, key[prefix.len..], line[eq..] });
        } else {
            try appendLines(out, allocator, &.{line});
        }
    }
}

fn shaderLevel(dna: PresetDna, comptime stage: enum { warp, comp }) u32 {
    const lines = if (stage == .warp) dna.warp_lines else dna.comp_lines;
    if (!hasShader(lines, @tagName(stage) ++ "_1")) return 0;
    const stated = if (stage == .warp) dna.ps_version_warp else dna.ps_version_comp;
    const explicit = if (stage == .warp) dna.has_ps_version_warp else dna.has_ps_version_comp;
    // A v200 preset's single level governs both stages unless a stage
    // provides its own. Preserve that level even when it is below our default.
    if (dna.preset_version == 200 and !explicit and dna.has_ps_version) return dna.ps_version;
    const floor: u32 = if (declaresLang(lines, @tagName(stage))) glsl_shader_level else hlsl_shader_level;
    return @max(stated, floor);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectLines(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try testing.expectEqualStrings(want, got);
}

const classic_preset =
    \\MILKDROP_PRESET_VERSION=201
    \\PSVERSION=3
    \\PSVERSION_WARP=3
    \\PSVERSION_COMP=3
    \\
    \\[preset00]
    \\fRating=3.000000
    \\fGammaAdj=1.700000
    \\nWaveMode=2
    \\nMotionVectorsX=12.000000
    \\fWaveAlpha=0.700000
    \\b1n=0.000000
    \\per_frame_init_1=q1 = 0;
    \\per_frame_1=zoom = 1.0 + 0.04*bass;
    \\per_frame_2=rot = 0.03*sin(time*0.5);
    \\per_pixel_1=zoom = zoom + 0.01*(1-rad);
    \\wavecode_0_enabled=1
    \\wavecode_0_samples=512
    \\wave_0_per_point1=x = sample;
    \\shapecode_0_enabled=1
    \\shape_0_per_frame1=rad = 0.2;
    \\bTexWrap=0
    \\warp_1=`shader_body
    \\warp_2=`{
    \\warp_3=`  ret = GetMain(uv);
    \\warp_4=`}
    \\comp_1=`shader_body
    \\comp_2=`{
    \\comp_3=`  ret = GetMain(uv) * 1.1;
    \\comp_4=`}
;

test "parse: strips BOM, handles CRLF and classifies every key" {
    // Re-encode the classic preset as BOM + CRLF to exercise both.
    var crlf: std.ArrayList(u8) = .empty;
    defer crlf.deinit(testing.allocator);
    try crlf.appendSlice(testing.allocator, bom);
    for (classic_preset, 0..) |c, i| {
        if (c == '\n') {
            if (i + 1 < classic_preset.len) try crlf.appendSlice(testing.allocator, "\r\n");
        } else {
            try crlf.append(testing.allocator, c);
        }
    }

    var dna = try parse(testing.allocator, crlf.items);
    defer dna.deinit(testing.allocator);

    try testing.expectEqual(@as(u32, 201), dna.preset_version);
    try testing.expectEqual(@as(u32, 3), dna.ps_version);
    try testing.expectEqual(@as(u32, 3), dna.ps_version_warp);
    try testing.expectEqual(@as(u32, 3), dna.ps_version_comp);

    // Nothing dropped, nothing duplicated.
    var source_lines: usize = 0;
    var it = std.mem.splitScalar(u8, classic_preset, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == '[') continue;
        if (std.mem.startsWith(u8, line, "MILKDROP") or std.mem.startsWith(u8, line, "PSVERSION")) continue;
        source_lines += 1;
    }
    try testing.expectEqual(source_lines, dna.lineCount());

    // No stray carriage returns.
    for (dna.motion_lines) |line| try testing.expect(std.mem.indexOfScalar(u8, line, '\r') == null);
    for (dna.warp_lines) |line| try testing.expect(std.mem.indexOfScalar(u8, line, '\r') == null);

    // Exact domain contents and order. Motion is declared first in the file,
    // then overlays, then the shaders.
    try expectLines(&.{
        "fRating=3.000000",
        "fGammaAdj=1.700000",
        "nWaveMode=2",
        "nMotionVectorsX=12.000000",
        "fWaveAlpha=0.700000",
        "b1n=0.000000",
        "per_frame_init_1=q1 = 0;",
        "per_frame_1=zoom = 1.0 + 0.04*bass;",
        "per_frame_2=rot = 0.03*sin(time*0.5);",
        "per_pixel_1=zoom = zoom + 0.01*(1-rad);",
    }, dna.motion_lines);
    try expectLines(&.{
        "wavecode_0_enabled=1",
        "wavecode_0_samples=512",
        "wave_0_per_point1=x = sample;",
        "shapecode_0_enabled=1",
        "shape_0_per_frame1=rad = 0.2;",
        "bTexWrap=0",
    }, dna.overlay_lines);
    try expectLines(&.{
        "warp_1=`shader_body",
        "warp_2=`{",
        "warp_3=`  ret = GetMain(uv);",
        "warp_4=`}",
    }, dna.warp_lines);
    try expectLines(&.{
        "comp_1=`shader_body",
        "comp_2=`{",
        "comp_3=`  ret = GetMain(uv) * 1.1;",
        "comp_4=`}",
    }, dna.comp_lines);

    try testing.expect(dna.hasWarpShader());
    try testing.expect(dna.hasCompShader());
}

test "parse: randomizer leftovers stay in the overlays domain" {
    var dna = try parse(testing.allocator,
        \\[preset00]
        \\bTexWrap=1
        \\fAlphaHelp=0.5
        \\fRr=0.3
        \\nBorder=2
    );
    defer dna.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 4), dna.overlay_lines.len);
    try testing.expectEqual(@as(usize, 0), dna.motion_lines.len);
}

test "parse: keys are classified case-insensitively" {
    var dna = try parse(testing.allocator,
        \\[preset00]
        \\ZOOM=1.0
        \\Wave_0_a=1
        \\WARP_1=shader_body { ret = GetMain(uv); }
        \\[Preset00]
    );
    defer dna.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), dna.motion_lines.len);
    try testing.expectEqual(@as(usize, 1), dna.overlay_lines.len);
    try testing.expectEqual(@as(usize, 1), dna.warp_lines.len);
    try testing.expect(dna.hasWarpShader());
}

test "parse: rejects empty, section-less and malformed presets" {
    try testing.expectError(error.InvalidPreset, parse(testing.allocator, ""));
    try testing.expectError(error.InvalidPreset, parse(testing.allocator, "\n\r\n   \n"));
    try testing.expectError(error.InvalidPreset, parse(testing.allocator, bom));
    try testing.expectError(error.InvalidPreset, parse(testing.allocator,
        \\MILKDROP_PRESET_VERSION=201
        \\PSVERSION=3
        \\zoom=1.0
    ));
    try testing.expectError(error.InvalidPreset, parse(testing.allocator,
        \\[preset99]
        \\zoom=1.0
    ));
    try testing.expectError(error.InvalidPreset, parse(testing.allocator,
        \\[preset00
        \\zoom=1.0
    ));
    try testing.expectError(error.InvalidPreset, parse(testing.allocator,
        \\[preset00]
        \\this line has no equals sign
    ));
    try testing.expectError(error.InvalidPreset, parse(testing.allocator,
        \\PSVERSION_WARP=three
        \\[preset00]
    ));
}

test "splice: round trip of a single parsed preset" {
    var dna = try parse(testing.allocator, classic_preset);
    defer dna.deinit(testing.allocator);

    const out = try splice(testing.allocator, .{
        .motion = &dna,
        .overlays = &dna,
        .warp = &dna,
        .comp = &dna,
    });
    defer testing.allocator.free(out);

    const expected =
        \\MILKDROP_PRESET_VERSION=201
        \\PSVERSION=3
        \\PSVERSION_WARP=3
        \\PSVERSION_COMP=3
        \\
        \\[preset00]
        \\fRating=3.000000
        \\fGammaAdj=1.700000
        \\nWaveMode=2
        \\nMotionVectorsX=12.000000
        \\fWaveAlpha=0.700000
        \\b1n=0.000000
        \\per_frame_init_1=q1 = 0;
        \\per_frame_1=zoom = 1.0 + 0.04*bass;
        \\per_frame_2=rot = 0.03*sin(time*0.5);
        \\per_pixel_1=zoom = zoom + 0.01*(1-rad);
        \\wavecode_0_enabled=1
        \\wavecode_0_samples=512
        \\wave_0_per_point1=x = sample;
        \\shapecode_0_enabled=1
        \\shape_0_per_frame1=rad = 0.2;
        \\bTexWrap=0
        \\warp_1=`shader_body
        \\warp_2=`{
        \\warp_3=`  ret = GetMain(uv);
        \\warp_4=`}
        \\comp_1=`shader_body
        \\comp_2=`{
        \\comp_3=`  ret = GetMain(uv) * 1.1;
        \\comp_4=`}
        \\
    ;
    try testing.expectEqualStrings(expected, out);

    // And the output must parse again into the same domains.
    var again = try parse(testing.allocator, out);
    defer again.deinit(testing.allocator);
    try expectLines(dna.motion_lines, again.motion_lines);
    try expectLines(dna.overlay_lines, again.overlay_lines);
    try expectLines(dna.warp_lines, again.warp_lines);
    try expectLines(dna.comp_lines, again.comp_lines);
}

// Four distinct source presets for the mashup tests.
const preset_a = // rhythm-heavy motion, no shaders, its own custom wave
    \\MILKDROP_PRESET_VERSION=201
    \\PSVERSION=3
    \\PSVERSION_WARP=3
    \\PSVERSION_COMP=3
    \\[preset00]
    \\fDecay=0.960000
    \\zoom=0.980000
    \\rot=0.020000
    \\wave_r=0.900000
    \\per_frame_1=zoom = 1.0 + 0.04*bass;
;
const preset_b = // overlays only: two custom shapes and a leftover key
    \\MILKDROP_PRESET_VERSION=201
    \\PSVERSION=3
    \\PSVERSION_WARP=3
    \\PSVERSION_COMP=3
    \\[preset00]
    \\wavecode_0_enabled=0
    \\shapecode_0_enabled=1
    \\shapecode_0_sides=64
    \\shape_0_per_frame1=rad = 0.2 + 0.05*bass;
    \\shapecode_1_enabled=1
    \\shapecode_1_sides=3
    \\shape_1_per_frame1=a = 0.4;
    \\bTexWrap=0
;
const preset_c = // warp shader only
    \\MILKDROP_PRESET_VERSION=201
    \\PSVERSION=3
    \\PSVERSION_WARP=3
    \\PSVERSION_COMP=3
    \\[preset00]
    \\warp_1=`shader_body
    \\warp_2=`{
    \\warp_3=`  float2 uv2 = uv - 0.5;
    \\warp_4=`  ret = GetMain(uv2 * 1.01 + 0.5);
    \\warp_5=`}
;
const preset_d = // comp shader plus its own motion noise
    \\MILKDROP_PRESET_VERSION=201
    \\PSVERSION=3
    \\PSVERSION_WARP=3
    \\PSVERSION_COMP=3
    \\[preset00]
    \\bBrighten=0
    \\per_frame_1=q1 = bass;
    \\comp_1=`shader_body
    \\comp_2=`{
    \\comp_3=`  float3 col = GetMain(uv);
    \\comp_4=`  ret = pow(col, 0.8);
    \\comp_5=`}
;

test "splice: four-way mashup keeps per-domain order and computes versions" {
    var a = try parse(testing.allocator, preset_a);
    defer a.deinit(testing.allocator);
    var b = try parse(testing.allocator, preset_b);
    defer b.deinit(testing.allocator);
    var c = try parse(testing.allocator, preset_c);
    defer c.deinit(testing.allocator);
    var d = try parse(testing.allocator, preset_d);
    defer d.deinit(testing.allocator);

    const out = try splice(testing.allocator, .{
        .motion = &a,
        .overlays = &b,
        .warp = &c,
        .comp = &d,
    });
    defer testing.allocator.free(out);

    // Sanity: every source line survived exactly once.
    try testing.expectEqual(a.motion_lines.len + b.overlay_lines.len + c.warp_lines.len + d.comp_lines.len, countBodyLines(out));

    const expected =
        \\MILKDROP_PRESET_VERSION=201
        \\PSVERSION=3
        \\PSVERSION_WARP=3
        \\PSVERSION_COMP=3
        \\
        \\[preset00]
        \\fDecay=0.960000
        \\zoom=0.980000
        \\rot=0.020000
        \\per_frame_1=zoom = 1.0 + 0.04*bass;
        \\wavecode_0_enabled=0
        \\shapecode_0_enabled=1
        \\shapecode_0_sides=64
        \\shape_0_per_frame1=rad = 0.2 + 0.05*bass;
        \\shapecode_1_enabled=1
        \\shapecode_1_sides=3
        \\shape_1_per_frame1=a = 0.4;
        \\bTexWrap=0
        \\warp_1=`shader_body
        \\warp_2=`{
        \\warp_3=`  float2 uv2 = uv - 0.5;
        \\warp_4=`  ret = GetMain(uv2 * 1.01 + 0.5);
        \\warp_5=`}
        \\comp_1=`shader_body
        \\comp_2=`{
        \\comp_3=`  float3 col = GetMain(uv);
        \\comp_4=`  ret = pow(col, 0.8);
        \\comp_5=`}
        \\
    ;
    // The exact compare also proves motion-before-overlays ordering and that
    // D's own motion line did not leak into the result.
    try testing.expectEqualStrings(expected, out);

    // Re-parsing the mashup gives exactly the source lines per domain.
    var merged = try parse(testing.allocator, out);
    defer merged.deinit(testing.allocator);
    try expectLines(a.motion_lines, merged.motion_lines);
    try expectLines(b.overlay_lines, merged.overlay_lines);
    try expectLines(c.warp_lines, merged.warp_lines);
    try expectLines(d.comp_lines, merged.comp_lines);
    try testing.expectEqual(@as(u32, 3), merged.ps_version);
    try testing.expectEqual(@as(u32, 3), merged.ps_version_warp);
    try testing.expectEqual(@as(u32, 3), merged.ps_version_comp);
}

fn countBodyLines(text: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == '[') continue;
        if (std.mem.startsWith(u8, line, "MILKDROP")) continue;
        if (std.mem.startsWith(u8, line, "PSVERSION")) continue;
        n += 1;
    }
    return n;
}

test "splice: shaderless warp with a shader comp yields PSVERSION_WARP=0" {
    var shaderless = try parse(testing.allocator,
        \\MILKDROP_PRESET_VERSION=201
        \\PSVERSION=3
        \\PSVERSION_WARP=3
        \\PSVERSION_COMP=3
        \\[preset00]
        \\zoom=0.99
    );
    defer shaderless.deinit(testing.allocator);
    var shader = try parse(testing.allocator, preset_d);
    defer shader.deinit(testing.allocator);

    const out = try splice(testing.allocator, .{
        .motion = &shaderless,
        .overlays = &shaderless,
        .warp = &shaderless,
        .comp = &shader,
    });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "PSVERSION=3\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "PSVERSION_WARP=0\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "PSVERSION_COMP=3\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "warp_1=") == null);

    var merged = try parse(testing.allocator, out);
    defer merged.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), merged.ps_version_warp);
    try testing.expectEqual(@as(u32, 3), merged.ps_version_comp);
    try testing.expectEqual(@as(u32, 3), merged.ps_version);
    try testing.expect(!merged.hasWarpShader());
    try testing.expect(merged.hasCompShader());
}

test "splice: classic shaderless preset keeps zero shader levels" {
    var plain = try parse(testing.allocator,
        \\MILKDROP_PRESET_VERSION=201
        \\PSVERSION=3
        \\PSVERSION_WARP=3
        \\PSVERSION_COMP=3
        \\[preset00]
        \\zoom=0.99
    );
    defer plain.deinit(testing.allocator);

    const out = try splice(testing.allocator, .{
        .motion = &plain,
        .overlays = &plain,
        .warp = &plain,
        .comp = &plain,
    });
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        \\MILKDROP_PRESET_VERSION=201
        \\PSVERSION=0
        \\PSVERSION_WARP=0
        \\PSVERSION_COMP=0
        \\
        \\[preset00]
        \\zoom=0.99
        \\
    , out);
}

test "splice: MilkDrop 2.0 single-PSVERSION preset is upgraded to 201 headers" {
    var old = try parse(testing.allocator,
        \\MILKDROP_PRESET_VERSION=200
        \\PSVERSION=2
        \\[preset00]
        \\zoom=0.99
        \\warp_1=shader_body { ret = GetMain(uv); }
    );
    defer old.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), old.ps_version);
    try testing.expectEqual(@as(u32, 0), old.ps_version_warp);

    const out = try splice(testing.allocator, .{
        .motion = &old,
        .overlays = &old,
        .warp = &old,
        .comp = &old,
    });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "MILKDROP_PRESET_VERSION=201\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "PSVERSION=2\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "PSVERSION_WARP=2\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "PSVERSION_COMP=0\n") != null);
}

test "splice: glsl_330 shaders keep level 2" {
    var glsl = try parse(testing.allocator,
        \\MILKDROP_PRESET_VERSION=201
        \\[preset00]
        \\WaRp_LaNg=GLSL_330
        \\warp_1=shader_body {
        \\warp_2=  ret = texture(sampler_main, uv).xyz;
        \\warp_3=}
        \\comp_lang=glsl_330
        \\comp_1=shader_body { ret = GetMain(uv); }
    );
    defer glsl.deinit(testing.allocator);

    const out = try splice(testing.allocator, .{
        .motion = &glsl,
        .overlays = &glsl,
        .warp = &glsl,
        .comp = &glsl,
    });
    defer testing.allocator.free(out);
    // No preset-wide PSVERSION is stated, so the GLSL language floor applies
    // and a GLSL mashup stays at level 2.
    try testing.expect(std.mem.indexOf(u8, out, "PSVERSION=2\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "PSVERSION_WARP=2\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "PSVERSION_COMP=2\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "WaRp_LaNg=GLSL_330\n") != null);
}

test "sparse stage metadata and orphan lines do not activate shaders" {
    var sparse = try parse(testing.allocator,
        \\MILKDROP_PRESET_VERSION=200
        \\PSVERSION=3
        \\[preset00]
        \\warp_0=not source
        \\warp_2=not source
        \\CoMp_LaNg=shader_body { ret = 1; }
    );
    defer sparse.deinit(testing.allocator);
    try testing.expect(!sparse.hasWarpShader() and !sparse.hasCompShader());
    try testing.expectEqual(@as(u32, 0), shaderLevel(sparse, .warp));
    try testing.expectEqual(@as(u32, 0), shaderLevel(sparse, .comp));
}

test "parse: comment lines and odd spacing are handled" {
    var dna = try parse(testing.allocator,
        \\# exported by paperdrop
        \\; hash comment
        \\// slash comment
        \\[preset00]
        \\  zoom = 0.99
    );
    defer dna.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), dna.motion_lines.len);
    try testing.expectEqualStrings("zoom = 0.99", dna.motion_lines[0]);
}

// ---------------------------------------------------------------------------
// File helper for host tooling (the CLI and tests).
// ---------------------------------------------------------------------------

/// Result of loading a preset from disk.
pub const LoadedPreset = struct {
    /// File contents; DNA line slices borrow from this.
    source: []u8,
    dna: PresetDna,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *LoadedPreset) void {
        self.dna.deinit(self.allocator);
        self.allocator.free(self.source);
        self.* = undefined;
    }
};

pub const max_preset_bytes = 8 * 1024 * 1024;

/// Reads one `.milk` preset from disk (max 8 MiB) and parses it.
pub fn loadFile(allocator: std.mem.Allocator, path: []const u8) !LoadedPreset {
    const file: std.fs.File = .{ .handle = try std.posix.open(path, .{ .NONBLOCK = true, .CLOEXEC = true }, 0) };
    defer file.close();
    if ((try file.stat()).kind != .file) return error.NotRegularFile;
    return loadOpenFile(allocator, file);
}

/// Reads from an already opened file; the caller retains ownership of the handle.
pub fn loadOpenFile(allocator: std.mem.Allocator, file: std.fs.File) !LoadedPreset {
    return parseOwned(allocator, try file.readToEndAlloc(allocator, max_preset_bytes));
}

fn parseOwned(allocator: std.mem.Allocator, source: []u8) !LoadedPreset {
    errdefer allocator.free(source);
    const dna = try parse(allocator, source);
    return .{ .source = source, .dna = dna, .allocator = allocator };
}

/// Publish a complete splice without opening/truncating the destination.
pub fn writeAtomic(path: []const u8, data: []const u8) !void {
    if (path.len == 0 or path[path.len - 1] == '/') return error.InvalidDestination;
    var dir = try std.fs.cwd().openDir(std.fs.path.dirname(path) orelse ".", .{});
    defer dir.close();
    const basename = std.fs.path.basename(path);
    try checkDestination(dir, basename);
    var temp = try dir.atomicFile(basename, .{ .mode = 0o644, .write_buffer = &.{} });
    defer temp.deinit();
    try temp.file_writer.file.writeAll(data);
    try temp.file_writer.file.sync();
    // Recheck after writing. Neither this check nor rename follows the final
    // symlink, and both act on the same pinned parent directory.
    try checkDestination(dir, basename);
    try temp.finish();
}

fn checkDestination(dir: std.fs.Dir, basename: []const u8) !void {
    const posix = std.posix;
    const stat = posix.fstatat(dir.fd, basename, posix.AT.SYMLINK_NOFOLLOW) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (!posix.S.ISREG(stat.mode)) return error.NotRegularFile;
}

test "atomic mashup export creates and replaces regular files but refuses directories and symlinks" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(root);
    const file = try std.fs.path.join(a, &.{ root, "test.milk" });
    defer a.free(file);
    const link = try std.fs.path.join(a, &.{ root, "link.milk" });
    defer a.free(link);
    const original = "[preset00]\nzoom=1\n";
    const replacement = "[preset00]\nzoom=2\n";

    try writeAtomic(file, original);
    const open = try tmp.dir.openFile("test.milk", .{});
    defer open.close();
    try writeAtomic(file, replacement);
    const before = try open.readToEndAlloc(a, 1024);
    defer a.free(before);
    try testing.expectEqualStrings(original, before);
    const after = try tmp.dir.readFileAlloc(a, "test.milk", 1024);
    defer a.free(after);
    try testing.expectEqualStrings(replacement, after);

    try tmp.dir.symLink("test.milk", "link.milk", .{});
    try testing.expectError(error.NotRegularFile, writeAtomic(link, original));
    try testing.expectError(error.NotRegularFile, writeAtomic(root, original));
}
