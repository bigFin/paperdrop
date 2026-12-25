// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const cli = @import("cli.zig");
const audio = @import("audio.zig");
const dna = @import("mashup.zig");
const milk2 = @import("milk2.zig");
const motion = @import("motion.zig");
const c = @cImport(@cInclude("projectM-4/projectM.h"));
const alloc = std.heap.c_allocator;
const posix = std.posix;
const PathKind = enum { external, bundled };

pub const Catalog = struct {
    dir: std.fs.Dir,
    names: []const [:0]const u8,

    pub fn close(self: Catalog) void {
        var dir = self.dir;
        dir.close();
    }
};

pub const PresetSource = struct {
    name: [:0]const u8,
    data: [:0]const u8,
};

pub const Mood = cli.Mood;

const bundled_moods = std.StaticStringMap(Mood).initComptime(.{
    .{ "01-everforest-pulse.milk", .organic },
    .{ "02-neon-vortex.milk", .cyber },
    .{ "03-solar-flare.milk", .ambient },
    .{ "04-jade-ribbons.milk", .organic },
    .{ "05-cyber-grid.milk", .cyber },
    .{ "06-deep-nebula.milk", .ambient },
    .{ "07-kaleido-lotus.milk", .geometric },
    .{ "08-liquid-chrome.milk", .minimal },
    .{ "09-acid-bloom.milk", .psychedelic },
    .{ "10-aurora-warp.milk", .ambient },
    .{ "11-hyper-tunnel.milk", .cyber },
    .{ "12-prism-fracture.milk", .geometric },
    .{ "13-bioluminescent-abyss.milk", .organic },
    .{ "14-molten-amber.milk", .ambient },
    .{ "15-retro-oscilloscope.milk", .cyber },
    .{ "16-velvet-horizon.milk", .minimal },
    .{ "17-fractal-bloom.milk", .psychedelic },
    .{ "18-starlight-warp.milk", .ambient },
    .{ "19-everforest-canopy.milk", .organic },
    .{ "20-plasma-lotus.milk", .psychedelic },
    .{ "21-synth-canyon.milk", .cyber },
    .{ "22-liquid-mercury.milk", .minimal },
    .{ "23-golden-spiral.milk", .geometric },
    .{ "24-midnight-rain.milk", .minimal },
    .{ "25-holo-tunnel.milk", .cyber },
    .{ "26-orbital-rings.milk", .geometric },
    .{ "27-acid-kaleidoscope.milk", .psychedelic },
    .{ "28-aurora-waves.milk", .ambient },
    .{ "29-crt-lissajous.milk", .cyber },
    .{ "30-stained-cathedral.milk", .geometric },
    .{ "31-magnetic-torus.milk", .geometric },
    .{ "32-coral-caustics.milk", .organic },
    .{ "33-fractal-fern.milk", .organic },
    .{ "34-synthwave-horizon.milk", .cyber },
    .{ "35-bioluminescent-reef.milk", .organic },
    .{ "36-chrome-helix.milk", .minimal },
    .{ "37-solar-prominence.milk", .ambient },
    .{ "38-neon-origami.milk", .geometric },
    .{ "39-warp-core.milk", .cyber },
    .{ "40-prism-lattice.milk", .geometric },
    .{ "41-sacred-mandala.milk", .geometric },
    .{ "42-liquid-plasma.milk", .psychedelic },
    .{ "43-cyber-vector.milk", .cyber },
    .{ "44-hadal-jelly.milk", .organic },
    .{ "45-solar-corona.milk", .ambient },
    .{ "46-moss-canopy.milk", .ambient },
    .{ "47-op-art-moire.milk", .minimal },
    .{ "48-quantum-tunnel.milk", .cyber },
});

pub fn presetMood(name: []const u8) Mood {
    if (bundled_moods.get(name)) |mood| return mood;
    if (containsAny(name, &.{ "acid", "plasma", "psyched", "fractal-bloom" })) return .psychedelic;
    if (containsAny(name, &.{ "cyber", "neon", "synth", "crt", "oscilloscope", "quantum", "holo", "warp-core" })) return .cyber;
    if (containsAny(name, &.{ "mandala", "kaleido", "prism", "lattice", "origami", "spiral", "torus", "cathedral", "orbital" })) return .geometric;
    if (containsAny(name, &.{ "fern", "coral", "reef", "jelly", "abyss", "jade", "forest", "canopy" })) return .organic;
    if (containsAny(name, &.{ "chrome", "mercury", "moire", "op-art", "minimal", "rain", "velvet" })) return .minimal;
    return .ambient;
}

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (std.mem.indexOf(u8, haystack, needle) != null) return true;
    }
    return false;
}

