// Wayland setup adapted from PaperToy, Copyright (c) 2025 sin-ack <sin-ack@protonmail.com>
// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const posix = std.posix;
const wayland = @import("wayland").client;
const wl = wayland.wl;
const zwlr = wayland.zwlr;
const wp = wayland.wp;
const gl = @import("compositor.zig");
const pm = @import("projectm.zig");
const Audio = @import("audio.zig").Input;
const AudioFrame = @import("audio.zig").Frame;
const Options = @import("cli.zig").Options;
const beat_clock = @import("beat_clock.zig");
const protocol = @import("control.zig");
const motion = @import("motion.zig");
// Zig 0.15.2's std.posix.POLL omits the Linux read-half-close bit.
const poll_rdhup: i16 = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("poll.h");
}).POLLRDHUP;

const alloc = std.heap.c_allocator;
const eq = std.mem.eql;
const Replies = struct {
    bytes: [protocol.max_line + 256]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    fn pending(self: *const Replies) bool {
        return self.end != self.start;
    }

    fn append(self: *Replies, line: []const u8) bool {
        if (line.len > self.bytes.len - self.end) return false;
        @memcpy(self.bytes[self.end..][0..line.len], line);
        self.end += line.len;
        return true;
    }
};

pub const Status = struct {
    const Event = enum { waiting, ready };
    fd: ?i32,
    signal: i32,
    last: ?Event = null,
    replies: ?*Replies = null,

    fn reply(s: *Status, seq: []const u8, result: anyerror!void) !void {
        if (s.fd == null) return;
        var buf: [protocol.max_line + 96]u8 = undefined;
        const line = if (result) |_| try std.fmt.bufPrint(&buf, "OK {s}\n", .{seq}) else |err| try std.fmt.bufPrint(&buf, "ERR {s} {s}\n", .{ seq, @errorName(err) });
        // A command is read only after all previous replies have drained.
        if (!s.replies.?.append(line)) return error.StatusQueueFull;
    }

    fn blocked(s: Status) bool {
        return if (s.replies) |q| q.pending() else false;
    }

    fn flush(s: *Status) !void {
        const q = s.replies orelse return;
        if (!q.pending()) return;
        const n = posix.write(s.fd.?, q.bytes[q.start..q.end]) catch |err| switch (err) {
            error.WouldBlock => return,
            error.BrokenPipe => {
                s.fd = null;
                q.start = 0;
                q.end = 0;
                return;
            },
            else => return err,
        };
        if (n == 0) return error.WriteZero;
        q.start += n;
        if (!q.pending()) {
            q.start = 0;
            q.end = 0;
        }
    }

    pub fn update(s: *Status, selected: bool, all_committed: bool, input: ?*Audio) !void {
        const fd = s.fd orelse return;
        if (selected and !all_committed) return;
        const next: Event = if (selected) .ready else .waiting;
        if (s.last == next) return;
        var line: []const u8 = if (selected) "READY\n" else "WAITING_FOR_OUTPUT\n";
        if (s.replies) |queue| {
            if (queue.append(line)) s.last = next;
            return;
        }
        // Keep shutdown responsive even when the supervisor's pipe is full.
        while (line.len != 0) {
            const capture = if (input) |audio| audio.pollfds() else @as([2]posix.pollfd, @splat(.{ .fd = -1, .events = 0, .revents = 0 }));
            var fds = [_]posix.pollfd{
                .{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 },
                .{ .fd = s.signal, .events = posix.POLL.IN, .revents = 0 },
                capture[0],
                capture[1],
            };
            _ = try posix.poll(&fds, if (input) |audio| audio.limitWait(-1) else -1);
            if (fds[1].revents != 0) return;
            if (input) |audio| audio.checkChild(fds[2].revents);
            if (fds[0].revents == 0) continue;
            // posix.write retries EINTR.
            const n = posix.write(fd, line) catch |err| switch (err) {
                error.WouldBlock => continue,
                error.BrokenPipe => {
                    s.fd = null;
                    return;
                },
                else => return err,
            };
            if (n == 0) return error.WriteZero;
            line = line[n..];
        }
        s.last = next;
    }
};
fn logicalAxis(mode: u32, factor: u64, fallback: u32) u32 {
    if (mode == 0) return fallback;
    return @intCast(@max(1, (@as(u64, mode) * 120 + factor / 2) / factor));
}
const Output = struct {
    id: u32,
    proxy: *wl.Output,
    name: ?[]u8 = null,
    ready: bool = false,
    committed: bool = false,
    removed: bool = false,
    closed: bool = false,
    retry_at: u64 = 0,
    dirty: bool = true,
    scale: u32 = 1,
    preferred: u32 = 0,
    surface: ?*wl.Surface = null,
    layer: ?*zwlr.LayerSurfaceV1 = null,
    viewport: ?*wp.Viewport = null,
    fractional: ?*wp.FractionalScaleV1 = null,
    window: ?*wl.EglWindow = null,
    pending: ?*wl.Callback = null,
    egl: gl.Surface = null,
    scene: ?gl.Scene = null,
    width: u32 = 0,
    height: u32 = 0,
    auto_width: bool = false,
    auto_height: bool = false,
    mode_width: u32 = 0,
    mode_height: u32 = 0,
    rotated: bool = false,

    fn metadata(_: *wl.Output, event: wl.Output.Event, o: *Output) void {
        switch (event) {
            .name => |n| {
                if (o.name) |old| alloc.free(old);
                o.name = alloc.dupe(u8, std.mem.sliceTo(n.name, 0)) catch null;
            },
            .scale => |s| {
                o.scale = @intCast(@max(1, s.factor));
                if (o.preferred == 0) o.refreshDerived();
            },
            .mode => |mode| {
                if (mode.flags.current and mode.width > 0 and mode.height > 0) {
                    o.mode_width = @intCast(mode.width);
                    o.mode_height = @intCast(mode.height);
                    o.refreshDerived();
                }
            },
            .geometry => |g| {
                o.rotated = switch (g.transform) {
                    .@"90", .@"270", .flipped_90, .flipped_270 => true,
                    else => false,
                };
                o.refreshDerived();
            },
            .done => o.ready = true,
            else => {},
        }
    }
    fn scale120(o: *const Output) u64 {
        return if (o.preferred != 0) o.preferred else @as(u64, o.scale) * 120;
    }
    fn refreshDerived(o: *Output) void {
        // Both flags stay false until the first layer configure.
        if (o.auto_width) o.width = logicalAxis(if (o.rotated) o.mode_height else o.mode_width, o.scale120(), if (o.width != 0) o.width else 1280);
        if (o.auto_height) o.height = logicalAxis(if (o.rotated) o.mode_width else o.mode_height, o.scale120(), if (o.height != 0) o.height else 720);
        o.dirty = true;
    }
    fn resize(o: *Output, w: u32, h: u32) void {
        o.auto_width = w == 0;
        o.auto_height = h == 0;
        // A zero axis may reuse the previous logical size until scale or mode changes.
        if (!o.auto_width) o.width = w;
        if (!o.auto_height) o.height = h;
        if (o.width == 0 or o.height == 0) o.refreshDerived();
        o.dirty = true;
    }
    fn configure(layer: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, o: *Output) void {
        switch (event) {
            .closed => o.closed = true,
            .configure => |cfg| {
                layer.ackConfigure(cfg.serial);
                o.resize(cfg.width, cfg.height);
            },
        }
    }
    fn setPreferred(o: *Output, scale: u32) void {
        o.preferred = scale;
        o.refreshDerived();
    }
    fn preferredScale(_: *wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event, o: *Output) void {
        switch (event) {
            .preferred_scale => |s| o.setPreferred(s.scale),
        }
    }
    fn open(o: *Output, env: *Registry, opts: Options) !void {
        const surface = try env.compositor.?.createSurface();
        o.surface = surface;
        if (!opts.dismiss) {
            const region = try env.compositor.?.createRegion();
            defer region.destroy();
            surface.setInputRegion(region);
        }
        const layer = try env.shell.?.getLayerSurface(surface, o.proxy, if (opts.screensaver) .overlay else .background, "paperdrop");
        o.layer = layer;
        layer.setListener(*Output, configure, o);
        layer.setExclusiveZone(-1);
        if (opts.dismiss) layer.setKeyboardInteractivity(1); // v1: exclusive keyboard focus.
        layer.setSize(0, 0);
        layer.setAnchor(.{ .top = true, .bottom = true, .left = true, .right = true });
        if (env.viewporter) |vp| {
            o.viewport = try vp.getViewport(surface);
            if (env.fractional) |manager| {
                o.fractional = try manager.getFractionalScale(surface);
                o.fractional.?.setListener(*Output, preferredScale, o);
            }
        }
        surface.commit();
    }
    fn frameDone(cb: *wl.Callback, _: wl.Callback.Event, o: *Output) void {
        cb.destroy();
        o.pending = null;
    }
    fn bufferSize(o: *const Output) gl.Size {
        const factor = o.scale120();
        return .{ .w = @intCast((o.width * factor + 60) / 120), .h = @intCast((o.height * factor + 60) / 120) };
    }
    fn render(o: *Output, r: gl.Egl, opts: Options, library: pm.Library, frame: AudioFrame, now: u64, visual_time: f32, initial: ?gl.Preset, deck_b: gl.DeckB) !void {
        const size = o.bufferSize();
        if (o.dirty) {
            if (o.viewport) |vp| vp.setDestination(@intCast(o.width), @intCast(o.height)) else o.surface.?.setBufferScale(@intCast(o.scale));
            if (o.window) |win| {
                win.resize(size.w, size.h, 0, 0);
            } else {
                o.window = try wl.EglWindow.create(o.surface.?, size.w, size.h);
                o.egl = try r.window(@ptrCast(o.window.?));
            }
            o.dirty = false;
        }
        if (o.pending == null) {
            o.pending = try o.surface.?.frame();
            o.pending.?.setListener(*Output, frameDone, o);
        }
        try r.current(o.egl);
        r.uncap();
        if (o.scene == null) {
            o.scene = try gl.Scene.init(opts, library);
            o.scene.?.deck_b = deck_b;
        }
        try o.scene.?.drawVisual(size, frame, now, visual_time, initial);
        try r.swap(o.egl);
    }
    fn closeLayer(o: *Output, r: gl.Egl) !void {
        var clean = true;
        if (o.pending) |cb| cb.destroy();
        if (o.egl != null) {
            if (o.scene) |scene| {
                clean = r.cleanupCurrent(o.egl);
                if (clean) scene.deinit();
            }
            r.release(o.egl);
        }
        if (o.window) |w| w.destroy();
        if (o.fractional) |f| f.destroy();
        if (o.viewport) |v| v.destroy();
        if (o.layer) |l| l.destroy();
        if (o.surface) |surface| surface.destroy();
        o.pending = null;
        o.egl = null;
        o.scene = null;
        o.window = null;
        o.fractional = null;
        o.viewport = null;
        o.layer = null;
        o.surface = null;
        o.width = 0;
        o.height = 0;
        o.preferred = 0;
        o.auto_width = false;
        o.auto_height = false;
        o.dirty = true;
        o.committed = false;
        o.closed = false;
        // If no context can be made current, exit instead of issuing GL calls
        // through an unrelated context or accumulating unreachable scenes.
        if (!clean) return error.CleanupCurrent;
    }

    fn destroy(o: *Output, r: gl.Egl) !void {
        defer alloc.destroy(o);
        defer o.proxy.release();
        defer if (o.name) |n| alloc.free(n);
        try o.closeLayer(r);
    }

    fn matches(o: *const Output, opts: Options) bool {
        return if (opts.output) |name| eq(u8, name, o.name orelse "") else true;
    }

    fn switchable(o: *Output) ?*gl.Scene {
        if (o.removed or o.closed) return null;
        return if (o.scene) |*scene| scene else null;
    }
};
const Registry = struct {
    compositor: ?*wl.Compositor = null,
    shell: ?*zwlr.LayerShellV1 = null,
    viewporter: ?*wp.Viewporter = null,
    fractional: ?*wp.FractionalScaleManagerV1 = null,
    outputs: std.ArrayList(*Output) = .empty,
    seats: std.ArrayList(*Seat) = .empty,
    dismiss: bool,
    dismissed: bool = false,
    failed: bool = false,
    const reopen_delay = 250 * std.time.ns_per_ms;

    fn reconcile(env: *Registry, r: gl.Egl, now: u64) !void {
        var i: usize = 0;
        while (i < env.outputs.items.len) {
            const o = env.outputs.items[i];
            if (o.removed) {
                try env.outputs.swapRemove(i).destroy(r);
                continue;
            }
            if (o.closed) {
                // A closed layer is not a withdrawn wl_output. Recreate it
                // after a short cooldown, keeping the output's metadata.
                try o.closeLayer(r);
                o.retry_at = now + reopen_delay;
            }
            i += 1;
        }
    }

    const Selection = struct { selected: bool = false, all_committed: bool = true };

    fn selection(env: *const Registry, opts: Options) Selection {
        var state: Selection = .{};
        for (env.outputs.items) |o| {
            if (o.removed or (!o.matches(opts) and o.name != null)) continue;
            // A newly advertised output may not have delivered its name yet.
            if (!o.ready) {
                state.all_committed = false;
                continue;
            }
            if (!o.matches(opts)) continue;
            state.selected = true;
            state.all_committed = state.all_committed and o.committed and !o.closed;
        }
        return state;
    }
    fn listener(reg: *wl.Registry, event: wl.Registry.Event, env: *Registry) void {
        switch (event) {
            .global_remove => |g| {
                for (env.outputs.items) |o| if (o.id == g.name) {
                    o.removed = true;
                };
                for (env.seats.items, 0..) |seat, i| if (seat.id == g.name) {
                    env.seats.swapRemove(i).deinit();
                    break;
                };
            },
            .global => |g| {
                inline for (.{ wl.Compositor, zwlr.LayerShellV1, wp.Viewporter, wp.FractionalScaleManagerV1 }, .{ "compositor", "shell", "viewporter", "fractional" }, .{ 4, 1, 1, 1 }) |T, field, version| {
                    if (std.mem.orderZ(u8, g.interface, T.interface.name) == .eq and g.version >= version) {
                        @field(env, field) = reg.bind(g.name, T, version) catch null;
                        return;
                    }
                }
                if (env.dismiss and std.mem.orderZ(u8, g.interface, wl.Seat.interface.name) == .eq and g.version >= 5) {
                    env.addSeat(reg, g.name) catch {
                        env.failed = true;
                    };
                    return;
                }
                if (std.mem.orderZ(u8, g.interface, wl.Output.interface.name) == .eq and g.version >= 4) {
                    env.add(reg, g.name) catch {
                        env.failed = true;
                    };
                }
            },
        }
    }
    fn add(env: *Registry, reg: *wl.Registry, id: u32) !void {
        const o = try alloc.create(Output);
        errdefer alloc.destroy(o);
        o.* = .{ .id = id, .proxy = try reg.bind(id, wl.Output, 4) };
        errdefer o.proxy.release();
        try env.outputs.append(alloc, o);
        o.proxy.setListener(*Output, Output.metadata, o);
    }
    fn addSeat(env: *Registry, reg: *wl.Registry, id: u32) !void {
        const seat = try alloc.create(Seat);
        errdefer alloc.destroy(seat);
        seat.* = .{ .id = id, .proxy = try reg.bind(id, wl.Seat, 5), .env = env };
        errdefer seat.proxy.release();
        try env.seats.append(alloc, seat);
        seat.proxy.setListener(*Seat, Seat.listen, seat);
    }

    fn deinit(env: *Registry, r: gl.Egl) void {
        for (env.seats.items) |seat| seat.deinit();
        env.seats.deinit(alloc);
        for (env.outputs.items) |o| o.destroy(r) catch {};
        env.outputs.deinit(alloc);
        if (env.shell) |s| s.destroy();
        if (env.viewporter) |v| v.destroy();
        if (env.fractional) |f| f.destroy();
        if (env.compositor) |comp| comp.destroy();
    }
};
const Wait = struct { stop: bool = false, readable: bool = false, hangup: bool = false };

