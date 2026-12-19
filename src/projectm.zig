// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const cli = @import("cli.zig");
const audio = @import("audio.zig");
const dna = @import("mashup.zig");
const c = @cImport(@cInclude("projectM-4/projectM.h"));
const alloc = std.heap.c_allocator;

pub const Library = struct {
    paths: []const [:0]const u8 = &.{},
    splice: ?[:0]const u8 = null,
    deck_b: ?[:0]const u8 = null,

    // All allocations live in the caller's arena, shared by output scenes.
    pub fn load(a: std.mem.Allocator, opts: cli.Options) !Library {
        var lib: Library = .{};
        if (opts.deck_b) |path| lib.deck_b = try checkedPath(a, path);
        if (opts.preset) |path| {
            const paths = try a.alloc([:0]const u8, 1);
            paths[0] = try checkedPath(a, path);
            lib.paths = paths;
        } else if (opts.mashup != null or opts.mashup_dir != null) {
            var paths: [4][]const u8 = undefined;
            if (opts.mashup) |given| {
                paths = given;
            } else {
                const files = try scan(a, opts.mashup_dir.?);
                var prng = std.Random.DefaultPrng.init(opts.mashup_seed orelse std.crypto.random.int(u64));
                for (&paths) |*path| path.* = files[prng.random().uintLessThan(usize, files.len)];
            }
            var source: [4]dna.LoadedPreset = undefined;
            for (paths, 0..) |path, i| {
                try checkExtension(path);
                source[i] = dna.loadFile(a, path) catch |err| {
                    std.log.err("cannot read mashup source '{s}': {s}", .{ path, @errorName(err) });
                    return err;
                };
            }
            const merged = try dna.splice(a, .{
                .motion = &source[0].dna,
                .overlays = &source[1].dna,
                .warp = &source[2].dna,
                .comp = &source[3].dna,
            });
            if (std.mem.indexOfScalar(u8, merged, 0) != null) return error.InvalidPresetData;
            lib.splice = try a.dupeZ(u8, merged);
            std.log.info("mashup: {s}, {s}, {s}, {s}", .{ paths[0], paths[1], paths[2], paths[3] });
        } else {
            lib.paths = if (opts.preset_dir) |dir| try scan(a, dir) else try bundled(a);
        }
        return lib;
    }
};

fn checkExtension(path: []const u8) !void {
    if (!std.ascii.endsWithIgnoreCase(path, ".milk")) {
        std.log.err("not a .milk preset: '{s}'", .{path});
        return error.NotMilkPreset;
    }
}

fn checkedPath(a: std.mem.Allocator, path: []const u8) ![:0]const u8 {
    try checkExtension(path);
    const file = std.fs.cwd().openFile(path, .{}) catch |err| {
        std.log.err("cannot open preset '{s}': {s}", .{ path, @errorName(err) });
        return err;
    };
    defer file.close();
    if ((try file.stat()).kind != .file) return error.NotRegularFile;
    return try a.dupeZ(u8, path);
}

fn scan(a: std.mem.Allocator, path: []const u8) ![]const [:0]const u8 {
    var dir = try std.fs.cwd().openDir(path, .{ .iterate = true });
    defer dir.close();
    var files: std.ArrayList([:0]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next()) |entry| {
        if (!std.ascii.endsWithIgnoreCase(entry.name, ".milk")) continue;
        switch (entry.kind) {
            .file => {},
            .sym_link, .unknown => if ((dir.statFile(entry.name) catch continue).kind != .file) continue,
            else => continue,
        }
        try files.append(a, try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ path, entry.name }, 0));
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

fn bundled(a: std.mem.Allocator) ![]const [:0]const u8 {
    const override = std.process.getEnvVarOwned(a, "PAPER_DROP_PRESETS_DIR") catch |err| switch (err) {
        error.EnvironmentVariableNotFound => null,
        else => return err,
    };
    if (override) |path| return scan(a, path) catch |err| {
        std.log.err("PAPER_DROP_PRESETS_DIR '{s}': {s}", .{ path, @errorName(err) });
        return err;
    };
    const exe = try std.fs.selfExeDirPathAlloc(a);
    const installed = try std.fs.path.join(a, &.{ exe, "../share/paper-drop/presets" });
    return scan(a, installed) catch |err| switch (err) {
        error.FileNotFound, error.NoMilkPresets => scan(a, "presets") catch |cwd_err| {
            std.log.err("no bundled presets found; use --preset, --preset-dir, or PAPER_DROP_PRESETS_DIR", .{});
            return cwd_err;
        },
        else => err,
    };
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
        c.projectm_set_fps(deck.handle, @intCast(opts.fps));
        c.projectm_set_beat_sensitivity(deck.handle, opts.beat_sensitivity);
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

    pub fn load(self: *Deck, value: [:0]const u8, memory: bool) !void {
        const before = self.failures;
        self.current = if (memory) "mashup" else value;
        if (memory) c.projectm_load_preset_data(self.handle, value.ptr, false) else c.projectm_load_preset_file(self.handle, value.ptr, false);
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
