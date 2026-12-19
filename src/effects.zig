// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
pub const Blend = enum(i32) { mix, add, screen, multiply, difference, @"luma-key", wipe };
pub const Settings = struct {
    blend: Blend = .mix,
    weight: f32 = 0,
    sectors: i32 = 1,
    hue: f32 = 0,
    saturation: f32 = 1,
    brightness: f32 = 1,
};

// Reference math for the corresponding GLSL kernels; runtime tests exercise the shaders.
fn blendChannel(mode: Blend, a: f32, b: f32, weight: f32) f32 {
    const result = switch (mode) {
        .mix => b,
        .add => a + b,
        .screen => a + b - a * b,
        .multiply => a * b,
        .difference => @abs(a - b),
        .@"luma-key", .wipe => unreachable,
    };
    return std.math.clamp(a + weight * (result - a), 0, 1);
}

fn fold(uv: [2]f32, aspect: f32, sectors: i32) [2]f32 {
    if (sectors == 1) return uv;
    const x = (uv[0] - 0.5) * aspect;
    const y = uv[1] - 0.5;
    const r = @sqrt(x * x + y * y);
    if (r == 0) return uv;
    const wedge = 2 * std.math.pi / @as(f32, @floatFromInt(sectors));
    const theta = @mod(std.math.atan2(y, x), wedge);
    const angle = @min(theta, wedge - theta);
    return .{ 0.5 + r * @cos(angle) / aspect, 0.5 + r * @sin(angle) };
}

test "basic blend math uses weight zero as Deck A and preserves distinct operators" {
    const close = std.testing.expectApproxEqAbs;
    inline for (.{ Blend.mix, .add, .screen, .multiply, .difference }, .{ @as(f32, 0.6), 0.8, 0.68, 0.12, 0.4 }) |mode, expected| {
        try close(@as(f32, 0.2), blendChannel(mode, 0.2, 0.6, 0), 0.00001);
        try close(expected, blendChannel(mode, 0.2, 0.6, 1), 0.00001);
    }
}

test "kaleidoscope mirrors the same physical radius on a widescreen surface" {
    try std.testing.expectEqual([2]f32{ 0.3, 0.6 }, fold(.{ 0.3, 0.6 }, 2, 1));
    const a = fold(.{ 0.6, 0.6 }, 2, 4);
    const b = fold(.{ 0.6, 0.4 }, 2, 4);
    const c = fold(.{ 0.45, 0.7 }, 2, 4);
    for (a, b, c) |x, y, z| {
        try std.testing.expectApproxEqAbs(x, y, 0.00001);
        try std.testing.expectApproxEqAbs(x, z, 0.00001);
    }
}
