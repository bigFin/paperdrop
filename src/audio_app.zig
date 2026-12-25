// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const libc = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("locale.h");
    @cInclude("wctype.h");
});

pub const Capture = opaque {
    extern fn pd_audio_app_start(name: [*:0]const u8) ?*Capture;
    extern fn pd_audio_app_read(self: *Capture, pcm: [*]f32, frames: usize, streaming: *bool) usize;
    extern fn pd_audio_app_stop(self: *Capture) void;

    pub fn start(name: []const u8) !*Capture {
        if (!validName(name)) return error.InvalidAudioApp;
        var storage: [256]u8 = undefined;
        @memcpy(storage[0..name.len], name);
        storage[name.len] = 0;
        return pd_audio_app_start(storage[0..name.len :0]) orelse error.AudioAppWorker;
    }

    pub fn read(self: *Capture, pcm: []f32, streaming: *bool) []const f32 {
        return pcm[0 .. 2 * pd_audio_app_read(self, pcm.ptr, pcm.len / 2, streaming)];
    }

    pub fn stop(self: *Capture) void {
        pd_audio_app_stop(self);
    }
};

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 or std.mem.trim(u8, name, " ").len == 0) return false;
    const view = std.unicode.Utf8View.init(name) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    return true;
}

fn lower(locale: libc.locale_t, cp: u21) u32 {
    if (cp <= 0x7f) return std.ascii.toLower(@intCast(cp));
    return if (locale != null) libc.towlower_l(cp, locale) else cp;
}

fn rank(name: []const u8, candidate: []const u8) c_uint {
    if (std.ascii.eqlIgnoreCase(candidate, name)) return 2;
    for (candidate) |b| {
        if (b > 0x7f) break;
    } else return if (std.ascii.indexOfIgnoreCase(candidate, name) != null) 1 else 0;

    // Use a private locale for UTF-8 matching, never the renderer's locale.
    const locale = libc.newlocale(libc.LC_CTYPE_MASK, "C.UTF-8", null);
    defer if (locale != null) libc.freelocale(locale);
    var folded: [255]u32 = undefined;
    var size: usize = 0;
    var needle = (std.unicode.Utf8View.init(name) catch unreachable).iterator();
    while (needle.nextCodepoint()) |cp| {
        folded[size] = lower(locale, cp);
        size += 1;
    }
    var remaining = (std.unicode.Utf8View.init(candidate) catch return 0).iterator();
    while (remaining.i < candidate.len) {
        var probe = remaining;
        const matched = for (folded[0..size]) |wanted| {
            const cp = probe.nextCodepoint() orelse return 0;
            if (lower(locale, cp) != wanted) break false;
        } else true;
        if (matched) return if (remaining.i == 0 and probe.i == candidate.len) 2 else 1;
        _ = remaining.nextCodepoint();
    }
    return 0;
}

export fn pd_audio_app_match(name: [*:0]const u8, candidate: [*:0]const u8) c_uint {
    return rank(std.mem.span(name), std.mem.span(candidate));
}

export fn pd_audio_app_prefer(score: c_uint, serial: u64, best_score: c_uint, best_serial: u64) bool {
    return score != 0 and (score > best_score or (score == best_score and serial < best_serial));
}

test "PipeWire matching prefers exact names and ties by unsigned serial" {
    try std.testing.expectEqual(@as(c_uint, 2), pd_audio_app_match("MuSiC", "music"));
    try std.testing.expectEqual(@as(c_uint, 1), pd_audio_app_match("MuSiC", "My music player"));
    try std.testing.expectEqual(@as(c_uint, 0), pd_audio_app_match("MuSiC", "My player"));
    try std.testing.expect(pd_audio_app_prefer(2, 200, 1, 2));
    try std.testing.expect(pd_audio_app_prefer(2, 20, 2, std.math.maxInt(u64)));
    try std.testing.expect(!pd_audio_app_prefer(2, 100, 2, 20));
    try std.testing.expect(!pd_audio_app_prefer(0, 1, 0, 0));
    for ([_][]const u8{ "", " ", "a\n", "a\u{85}", "\xff", "a" ** 256 }) |bad| try std.testing.expect(!validName(bad));
    try std.testing.expect(validName("Audio Player 2"));
}

test "PipeWire matching folds UTF-8 when C.UTF-8 exists" {
    const locale = libc.newlocale(libc.LC_CTYPE_MASK, "C.UTF-8", null);
    if (locale != null) {
        defer libc.freelocale(locale);
        try std.testing.expectEqual(@as(c_uint, 2), pd_audio_app_match("Étage", "étage"));
        try std.testing.expectEqual(@as(c_uint, 1), pd_audio_app_match("Étage", "PD étage cinéma"));
    }
}