fn wait(display: *wl.Display, status: *Status, timeout: i32, input: *Audio, watch_control: bool, buffered: bool) !Wait {
    if (!display.prepareRead()) return .{};
    var prepared = true;
    defer if (prepared) display.cancelRead();
    const capture = input.pollfds();
    var fds = [_]posix.pollfd{
        .{ .fd = display.getFd(), .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = status.signal, .events = posix.POLL.IN, .revents = 0 },
        capture[0],
        capture[1],
        // Pipes report HUP unconditionally; sockets need RDHUP requested
        // even while reply backpressure prevents reading further commands.
        .{ .fd = if (watch_control) posix.STDIN_FILENO else -1, .events = poll_rdhup | (if (buffered and status.blocked()) @as(i16, 0) else posix.POLL.IN), .revents = 0 },
        .{ .fd = if (status.blocked()) status.fd.? else -1, .events = posix.POLL.OUT, .revents = 0 },
    };
    switch (display.flush()) {
        .SUCCESS => {},
        .AGAIN => fds[0].events |= posix.POLL.OUT,
        else => return error.Flush,
    }
    _ = try posix.poll(&fds, input.limitWait(timeout));
    if (fds[1].revents != 0) return .{ .stop = true };
    input.checkChild(fds[2].revents);
    if (fds[0].revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL) != 0) return error.Disconnected;
    if (fds[0].revents & posix.POLL.IN != 0) {
        prepared = false;
        if (display.readEvents() != .SUCCESS) return error.Dispatch;
    }
    if (fds[5].revents != 0) try status.flush();
    if (fds[4].revents & (posix.POLL.NVAL | posix.POLL.ERR) != 0) return error.InvalidControlInput;
    return .{
        .readable = fds[4].revents & posix.POLL.IN != 0,
        .hangup = fds[4].revents & (poll_rdhup | posix.POLL.HUP) != 0,
    };
}

