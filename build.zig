// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");

const Scanner = @import("zig-wayland").Scanner;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The pinned Zig scanner cannot generate the new server error helpers
    // from Wayland 1.26's XML. This engine uses the older client protocol subset.
    const scanner = Scanner.create(b, .{ .wayland_xml = b.path("protocols/wayland.xml") });
    const wayland = b.createModule(.{ .root_source_file = scanner.result });

    scanner.addSystemProtocol("stable/xdg-shell/xdg-shell.xml");
    scanner.addSystemProtocol("staging/fractional-scale/fractional-scale-v1.xml");
    scanner.addSystemProtocol("stable/viewporter/viewporter.xml");
    scanner.addCustomProtocol(b.path("protocols/wlr-layer-shell-unstable-v1.xml"));
    scanner.generate("wl_compositor", 4);
    scanner.generate("wl_output", 4);
    scanner.generate("wl_seat", 5);
    scanner.generate("zwlr_layer_shell_v1", 1);
    scanner.generate("wp_fractional_scale_manager_v1", 1);
    scanner.generate("wp_viewporter", 1);

    const exe = b.addExecutable(.{
        .name = "paperdrop",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("wayland", wayland);
    // Use only PipeWire headers. The per-app capture worker loads the library
    // at runtime and no other audio/render path depends on it.
    const pw_cflags = b.run(&.{ "pkg-config", "--cflags", "libpipewire-0.3" });
    var pw_flags = std.mem.tokenizeAny(u8, pw_cflags, " \r\n\t");
    var flags: std.ArrayList([]const u8) = .empty;
    while (pw_flags.next()) |flag| {
        flags.append(b.allocator, flag) catch @panic("out of memory");
        // A header search path in DWARF or __FILE__ can retain the Nix dev
        // output and its runtime library even without any dynamic dependency.
        if (std.mem.startsWith(u8, flag, "-I/")) {
            flags.append(b.allocator, b.fmt("-ffile-prefix-map={s}=/usr/include", .{flag[2..]})) catch @panic("out of memory");
        }
    }
    exe.root_module.addCSourceFile(.{ .file = b.path("src/audio_app.c"), .flags = flags.items });
    exe.linkLibC();
    exe.linkSystemLibrary("wayland-client");
    exe.linkSystemLibrary("wayland-egl");
    exe.linkSystemLibrary("EGL");
    exe.linkSystemLibrary("GL");
    exe.linkSystemLibrary("png");
    exe.linkSystemLibrary("projectM-4");
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const exe_unit_tests = b.addTest(.{
        .name = "run unit tests",
        .root_module = exe.root_module,
    });
    const run_exe_unit_tests = b.addRunArtifact(exe_unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_unit_tests.step);
    test_step.dependOn(&exe.step);
    const presets = b.addTest(.{ .name = "starter preset tests", .root_module = b.createModule(.{
        .root_source_file = b.path("presets/tests.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    presets.root_module.addImport("mashup", b.createModule(.{ .root_source_file = b.path("src/mashup.zig") }));
    test_step.dependOn(&b.addRunArtifact(presets).step);
}