pub fn filterByMood(a: std.mem.Allocator, names: []const [:0]const u8, mood: Mood) ![]const [:0]const u8 {
    var filtered: std.ArrayList([:0]const u8) = .empty;
    errdefer filtered.deinit(a);
    for (names) |name| {
        if (presetMood(std.fs.path.basename(name)) == mood) {
            try filtered.append(a, name);
        }
    }
    if (filtered.items.len == 0) return error.NoMilkPresets;
    return filtered.toOwnedSlice(a);
}

pub const Library = struct {
    paths: []const [:0]const u8 = &.{},
    paths_kind: PathKind = .external,
    splice: ?[:0]const u8 = null,
    deck_a_snapshot: ?PresetSource = null,
    deck_b: ?[:0]const u8 = null,
    deck_b_kind: PathKind = .external,
    deck_b_snapshot: ?PresetSource = null,
    catalog: ?Catalog = null,
    playlist: bool = false,

    // The caller owns the catalog handle and arena. Scenes borrow both.
    pub fn load(a: std.mem.Allocator, opts: cli.Options) !Library {
        return loadPair(a, opts, null);
    }

    pub fn loadPair(a: std.mem.Allocator, opts: cli.Options, pair: ?milk2.Pair) !Library {
        var lib: Library = .{};
        errdefer lib.deinit();
        const needs_bundled_a = pair == null and opts.preset == null and opts.preset_dir == null and opts.mashup == null and opts.mashup_dir == null;
        if (needs_bundled_a or opts.deck_b_bundled != null or opts.cycle_deck_b or (opts.live_control and opts.mashup_dir == null)) {
            lib.catalog = try bundled(a);
        } else if (opts.live_control) {
            // An explicitly external mashup can still run with no catalog,
            // but its bundled-only commands will then return an error.
            lib.catalog = findBundled(a) catch |err| switch (err) {
                error.FileNotFound, error.NoMilkPresets => null,
                else => return err,
            };
        }
        const bundled_names = if (lib.catalog) |catalog| catalog.names else &.{};
        if (pair) |presets| {
            lib.deck_a_snapshot = .{ .name = "milk2 preset 1", .data = try a.dupeZ(u8, presets.presets[0]) };
            lib.deck_b = "milk2 preset 2";
            lib.deck_b_snapshot = .{ .name = lib.deck_b.?, .data = try a.dupeZ(u8, presets.presets[1]) };
            return lib;
        }
        if (needs_bundled_a) lib.paths_kind = .bundled;
        if (opts.deck_b) |path| lib.deck_b = try checkedPath(a, path);
        if (opts.deck_b_bundled) |name| {
            lib.deck_b = try selectBundled(bundled_names, name);
            lib.deck_b_kind = .bundled;
        }
        if (opts.live_control or opts.cycle_deck_b) if (lib.deck_b) |path| {
            lib.deck_b_snapshot = .{ .name = path, .data = try readPresetData(a, path, lib.bundledDir(lib.deck_b_kind)) };
        };
        if (opts.preset != null or opts.bundled_preset != null) {
            const paths = try a.alloc([:0]const u8, 1);
            paths[0] = if (opts.preset) |path| try checkedPath(a, path) else try selectBundled(bundled_names, opts.bundled_preset.?);
            lib.paths = paths;
        } else if (opts.mashup != null or opts.mashup_dir != null or opts.mashup_seed != null) {
            lib.splice = if (opts.mashup) |paths| try buildSplice(a, paths, null) else try lib.roll(a, opts.mashup_dir, opts.mashup_seed orelse std.crypto.random.int(u64));
        } else {
            const scanned = if (opts.preset_dir) |dir| try scanExternal(a, dir) else bundled_names;
            lib.paths = if (opts.mood) |mood| filterByMood(a, scanned, mood) catch |err| {
                if (err == error.NoMilkPresets) std.log.err("no presets match mood '{s}'", .{@tagName(mood)});
                return err;
            } else scanned;
            lib.playlist = true;
        }
        return lib;
    }

    pub fn roll(self: Library, a: std.mem.Allocator, dir: ?[]const u8, seed: u64) ![:0]const u8 {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const files = if (dir) |path| try scanExternal(scratch.allocator(), path) else self.catalog.?.names;
        var prng = std.Random.DefaultPrng.init(seed);
        var paths: [4][]const u8 = undefined;
        for (&paths) |*path| path.* = files[prng.random().uintLessThan(usize, files.len)];
        return buildSplice(a, paths, if (dir == null) self.catalog.?.dir else null);
    }

    pub fn bundledDir(self: Library, kind: PathKind) ?std.fs.Dir {
        return if (kind == .bundled) self.catalog.?.dir else null;
    }

    // Snapshot once: every output, including a later hotplug, gets the same
    // bytes. A rejected subsequent command can restore this committed data.
    pub fn readBundled(self: Library, a: std.mem.Allocator, name: []const u8) !PresetSource {
        if (!cli.validBundledBasename(name)) return error.InvalidBundledBasename;
        const catalog = self.catalog orelse return error.NoMilkPresets;
        const entry = try selectBundled(catalog.names, name);
        return .{ .name = entry, .data = try readPresetData(a, entry, catalog.dir) };
    }

    pub fn readPlaylist(self: Library, a: std.mem.Allocator, index: usize) ![:0]const u8 {
        return readPresetData(a, self.paths[index], self.bundledDir(self.paths_kind));
    }

    pub fn exportPair(self: Library, a: std.mem.Allocator) ![2][]const u8 {
        const b = self.deck_b orelse return error.Milk2RequiresBothDecks;
        return .{
            if (self.deck_a_snapshot) |src| src.data else self.splice orelse try self.readPlaylist(a, 0),
            if (self.deck_b_snapshot) |src| src.data else try readPresetData(a, b, self.bundledDir(self.deck_b_kind)),
        };
    }

    pub fn deinit(self: Library) void {
        if (self.catalog) |catalog| catalog.close();
    }
};

