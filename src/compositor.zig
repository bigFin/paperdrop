// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const Options = @import("cli.zig").Options;
const pm = @import("projectm.zig");
const effects = @import("effects.zig");
const AudioFrame = @import("audio.zig").Frame;
const c = @cImport({
    @cDefine("GL_GLEXT_PROTOTYPES", "1");
    @cInclude("GL/glcorearb.h");
    @cInclude("EGL/egl.h");
    @cInclude("EGL/eglext.h");
    @cInclude("png.h");
});

pub const Surface = c.EGLSurface;
pub const Size = struct {
    w: i32,
    h: i32,

    pub fn rgbaBytes(self: Size) usize {
        return @as(usize, @intCast(self.w)) * @as(usize, @intCast(self.h)) * 4;
    }
};

pub const Egl = struct {
    display: c.EGLDisplay,
    config: c.EGLConfig,
    context: c.EGLContext,

    pub fn init(native: ?*anyopaque) !Egl {
        if (native) |wayland| return initDisplay(c.eglGetPlatformDisplay(c.EGL_PLATFORM_WAYLAND_KHR, wayland, null), c.EGL_WINDOW_BIT);
        return initDisplay(c.eglGetPlatformDisplay(c.EGL_PLATFORM_SURFACELESS_MESA, null, null), c.EGL_PBUFFER_BIT) catch |err| switch (err) {
            error.OutOfMemory => err,
            else => initDevice() catch |device_err| if (device_err == error.NoEglDevice) err else device_err,
        };
    }

    fn initDevice() !Egl {
        const query: c.PFNEGLQUERYDEVICESEXTPROC = @ptrCast(c.eglGetProcAddress("eglQueryDevicesEXT"));
        const get_display: c.PFNEGLGETPLATFORMDISPLAYEXTPROC = @ptrCast(c.eglGetProcAddress("eglGetPlatformDisplayEXT"));
        if (query == null or get_display == null) return error.NoEglDevice;
        var count: c.EGLint = 0;
        if (query.?(0, null, &count) == 0 or count <= 0) return error.NoEglDevice;
        const alloc = std.heap.c_allocator;
        const devices = try alloc.alloc(c.EGLDeviceEXT, @intCast(count));
        defer alloc.free(devices);
        if (query.?(count, devices.ptr, &count) == 0) return error.NoEglDevice;
        for (devices[0..@intCast(count)]) |device| {
            const display = get_display.?(c.EGL_PLATFORM_DEVICE_EXT, device, null);
            const egl = initDisplay(display, c.EGL_PBUFFER_BIT) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            std.log.info("headless EGL: using EGL_PLATFORM_DEVICE_EXT", .{});
            return egl;
        }
        return error.NoEglDevice;
    }

    fn initDisplay(display: c.EGLDisplay, surface_type: c.EGLint) !Egl {
        if (display == null) return error.NoEglDisplay;
        if (c.eglInitialize(display, null, null) == 0) return error.EglInit;
        errdefer _ = c.eglTerminate(display);
        if (c.eglBindAPI(c.EGL_OPENGL_API) == 0) return error.NoOpenGL;
        const attrs = [_]i32{
            c.EGL_SURFACE_TYPE,    surface_type,
            c.EGL_RENDERABLE_TYPE, c.EGL_OPENGL_BIT,
            c.EGL_RED_SIZE,        8,
            c.EGL_GREEN_SIZE,      8,
            c.EGL_BLUE_SIZE,       8,
            c.EGL_ALPHA_SIZE,      8,
            c.EGL_SAMPLE_BUFFERS,  0,
            c.EGL_NONE,
        };
        var count: i32 = 0;
        if (c.eglChooseConfig(display, &attrs, null, 0, &count) == 0 or count == 0) return error.NoEglConfig;
        const configs = try std.heap.c_allocator.alloc(c.EGLConfig, @intCast(count));
        defer std.heap.c_allocator.free(configs);
        if (c.eglChooseConfig(display, &attrs, configs.ptr, count, &count) == 0) return error.NoEglConfig;
        var config: c.EGLConfig = null;
        // EGL size attributes are minimums; blits require the default buffer to be single-sampled.
        for (configs[0..@intCast(count)]) |cfg| {
            var samples: i32 = -1;
            if (c.eglGetConfigAttrib(display, cfg, c.EGL_SAMPLES, &samples) != 0 and samples == 0) {
                config = cfg;
                break;
            }
        }
        if (config == null) return error.NoEglConfig;
        const context = c.eglCreateContext(display, config, null, &[_]i32{
            c.EGL_CONTEXT_MAJOR_VERSION,       3,                                     c.EGL_CONTEXT_MINOR_VERSION, 3,
            c.EGL_CONTEXT_OPENGL_PROFILE_MASK, c.EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT, c.EGL_NONE,
        }) orelse return error.NoCoreContext;
        return .{ .display = display, .config = config, .context = context };
    }

    pub fn deinit(self: Egl) void {
        _ = c.eglMakeCurrent(self.display, null, null, null);
        _ = c.eglDestroyContext(self.display, self.context);
        _ = c.eglTerminate(self.display);
        _ = c.eglReleaseThread();
    }

    pub fn window(self: Egl, native: *anyopaque) !Surface {
        return c.eglCreatePlatformWindowSurface(self.display, self.config, native, null) orelse error.WindowSurface;
    }

    pub fn pbuffer(self: Egl, size: Size) !Surface {
        const surface = c.eglCreatePbufferSurface(self.display, self.config, &[_]i32{ c.EGL_WIDTH, size.w, c.EGL_HEIGHT, size.h, c.EGL_NONE }) orelse return error.Pbuffer;
        errdefer self.release(surface);
        var w: i32 = 0;
        var h: i32 = 0;
        if (c.eglQuerySurface(self.display, surface, c.EGL_WIDTH, &w) == 0 or c.eglQuerySurface(self.display, surface, c.EGL_HEIGHT, &h) == 0 or w != size.w or h != size.h) return error.PbufferSize;
        return surface;
    }

    pub fn current(self: Egl, surface: Surface) !void {
        if (c.eglMakeCurrent(self.display, surface, surface, self.context) == 0) return error.MakeCurrent;
    }

    pub fn cleanupCurrent(self: Egl, surface: Surface) bool {
        if (c.eglGetCurrentContext() == self.context) return true;
        self.current(surface) catch {
            // A withdrawn Wayland window may no longer be usable. If EGL
            // supports a surfaceless context, GL objects can still be deleted.
            return c.eglMakeCurrent(self.display, null, null, self.context) != 0;
        };
        return true;
    }

    pub fn uncap(self: Egl) void {
        // Wayland frame callbacks and the application's deadline pace presentation.
        _ = c.eglSwapInterval(self.display, 0);
    }

    pub fn swap(self: Egl, surface: Surface) !void {
        if (c.eglSwapBuffers(self.display, surface) == 0) return error.SwapBuffers;
    }

    pub fn release(self: Egl, surface: Surface) void {
        if (c.eglGetCurrentSurface(c.EGL_DRAW) == surface) _ = c.eglMakeCurrent(self.display, null, null, null);
        _ = c.eglDestroySurface(self.display, surface);
    }
};