const Control = struct {
    reader: protocol.Reader = .{},
    chunk: [protocol.read_size]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    preset: ?gl.Preset = null,
    deck_b: gl.DeckB = .startup,
    cursor: usize = 0,
    next_cycle_b: bool = false,
    next_switch: ?u64 = null,
    bar_tracker: beat_clock.BarTracker = .{},
    onsets: motion.Onsets = .{},
    color_history: motion.History(motion.Grade) = .{},
    preset_history: motion.History(Saved) = .{},
    clock: motion.Clock = .{},
    record_history: bool = false,
    input_closed: bool = false,
    eof: bool = false,
    drain_until: ?u64 = null,
    const drain_grace = 2 * std.time.ns_per_s;

    fn resetTimer(self: *Control, opts: Options, now: u64) void {
        if (opts.cycle_bars != null) {
            self.next_switch = null;
            self.bar_tracker.reset();
            return;
        }
        const seconds: f64 = if (opts.cycle_seconds) |s| @floatFromInt(s) else opts.preset_duration;
        self.next_switch = now +| @as(u64, @intFromFloat(seconds * std.time.ns_per_s));
    }

    fn rebaseTimer(self: *Control, opts: Options, now: u64) void {
        if (opts.cycle_bars != null) {
            self.next_switch = null;
            self.bar_tracker.rebase();
            return;
        }
        self.resetTimer(opts, now);
    }

    fn deckBActive(self: Control, library: pm.Library) bool {
        return switch (self.deck_b) {
            .off => false,
            .bundled => true,
            .startup => library.deck_b != null,
        };
    }

    fn deckBName(self: Control, library: pm.Library) []const u8 {
        return switch (self.deck_b) {
            .off => "",
            .bundled => |src| src.name,
            .startup => if (library.deck_b) |path| std.fs.path.basename(path) else "",
        };
    }

    fn deckAName(self: Control, library: pm.Library) []const u8 {
        return switch (self.preset.?) {
            .playlist => |entry| std.fs.path.basename(library.paths[entry.index]),
            .bundled => |src| src.name,
            .mashup => "",
        };
    }

    fn rotateDeckB(self: *Control, opts: Options, library: pm.Library, env: *Registry, r: gl.Egl) void {
        const pool = if (library.catalog) |cat| cat.names else return;
        const deck_a_name = self.deckAName(library);
        const deck_b_name = self.deckBName(library);
        // Start just after the current B selection if it is in the catalog.
        const start = for (pool, 0..) |name, i| {
            if (eq(u8, name, deck_b_name)) break i + 1;
        } else 0;
        var attempted = false;
        for (0..pool.len) |step| {
            const name = pool[(start + step) % pool.len];
            if (opts.mood) |want| if (pm.presetMood(name) != want) continue;
            if (eq(u8, name, deck_a_name) or eq(u8, name, deck_b_name)) continue;
            attempted = true;
            const preset = library.readBundled(alloc, name) catch continue;
            self.switchTo(.{ .b = .{ .bundled = preset } }, env, r, true, .replace) catch {
                alloc.free(preset.data);
                continue;
            };
            return;
        }
        if (attempted) std.log.warn("deck B rotation: no preset could be loaded; retrying on its next turn", .{});
    }

    fn canRotate(self: Control, opts: Options, library: pm.Library) bool {
        return library.playlist and library.paths.len != 0 and (library.paths.len > 1 or
            (opts.cycle_deck_b and self.deckBActive(library)) or self.restoreSingleton(opts, library));
    }

    fn restoreSingleton(self: Control, opts: Options, library: pm.Library) bool {
        if (opts.mood == null or library.paths.len != 1) return false;
        const preset = self.preset orelse return false;
        return switch (preset) {
            .playlist => false,
            .bundled => |src| library.paths_kind != .bundled or !eq(u8, src.name, library.paths[0]),
            .mashup => true,
        };
    }

    fn rotatePlaylist(self: *Control, opts: Options, library: pm.Library, env: *Registry, r: gl.Egl, now: u64) void {
        self.resetTimer(opts, now);
        const alternating = opts.cycle_deck_b and self.deckBActive(library);
        const rotate_b = alternating and self.next_cycle_b;
        self.next_cycle_b = alternating and !rotate_b;
        if (rotate_b) {
            self.rotateDeckB(opts, library, env, r);
            return;
        }
        if (library.paths.len == 1) {
            if (!self.restoreSingleton(opts, library) or
                eq(u8, std.fs.path.basename(library.paths[0]), self.deckBName(library))) return;
            self.switchPlaylist(library, 0, env, r, true) catch {
                std.log.warn("preset rotation: no preset could be loaded; retrying after the configured interval", .{});
                return;
            };
            self.onsets.last_switch = now;
            return;
        }
        const deck_b_name = if (alternating) self.deckBName(library) else "";
        const deck_a_name = if (alternating) self.deckAName(library) else "";
        var attempted = false;
        for (1..library.paths.len + 1) |step| {
            const candidate = (self.cursor + step) % library.paths.len;
            const name = std.fs.path.basename(library.paths[candidate]);
            if (alternating and (eq(u8, name, deck_a_name) or eq(u8, name, deck_b_name))) continue;
            attempted = true;
            self.switchPlaylist(library, candidate, env, r, true) catch continue;
            self.onsets.last_switch = now;
            return;
        }
        if (attempted) std.log.warn("preset rotation: no preset could be loaded; retrying after the configured interval", .{});
    }

    fn hardcut(self: *Control, opts: Options, library: pm.Library, env: *Registry, r: gl.Egl, energy: f32, now: u64) void {
        if (!library.playlist or self.preset == null) return;
        if (!self.onsets.update(opts.hardcut, opts.hardcut_cooldown, energy, now) or !env.selection(opts).selected) return;
        const deck_b_name = self.deckBName(library);
        const deck_a_name = self.deckAName(library);
        for (1..library.paths.len + 1) |step| {
            const candidate = (self.cursor + step) % library.paths.len;
            const name = std.fs.path.basename(library.paths[candidate]);
            if (eq(u8, name, deck_a_name) or eq(u8, name, deck_b_name)) continue;
            self.switchPlaylist(library, candidate, env, r, false) catch continue;
            self.onsets.last_switch = now;
            // Explicit seconds/bars keep their own schedule. The implicit
            // playlist timer gives the new preset a fresh full duration.
            if (!opts.autoCycle()) self.resetTimer(opts, now);
            std.log.info("hardcut deck A: {s}", .{name});
            return;
        }
    }

    const Saved = struct { preset: gl.Preset, cursor: usize };
    const HistoryAction = enum { replace, record, undo };

    fn deinit(self: *Control) void {
        if (self.preset) |old| freePreset(old);
        while (self.preset_history.pop()) |old| freePreset(old.preset);
        if (self.deck_b == .bundled) alloc.free(self.deck_b.bundled.data);
    }

    fn freePreset(old: gl.Preset) void {
        switch (old) {
            .mashup => |data| alloc.free(data),
            .bundled => |preset| alloc.free(preset.data),
            .playlist => |entry| if (entry.data) |data| alloc.free(data),
        }
    }

    fn adopt(self: *Control, scene: *gl.Scene) !void {
        // Startup playlist bytes are already scene-owned. Mashup and milk2
        // startup bytes belong to the library arena, so snapshot them here.
        self.preset = switch (scene.preset.?) {
            .playlist => |entry| blk: {
                self.cursor = entry.index;
                scene.fallback_data = null;
                break :blk .{ .playlist = entry };
            },
            .mashup => |data| .{ .mashup = try alloc.dupeZ(u8, data) },
            .bundled => |src| .{ .bundled = .{ .name = src.name, .data = try alloc.dupeZ(u8, src.data) } },
        };
        scene.preset = self.preset;
    }

    fn commitA(self: *Control, preset: gl.Preset, action: HistoryAction) void {
        if (self.preset) |entry| {
            if (action == .record and self.record_history) {
                if (self.preset_history.push(.{ .preset = entry, .cursor = self.cursor })) |dropped| freePreset(dropped.preset);
            } else freePreset(entry);
        }
        if (action == .undo) {
            self.cursor = self.preset_history.pop().?.cursor;
        } else if (preset == .playlist) self.cursor = preset.playlist.index;
        self.preset = preset;
    }

    const Change = union(enum) {
        a: gl.Preset,
        b: gl.DeckB,

        fn load(change: Change, o: *Output, scene: *gl.Scene, r: gl.Egl, smooth: bool) !void {
            try r.current(o.egl);
            switch (change) {
                .a => |preset| try scene.loadPreset(preset, smooth),
                .b => |selection| try scene.loadDeckB(selection, smooth),
            }
        }
    };

    fn switchTo(self: *Control, change: Change, env: *Registry, r: gl.Egl, smooth: bool, history: HistoryAction) !void {
        for (env.outputs.items, 0..) |o, i| {
            const scene = o.switchable() orelse continue;
            errdefer for (env.outputs.items[0..i]) |earlier| {
                const switched = earlier.switchable() orelse continue;
                // No frame was drawn since the tentative switch. Cancel any
                // pending blend before the compositor can present it.
                const restore: Change = switch (change) {
                    .a => .{ .a = switched.preset.? },
                    .b => .{ .b = switched.deck_b },
                };
                restore.load(earlier, switched, r, false) catch |err| {
                    std.log.err("cannot restore preset on output {s}: {s}; reopening layer", .{ earlier.name orelse "(unnamed)", @errorName(err) });
                    earlier.closed = true;
                };
            };
            try change.load(o, scene, r, smooth);
        }
        for (env.outputs.items) |o| if (o.switchable()) |scene| switch (change) {
            .a => |preset| scene.commitPreset(preset),
            .b => |selection| scene.deck_b = selection,
        };
        switch (change) {
            .a => |preset| self.commitA(preset, history),
            .b => |selection| {
                if (self.deck_b == .bundled) alloc.free(self.deck_b.bundled.data);
                self.deck_b = selection;
            },
        }
    }

    fn switchPlaylist(self: *Control, library: pm.Library, index: usize, env: *Registry, r: gl.Egl, smooth: bool) !void {
        const data = try library.readPlaylist(alloc, index);
        errdefer alloc.free(data);
        try self.switchTo(.{ .a = .{ .playlist = .{ .index = index, .data = data } } }, env, r, smooth, .record);
    }

    fn applyColor(opts: *Options, env: *Registry, grade: motion.Grade) void {
        grade.apply(&opts.fx);
        for (env.outputs.items) |o| if (o.scene) |*scene| scene.setFx(opts.fx, opts.beat_sensitivity);
    }

    fn command(self: *Control, line: protocol.Line, opts: *Options, library: pm.Library, env: *Registry, r: gl.Egl, now: u64) !void {
        const cmd = try protocol.parse(line, .{ .settings = opts.fx, .beat = opts.beat_sensitivity, .speed = opts.speed, .hardcut = opts.hardcut });
        switch (cmd) {
            .fx => |fx| {
                if (fx.hardcut != .off and (!library.playlist or !(opts.audio or opts.test_beat or opts.beat_clock != null))) return error.HardcutRequiresLivePlaylistAndBeat;
                try pm.requireSpeed(fx.speed);
                self.clock.set(now, fx.speed);
                opts.speed = fx.speed;
                if (fx.hardcut != opts.hardcut) self.onsets.latched = false;
                opts.hardcut = fx.hardcut;
                opts.fx = fx.settings;
                opts.beat_sensitivity = fx.beat;
                for (env.outputs.items) |o| if (o.scene) |*scene| {
                    scene.setFx(fx.settings, fx.beat);
                    scene.setSpeed(fx.speed);
                };
            },
            .color_roll => |seed| {
                _ = self.color_history.push(motion.Grade.get(opts.fx));
                applyColor(opts, env, motion.Grade.roll(seed));
            },
            .color_undo => applyColor(opts, env, self.color_history.pop() orelse return error.NoColorUndo),
            .undo => {
                const previous = self.preset_history.peek() orelse return error.NoUndo;
                try self.switchTo(.{ .a = previous.preset }, env, r, true, .undo);
                self.rebaseTimer(opts.*, now);
                self.onsets.last_switch = now;
            },
            .blend => |mode| {
                opts.fx.blend = mode;
                for (env.outputs.items) |o| if (o.scene) |*scene| scene.setBlend(mode);
            },
            .next, .prev => {
                if (!library.playlist) return error.NoPlaylist;
                const len = library.paths.len;
                const index = if (cmd == .next) (self.cursor + 1) % len else (self.cursor + len - 1) % len;
                try self.switchPlaylist(library, index, env, r, true);
                self.rebaseTimer(opts.*, now);
                self.onsets.last_switch = now;
            },
            .mashup => |seed| {
                const data = try library.roll(alloc, opts.mashup_dir, seed);
                errdefer alloc.free(data);
                try self.switchTo(.{ .a = .{ .mashup = data } }, env, r, true, .record);
                self.rebaseTimer(opts.*, now);
                self.onsets.last_switch = now;
            },
            .preset => |name| {
                const preset = try library.readBundled(alloc, name);
                errdefer alloc.free(preset.data);
                try self.switchTo(.{ .a = .{ .bundled = preset } }, env, r, true, .record);
                if (library.playlist and library.paths_kind == .bundled) {
                    for (library.paths, 0..) |path, i| if (eq(u8, path, preset.name)) {
                        self.cursor = i;
                        break;
                    };
                }
                self.rebaseTimer(opts.*, now);
                self.onsets.last_switch = now;
            },
            .deck_b => |name| {
                const was_active = self.deckBActive(library);
                const selection: gl.DeckB = if (name) |basename| .{ .bundled = try library.readBundled(alloc, basename) } else .off;
                errdefer if (selection == .bundled) alloc.free(selection.bundled.data);
                try self.switchTo(.{ .b = selection }, env, r, true, .replace);
                if (was_active != self.deckBActive(library)) self.next_cycle_b = false;
            },
        }
    }

    fn buffered(self: Control) bool {
        return self.start != self.end;
    }

    fn drainExpired(self: *Control, blocked: bool, now: u64) bool {
        if (!self.input_closed or !blocked) {
            self.drain_until = null;
            return false;
        }
        const until = self.drain_until orelse now +| drain_grace;
        self.drain_until = until;
        return now >= until;
    }

    fn receive(self: *Control, opts: *Options, library: pm.Library, env: *Registry, r: gl.Egl, status: *Status, event: Wait, now: u64) !bool {
        // A hangup means the writer closed, not that the kernel input queue is
        // empty. Keep draining commands and replies in order, but don't let
        // a supervisor that never reads its status pipe prevent shutdown.
        self.input_closed = self.input_closed or event.hangup;
        if (self.eof) return !status.blocked();
        if (!self.buffered()) {
            if (!event.readable and !self.input_closed) return false;
            const size = posix.read(posix.STDIN_FILENO, &self.chunk) catch |err| switch (err) {
                error.WouldBlock => return false,
                else => return err,
            };
            self.start = 0;
            self.end = size;
            if (size == 0) {
                self.input_closed = true;
                self.eof = true;
                return !status.blocked();
            }
        }
        if (status.blocked()) return false;
        // At most one command per loop; a burst of expensive splices cannot
        // starve the regular Wayland dispatch and audio/render work.
        while (self.start < self.end) {
            const byte = self.chunk[self.start];
            self.start += 1;
            if (self.reader.push(byte)) |line| {
                if (line.sequence()) |seq| {
                    try status.reply(seq, self.command(line, opts, library, env, r, now));
                    try status.flush();
                }
                break;
            }
        }
        return false;
    }
};