fn buildSplice(a: std.mem.Allocator, paths: [4][]const u8, dir: ?std.fs.Dir) ![:0]const u8 {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var source: [4]dna.LoadedPreset = undefined;
    for (paths, 0..) |path, i| {
        try checkExtension(path);
        source[i] = loadMashupSource(tmp, path, dir) catch |err| {
            std.log.err("cannot read mashup source '{s}': {s}", .{ path, @errorName(err) });
            return err;
        };
    }
    const merged = try dna.splice(tmp, .{
        .motion = &source[0].dna,
        .overlays = &source[1].dna,
        .warp = &source[2].dna,
        .comp = &source[3].dna,
    });
    if (std.mem.indexOfScalar(u8, merged, 0) != null) return error.InvalidPresetData;
    const data = try a.dupeZ(u8, merged);
    std.log.info("mashup: {s}, {s}, {s}, {s}", .{ paths[0], paths[1], paths[2], paths[3] });
    return data;
}

fn loadMashupSource(a: std.mem.Allocator, path: []const u8, bundled_dir: ?std.fs.Dir) !dna.LoadedPreset {
    const dir = bundled_dir orelse return dna.loadFile(a, path);
    const file = try openBundled(dir, path);
    defer file.close();
    return dna.loadOpenFile(a, file);
}

fn openBundled(dir: std.fs.Dir, name: []const u8) !std.fs.File {
    if (!cli.validBundledBasename(name)) return error.InvalidBundledBasename;
    // Keep both directory and file identity stable if their paths change.
    const file: std.fs.File = .{
        .handle = try posix.openat(dir.fd, name, .{
            .NOFOLLOW = true,
            .NONBLOCK = true, // A replacement FIFO must not stall startup or rotation.
            .CLOEXEC = true,
        }, 0),
    };
    errdefer file.close();
    if ((try file.stat()).kind != .file) return error.NotRegularFile;
    return file;
}

fn readPresetData(a: std.mem.Allocator, name: []const u8, dir: ?std.fs.Dir) ![:0]const u8 {
    const file = if (dir) |bundled_dir| try openBundled(bundled_dir, name) else try openExternal(name);
    defer file.close();
    const data = try file.readToEndAllocOptions(a, dna.max_preset_bytes, null, .of(u8), 0);
    errdefer a.free(data);
    if (std.mem.indexOfScalar(u8, data, 0) != null) return error.InvalidPresetData;
    return data;
}

fn checkExtension(path: []const u8) !void {
    if (!std.ascii.endsWithIgnoreCase(path, ".milk")) {
        std.log.err("not a .milk preset: '{s}'", .{path});
        return error.NotMilkPreset;
    }
}

