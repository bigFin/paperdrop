// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const eq = std.mem.eql;
const effects = @import("effects.zig");
const audio = @import("audio.zig");

pub const usage =
    \\paperdrop [--output NAME] [--fps 1..240] [--screensaver [--dismiss-on-input]]
    \\  [--preset PATH | --bundled-preset FILENAME | --preset-dir DIR |
    \\   --mashup MOTION,OVERLAYS,WARP,COMP | --mashup-dir DIR [--mashup-seed U64] |
    \\   --mashup-seed U64] [--preset-duration SECONDS]
    \\  [--deck-b PATH | --deck-b-bundled FILENAME]
    \\  [--blend-mode mix|add|screen|multiply|difference|luma-key|wipe]
    \\  [--blend-weight 0..1] [--kaleidoscope 1|2|4|6] [--hue-shift DEGREES]
    \\  [--saturation 0..2] [--brightness 0..2] [--beat-sensitivity FLOAT]
    \\  [--audio [--audio-source desktop|mic] | --test-beat]
    \\  [--status-fd FD | --export-still-png PATH [--width PX] [--height PX] [--frames N]]
    \\paperdrop --list-bundled-presets
    \\paperdrop --help | --version
    \\Bundled selectors take .milk basenames. A seed without DIR uses bundled presets.
    \\--list-bundled-presets must be used alone. It lists basenames without rendering.
    \\
;