test "Deck A history owns snapshots, evicts the oldest, and restores each playlist cursor" {
    var controller: Control = .{ .record_history = true };
    defer controller.deinit();
    for (0..20) |i| {
        const data = try std.fmt.allocPrintSentinel(alloc, "preset {d}", .{i}, 0);
        if (i % 2 == 0) {
            controller.commitA(.{ .playlist = .{ .index = i, .data = data } }, .record);
        } else {
            controller.commitA(.{ .mashup = data }, .record);
        }
    }
    for (0..16) |i| {
        const previous = controller.preset_history.peek().?;
        controller.commitA(previous.preset, .undo);
        const n = 18 - i;
        try std.testing.expectEqual(n & ~@as(usize, 1), controller.cursor);
        var label: [32]u8 = undefined;
        const data = switch (controller.preset.?) {
            .playlist => |p| p.data.?,
            .mashup => |p| p,
            .bundled => unreachable,
        };
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&label, "preset {d}", .{n}), data);
    }
    try std.testing.expect(controller.preset_history.peek() == null);
}

fn nonblock(fd: i32) !usize {
    const flags = try posix.fcntl(fd, posix.F.GETFL, 0);
    _ = try posix.fcntl(fd, posix.F.SETFL, flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
    return flags;
}

pub fn run(original_opts: Options, library: pm.Library, input: *Audio, status: *Status) !void {
    var opts = original_opts;
    const shared_control = opts.live_control or opts.autoCycle() or opts.hardcut != .off;
    var replies: Replies = .{};
    var control: Control = .{ .clock = .{ .speed = opts.speed }, .record_history = opts.live_control };
    defer control.deinit();
    const status_fd = if (opts.live_control) opts.status_fd else null;
    const in_flags = if (opts.live_control) try nonblock(posix.STDIN_FILENO) else 0;
    defer if (opts.live_control) {
        _ = posix.fcntl(posix.STDIN_FILENO, posix.F.SETFL, in_flags) catch {};
    };
    const status_flags = if (status_fd) |fd| try nonblock(fd) else 0;
    defer if (status_fd) |fd| {
        _ = posix.fcntl(fd, posix.F.SETFL, status_flags) catch {};
    };
    if (opts.live_control) status.replies = &replies;
    defer status.replies = null;
    const display = try wl.Display.connect(null);
    defer display.disconnect();
    const r = try gl.Egl.init(@ptrCast(display));
    defer r.deinit();
    const registry = try display.getRegistry();
    defer registry.destroy();
    var env: Registry = .{ .dismiss = opts.dismiss };
    defer env.deinit(r);
    registry.setListener(*Registry, Registry.listener, &env);
    if (display.roundtrip() != .SUCCESS or display.roundtrip() != .SUCCESS) return error.Roundtrip;
    if (env.shell == null or env.compositor == null) return error.NoLayerShell;
    var timer = try std.time.Timer.start();
    const period = std.time.ns_per_s / opts.fps;
    var deadline: ?u64 = null;
    while (true) {
        if (display.dispatchPending() != .SUCCESS or env.failed) return error.Dispatch;
        if (env.dismissed) return;
        const now = timer.read();
        const tick = deadline != null and now >= deadline.?;
        var active = false;
        var frame: ?AudioFrame = null;
        try env.reconcile(r, now);
        if (shared_control and opts.cycle_bars == null and control.canRotate(opts, library) and
            control.preset != null and control.next_switch != null and now >= control.next_switch.? and env.selection(opts).selected)
        {
            control.rotatePlaylist(opts, library, &env, r, now);
            try env.reconcile(r, timer.read());
        }
        var retry: ?u64 = null;
        var new_commit = false;
        for (env.outputs.items) |o| {
            if (o.closed or !o.ready or !o.matches(opts)) continue;
            if (o.surface == null) {
                if (o.retry_at > now) {
                    retry = @min(retry orelse o.retry_at, o.retry_at);
                    continue;
                }
                try o.open(&env, opts);
            }
            if (o.width == 0 or o.height == 0 or (o.pending != null and !o.dirty)) continue;
            // Don't let a covered output hold up the others.
            active = true;
            if (o.dirty or tick) {
                if (frame == null) {
                    frame = input.frame(opts.fps, now);
                    if (opts.cycle_bars) |bars| {
                        if (control.canRotate(opts, library) and control.preset != null and
                            env.selection(opts).selected and control.bar_tracker.update(input.last_clock, bars))
                        {
                            control.rotatePlaylist(opts, library, &env, r, now);
                        }
                    }
                    if (shared_control) control.hardcut(opts, library, &env, r, frame.?.energy, now);
                }
                // A beat-triggered switch above can quarantine this output
                // if rollback failed. Never draw its tentative preset.
                if (o.closed) continue;
                try o.render(r, opts, library, frame.?, now, control.clock.time(now), control.preset, control.deck_b);
                if (shared_control and control.preset == null) {
                    // Adopt the first drawable startup choice and its bytes,
                    // so later outputs get exactly the same source.
                    try control.adopt(&o.scene.?);
                    control.onsets.last_switch = now;
                    if (library.playlist) control.resetTimer(opts, now);
                }
                if (opts.status_fd != null and !o.committed) {
                    // EGL has swapped the buffer, unlike the empty commit in open().
                    o.surface.?.commit();
                    new_commit = true;
                    o.committed = true;
                }
            }
        }
        if (active and (tick or deadline == null)) deadline = now + period;
        if (new_commit) {
            if (display.roundtrip() != .SUCCESS or env.failed) return error.Roundtrip;
            if (env.dismissed) return;
            try env.reconcile(r, timer.read());
        }
        // Roundtrip dispatches registry and close events; never announce a
        // snapshot from before those events or from a withdrawn layer.
        const state = env.selection(opts);
        try status.update(state.selected, state.all_committed, input);
        try status.flush();
        if (opts.live_control and control.drainExpired(status.blocked(), timer.read())) break;
        if (new_commit) continue;
        var wake = if (active and deadline != null) @min(retry orelse deadline.?, deadline.?) else retry;
        if (control.drain_until) |until| wake = @min(wake orelse until, until);
        const timeout: i32 = if (wake) |when| @intCast(@max(1, (when -| timer.read() + 999999) / 1000000)) else -1;
        const immediate = opts.live_control and (control.buffered() or control.input_closed) and !status.blocked();
        // Once seen, hangup is sticky; polling that fd again would spin while
        // waiting for the status pipe. receive() reads it directly when able.
        const event = try wait(display, status, if (immediate) 0 else timeout, input, opts.live_control and !control.input_closed, control.buffered());
        if (event.stop) break;
        if (opts.live_control and try control.receive(&opts, library, &env, r, status, event, timer.read())) break;
    }
}

test "control EOF timeout bounds status stalls, not command execution time" {
    var control: Control = .{};
    const grace = Control.drain_grace;
    try std.testing.expect(!control.drainExpired(true, 0));
    try std.testing.expectEqual(@as(?u64, null), control.drain_until);
    control.input_closed = true;
    try std.testing.expect(!control.drainExpired(false, grace * 2));
    try std.testing.expect(!control.drainExpired(true, grace * 3));
    try std.testing.expect(!control.drainExpired(true, grace * 4 - 1));
    try std.testing.expect(!control.drainExpired(false, grace * 4));
    try std.testing.expect(!control.drainExpired(true, grace * 5));
    try std.testing.expect(control.drainExpired(true, grace * 6));
}

const Seat = struct {
    id: u32,
    proxy: *wl.Seat,
    env: *Registry,
    keyboard: ?*wl.Keyboard = null,
    pointer: ?*wl.Pointer = null,

    fn listen(_: *wl.Seat, event: wl.Seat.Event, self: *Seat) void {
        switch (event) {
            .capabilities => |cap| {
                if (cap.capabilities.keyboard and self.keyboard == null) {
                    self.keyboard = self.proxy.getKeyboard() catch {
                        self.env.failed = true;
                        return;
                    };
                    self.keyboard.?.setListener(*Seat, key, self);
                } else if (!cap.capabilities.keyboard) {
                    if (self.keyboard) |device| device.release();
                    self.keyboard = null;
                }
                if (cap.capabilities.pointer and self.pointer == null) {
                    self.pointer = self.proxy.getPointer() catch {
                        self.env.failed = true;
                        return;
                    };
                    self.pointer.?.setListener(*Seat, point, self);
                } else if (!cap.capabilities.pointer) {
                    if (self.pointer) |device| device.release();
                    self.pointer = null;
                }
            },
            else => {},
        }
    }

    fn key(_: *wl.Keyboard, event: wl.Keyboard.Event, self: *Seat) void {
        switch (event) {
            .keymap => |map| posix.close(map.fd),
            .key => |ev| if (ev.state == .pressed) {
                self.env.dismissed = true;
            },
            else => {},
        }
    }

    fn point(_: *wl.Pointer, event: wl.Pointer.Event, self: *Seat) void {
        switch (event) {
            .motion, .axis => self.env.dismissed = true,
            .button => |ev| if (ev.state == .pressed) {
                self.env.dismissed = true;
            },
            // Focus/enter alone is not user activity.
            else => {},
        }
    }

    fn deinit(self: *Seat) void {
        if (self.keyboard) |device| device.release();
        if (self.pointer) |device| device.release();
        self.proxy.release();
        alloc.destroy(self);
    }
};

test "status waits for each selected output and repeats only after output loss" {
    const pipe = try posix.pipe();
    defer posix.close(pipe[0]);
    defer posix.close(pipe[1]);
    var status: Status = .{ .fd = pipe[1], .signal = -1 };
    for (0..2) |_| {
        try status.update(false, true, null);
        try status.update(false, true, null);
        try status.update(true, false, null);
        try std.testing.expect(status.last == .waiting);
        try status.update(true, true, null);
        try status.update(true, true, null);
    }
    var buf: [128]u8 = undefined;
    const n = try posix.read(pipe[0], &buf);
    try std.testing.expectEqualStrings("WAITING_FOR_OUTPUT\nREADY\n" ** 2, buf[0..n]);
}

test "post-dispatch selection excludes removed outputs and gates closed layers" {
    var output: Output = .{ .id = 9, .proxy = undefined, .ready = true, .committed = true };
    var pending: Output = .{ .id = 10, .proxy = undefined };
    var storage = [_]*Output{ &output, &pending };
    var env: Registry = .{ .dismiss = false, .outputs = .{ .items = storage[0..1], .capacity = storage.len } };
    try std.testing.expectEqual(Registry.Selection{ .selected = true }, env.selection(.{}));
    env.outputs.items = &storage;
    try std.testing.expectEqual(Registry.Selection{ .selected = true, .all_committed = false }, env.selection(.{}));
    env.outputs.items = storage[0..1];
    output.closed = true;
    try std.testing.expectEqual(Registry.Selection{ .selected = true, .all_committed = false }, env.selection(.{}));
    // No Wayland resources are attached in this test. Reconcile must retain
    // the advertised record and reset only its layer generation.
    try env.reconcile(undefined, 1);
    try std.testing.expect(env.outputs.items[0] == &output and !output.closed and !output.committed);
    try std.testing.expectEqual(1 + Registry.reopen_delay, output.retry_at);
    output.removed = true;
    try std.testing.expectEqual(Registry.Selection{}, env.selection(.{}));
}

test "singleton mood playlist wakes to restore a manual override even without deck B" {
    const opts: Options = .{ .cycle_deck_b = true, .cycle_seconds = 5, .mood = .ambient };
    const library: pm.Library = .{ .playlist = true, .paths = &.{"a.milk"}, .deck_b = "b.milk" };
    var control: Control = .{};
    try std.testing.expect(control.canRotate(opts, library));
    try std.testing.expect(!control.canRotate(.{}, library));
    control.deck_b = .off;
    control.preset = .{ .playlist = .{ .index = 0 } };
    try std.testing.expect(!control.canRotate(opts, library));
    control.preset = .{ .mashup = "" };
    try std.testing.expect(control.canRotate(opts, library));
    try std.testing.expect(!control.canRotate(.{}, library));
}