fn openExternal(path: []const u8) !std.fs.File {
    try checkExtension(path);
    // Do not wait for a writer before we know this path is a regular file.
    const handle = posix.open(path, .{ .NONBLOCK = true, .CLOEXEC = true }, 0) catch |err| {
        std.log.err("cannot open preset '{s}': {s}", .{ path, @errorName(err) });
        return err;
    };
    const file: std.fs.File = .{ .handle = handle };
    errdefer file.close();
    if ((try file.stat()).kind != .file) return error.NotRegularFile;
    return file;
}

fn checkedPath(a: std.mem.Allocator, path: []const u8) ![:0]const u8 {
    const file = try openExternal(path);
    defer file.close();
    return try a.dupeZ(u8, path);
}

fn selectBundled(names: []const [:0]const u8, name: []const u8) ![:0]const u8 {
    for (names) |entry| {
        if (std.mem.eql(u8, entry, name)) return entry;
    }
    std.log.err("bundled preset '{s}' not found; see --list-bundled-presets", .{name});
    return error.BundledPresetNotFound;
}

fn scanExternal(a: std.mem.Allocator, path: []const u8) ![]const [:0]const u8 {
    var dir = try std.fs.cwd().openDir(path, .{ .iterate = true });
    defer dir.close();
    return scan(a, dir, path);
}

fn openCatalog(a: std.mem.Allocator, parent: std.fs.Dir, path: []const u8) !Catalog {
    var dir = try parent.openDir(path, .{ .iterate = true });
    errdefer dir.close();
    return .{ .dir = dir, .names = try scan(a, dir, null) };
}

// Bundled entries are basenames; only external entries retain full paths.
fn scan(a: std.mem.Allocator, dir: std.fs.Dir, external_path: ?[]const u8) ![]const [:0]const u8 {
    var files: std.ArrayList([:0]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next()) |entry| {
        const name = if (external_path) |path| external: {
            if (!std.ascii.endsWithIgnoreCase(entry.name, ".milk")) continue;
            switch (entry.kind) {
                .file => {},
                .sym_link, .unknown => if ((dir.statFile(entry.name) catch continue).kind != .file) continue,
                else => continue,
            }
            break :external try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ path, entry.name }, 0);
        } else bundled_entry: {
            if (!cli.validBundledBasename(entry.name)) continue;
            const stat = posix.fstatat(dir.fd, entry.name, posix.AT.SYMLINK_NOFOLLOW) catch continue;
            if (!posix.S.ISREG(stat.mode)) continue;
            break :bundled_entry try a.dupeZ(u8, entry.name);
        };
        try files.append(a, name);
    }
    if (files.items.len == 0) return error.NoMilkPresets;
    const Sort = struct {
        fn less(_: void, x: [:0]const u8, y: [:0]const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    };
    std.mem.sort([:0]const u8, files.items, {}, Sort.less);
    return files.items;
}

pub fn bundled(a: std.mem.Allocator) !Catalog {
    return findBundled(a) catch |err| {
        std.log.err("cannot open bundled preset catalog ({s}); use --preset, --preset-dir, or PAPERDROP_PRESETS_DIR", .{@errorName(err)});
        return err;
    };
}

fn findBundled(a: std.mem.Allocator) !Catalog {
    const override = std.process.getEnvVarOwned(a, "PAPERDROP_PRESETS_DIR") catch |err| switch (err) {
        error.EnvironmentVariableNotFound => null,
        else => return err,
    };
    const cwd = std.fs.cwd();
    if (override) |path| return openCatalog(a, cwd, path);
    const exe = try std.fs.selfExeDirPathAlloc(a);
    const installed = try std.fs.path.join(a, &.{ exe, "../share/paperdrop/presets" });
    return openCatalog(a, cwd, installed) catch |err| switch (err) {
        error.FileNotFound, error.NoMilkPresets => openCatalog(a, cwd, "presets"),
        else => err,
    };
}

const TimeScale = *const fn (c.projectm_handle, f64, f64) callconv(.c) void;

fn timingExtension() ?TimeScale {
    return @ptrCast(std.c.dlsym(null, "projectm_set_time_scale"));
}

pub fn requireSpeed(speed: f32) !void {
    if (speed != 1 and timingExtension() == null) return error.ProjectMTimeScaleUnavailable;
}