pub const Options = struct {
    preset: ?[]const u8 = null,
    bundled_preset: ?[]const u8 = null,
    preset_dir: ?[]const u8 = null,
    preset_duration: f64 = 30,
    deck_b: ?[]const u8 = null,
    deck_b_bundled: ?[]const u8 = null,
    list_bundled_presets: bool = false,
    mashup: ?[4][]const u8 = null,
    mashup_dir: ?[]const u8 = null,
    mashup_seed: ?u64 = null,
    beat_sensitivity: f32 = 1,
    fx: effects.Settings = .{},
    audio: bool = false,
    audio_source: audio.Source = .desktop,
    test_beat: bool = false,
    output: ?[]const u8 = null,
    fps: u32 = 60,
    screensaver: bool = false,
    dismiss: bool = false,
    status_fd: ?i32 = null,
    still: ?[]const u8 = null,
    width: i32 = 1280,
    height: i32 = 720,
    frames: u32 = 30,

    pub fn parse(args: []const []const u8) !Options {
        // Check before --help and --version can return early in either order.
        for (args) |arg| {
            if (eq(u8, arg, "--list-bundled-presets")) {
                if (args.len != 1) return error.ConflictingListOptions;
                return .{ .list_bundled_presets = true };
            }
        }
        var opts: Options = .{};
        var weight: ?f32 = null;
        var source_set = false;
        var still_options = false;
        var i: usize = 0;
        args_loop: while (i < args.len) : (i += 1) {
            const key = args[i];
            if (eq(u8, key, "--help")) return error.Help;
            if (eq(u8, key, "--version")) return error.Version;
            inline for (.{ "audio", "test-beat", "screensaver", "dismiss-on-input" }, .{ "audio", "test_beat", "screensaver", "dismiss" }) |flag, field| {
                if (eq(u8, key, "--" ++ flag)) {
                    @field(opts, field) = true;
                    continue :args_loop;
                }
            }
            i += 1;
            if (i == args.len or args[i].len == 0) return error.MissingValue;
            const value = args[i];
            if (std.mem.startsWith(u8, value, "--") and
                !((eq(u8, key, "--bundled-preset") or eq(u8, key, "--deck-b-bundled")) and validBundledBasename(value))) return error.MissingValue;
            if (eq(u8, key, "--preset")) {
                opts.preset = value;
            } else if (eq(u8, key, "--bundled-preset")) {
                if (!validBundledBasename(value)) return error.InvalidBundledBasename;
                opts.bundled_preset = value;
            } else if (eq(u8, key, "--preset-dir")) {
                opts.preset_dir = value;
            } else if (eq(u8, key, "--preset-duration")) {
                opts.preset_duration = try bounded(f64, value, 0.001, 1e9);
            } else if (eq(u8, key, "--deck-b")) {
                opts.deck_b = value;
            } else if (eq(u8, key, "--deck-b-bundled")) {
                if (!validBundledBasename(value)) return error.InvalidBundledBasename;
                opts.deck_b_bundled = value;
            } else if (eq(u8, key, "--mashup")) {
                var paths: [4][]const u8 = undefined;
                var parts = std.mem.splitScalar(u8, value, ',');
                for (&paths) |*path| {
                    path.* = parts.next() orelse return error.InvalidMashup;
                    if (path.len == 0) return error.InvalidMashup;
                }
                if (parts.next() != null) return error.InvalidMashup;
                opts.mashup = paths;
            } else if (eq(u8, key, "--mashup-dir")) {
                opts.mashup_dir = value;
            } else if (eq(u8, key, "--mashup-seed")) {
                opts.mashup_seed = try std.fmt.parseInt(u64, value, 10);
            } else if (eq(u8, key, "--beat-sensitivity")) {
                opts.beat_sensitivity = try bounded(f32, value, 0, std.math.floatMax(f32));
            } else if (eq(u8, key, "--blend-mode")) {
                opts.fx.blend = std.meta.stringToEnum(effects.Blend, value) orelse return error.InvalidBlendMode;
            } else if (eq(u8, key, "--blend-weight")) {
                weight = try bounded(f32, value, 0, 1);
            } else if (eq(u8, key, "--kaleidoscope")) {
                opts.fx.sectors = switch (try std.fmt.parseInt(u32, value, 10)) {
                    1, 2, 4, 6 => |n| @intCast(n),
                    else => return error.InvalidKaleidoscope,
                };
            } else if (eq(u8, key, "--hue-shift")) {
                opts.fx.hue = @mod(try bounded(f32, value, -std.math.floatMax(f32), std.math.floatMax(f32)), 360);
            } else if (eq(u8, key, "--saturation")) {
                opts.fx.saturation = try bounded(f32, value, 0, 2);
            } else if (eq(u8, key, "--brightness")) {
                opts.fx.brightness = try bounded(f32, value, 0, 2);
            } else if (eq(u8, key, "--audio-source")) {
                source_set = true;
                opts.audio_source = std.meta.stringToEnum(audio.Source, value) orelse return error.InvalidAudioSource;
            } else if (eq(u8, key, "--output")) {
                opts.output = value;
            } else if (eq(u8, key, "--fps")) {
                opts.fps = try positive(u32, value, 240);
            } else if (eq(u8, key, "--status-fd")) {
                for (value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidStatusFd;
                const fd = std.fmt.parseInt(u31, value, 10) catch return error.InvalidStatusFd;
                if (fd < 3 or opts.status_fd != null) return error.InvalidStatusFd;
                opts.status_fd = fd;
            } else if (eq(u8, key, "--export-still-png")) {
                opts.still = value;
            } else if (eq(u8, key, "--width")) {
                opts.width = try positive(i32, value, 8192);
                still_options = true;
            } else if (eq(u8, key, "--height")) {
                opts.height = try positive(i32, value, 8192);
                still_options = true;
            } else if (eq(u8, key, "--frames")) {
                opts.frames = try positive(u32, value, std.math.maxInt(u32));
                still_options = true;
            } else return error.UnknownOption;
        }
        var selections: usize = 0;
        inline for (.{ opts.preset, opts.bundled_preset, opts.preset_dir, opts.mashup, opts.mashup_dir }) |selection| {
            selections += @intFromBool(selection != null);
        }
        if (opts.mashup_seed != null and opts.mashup_dir == null) selections += 1;
        if (selections > 1 or (opts.deck_b != null and opts.deck_b_bundled != null)) return error.ConflictingPresetOptions;
        if ((opts.audio and opts.test_beat) or (source_set and !opts.audio)) return error.ConflictingAudioOptions;
        if (opts.dismiss and !opts.screensaver) return error.DismissRequiresScreensaver;
        if (opts.still != null and (opts.status_fd != null or opts.output != null or opts.screensaver)) return error.ConflictingExportOptions;
        if (still_options and opts.still == null) return error.ConflictingExportOptions;
        opts.fx.weight = weight orelse (if (opts.deck_b != null or opts.deck_b_bundled != null) @as(f32, 0.5) else 0);
        return opts;
    }
};

pub fn validBundledBasename(name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".milk") or std.mem.indexOfAny(u8, name, "/\\") != null or
        std.mem.indexOf(u8, name, "..") != null) return false;
    const utf8 = std.unicode.Utf8View.init(name) catch return false;
    var it = utf8.iterator();
    while (it.nextCodepoint()) |cp| if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    return true;
}

fn bounded(comptime T: type, s: []const u8, min: T, max: T) !T {
    const n = try std.fmt.parseFloat(T, s);
    if (!std.math.isFinite(n) or n < min or n > max) return error.OutOfRange;
    return n;
}

fn positive(comptime T: type, s: []const u8, max: T) !T {
    const n = try std.fmt.parseInt(T, s, 10);
    if (n < 1 or n > max) return error.OutOfRange;
    return n;
}

test "CLI chooses silent defaults and enables blend weight only with a second deck" {
    const defaults = try Options.parse(&.{});
    try std.testing.expect(!defaults.audio and !defaults.test_beat and defaults.audio_source == .desktop);
    try std.testing.expectEqual(@as(f32, 0), defaults.fx.weight);
    try std.testing.expectEqual(@as(u32, 60), defaults.fps);
    const dual = try Options.parse(&.{ "--deck-b", "b.milk", "--blend-mode", "luma-key", "--hue-shift", "-45", "--test-beat" });
    try std.testing.expect(dual.test_beat and dual.fx.weight == 0.5 and dual.fx.blend == .@"luma-key" and dual.fx.hue == 315);
}