const Target = struct {
    fbo: u32 = 0,
    tex: u32 = 0,

    fn resize(self: *Target, size: Size) !void {
        if (self.fbo == 0) c.glGenFramebuffers(1, &self.fbo);
        if (self.tex == 0) c.glGenTextures(1, &self.tex);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, self.tex);
        c.glBindBuffer(c.GL_PIXEL_UNPACK_BUFFER, 0);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, size.w, size.h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        c.glBindFramebuffer(c.GL_DRAW_FRAMEBUFFER, self.fbo);
        c.glFramebufferTexture2D(c.GL_DRAW_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, self.tex, 0);
        if (c.glCheckFramebufferStatus(c.GL_DRAW_FRAMEBUFFER) != c.GL_FRAMEBUFFER_COMPLETE) return error.IncompleteFramebuffer;
    }

    fn deinit(self: Target) void {
        if (self.fbo != 0) c.glDeleteFramebuffers(1, &self.fbo);
        if (self.tex != 0) c.glDeleteTextures(1, &self.tex);
    }

    fn capture(self: Target, deck: *pm.Deck, size: Size) !void {
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        state(size);
        c.glClearColor(0, 0, 0, 1);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        try deck.render();
        state(size);
        // 4.1.8 leaves its own read FBO bound. The final Deck image is in 0.
        c.glBindFramebuffer(c.GL_READ_FRAMEBUFFER, 0);
        c.glBindFramebuffer(c.GL_DRAW_FRAMEBUFFER, self.fbo);
        c.glBlitFramebuffer(0, 0, size.w, size.h, 0, 0, size.w, size.h, c.GL_COLOR_BUFFER_BIT, c.GL_NEAREST);
    }
};