pub const Deck = struct {
    handle: c.projectm_handle,
    label: []const u8,
    current: []const u8 = "(idle)",
    failures: u64 = 0,

    // Heap allocation keeps the callback's user_data stable when a scene moves.
    pub fn create(label: []const u8, opts: cli.Options) !*Deck {
        const deck = try alloc.create(Deck);
        errdefer alloc.destroy(deck);
        deck.* = .{ .handle = c.projectm_create() orelse return error.ProjectMCreate, .label = label };
        c.projectm_set_preset_switch_failed_event_callback(deck.handle, failed, deck);
        // App-owned cycling gives each output the same order; libprojectM must not request a switch.
        c.projectm_set_preset_locked(deck.handle, true);
        deck.setSpeed(opts.fps, opts.speed, opts.render_frames or opts.still != null);
        deck.setBeat(opts.beat_sensitivity);
        return deck;
    }

    fn failed(file: [*c]const u8, msg: [*c]const u8, user: ?*anyopaque) callconv(.c) void {
        const self: *Deck = @ptrCast(@alignCast(user.?));
        self.failures += 1;
        std.log.err("preset_switch_failed (deck {s}, {s}, projectM: {s}): {s}", .{
            self.label,                                            self.current,
            if (file == null) "(unknown)" else std.mem.span(file), if (msg == null) "(no detail)" else std.mem.span(msg),
        });
    }

    pub fn setBeat(self: *Deck, beat: f32) void {
        c.projectm_set_beat_sensitivity(self.handle, beat);
    }

    pub fn setSpeed(self: *Deck, fps: u32, speed: f32, fixed: bool) void {
        c.projectm_set_fps(self.handle, motion.effectiveFps(fps, speed));
        if (timingExtension()) |setTimeScale| {
            const step = if (fixed and speed != 1) 1 / @as(f64, @floatFromInt(fps)) else 0;
            setTimeScale(self.handle, speed, step);
        }
    }

    pub fn loadPath(self: *Deck, path: [:0]const u8, bundled_dir: ?std.fs.Dir, smooth: bool) !void {
        if (bundled_dir) |dir| {
            self.loadBundledPath(dir, path, smooth) catch |err| {
                if (err != error.PresetSwitchFailed) std.log.err("cannot load bundled preset '{s}': {s}", .{ path, @errorName(err) });
                return err;
            };
            return;
        }
        const before = self.failures;
        const previous = self.current;
        self.current = path;
        errdefer self.current = previous;
        c.projectm_load_preset_file(self.handle, path.ptr, smooth);
        try self.finishLoad(before);
    }

    fn loadBundledPath(self: *Deck, dir: std.fs.Dir, path: [:0]const u8, smooth: bool) !void {
        const data = try readPresetData(alloc, path, dir);
        defer alloc.free(data);
        try self.loadData(path, data, smooth);
    }

    pub fn loadData(self: *Deck, name: []const u8, data: [:0]const u8, smooth: bool) !void {
        const before = self.failures;
        const previous = self.current;
        self.current = name;
        errdefer self.current = previous;
        c.projectm_load_preset_data(self.handle, data.ptr, smooth);
        try self.finishLoad(before);
    }

    fn finishLoad(self: *Deck, before: u64) !void {
        if (self.failures != before) return error.PresetSwitchFailed;
        std.log.info("deck {s}: {s}", .{ self.label, self.current });
    }

    pub fn deinit(self: *Deck) void {
        c.projectm_destroy(self.handle);
        alloc.destroy(self);
    }

    pub fn resize(self: *Deck, width: i32, height: i32) void {
        c.projectm_set_window_size(self.handle, @intCast(width), @intCast(height));
    }

    pub fn render(self: *Deck) !void {
        const before = self.failures;
        c.projectm_opengl_render_frame(self.handle);
        if (self.failures != before) return error.PresetSwitchFailed;
    }

    pub fn feed(a: *Deck, b: ?*Deck, pcm: []const f32) void {
        if (pcm.len == 0) return;
        var chunks: audio.Chunks = .{ .pcm = pcm, .max_frames = c.projectm_pcm_get_max_samples() };
        while (chunks.next()) |chunk| {
            c.projectm_pcm_add_float(a.handle, chunk.ptr, @intCast(chunk.len / 2), c.PROJECTM_STEREO);
            if (b) |deck| c.projectm_pcm_add_float(deck.handle, chunk.ptr, @intCast(chunk.len / 2), c.PROJECTM_STEREO);
        }
    }
};