test "CLI rejects ambiguous audio, preset and export inputs" {
    try std.testing.expectError(error.ConflictingAudioOptions, Options.parse(&.{ "--audio-source", "mic" }));
    try std.testing.expectError(error.ConflictingAudioOptions, Options.parse(&.{ "--audio", "--test-beat" }));
    try std.testing.expectError(error.ConflictingPresetOptions, Options.parse(&.{ "--preset", "a", "--mashup-dir", "b" }));
    try std.testing.expectError(error.InvalidMashup, Options.parse(&.{ "--mashup", "a,b,,d" }));
    try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--blend-weight", "nan" }));
    try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--fps", "241" }));
    try std.testing.expectError(error.InvalidStatusFd, Options.parse(&.{ "--status-fd", "2" }));
    try std.testing.expectError(error.ConflictingExportOptions, Options.parse(&.{ "--status-fd", "3", "--export-still-png", "a.png" }));
}

test "CLI recognizes bundled catalog and both deck selectors" {
    try std.testing.expect((try Options.parse(&.{"--list-bundled-presets"})).list_bundled_presets);
    const dual = try Options.parse(&.{ "--bundled-preset", "10-aurora-warp.milk", "--deck-b-bundled", "07-kaleido-lotus.milk" });
    try std.testing.expectEqualStrings("10-aurora-warp.milk", dual.bundled_preset.?);
    try std.testing.expectEqualStrings("07-kaleido-lotus.milk", dual.deck_b_bundled.?);
    try std.testing.expectEqual(@as(f32, 0.5), dual.fx.weight);
    try std.testing.expectEqual(@as(f32, 0.25), (try Options.parse(&.{ "--deck-b-bundled", "--foo.milk", "--blend-weight", "0.25" })).fx.weight);
    try std.testing.expectError(error.ConflictingPresetOptions, Options.parse(&.{ "--deck-b-bundled", "b.milk", "--deck-b", "b.milk" }));
}

test "CLI rejects unsafe bundled basenames in either deck" {
    for ([_][]const u8{ "--bundled-preset", "--deck-b-bundled" }) |flag| {
        try std.testing.expectError(error.MissingValue, Options.parse(&.{flag}));
        for ([_][]const u8{ "../foo.milk", "/foo.milk", "sub/foo.milk", "sub\\foo.milk", "foo..bar.milk", "foo\n.milk", "foo\x7f.milk", "foo\u{85}.milk", "foo.txt" }) |bad| {
            try std.testing.expectError(error.InvalidBundledBasename, Options.parse(&.{ flag, bad }));
        }
    }
}

test "CLI requires bundled catalog listing to stand alone in either order" {
    const list = "--list-bundled-presets";
    const only_list = [_][]const u8{list};
    inline for (.{
        [_][]const u8{ "--fps", "60" },
        [_][]const u8{"--audio"},
        [_][]const u8{ "--export-still-png", "out.png" },
        [_][]const u8{ "--status-fd", "3" },
        [_][]const u8{ "--preset", "a.milk" },
        [_][]const u8{"--help"},
        [_][]const u8{"--version"},
        only_list,
    }) |other| {
        try std.testing.expectError(error.ConflictingListOptions, Options.parse(&(only_list ++ other)));
        try std.testing.expectError(error.ConflictingListOptions, Options.parse(&(other ++ only_list)));
    }
}

test "CLI accepts stand-alone mashup seeds and rejects competing Deck A sources" {
    const standalone = try Options.parse(&.{ "--mashup-seed", "18446744073709551615" });
    try std.testing.expectEqual(std.math.maxInt(u64), standalone.mashup_seed.?);
    try std.testing.expect(standalone.mashup_dir == null);
    const directory = try Options.parse(&.{ "--mashup-dir", "presets", "--mashup-seed", "0" });
    try std.testing.expectEqual(@as(u64, 0), directory.mashup_seed.?);
    try std.testing.expectEqualStrings("presets", directory.mashup_dir.?);
    for ([_][2][]const u8{ .{ "--preset", "a.milk" }, .{ "--preset-dir", "presets" }, .{ "--mashup", "a,b,c,d" } }) |selection| {
        try std.testing.expectError(error.ConflictingPresetOptions, Options.parse(&.{ "--mashup-seed", "42", selection[0], selection[1] }));
        try std.testing.expectError(error.ConflictingPresetOptions, Options.parse(&.{ selection[0], selection[1], "--bundled-preset", "a.milk" }));
    }
    try std.testing.expectError(error.ConflictingPresetOptions, Options.parse(&.{ "--bundled-preset", "a.milk", "--mashup-dir", "presets" }));
    try std.testing.expectError(error.ConflictingPresetOptions, Options.parse(&.{ "--bundled-preset", "a.milk", "--mashup-seed", "42" }));
}