fn state(size: Size) void {
    c.glUseProgram(0);
    c.glBindVertexArray(0);
    c.glActiveTexture(c.GL_TEXTURE0);
    c.glViewport(0, 0, size.w, size.h);
    for ([_]u32{ c.GL_SCISSOR_TEST, c.GL_DEPTH_TEST, c.GL_BLEND, c.GL_STENCIL_TEST, c.GL_CULL_FACE, c.GL_RASTERIZER_DISCARD, c.GL_FRAMEBUFFER_SRGB }) |flag| c.glDisable(flag);
    c.glColorMask(c.GL_TRUE, c.GL_TRUE, c.GL_TRUE, c.GL_TRUE);
    c.glPolygonMode(c.GL_FRONT_AND_BACK, c.GL_FILL);
}

fn attach(program: u32, kind: u32, source: [*:0]const u8) !void {
    const shader = c.glCreateShader(kind);
    if (shader == 0) return error.ShaderCreate;
    defer c.glDeleteShader(shader);
    c.glShaderSource(shader, 1, @ptrCast(&source), null);
    c.glCompileShader(shader);
    var ok: i32 = 0;
    c.glGetShaderiv(shader, c.GL_COMPILE_STATUS, &ok);
    if (ok == 0) {
        var log: [4096]u8 = undefined;
        var n: i32 = 0;
        c.glGetShaderInfoLog(shader, log.len, &n, &log);
        std.log.err("compositor shader: {s}", .{log[0..@intCast(n)]});
        return error.ShaderCompile;
    }
    c.glAttachShader(program, shader);
}

const Pipeline = struct {
    const uniforms = .{ "deckA", "deckB", "dual", "mode", "weight", "sectors", "aspect", "hue", "saturation", "brightness", "bloom", "mirror", "uAudioEnergy", "uTime", "pixelSize", "uVignette", "uChromatic", "uBeatClockWeight", "uBeatClockMix" };
    program: u32,
    vao: u32 = 0,
    loc: [uniforms.len]i32 = undefined,
    a: Target = .{},
    b: Target = .{},

    fn init() !Pipeline {
        const program = c.glCreateProgram();
        if (program == 0) return error.ProgramCreate;
        errdefer c.glDeleteProgram(program);
        try attach(program, c.GL_VERTEX_SHADER, @embedFile("compositor.vert.glsl"));
        try attach(program, c.GL_FRAGMENT_SHADER, @embedFile("compositor.frag.glsl"));
        c.glLinkProgram(program);
        var ok: i32 = 0;
        c.glGetProgramiv(program, c.GL_LINK_STATUS, &ok);
        if (ok == 0) {
            var log: [4096]u8 = undefined;
            var n: i32 = 0;
            c.glGetProgramInfoLog(program, log.len, &n, &log);
            std.log.err("compositor link: {s}", .{log[0..@intCast(n)]});
            return error.ShaderLink;
        }
        var self: Pipeline = .{ .program = program };
        inline for (uniforms, 0..) |name, i| self.loc[i] = c.glGetUniformLocation(program, name);
        c.glGenVertexArrays(1, &self.vao);
        return self;
    }

    fn deinit(self: Pipeline) void {
        self.b.deinit();
        self.a.deinit();
        c.glDeleteVertexArrays(1, &self.vao);
        c.glDeleteProgram(self.program);
    }

    fn draw(self: Pipeline, size: Size, dual: bool, fx: effects.Settings, audio: AudioFrame, time: f32) void {
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        state(size);
        c.glUseProgram(self.program);
        c.glBindVertexArray(self.vao);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, self.a.tex);
        c.glBindSampler(0, 0);
        c.glActiveTexture(c.GL_TEXTURE1);
        c.glBindTexture(c.GL_TEXTURE_2D, if (dual) self.b.tex else self.a.tex);
        c.glBindSampler(1, 0);
        c.glUniform1i(self.loc[0], 0);
        c.glUniform1i(self.loc[1], 1);
        c.glUniform1i(self.loc[2], @intFromBool(dual));
        c.glUniform1i(self.loc[3], @intFromEnum(fx.blend));
        c.glUniform1f(self.loc[4], fx.weight);
        c.glUniform1i(self.loc[5], fx.sectors);
        const w: f32 = @floatFromInt(size.w);
        const h: f32 = @floatFromInt(size.h);
        c.glUniform1f(self.loc[6], w / h);
        c.glUniform1f(self.loc[7], fx.hue);
        c.glUniform1f(self.loc[8], fx.saturation);
        c.glUniform1f(self.loc[9], fx.brightness);
        c.glUniform1f(self.loc[10], fx.bloom);
        c.glUniform1i(self.loc[11], @intFromEnum(fx.mirror));
        c.glUniform1f(self.loc[12], audio.energy);
        c.glUniform1f(self.loc[13], time);
        c.glUniform2f(self.loc[14], 1 / w, 1 / h);
        c.glUniform1f(self.loc[15], fx.vignette);
        c.glUniform1f(self.loc[16], fx.chromatic);
        c.glUniform1f(self.loc[17], audio.beat_clock_weight);
        c.glUniform1f(self.loc[18], audio.beat_clock_mix);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 3);
        c.glActiveTexture(c.GL_TEXTURE0);
    }
};