test "bundled loader refuses a regular file replaced by a symlink after discovery" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "source.milk", .data = "[preset00]\nzoom=1\n" });
    try tmp.dir.writeFile(.{ .sub_path = "target.milk", .data = "[preset00]\nzoom=2\n" });
    const path = try tmp.dir.realpathAlloc(std.testing.allocator, "source.milk");
    defer std.testing.allocator.free(path);
    const regular = try openBundled(tmp.dir, "source.milk");
    regular.close();
    try tmp.dir.deleteFile("source.milk");
    try tmp.dir.symLink("target.milk", "source.milk", .{});
    try std.testing.expectError(error.SymLinkLoop, openBundled(tmp.dir, "source.milk"));
    try std.testing.expectError(error.SymLinkLoop, loadMashupSource(std.testing.allocator, "source.milk", tmp.dir));
    var external = try loadMashupSource(std.testing.allocator, path, null);
    defer external.deinit();
    try std.testing.expectEqualStrings("zoom=2", external.dna.motion_lines[0]);
}

test "bundled loader keeps the original catalog when its path is replaced" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makeDir("catalog");
    try tmp.dir.makeDir("replacement");
    const original = "[preset00]\nzoom=1\n";
    const replacement = "[preset00]\nzoom=2\n";
    try tmp.dir.writeFile(.{ .sub_path = "catalog/seed.milk", .data = original });
    try tmp.dir.writeFile(.{ .sub_path = "replacement/seed.milk", .data = replacement });
    const catalog = try openCatalog(arena.allocator(), tmp.dir, "catalog");
    defer catalog.close();
    const name = try selectBundled(catalog.names, "seed.milk");

    try tmp.dir.rename("catalog", "original");
    try tmp.dir.symLink("replacement", "catalog", .{ .is_directory = true });

    const by_path = try tmp.dir.readFileAlloc(a, "catalog/seed.milk", 1024);
    defer a.free(by_path);
    try std.testing.expectEqualStrings(replacement, by_path);
    var pinned = try loadMashupSource(a, name, catalog.dir);
    defer pinned.deinit();
    try std.testing.expectEqualStrings(original, pinned.source);
}

test "bundled mood classification covers all 48 bundled presets and falls back cleanly" {
    try std.testing.expectEqual(@as(usize, 48), bundled_moods.keys().len);
    for (bundled_moods.keys()) |name| {
        try std.testing.expectEqual(bundled_moods.get(name).?, presetMood(name));
    }
    try std.testing.expectEqual(Mood.cyber, presetMood("custom-neon-grid.milk"));
    try std.testing.expectEqual(Mood.organic, presetMood("custom-deep-reef.milk"));
    try std.testing.expectEqual(Mood.geometric, presetMood("custom-mandala.milk"));
    try std.testing.expectEqual(Mood.psychedelic, presetMood("custom-acid-dream.milk"));
    try std.testing.expectEqual(Mood.minimal, presetMood("custom-chrome-line.milk"));
    try std.testing.expectEqual(Mood.ambient, presetMood("custom-unclassified.milk"));
}

test "filterByMood keeps exact matching counts for cyber and ambient and handles external paths" {
    const a = std.testing.allocator;
    const all = bundled_moods.keys();
    var names_buf: [48][:0]const u8 = undefined;
    for (all, 0..) |name, i| names_buf[i] = try a.dupeZ(u8, name);
    defer for (&names_buf) |n| a.free(n);

    const cyber = try filterByMood(a, &names_buf, .cyber);
    defer a.free(cyber);
    try std.testing.expectEqual(@as(usize, 11), cyber.len);
    for (cyber) |name| try std.testing.expectEqual(Mood.cyber, presetMood(name));

    const ambient = try filterByMood(a, &names_buf, .ambient);
    defer a.free(ambient);
    try std.testing.expectEqual(@as(usize, 9), ambient.len);
    for (ambient) |name| try std.testing.expectEqual(Mood.ambient, presetMood(name));

    const external = [_][:0]const u8{
        "presets/02-neon-vortex.milk",
        "presets/03-solar-flare.milk",
    };
    const ext_cyber = try filterByMood(a, &external, .cyber);
    defer a.free(ext_cyber);
    try std.testing.expectEqual(@as(usize, 1), ext_cyber.len);
    try std.testing.expectEqualStrings("presets/02-neon-vortex.milk", ext_cyber[0]);

    try std.testing.expectError(error.NoMilkPresets, filterByMood(a, ext_cyber, .ambient));
}
