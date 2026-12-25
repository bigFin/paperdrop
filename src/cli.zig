// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const eq = std.mem.eql;
const effects = @import("effects.zig");
const bounded = effects.bounded;
const audio = @import("audio.zig");
const beat_clock = @import("beat_clock.zig");
const motion = @import("motion.zig");

pub const usage =
    \\paperdrop [--output NAME] [--fps 1..240] [--screensaver [--dismiss-on-input]]
    \\  [--preset PATH | --bundled-preset FILENAME | --preset-dir DIR |
    \\   --mashup MOTION,OVERLAYS,WARP,COMP | --mashup-dir DIR [--mashup-seed U64] |
    \\   --mashup-seed U64] [--mood ambient|cyber|geometric|minimal|organic|psychedelic]
    \\  [--milk2 PATH] [--speed 0.25..3.0]
    \\  [--preset-duration SECONDS | --cycle-seconds 5..86400 | --cycle-bars 1..64] [--cycle-deck-b]
    \\  [--deck-b PATH | --deck-b-bundled FILENAME]
    \\  [--blend-mode mix|add|screen|multiply|difference|luma-key|wipe|radial-split|beat-crossfade|spiral-wipe|
    \\   luma-mask|kaleido-merge|wave-wipe|ring-burst]
    \\  [--blend-weight 0..1] [--kaleidoscope 1|2|4|6] [--hue-shift DEGREES]
    \\  [--bloom 0..1] [--vignette 0..1] [--chromatic 0..1] [--mirror off|horizontal|vertical|quad]
    \\  [--saturation 0..2] [--brightness 0..2] [--beat-sensitivity FLOAT]
    \\  [--audio [--audio-source desktop|mic] [--audio-app NAME] | --test-beat] [--beat-clock [PORT]]
    \\  [--hardcut off|soft|medium|punchy] [--hardcut-cooldown 0.5..60]
    \\  [--status-fd FD [--live-control] | --export-still-png PATH [--width PX] [--height PX] [--frames N]]
    \\paperdrop --export-mashup PATH (--mashup MOTION,OVERLAYS,WARP,COMP | --mashup-dir DIR [--mashup-seed U64] | --mashup-seed U64)
    \\paperdrop --export-milk2 PATH (--milk2 PATH | Deck A and Deck B options) [--blend-mode MODE] [--blend-weight 0..1]
    \\paperdrop --preview-live [preset and compositor options] [--width PX] [--height PX] [--fps 1..60] [--frames N] [--test-beat | --beat-clock [PORT]]
    \\  Live preview writes top-down RGBA8 to stdout (default 384x216 at 24 fps); no audio capture.
    \\paperdrop --render-frames WxH [preset and compositor options] [--fps 1..240]
    \\  [--audio-wav PATH | --test-beat] [--duration SECONDS] [--raw-rgba]
    \\  Offline rendering defaults to 60 fps and the WAV duration, if supplied.
    \\paperdrop --list-bundled-presets | --list-bundled-presets-json [--mood TAG]
    \\paperdrop --help | --version
    \\Bundled selectors take .milk basenames. A seed without DIR uses bundled presets.
    \\--beat-clock receives PAPERBEAT/1 UDP packets on 127.0.0.1 (default 41920, ports 1024..65535).
    \\--cycle-seconds and --cycle-bars smoothly rotate Deck A in live mode; --cycle-bars requires --beat-clock.
    \\--cycle-deck-b makes Deck A and Deck B take turns, starting with A. It requires a cycle interval
    \\and --deck-b, --deck-b-bundled, or --live-control.
    \\--mood filters --list-bundled-presets-json and playlist rotation to one mood tag.
    \\--list-bundled-presets must be used alone; --list-bundled-presets-json accepts only --mood.
    \\
;

pub const Mood = enum {
    ambient,
    cyber,
    geometric,
    minimal,
    organic,
    psychedelic,
};

