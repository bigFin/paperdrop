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

const alloc = std.heap.c_allocator;
const eq = std.mem.eql;
pub const Status = struct {
    const Event = enum { waiting, ready };
    fd: ?i32,
    signal: i32,
    last: ?Event = null,

    pub fn update(s: *Status, selected: bool, all_committed: bool, input: ?*Audio) !void {
        const fd = s.fd orelse return;
        if (selected and !all_committed) return;
        const next: Event = if (selected) .ready else .waiting;
        if (s.last == next) return;
        var line: []const u8 = if (selected) "READY\n" else "WAITING_FOR_OUTPUT\n";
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
    fn render(o: *Output, r: gl.Egl, opts: Options, library: pm.Library, frame: AudioFrame, now: u64) !void {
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
        if (o.scene == null) o.scene = try gl.Scene.init(opts, library);
        try o.scene.?.draw(size, frame, now);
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
fn wait(display: *wl.Display, signal: i32, timeout: i32, input: *Audio) !bool {
    if (!display.prepareRead()) return false;
    var prepared = true;
    defer if (prepared) display.cancelRead();
    const capture = input.pollfds();
    var fds = [_]posix.pollfd{
        .{ .fd = display.getFd(), .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = signal, .events = posix.POLL.IN, .revents = 0 },
        capture[0],
        capture[1],
    };
    switch (display.flush()) {
        .SUCCESS => {},
        .AGAIN => fds[0].events |= posix.POLL.OUT,
        else => return error.Flush,
    }
    _ = try posix.poll(&fds, input.limitWait(timeout));
    if (fds[1].revents != 0) return true;
    input.checkChild(fds[2].revents);
    if (fds[0].revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL) != 0) return error.Disconnected;
    if (fds[0].revents & posix.POLL.IN != 0) {
        prepared = false;
        if (display.readEvents() != .SUCCESS) return error.Dispatch;
    }
    return false;
}
pub fn run(opts: Options, library: pm.Library, input: *Audio, status: *Status) !void {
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
        var retry: ?u64 = null;
        var new_commit = false;
        for (env.outputs.items) |o| {
            if (!o.ready or !o.matches(opts)) continue;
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
                if (frame == null) frame = input.frame(opts.fps, now);
                try o.render(r, opts, library, frame.?, now);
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
        if (new_commit) continue;
        const wake = if (active and deadline != null) @min(retry orelse deadline.?, deadline.?) else retry;
        const timeout: i32 = if (wake) |when| @intCast(@max(1, (when -| timer.read() + 999999) / 1000000)) else -1;
        if (try wait(display, status.signal, timeout, input)) break;
    }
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