pub const PlaylistPreset = struct { index: usize, data: ?[:0]const u8 = null };
pub const Preset = union(enum) { playlist: PlaylistPreset, mashup: [:0]const u8, bundled: pm.PresetSource };
pub const DeckB = union(enum) { startup, off, bundled: pm.PresetSource };

pub const Scene = struct {
    const alloc = std.heap.c_allocator;

    a: *pm.Deck,
    b: ?*pm.Deck = null,
    pipeline: Pipeline,
    size: Size = .{ .w = 0, .h = 0 },
    next_preset: usize = 0,
    next_switch: u64 = 0,
    preset: ?Preset = null,
    // A scene owns a fallback snapshot until the controller adopts it or
    // commits a replacement. Other snapshots are borrowed from the controller.
    fallback_data: ?[:0]const u8 = null,
    deck_b: DeckB = .startup,
    opts: Options,
    library: pm.Library,

    // The caller must keep its EGL context current through init/draw/deinit.
    pub fn init(opts: Options, library: pm.Library) !Scene {
        const a = try pm.Deck.create("A", opts);
        errdefer a.deinit();
        const pipeline = try Pipeline.init();
        return .{ .a = a, .pipeline = pipeline, .opts = opts, .library = library };
    }

    pub fn deinit(self: Scene) void {
        if (self.fallback_data) |data| alloc.free(data);
        self.pipeline.deinit();
        if (self.b) |deck| deck.deinit();
        self.a.deinit();
    }

    pub fn setFx(self: *Scene, fx: effects.Settings, beat: f32) void {
        self.opts.fx = fx;
        if (self.opts.beat_sensitivity != beat) {
            self.a.setBeat(beat);
            if (self.b) |b| b.setBeat(beat);
            self.opts.beat_sensitivity = beat;
        }
    }

    pub fn setBlend(self: *Scene, mode: effects.Blend) void {
        self.opts.fx.blend = mode;
    }

    pub fn setSpeed(self: *Scene, speed: f32) void {
        if (self.opts.speed == speed) return;
        self.opts.speed = speed;
        self.a.setSpeed(self.opts.fps, speed, false);
        if (self.b) |deck| deck.setSpeed(self.opts.fps, speed, false);
    }

    // Loading and recording are separate so the caller can load every live
    // output before committing the new selection on any of them.
    pub fn loadPreset(self: *Scene, preset: Preset, smooth: bool) !void {
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        state(self.size);
        switch (preset) {
            .playlist => |entry| if (entry.data) |data|
                try self.a.loadData(self.library.paths[entry.index], data, smooth)
            else
                try self.a.loadPath(self.library.paths[entry.index], self.library.bundledDir(self.library.paths_kind), smooth),
            .mashup => |data| try self.a.loadData("mashup", data, smooth),
            .bundled => |preset_data| try self.a.loadData(preset_data.name, preset_data.data, smooth),
        }
    }

    pub fn commitPreset(self: *Scene, preset: Preset) void {
        if (self.fallback_data) |data| alloc.free(data);
        self.fallback_data = null;
        self.preset = preset;
    }

    fn activeB(self: *const Scene) ?*pm.Deck {
        return if (self.deck_b == .off or (self.deck_b == .startup and self.library.deck_b == null)) null else self.b;
    }

    pub fn loadDeckB(self: *Scene, selection: DeckB, smooth: bool) !void {
        if (selection == .off or (selection == .startup and self.library.deck_b == null)) {
            self.releaseB();
            return;
        }
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        state(self.size);
        const fresh = self.b == null;
        const transition = smooth and self.activeB() != null;
        const deck = self.b orelse try pm.Deck.create("B", self.opts);
        self.b = deck;
        errdefer if (fresh) self.releaseB();
        if (fresh) {
            try self.pipeline.b.resize(self.size);
            deck.resize(self.size.w, self.size.h);
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        }
        switch (selection) {
            .startup => if (self.library.deck_b_snapshot) |preset|
                try deck.loadData(preset.name, preset.data, transition)
            else
                try deck.loadPath(self.library.deck_b.?, self.library.bundledDir(self.library.deck_b_kind), transition),
            .bundled => |preset| try deck.loadData(preset.name, preset.data, transition),
            .off => unreachable,
        }
    }

    fn releaseB(self: *Scene) void {
        if (self.b) |deck| deck.deinit();
        self.b = null;
        self.pipeline.b.deinit();
        self.pipeline.b = .{};
    }

    fn cycle(self: *Scene, now: u64, startup: bool) !void {
        const paths = self.library.paths;
        if (startup) {
            if (self.library.deck_a_snapshot) |data| {
                const preset: Preset = .{ .bundled = data };
                try self.loadPreset(preset, false);
                self.preset = preset;
                return;
            }
            if (self.library.splice) |data| {
                try self.a.loadData("mashup", data, false);
                self.preset = .{ .mashup = data };
                return;
            }
        } else if (self.opts.live_control or self.opts.autoCycle() or (self.opts.hardcut != .off and self.library.playlist) or paths.len <= 1 or now < self.next_switch) return;
        self.next_switch = now +| @as(u64, @intFromFloat(self.opts.preset_duration * std.time.ns_per_s));
        for (0..paths.len) |_| {
            const index = self.next_preset;
            self.next_preset = (self.next_preset + 1) % paths.len;
            const data = if (self.opts.live_control or self.opts.autoCycle() or (self.opts.hardcut != .off and self.library.playlist)) self.library.readPlaylist(alloc, index) catch continue else null;
            const preset: Preset = .{ .playlist = .{ .index = index, .data = data } };
            self.loadPreset(preset, false) catch {
                if (data) |snapshot| alloc.free(snapshot);
                continue;
            };
            self.commitPreset(preset);
            self.fallback_data = data;
            return;
        }
        if (startup) return error.PresetSwitchFailed;
        std.log.warn("preset rotation: no preset could be loaded; retrying after the configured interval", .{});
    }

    pub fn draw(self: *Scene, size: Size, audio: AudioFrame, now: u64, initial: ?Preset) !void {
        try self.drawTimed(size, audio, now, @as(f32, @floatFromInt(now)) / std.time.ns_per_s, initial);
    }

    pub fn drawTimed(self: *Scene, size: Size, audio: AudioFrame, now: u64, time: f32, initial: ?Preset) !void {
        try self.drawVisual(size, audio, now, time * self.opts.speed, initial);
    }

    pub fn drawVisual(self: *Scene, size: Size, audio: AudioFrame, now: u64, time: f32, initial: ?Preset) !void {
        const first = self.size.w == 0;
        if (size.w != self.size.w or size.h != self.size.h) {
            try self.pipeline.a.resize(size);
            self.a.resize(size.w, size.h);
            if (self.b) |deck| {
                try self.pipeline.b.resize(size);
                deck.resize(size.w, size.h);
            }
            self.size = size;
        }
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        if (first) self.loadDeckB(self.deck_b, false) catch |err| {
            if (self.deck_b != .bundled) return err;
            // An override accepted without a renderable output may not compile.
            self.deck_b = .startup;
            try self.loadDeckB(.startup, false);
        };
        if (first and initial != null) {
            // A deferred switch may fail if its source disappeared or the
            // output cannot compile it. Use the startup source rather than blanking.
            if (self.loadPreset(initial.?, false)) |_| {
                self.preset = initial;
            } else |_| try self.cycle(now, true);
        } else try self.cycle(now, first);
        const b = self.activeB();
        self.a.feed(b, audio.pcm);
        try self.pipeline.a.capture(self.a, size);
        if (b) |deck| try self.pipeline.b.capture(deck, size);
        self.pipeline.draw(size, b != null, self.opts.fx, audio, time);
        const err = c.glGetError();
        if (err != c.GL_NO_ERROR) {
            std.log.err("OpenGL frame failed (0x{x})", .{err});
            return error.Draw;
        }
    }
};