pub const Options = struct {
    preset: ?[]const u8 = null,
    bundled_preset: ?[]const u8 = null,
    preset_dir: ?[]const u8 = null,
    mood: ?Mood = null,
    preset_duration: f64 = 30,
    cycle_seconds: ?u32 = null,
    cycle_bars: ?u32 = null,
    cycle_deck_b: bool = false,
    deck_b: ?[]const u8 = null,
    deck_b_bundled: ?[]const u8 = null,
    list_bundled_presets: bool = false,
    list_bundled_presets_json: bool = false,
    mashup: ?[4][]const u8 = null,
    mashup_dir: ?[]const u8 = null,
    mashup_seed: ?u64 = null,
    milk2: ?[]const u8 = null,
    export_milk2: ?[]const u8 = null,
    blend_override: bool = false,
    weight_override: bool = false,
    speed: f32 = 1,
    hardcut: motion.Hardcut = .off,
    hardcut_cooldown: ?f64 = null,
    beat_sensitivity: f32 = 1,
    fx: effects.Settings = .{},
    audio: bool = false,
    audio_source: audio.Source = .desktop,
    audio_app: ?[]const u8 = null,
    test_beat: bool = false,
    beat_clock: ?u16 = null,
    output: ?[]const u8 = null,
    fps: u32 = 60,
    screensaver: bool = false,
    dismiss: bool = false,
    status_fd: ?i32 = null,
    live_control: bool = false,
    still: ?[]const u8 = null,
    export_mashup: ?[]const u8 = null,
    preview_live: bool = false,
    render_frames: bool = false,
    audio_wav: ?[]const u8 = null,
    duration: ?f64 = null,
    raw_rgba: bool = false,
    width: i32 = 1280,
    height: i32 = 720,
    frames: ?u32 = null,

    pub fn autoCycle(self: Options) bool {
        return self.cycle_seconds != null or self.cycle_bars != null;
    }

    pub fn parse(args: []const []const u8) !Options {
        // Check before --help and --version can return early in either order.
        for (args, 0..) |arg, idx| {
            if (eq(u8, arg, "--list-bundled-presets")) {
                if (args.len != 1) return error.ConflictingListOptions;
                return .{ .list_bundled_presets = true };
            }
            if (eq(u8, arg, "--list-bundled-presets-json")) {
                if (args.len == 1) return .{ .list_bundled_presets_json = true };
                if (args.len == 3) {
                    const mood_pair = if (idx == 0) args[1..3] else if (idx == 2) args[0..2] else return error.ConflictingListOptions;
                    if (eq(u8, mood_pair[0], "--mood")) {
                        if (mood_pair[1].len == 0 or std.mem.startsWith(u8, mood_pair[1], "--")) return error.MissingValue;
                        return .{ .list_bundled_presets_json = true, .mood = try parseMood(mood_pair[1]) };
                    }
                }
                if (args.len == 2 and eq(u8, args[1 - idx], "--mood")) return error.MissingValue;
                return error.ConflictingListOptions;
            }
        }
        var opts: Options = .{};
        var weight: ?f32 = null;
        var source_set = false;
        var preset_duration_set = false;
        var fps: ?u32 = null;
        var width: ?i32 = null;
        var height: ?i32 = null;
        var render_size: ?[2]i32 = null;
        var i: usize = 0;
        args_loop: while (i < args.len) : (i += 1) {
            const key = args[i];
            if (eq(u8, key, "--help")) return error.Help;
            if (eq(u8, key, "--version")) return error.Version;
            inline for (.{ "audio", "test-beat", "screensaver", "dismiss-on-input", "preview-live", "live-control", "raw-rgba", "cycle-deck-b" }, .{ "audio", "test_beat", "screensaver", "dismiss", "preview_live", "live_control", "raw_rgba", "cycle_deck_b" }) |flag, field| {
                if (eq(u8, key, "--" ++ flag)) {
                    @field(opts, field) = true;
                    continue :args_loop;
                }
            }
            if (eq(u8, key, "--beat-clock")) {
                if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "--")) {
                    i += 1;
                    opts.beat_clock = try parseBeatClockPort(args[i]);
                } else {
                    opts.beat_clock = beat_clock.default_port;
                }
                continue :args_loop;
            }
            if (std.mem.startsWith(u8, key, "--beat-clock=")) {
                opts.beat_clock = try parseBeatClockPort(key["--beat-clock=".len..]);
                continue :args_loop;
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
            } else if (eq(u8, key, "--mood")) {
                opts.mood = try parseMood(value);
            } else if (eq(u8, key, "--preset-duration")) {
                preset_duration_set = true;
                opts.preset_duration = try bounded(f64, value, 0.001, 1e9);
            } else if (eq(u8, key, "--cycle-seconds")) {
                opts.cycle_seconds = try boundedUint(u32, value, 5, 86400);
            } else if (eq(u8, key, "--cycle-bars")) {
                opts.cycle_bars = try boundedUint(u32, value, 1, 64);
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
            } else if (eq(u8, key, "--milk2")) {
                opts.milk2 = value;
            } else if (eq(u8, key, "--speed")) {
                opts.speed = try motion.parseSpeed(value);
            } else if (eq(u8, key, "--hardcut")) {
                opts.hardcut = try motion.parseHardcut(value);
            } else if (eq(u8, key, "--hardcut-cooldown")) {
                opts.hardcut_cooldown = try bounded(f64, value, 0.5, 60);
            } else if (eq(u8, key, "--beat-sensitivity")) {
                opts.beat_sensitivity = try effects.beat(value);
            } else if (eq(u8, key, "--blend-mode")) {
                opts.fx.blend = std.meta.stringToEnum(effects.Blend, value) orelse return error.InvalidBlendMode;
                opts.blend_override = true;
            } else if (eq(u8, key, "--blend-weight")) {
                weight = try bounded(f32, value, 0, 1);
            } else if (eq(u8, key, "--bloom")) {
                opts.fx.bloom = try bounded(f32, value, 0, 1);
            } else if (eq(u8, key, "--vignette")) {
                opts.fx.vignette = try bounded(f32, value, 0, 1);
            } else if (eq(u8, key, "--chromatic")) {
                opts.fx.chromatic = try bounded(f32, value, 0, 1);
            } else if (eq(u8, key, "--mirror")) {
                opts.fx.mirror = std.meta.stringToEnum(effects.Mirror, value) orelse return error.InvalidMirror;
            } else if (eq(u8, key, "--kaleidoscope")) {
                opts.fx.sectors = try effects.parseSectors(value);
            } else if (eq(u8, key, "--hue-shift")) {
                opts.fx.hue = try effects.hue(value);
            } else if (eq(u8, key, "--saturation")) {
                opts.fx.saturation = try bounded(f32, value, 0, 2);
            } else if (eq(u8, key, "--brightness")) {
                opts.fx.brightness = try bounded(f32, value, 0, 2);
            } else if (eq(u8, key, "--audio-source")) {
                source_set = true;
                opts.audio_source = std.meta.stringToEnum(audio.Source, value) orelse return error.InvalidAudioSource;
            } else if (eq(u8, key, "--audio-app")) {
                if (!audio.validAppName(value)) return error.InvalidAudioApp;
                opts.audio_app = value;
            } else if (eq(u8, key, "--output")) {
                opts.output = value;
            } else if (eq(u8, key, "--fps")) {
                fps = try positive(u32, value, 240);
            } else if (eq(u8, key, "--status-fd")) {
                for (value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidStatusFd;
                const fd = std.fmt.parseInt(u31, value, 10) catch return error.InvalidStatusFd;
                if (fd < 3 or opts.status_fd != null) return error.InvalidStatusFd;
                opts.status_fd = fd;
            } else if (eq(u8, key, "--export-still-png")) {
                opts.still = value;
            } else if (eq(u8, key, "--export-mashup")) {
                opts.export_mashup = value;
            } else if (eq(u8, key, "--export-milk2")) {
                opts.export_milk2 = value;
            } else if (eq(u8, key, "--render-frames")) {
                if (render_size != null) return error.InvalidRenderSize;
                const split = std.mem.indexOfScalar(u8, value, 'x') orelse return error.InvalidRenderSize;
                for (value, 0..) |ch, offset| if (offset != split and !std.ascii.isDigit(ch)) return error.InvalidRenderSize;
                render_size = .{ try positive(i32, value[0..split], 8192), try positive(i32, value[split + 1 ..], 8192) };
                opts.render_frames = true;
            } else if (eq(u8, key, "--audio-wav")) {
                opts.audio_wav = value;
            } else if (eq(u8, key, "--duration")) {
                opts.duration = try bounded(f64, value, 0, 1e9);
                if (opts.duration.? == 0) return error.OutOfRange;
            } else if (eq(u8, key, "--width")) {
                width = try positive(i32, value, 8192);
            } else if (eq(u8, key, "--height")) {
                height = try positive(i32, value, 8192);
            } else if (eq(u8, key, "--frames")) {
                opts.frames = try positive(u32, value, std.math.maxInt(u32));
            } else return error.UnknownOption;
        }
        var selections: usize = 0;
        inline for (.{ opts.preset, opts.bundled_preset, opts.preset_dir, opts.mashup, opts.mashup_dir }) |selection| {
            selections += @intFromBool(selection != null);
        }
        if (opts.mashup_seed != null and opts.mashup_dir == null) selections += 1;
        if (selections > 1 or (opts.deck_b != null and opts.deck_b_bundled != null)) return error.ConflictingPresetOptions;
        if (opts.milk2 != null and (selections != 0 or opts.mood != null or opts.autoCycle() or opts.cycle_deck_b or
            opts.deck_b != null or opts.deck_b_bundled != null or opts.export_mashup != null)) return error.ConflictingMilk2Options;
        if (opts.cycle_seconds != null and opts.cycle_bars != null) return error.ConflictingCycleOptions;
        if (opts.cycle_bars != null and opts.beat_clock == null) return error.CycleBarsRequiresBeatClock;
        if (opts.cycle_deck_b and !opts.autoCycle()) return error.CycleDeckBRequiresAutoCycle;
        if (opts.mood != null and (opts.preset != null or opts.bundled_preset != null or opts.mashup != null or opts.mashup_dir != null or opts.mashup_seed != null)) return error.ConflictingMoodOptions;
        if (opts.render_frames) {
            if (opts.audio or source_set or opts.beat_clock != null or opts.autoCycle() or opts.status_fd != null or opts.live_control or opts.output != null or
                opts.screensaver or opts.dismiss or opts.still != null or opts.export_mashup != null or opts.preview_live or
                width != null or height != null or opts.frames != null or (opts.audio_wav != null and opts.test_beat)) return error.ConflictingRenderOptions;
            if (opts.audio_wav == null and opts.duration == null) return error.RenderDurationRequired;
            width = render_size.?[0];
            height = render_size.?[1];
        } else if (opts.audio_wav != null or opts.duration != null or opts.raw_rgba) return error.RenderModeRequired;
        if (opts.autoCycle()) {
            if (preset_duration_set or opts.preset != null or opts.bundled_preset != null or opts.mashup != null or
                opts.mashup_dir != null or opts.mashup_seed != null or opts.still != null or opts.export_mashup != null or
                opts.preview_live) return error.ConflictingCycleOptions;
        }
        if ((opts.audio and opts.test_beat) or (opts.beat_clock != null and opts.test_beat) or (source_set and !opts.audio)) return error.ConflictingAudioOptions;
        if (opts.dismiss and !opts.screensaver) return error.DismissRequiresScreensaver;
        if (opts.live_control and opts.status_fd == null) return error.LiveControlRequiresStatusFd;
        if (opts.cycle_deck_b and opts.deck_b == null and opts.deck_b_bundled == null and !opts.live_control) return error.CycleDeckBRequiresDeckB;
        const wayland_options = opts.status_fd != null or opts.output != null or opts.screensaver;
        const offline = opts.render_frames or opts.still != null or opts.preview_live or opts.export_mashup != null or opts.export_milk2 != null;
        if (opts.audio_app != null and (!opts.audio or opts.audio_source == .mic or opts.test_beat or offline)) return error.ConflictingAudioAppOptions;
        if (opts.hardcut != .off and (offline or opts.milk2 != null or opts.preset != null or opts.bundled_preset != null or
            opts.mashup != null or opts.mashup_dir != null or opts.mashup_seed != null or
            !(opts.audio or opts.test_beat or opts.beat_clock != null))) return error.HardcutRequiresLivePlaylistAndBeat;
        if (opts.export_milk2 != null) {
            if (wayland_options or opts.render_frames or opts.still != null or opts.preview_live or opts.export_mashup != null or
                opts.audio or opts.test_beat or opts.beat_clock != null or opts.autoCycle()) return error.ConflictingExportOptions;
            if (opts.milk2 == null and opts.deck_b == null and opts.deck_b_bundled == null) return error.Milk2RequiresBothDecks;
        }
        if (opts.still != null and wayland_options) return error.ConflictingExportOptions;
        if (opts.export_mashup != null) {
            if (wayland_options or opts.still != null or opts.preview_live or opts.audio or opts.beat_clock != null) return error.ConflictingExportOptions;
            if (opts.mashup == null and opts.mashup_dir == null and opts.mashup_seed == null) return error.MashupSourceRequired;
        }
        if (opts.preview_live and (wayland_options or opts.still != null or opts.audio)) return error.ConflictingPreviewOptions;
        if ((width != null or height != null or opts.frames != null) and opts.still == null and !opts.preview_live and !opts.render_frames) return error.ConflictingExportOptions;
        opts.fps = fps orelse if (opts.preview_live) 24 else 60;
        if (opts.preview_live and opts.fps > 60) return error.OutOfRange;
        opts.width = width orelse if (opts.preview_live) 384 else 1280;
        opts.height = height orelse if (opts.preview_live) 216 else 720;
        opts.fx.weight = weight orelse (if (opts.deck_b != null or opts.deck_b_bundled != null) @as(f32, 0.5) else 0);
        opts.weight_override = weight != null;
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

fn positive(comptime T: type, s: []const u8, max: T) !T {
    const n = try std.fmt.parseInt(T, s, 10);
    if (n < 1 or n > max) return error.OutOfRange;
    return n;
}

fn boundedUint(comptime T: type, s: []const u8, min: T, max: T) !T {
    if (s.len == 0) return error.InvalidCycleInterval;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidCycleInterval;
    const n = std.fmt.parseInt(T, s, 10) catch return error.OutOfRange;
    if (n < min or n > max) return error.OutOfRange;
    return n;
}

fn parseMood(value: []const u8) !Mood {
    return std.meta.stringToEnum(Mood, value) orelse error.InvalidMood;
}

fn parseBeatClockPort(value: []const u8) !u16 {
    if (value.len == 0) return error.InvalidBeatClockPort;
    for (value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidBeatClockPort;
    const port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidBeatClockPort;
    if (port < 1024) return error.InvalidBeatClockPort;
    return port;
}

test "CLI chooses silent defaults and enables blend weight only with a second deck" {
    const defaults = try Options.parse(&.{});
    try std.testing.expect(!defaults.audio and !defaults.test_beat and defaults.audio_source == .desktop);
    try std.testing.expectEqual(@as(f32, 0), defaults.fx.weight);
    try std.testing.expectEqual(@as(u32, 60), defaults.fps);
    const dual = try Options.parse(&.{ "--deck-b", "b.milk", "--blend-mode", "luma-key", "--hue-shift", "-45", "--test-beat" });
    try std.testing.expect(dual.test_beat and dual.fx.weight == 0.5 and dual.fx.blend == .@"luma-key" and dual.fx.hue == 315);
}

test "CLI enforces milk2 selectors, app capture privacy, and live hardcut settings" {
    const milk = [_][]const u8{ "--milk2", "pair.milk2" };
    for ([_][2][]const u8{
        .{ "--preset", "a.milk" },   .{ "--bundled-preset", "a.milk" }, .{ "--preset-dir", "a" },
        .{ "--mashup-dir", "a" },    .{ "--mashup-seed", "123" },       .{ "--mashup", "a,b,c,d" },
        .{ "--mood", "ambient" },    .{ "--deck-b", "b.milk" },         .{ "--deck-b-bundled", "b.milk" },
        .{ "--cycle-seconds", "5" },
    }) |conflict| try std.testing.expectError(error.ConflictingMilk2Options, Options.parse(&(milk ++ conflict)));
    const pair = try Options.parse(&(milk ++ [_][]const u8{ "--blend-mode", "mix", "--blend-weight", "0", "--export-milk2", "out.milk2" }));
    try std.testing.expect(pair.blend_override and pair.weight_override and pair.fx.weight == 0 and pair.fx.blend == .mix);
    try std.testing.expectError(error.Milk2RequiresBothDecks, Options.parse(&.{ "--export-milk2", "out.milk2" }));
    const app = [_][]const u8{ "--audio-app", "Synth" };
    try std.testing.expectError(error.ConflictingAudioAppOptions, Options.parse(&app));
    try std.testing.expectError(error.ConflictingAudioAppOptions, Options.parse(&(app ++ [_][]const u8{ "--audio", "--audio-source", "mic" })));
    try std.testing.expectError(error.ConflictingAudioAppOptions, Options.parse(&(app ++ [_][]const u8{ "--audio", "--export-still-png", "out.png" })));
    try std.testing.expectEqualStrings("Synth", (try Options.parse(&(app ++ [_][]const u8{"--audio"}))).audio_app.?);
    const active = try Options.parse(&.{ "--test-beat", "--hardcut", "punchy", "--hardcut-cooldown", "0.5", "--speed", "3", "--cycle-seconds", "5" });
    try std.testing.expect(active.hardcut == .punchy and active.hardcut_cooldown.? == 0.5 and active.speed == 3);
    try std.testing.expectError(error.HardcutRequiresLivePlaylistAndBeat, Options.parse(&.{ "--hardcut", "soft" }));
    try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--hardcut-cooldown", "60.01" }));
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

test "CLI accepts all blend and mirror values and bounds bloom" {
    try std.testing.expectEqual(@as(usize, 14), std.enums.values(effects.Blend).len);
    for (std.enums.values(effects.Blend)) |mode| {
        try std.testing.expectEqual(mode, (try Options.parse(&.{ "--blend-mode", @tagName(mode) })).fx.blend);
        try std.testing.expect(std.mem.indexOf(u8, usage, @tagName(mode)) != null);
    }
    try std.testing.expectError(error.InvalidBlendMode, Options.parse(&.{ "--blend-mode", "overlay" }));
    for (std.enums.values(effects.Mirror)) |mirror| {
        try std.testing.expectEqual(mirror, (try Options.parse(&.{ "--mirror", @tagName(mirror) })).fx.mirror);
    }
    for ([_][]const u8{ "-0.1", "1.01", "nan", "inf" }) |bad| {
        try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--bloom", bad }));
    }
    try std.testing.expectError(error.InvalidMirror, Options.parse(&.{ "--mirror", "diagonal" }));
    try std.testing.expectEqual(@as(f32, 0.8), (try Options.parse(&.{ "--bloom", "0.8" })).fx.bloom);
}

test "CLI accepts opt-in vignette and chromatic, rejecting non-finite and out-of-range values" {
    const defaults = try Options.parse(&.{});
    try std.testing.expect(defaults.fx.vignette == 0 and defaults.fx.chromatic == 0);
    for ([_][]const u8{ "--vignette", "--chromatic" }) |flag| {
        for ([_][]const u8{ "-0.01", "1.01", "nan", "inf", "-inf" }) |value| {
            try std.testing.expectError(error.OutOfRange, Options.parse(&.{ flag, value }));
        }
    }
    const enabled = try Options.parse(&.{ "--vignette", "1", "--chromatic", "0.8" });
    try std.testing.expect(enabled.fx.vignette == 1 and enabled.fx.chromatic == 0.8);
}

test "CLI requires a dedicated live-control status fd and rejects all non-Wayland modes" {
    const managed = [_][]const u8{ "--live-control", "--status-fd", "3" };
    try std.testing.expect((try Options.parse(&managed)).live_control);
    try std.testing.expectError(error.LiveControlRequiresStatusFd, Options.parse(&.{"--live-control"}));
    try std.testing.expectError(error.InvalidStatusFd, Options.parse(&.{ "--status-fd", "0", "--live-control" }));
    inline for (.{
        .{ error.ConflictingExportOptions, [_][]const u8{ "--export-still-png", "a.png" } },
        .{ error.ConflictingExportOptions, [_][]const u8{ "--export-mashup", "a.milk", "--mashup-seed", "1" } },
        .{ error.ConflictingPreviewOptions, [_][]const u8{"--preview-live"} },
        .{ error.ConflictingListOptions, [_][]const u8{"--list-bundled-presets"} },
    }) |case| {
        try std.testing.expectError(case[0], Options.parse(&(managed ++ case[1])));
        try std.testing.expectError(case[0], Options.parse(&(case[1] ++ managed)));
    }
}

test "CLI selects preview-specific defaults and accepts bounded stream overrides in either order" {
    const preview = try Options.parse(&.{"--preview-live"});
    try std.testing.expect(preview.preview_live and !preview.audio and !preview.test_beat and preview.frames == null);
    try std.testing.expect(preview.width == 384 and preview.height == 216 and preview.fps == 24);
    const tuned = try Options.parse(&.{ "--fps", "60", "--width", "257", "--preview-live", "--height", "120", "--frames", "6", "--test-beat" });
    try std.testing.expect(tuned.preview_live and tuned.test_beat and tuned.frames.? == 6);
    try std.testing.expect(tuned.width == 257 and tuned.height == 120 and tuned.fps == 60);
    const still = try Options.parse(&.{ "--export-still-png", "out.png", "--fps", "240" });
    try std.testing.expect(still.width == 1280 and still.height == 720 and still.fps == 240 and !still.preview_live);
    try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--fps", "61", "--preview-live" }));
    try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--preview-live", "--fps", "0" }));
    try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--preview-live", "--frames", "0" }));
    try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--preview-live", "--width", "8193" }));
    try std.testing.expectError(error.ConflictingExportOptions, Options.parse(&.{ "--frames", "3" }));
}

test "CLI requires a mashup source for export and rejects mixed runtime modes in both orders" {
    const export_mashup = [_][]const u8{ "--export-mashup", "out.milk" };
    const seed = [_][]const u8{ "--mashup-seed", "42" };
    const preview = [_][]const u8{"--preview-live"};
    try std.testing.expectError(error.MashupSourceRequired, Options.parse(&export_mashup));
    try std.testing.expectError(error.MashupSourceRequired, Options.parse(&(export_mashup ++ [_][]const u8{ "--preset", "a.milk" })));
    for ([_][2][]const u8{ seed, .{ "--mashup", "a,b,c,d" }, .{ "--mashup-dir", "presets" } }) |source| {
        try std.testing.expectEqualStrings("out.milk", (try Options.parse(&(source ++ export_mashup))).export_mashup.?);
        try std.testing.expect((try Options.parse(&(preview ++ source))).preview_live);
    }
    inline for (.{
        [_][]const u8{"--audio"},
        [_][]const u8{ "--status-fd", "3" },
        [_][]const u8{ "--output", "DP-1" },
        [_][]const u8{"--screensaver"},
        [_][]const u8{ "--export-still-png", "out.png" },
    }) |other| {
        try std.testing.expectError(error.ConflictingExportOptions, Options.parse(&(other ++ seed ++ export_mashup)));
        try std.testing.expectError(error.ConflictingExportOptions, Options.parse(&(export_mashup ++ seed ++ other)));
        try std.testing.expectError(error.ConflictingPreviewOptions, Options.parse(&(other ++ preview)));
        try std.testing.expectError(error.ConflictingPreviewOptions, Options.parse(&(preview ++ other)));
    }
    try std.testing.expectError(error.ConflictingExportOptions, Options.parse(&(preview ++ seed ++ export_mashup)));
    try std.testing.expectError(error.ConflictingListOptions, Options.parse(&(preview ++ [_][]const u8{"--list-bundled-presets"})));
    try std.testing.expectError(error.ConflictingListOptions, Options.parse(&([_][]const u8{"--list-bundled-presets"} ++ export_mashup ++ seed)));
}

test "CLI selects offline WAV defaults and validates render size, fps and duration" {
    const wav = try Options.parse(&.{ "--audio-wav", "kick.wav", "--render-frames", "320x180" });
    try std.testing.expect(wav.render_frames and wav.width == 320 and wav.height == 180 and wav.fps == 60);
    try std.testing.expectEqualStrings("kick.wav", wav.audio_wav.?);
    try std.testing.expect(wav.duration == null and !wav.raw_rgba);
    const beat = try Options.parse(&.{ "--raw-rgba", "--test-beat", "--fps", "240", "--duration", "0.07", "--render-frames", "1x8192" });
    try std.testing.expect(beat.test_beat and beat.raw_rgba and beat.duration.? == 0.07 and beat.fps == 240);
    try std.testing.expectError(error.RenderDurationRequired, Options.parse(&.{ "--render-frames", "320x180" }));
    for ([_][]const u8{ "320X180", "320x180x1", "+320x180", "3_20x180" }) |size| {
        try std.testing.expectError(error.InvalidRenderSize, Options.parse(&.{ "--render-frames", size }));
    }
    try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--render-frames", "8193x1" }));
    for ([_][]const u8{ "0", "-1", "nan", "inf" }) |seconds| {
        try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--render-frames", "1x1", "--duration", seconds }));
    }
}

test "CLI rejects offline renderer conflicts in both argument orders" {
    const wav = [_][]const u8{ "--render-frames", "320x180", "--audio-wav", "kick.wav" };
    inline for (.{
        [_][]const u8{"--audio"},
        [_][]const u8{"--test-beat"},
        [_][]const u8{"--live-control"},
        [_][]const u8{"--screensaver"},
        [_][]const u8{"--preview-live"},
        [_][]const u8{ "--status-fd", "3" },
        [_][]const u8{ "--output", "DP-1" },
        [_][]const u8{ "--export-still-png", "out.png" },
        [_][]const u8{ "--export-mashup", "out.milk" },
        [_][]const u8{ "--width", "320" },
        [_][]const u8{ "--frames", "1" },
    }) |other| {
        try std.testing.expectError(error.ConflictingRenderOptions, Options.parse(&(wav ++ other)));
        try std.testing.expectError(error.ConflictingRenderOptions, Options.parse(&(other ++ wav)));
    }
    try std.testing.expectError(error.ConflictingListOptions, Options.parse(&(wav ++ [_][]const u8{"--list-bundled-presets"})));
    try std.testing.expectError(error.RenderModeRequired, Options.parse(&.{"--raw-rgba"}));
}

test "CLI accepts optional --beat-clock ports and rejects invalid ports or offline conflicts" {
    try std.testing.expectEqual(@as(?u16, 41920), (try Options.parse(&.{"--beat-clock"})).beat_clock);
    const with_audio = try Options.parse(&.{ "--beat-clock", "--audio" });
    try std.testing.expect(with_audio.audio and with_audio.beat_clock.? == 41920);
    try std.testing.expectEqual(@as(?u16, 1024), (try Options.parse(&.{ "--beat-clock", "1024" })).beat_clock);
    try std.testing.expectEqual(@as(?u16, 65535), (try Options.parse(&.{"--beat-clock=65535"})).beat_clock);
    const preview = try Options.parse(&.{ "--preview-live", "--beat-clock", "42000" });
    try std.testing.expect(preview.preview_live and !preview.audio and preview.beat_clock.? == 42000);
    for ([_][]const []const u8{
        &.{ "--beat-clock", "0" },
        &.{ "--beat-clock", "1023" },
        &.{ "--beat-clock", "65536" },
        &.{ "--beat-clock", "-1" },
        &.{ "--beat-clock", "41_920" },
        &.{ "--beat-clock", "abc" },
        &.{"--beat-clock="},
        &.{"--beat-clock=80"},
        &.{"--beat-clock=65536"},
    }) |bad| try std.testing.expectError(error.InvalidBeatClockPort, Options.parse(bad));
    const render_args = [_][]const u8{ "--render-frames", "320x180", "--duration", "1" };
    const clock_args = [_][]const u8{"--beat-clock"};
    try std.testing.expectError(error.ConflictingRenderOptions, Options.parse(&(render_args ++ clock_args)));
    try std.testing.expectError(error.ConflictingRenderOptions, Options.parse(&(clock_args ++ render_args)));
    try std.testing.expectError(error.ConflictingAudioOptions, Options.parse(&.{ "--beat-clock", "--test-beat" }));
    try std.testing.expectError(error.ConflictingExportOptions, Options.parse(&.{ "--beat-clock", "--export-mashup", "out.milk", "--mashup-seed", "1" }));
    try std.testing.expectError(error.ConflictingListOptions, Options.parse(&.{ "--beat-clock", "--list-bundled-presets" }));
}

test "CLI requires --list-bundled-presets-json to stand alone in either order" {
    const json_flag = "--list-bundled-presets-json";
    try std.testing.expect((try Options.parse(&.{json_flag})).list_bundled_presets_json);
    const only = [_][]const u8{json_flag};
    inline for (.{
        [_][]const u8{"--list-bundled-presets"},
        [_][]const u8{ "--fps", "60" },
        [_][]const u8{"--audio"},
        [_][]const u8{"--help"},
        [_][]const u8{"--version"},
        [_][]const u8{ "--cycle-seconds", "10" },
        only,
    }) |other| {
        try std.testing.expectError(error.ConflictingListOptions, Options.parse(&(only ++ other)));
        try std.testing.expectError(error.ConflictingListOptions, Options.parse(&(other ++ only)));
    }
}

test "CLI validates --cycle-seconds and --cycle-bars bounds and mutual exclusions" {
    const defaults = try Options.parse(&.{});
    try std.testing.expect(!defaults.autoCycle());
    try std.testing.expect(defaults.cycle_seconds == null and defaults.cycle_bars == null);

    const by_seconds = try Options.parse(&.{ "--cycle-seconds", "5" });
    try std.testing.expect(by_seconds.autoCycle() and by_seconds.cycle_seconds.? == 5 and by_seconds.cycle_bars == null);
    try std.testing.expectEqual(@as(?u32, 86400), (try Options.parse(&.{ "--cycle-seconds", "86400" })).cycle_seconds);
    try std.testing.expectEqual(@as(?u32, 42), (try Options.parse(&.{ "--preset-dir", "presets", "--cycle-seconds", "42" })).cycle_seconds);

    const by_bars = try Options.parse(&.{ "--beat-clock", "41920", "--cycle-bars", "1" });
    try std.testing.expect(by_bars.autoCycle() and by_bars.cycle_bars.? == 1 and by_bars.beat_clock.? == 41920);
    try std.testing.expectEqual(@as(?u32, 64), (try Options.parse(&.{ "--cycle-bars", "64", "--beat-clock" })).cycle_bars);

    for ([_][]const u8{ "0", "4", "86401", "999999999999" }) |bad| {
        try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--cycle-seconds", bad }));
    }
    for ([_][]const u8{ "-5", "+5", "5.5", "1_0", "abc" }) |bad| {
        try std.testing.expectError(error.InvalidCycleInterval, Options.parse(&.{ "--cycle-seconds", bad }));
    }
    for ([_][]const u8{ "0", "65", "999999999999" }) |bad| {
        try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--beat-clock", "--cycle-bars", bad }));
    }
    for ([_][]const u8{ "-1", "+1", "2.0", "1_6", "bar" }) |bad| {
        try std.testing.expectError(error.InvalidCycleInterval, Options.parse(&.{ "--beat-clock", "--cycle-bars", bad }));
    }

    try std.testing.expectError(error.CycleBarsRequiresBeatClock, Options.parse(&.{ "--cycle-bars", "4" }));
    try std.testing.expectError(error.ConflictingCycleOptions, Options.parse(&.{ "--beat-clock", "--cycle-seconds", "10", "--cycle-bars", "4" }));
    try std.testing.expectError(error.ConflictingCycleOptions, Options.parse(&.{ "--cycle-seconds", "10", "--preset-duration", "20" }));
    try std.testing.expectError(error.ConflictingCycleOptions, Options.parse(&.{ "--cycle-seconds", "10", "--bundled-preset", "01-everforest-pulse.milk" }));
    try std.testing.expectError(error.ConflictingCycleOptions, Options.parse(&.{ "--cycle-seconds", "10", "--preset", "a.milk" }));
    try std.testing.expectError(error.ConflictingCycleOptions, Options.parse(&.{ "--cycle-seconds", "10", "--mashup-seed", "1" }));
    try std.testing.expectError(error.ConflictingCycleOptions, Options.parse(&.{ "--cycle-seconds", "10", "--export-still-png", "a.png" }));
    try std.testing.expectError(error.ConflictingCycleOptions, Options.parse(&.{ "--cycle-seconds", "10", "--preview-live" }));
    try std.testing.expectError(error.ConflictingCycleOptions, Options.parse(&.{ "--beat-clock", "--cycle-bars", "4", "--preview-live" }));
    try std.testing.expectError(error.ConflictingCycleOptions, Options.parse(&.{ "--beat-clock", "--cycle-bars", "4", "--bundled-preset", "01-everforest-pulse.milk" }));
    try std.testing.expectError(error.ConflictingRenderOptions, Options.parse(&.{ "--render-frames", "320x180", "--duration", "1", "--cycle-seconds", "10" }));
}

test "CLI validates --mood filtering, conflicts and --list-bundled-presets-json --mood" {
    for (std.enums.values(Mood)) |mood| {
        const listed_after = try Options.parse(&.{ "--list-bundled-presets-json", "--mood", @tagName(mood) });
        try std.testing.expect(listed_after.list_bundled_presets_json and listed_after.mood.? == mood);
        const listed_before = try Options.parse(&.{ "--mood", @tagName(mood), "--list-bundled-presets-json" });
        try std.testing.expect(listed_before.list_bundled_presets_json and listed_before.mood.? == mood);
        const cycling = try Options.parse(&.{ "--mood", @tagName(mood), "--cycle-seconds", "10" });
        try std.testing.expect(cycling.mood.? == mood and cycling.cycle_seconds.? == 10);
    }
    try std.testing.expectError(error.InvalidMood, Options.parse(&.{ "--mood", "vaporwave" }));
    try std.testing.expectError(error.InvalidMood, Options.parse(&.{ "--list-bundled-presets-json", "--mood", "vaporwave" }));
    try std.testing.expectError(error.MissingValue, Options.parse(&.{ "--list-bundled-presets-json", "--mood" }));
    try std.testing.expectError(error.MissingValue, Options.parse(&.{ "--mood", "--list-bundled-presets-json" }));
    try std.testing.expectError(error.ConflictingListOptions, Options.parse(&.{ "--list-bundled-presets", "--mood", "cyber" }));
    try std.testing.expectError(error.ConflictingListOptions, Options.parse(&.{ "--list-bundled-presets-json", "--mood", "cyber", "--fps", "60" }));
    try std.testing.expectError(error.ConflictingListOptions, Options.parse(&.{ "--mood", "cyber", "--list-bundled-presets-json", "--mood", "ambient" }));
    try std.testing.expectError(error.ConflictingMoodOptions, Options.parse(&.{ "--mood", "cyber", "--bundled-preset", "02-neon-vortex.milk" }));
    try std.testing.expectError(error.ConflictingMoodOptions, Options.parse(&.{ "--mood", "ambient", "--preset", "a.milk" }));
    try std.testing.expectError(error.ConflictingMoodOptions, Options.parse(&.{ "--mood", "organic", "--mashup-seed", "42" }));
    try std.testing.expectError(error.ConflictingMoodOptions, Options.parse(&.{ "--mood", "minimal", "--mashup-dir", "presets" }));
    try std.testing.expectError(error.ConflictingMoodOptions, Options.parse(&.{ "--mood", "geometric", "--mashup", "a,b,c,d" }));
    try std.testing.expect((try Options.parse(&.{ "--mood", "cyber", "--preset-dir", "presets" })).mood.? == .cyber);
}

test "CLI requires --cycle-seconds or --cycle-bars for --cycle-deck-b" {
    try std.testing.expect(!(try Options.parse(&.{})).cycle_deck_b);
    try std.testing.expectError(error.CycleDeckBRequiresAutoCycle, Options.parse(&.{"--cycle-deck-b"}));
    try std.testing.expectError(error.CycleDeckBRequiresAutoCycle, Options.parse(&.{ "--deck-b-bundled", "05-cyber-grid.milk", "--blend-mode", "mix", "--cycle-deck-b" }));
    try std.testing.expectError(error.CycleDeckBRequiresDeckB, Options.parse(&.{ "--cycle-seconds", "5", "--cycle-deck-b" }));
    try std.testing.expectError(error.ConflictingCycleOptions, Options.parse(&.{ "--cycle-seconds", "5", "--cycle-deck-b", "--deck-b", "b.milk", "--preset-duration", "30" }));
    try std.testing.expectError(error.ConflictingRenderOptions, Options.parse(&.{ "--render-frames", "320x180", "--duration", "1", "--cycle-seconds", "5", "--cycle-deck-b", "--deck-b", "b.milk" }));
    try std.testing.expect((try Options.parse(&.{ "--cycle-seconds", "5", "--cycle-deck-b", "--live-control", "--status-fd", "3" })).cycle_deck_b);
    const timed = try Options.parse(&.{ "--cycle-seconds", "10", "--deck-b-bundled", "05-cyber-grid.milk", "--blend-mode", "mix", "--cycle-deck-b", "--mood", "cyber" });
    try std.testing.expect(timed.cycle_deck_b and timed.cycle_seconds.? == 10 and timed.mood.? == .cyber);
    const beat = try Options.parse(&.{ "--beat-clock", "--cycle-bars", "4", "--deck-b", "b.milk", "--cycle-deck-b" });
    try std.testing.expect(beat.cycle_deck_b and beat.cycle_bars.? == 4);
}