pub fn readRgba(size: Size, pixels: []u8) !void {
    std.debug.assert(pixels.len == size.rgbaBytes());
    c.glBindFramebuffer(c.GL_READ_FRAMEBUFFER, 0);
    c.glBindBuffer(c.GL_PIXEL_PACK_BUFFER, 0);
    c.glPixelStorei(c.GL_PACK_ROW_LENGTH, 0);
    c.glPixelStorei(c.GL_PACK_SKIP_ROWS, 0);
    c.glPixelStorei(c.GL_PACK_SKIP_PIXELS, 0);
    c.glPixelStorei(c.GL_PACK_ALIGNMENT, 1);
    c.glReadPixels(0, 0, size.w, size.h, c.GL_RGBA, c.GL_UNSIGNED_BYTE, pixels.ptr);
    if (c.glGetError() != c.GL_NO_ERROR) return error.ReadPixels;
}

pub fn flipRgba(size: Size, pixels: []u8, row: []u8) void {
    const height: usize = @intCast(size.h);
    const stride = row.len;
    std.debug.assert(pixels.len == size.rgbaBytes() and stride == @as(usize, @intCast(size.w)) * 4);
    for (0..height / 2) |i| {
        const low = pixels[i * stride ..][0..stride];
        const high = pixels[(height - 1 - i) * stride ..][0..stride];
        @memcpy(row, low);
        @memcpy(low, high);
        @memcpy(high, row);
    }
}

pub fn exportPng(path: [:0]const u8, size: Size) !void {
    const alloc = std.heap.c_allocator;
    const pixels = try alloc.alloc(u8, size.rgbaBytes());
    defer alloc.free(pixels);
    try readRgba(size, pixels);
    var image = std.mem.zeroes(c.png_image);
    defer c.png_image_free(&image);
    image.version = c.PNG_IMAGE_VERSION;
    image.width = @intCast(size.w);
    image.height = @intCast(size.h);
    image.format = c.PNG_FORMAT_RGBA;
    if (c.png_image_write_to_file(&image, path.ptr, 0, pixels.ptr, -size.w * 4, null) == 0) {
        std.log.err("write '{s}': {s}", .{ path, std.mem.sliceTo(&image.message, 0) });
        return error.WritePng;
    }
}

test "RGBA readback flip swaps rows without moving pixels or the middle row" {
    var pixels = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    var row: [4]u8 = undefined;
    flipRgba(.{ .w = 1, .h = 3 }, &pixels, &row);
    try std.testing.expectEqualSlices(u8, &.{ 9, 10, 11, 12, 5, 6, 7, 8, 1, 2, 3, 4 }, &pixels);
}

test "embedded compositor fragment shader covers all 14 blend mode ordinals" {
    const shader = @embedFile("compositor.frag.glsl");
    try std.testing.expectEqual(@as(usize, 14), std.meta.fields(effects.Blend).len);
    inline for (1..std.meta.fields(effects.Blend).len) |ordinal| {
        const needle = std.fmt.comptimePrint("mode == {d}", .{ordinal});
        try std.testing.expect(std.mem.indexOf(u8, shader, needle) != null);
    }
}
