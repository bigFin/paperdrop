// SPDX-License-Identifier: GPL-3.0-only
//! Seekable RIFF/WAVE reader. Offsets and counts are in sample frames.
const std = @import("std");
pub const max_rate = 768000;
const Encoding = enum { pcm16, float32 };
const Format = struct { encoding: Encoding, channels: u16, rate: u32, stride: u16 };

pub const Wav = struct {
    file: std.fs.File,
    format: Format,
    data_offset: u64,
    samples: u64,

    pub fn open(path: []const u8) !Wav {
        const file: std.fs.File = .{ .handle = try std.posix.open(path, .{ .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) };
        errdefer file.close();
        return parse(file);
    }

    pub fn close(self: Wav) void {
        self.file.close();
    }

    pub fn sampleRate(self: Wav) u32 {
        return self.format.rate;
    }

    pub fn videoFrameCount(self: Wav, fps: u32) u64 {
        return (self.samples * fps + self.format.rate - 1) / self.format.rate;
    }

    /// Preserve stereo, duplicate mono, and pad past the end with silence.
    /// Return the peak across both channels, including impulses shorter than
    /// the visualization engine's analysis window.
    pub fn readStereo(self: Wav, start: u64, output: [][2]f32) !f32 {
        var bytes: [8192]u8 = undefined;
        const stride = self.format.stride;
        const count = @min(output.len, self.samples -| start);
        var done: usize = 0;
        var peak: f32 = 0;
        while (done < count) {
            const n = @min(count - done, bytes.len / stride);
            const raw = bytes[0 .. n * stride];
            try readExact(self.file, self.data_offset + (start + done) * stride, raw);
            for (output[done..][0..n], 0..) |*sample, i| {
                const frame = raw[i * stride ..][0..stride];
                const left = decode(self.format.encoding, frame);
                const right = if (self.format.channels == 1) left else decode(self.format.encoding, frame[stride / 2 ..]);
                sample.* = .{ left, right };
                peak = @max(peak, @abs(left), @abs(right));
            }
            done += n;
        }
        @memset(output[done..], .{ 0, 0 });
        return peak;
    }
};

fn readExact(file: std.fs.File, offset: u64, bytes: []u8) !void {
    if (try file.preadAll(bytes, offset) != bytes.len) return error.TruncatedWav;
}

fn parse(file: std.fs.File) !Wav {
    const stat = try file.stat();
    if (stat.kind != .file) return error.WavNotRegularFile;
    var header: [12]u8 = undefined;
    try readExact(file, 0, &header);
    if (!std.mem.eql(u8, header[0..4], "RIFF") or !std.mem.eql(u8, header[8..12], "WAVE")) return error.InvalidWav;
    const end = @as(u64, std.mem.readInt(u32, header[4..8], .little)) + 8;
    if (end < header.len or end > stat.size) return error.TruncatedWav;
    var offset: u64 = header.len;
    var format: ?Format = null;
    var data_offset: ?u64 = null;
    var data_size: u64 = 0;
    while (offset < end) {
        var chunk: [8]u8 = undefined;
        if (end - offset < chunk.len) return error.TruncatedWav;
        try readExact(file, offset, &chunk);
        const size = @as(u64, std.mem.readInt(u32, chunk[4..8], .little));
        const body = offset + chunk.len;
        const padded = size + size % 2;
        if (padded > end - body) return error.TruncatedWav;
        offset = body + padded;
        if (std.mem.eql(u8, chunk[0..4], "fmt ")) {
            if (format != null or size < 16) return error.InvalidWav;
            var fmt: [40]u8 = undefined;
            const bytes = fmt[0..@min(size, fmt.len)];
            try readExact(file, body, bytes);
            format = try parseFormat(bytes, size);
        } else if (std.mem.eql(u8, chunk[0..4], "data")) {
            if (data_offset != null) return error.InvalidWav;
            data_offset = body;
            data_size = size;
        }
    }
    const fmt = format orelse return error.InvalidWav;
    if (data_size == 0 or data_size % fmt.stride != 0) return error.InvalidWav;
    return .{ .file = file, .format = fmt, .data_offset = data_offset orelse return error.InvalidWav, .samples = data_size / fmt.stride };
}

fn parseFormat(fmt: []const u8, size: u64) !Format {
    var tag = std.mem.readInt(u16, fmt[0..2], .little);
    const channels = std.mem.readInt(u16, fmt[2..4], .little);
    const rate = std.mem.readInt(u32, fmt[4..8], .little);
    const byte_rate = std.mem.readInt(u32, fmt[8..12], .little);
    const stride = std.mem.readInt(u16, fmt[12..14], .little);
    const bits = std.mem.readInt(u16, fmt[14..16], .little);
    if (size != 16 and (size < 18 or 18 + @as(u64, std.mem.readInt(u16, fmt[16..18], .little)) > size)) return error.InvalidWav;
    if (tag == 0xfffe) {
        const guid_suffix = "\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71";
        if (size < 40 or std.mem.readInt(u16, fmt[16..18], .little) < 22 or
            std.mem.readInt(u16, fmt[18..20], .little) != bits or !std.mem.eql(u8, fmt[26..40], guid_suffix)) return error.UnsupportedWavFormat;
        tag = std.mem.readInt(u16, fmt[24..26], .little);
    }
    const encoding: Encoding = if (tag == 1 and bits == 16) .pcm16 else if (tag == 3 and bits == 32) .float32 else return error.UnsupportedWavFormat;
    if (channels < 1 or channels > 2 or rate == 0 or rate > max_rate) return error.UnsupportedWavFormat;
    if (stride != channels * (bits / 8) or byte_rate != rate * stride) return error.InvalidWav;
    return .{ .encoding = encoding, .channels = channels, .rate = rate, .stride = stride };
}

fn decode(encoding: Encoding, bytes: []const u8) f32 {
    return switch (encoding) {
        .pcm16 => @as(f32, @floatFromInt(std.mem.readInt(i16, bytes[0..2], .little))) / 32768,
        .float32 => blk: {
            const sample: f32 = @bitCast(std.mem.readInt(u32, bytes[0..4], .little));
            break :blk if (std.math.isFinite(sample)) std.math.clamp(sample, -1, 1) else 0;
        },
    };
}

const stereo = "RIFF\x34\x00\x00\x00WAVEJUNK\x03\x00\x00\x00odd\x00" ++
    "fmt \x10\x00\x00\x00\x01\x00\x02\x00\x80\xbb\x00\x00\x00\xee\x02\x00\x04\x00\x10\x00" ++
    "data\x04\x00\x00\x00\x00\x80\x00\x40";

fn fixture(dir: std.fs.Dir, bytes: []const u8) !std.fs.File {
    const file = try dir.createFile("audio.wav", .{ .read = true });
    errdefer file.close();
    try file.writeAll(bytes);
    return file;
}

test "WAV PCM16 stereo preserves independent channels and a one-sample peak" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try fixture(tmp.dir, stereo);
    defer file.close();
    const wav = try parse(file);
    try std.testing.expectEqual(48000, wav.sampleRate());
    try std.testing.expectEqual(1, wav.samples);
    try std.testing.expectEqual(1, wav.videoFrameCount(60));
    var samples: [800][2]f32 = undefined;
    try std.testing.expectEqual(1, try wav.readStereo(0, &samples));
    try std.testing.expectEqual([2]f32{ -1, 0.5 }, samples[0]);
    for (samples[1..]) |sample| try std.testing.expectEqual([2]f32{ 0, 0 }, sample);
    try std.testing.expectEqual(0, try wav.readStereo(1, &samples));
    try std.testing.expectEqual([2]f32{ 0, 0 }, samples[0]);
}

test "WAV float32 extensible mono duplicates channels and sanitizes non-finite values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try fixture(tmp.dir, "RIFF\x48\x00\x00\x00WAVE" ++
        "fmt \x28\x00\x00\x00\xfe\xff\x01\x00\x44\xac\x00\x00\x10\xb1\x02\x00\x04\x00\x20\x00" ++
        "\x16\x00\x20\x00\x04\x00\x00\x00\x03\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71" ++
        "data\x0c\x00\x00\x00\x00\x00\x00\x3f\x00\x00\xc0\x7f\x00\x00\x00\xc0");
    defer file.close();
    const wav = try parse(file);
    try std.testing.expectEqual(44100, wav.sampleRate());
    var samples: [3][2]f32 = undefined;
    try std.testing.expectEqual(1, try wav.readStereo(0, &samples));
    try std.testing.expectEqualSlices([2]f32, &.{ .{ 0.5, 0.5 }, .{ 0, 0 }, .{ -1, -1 } }, &samples);
}

test "WAV rejects truncated containers and chunks, wrong format and bad alignment" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try fixture(tmp.dir, stereo[0 .. stereo.len - 1]);
    defer file.close();
    try std.testing.expectError(error.TruncatedWav, parse(file));
    var bytes = stereo[0..stereo.len].*;
    bytes[32] = 7;
    try file.pwriteAll(&bytes, 0);
    try std.testing.expectError(error.UnsupportedWavFormat, parse(file));
    bytes[32] = 1;
    bytes[44] = 2;
    try file.pwriteAll(&bytes, 0);
    try std.testing.expectError(error.InvalidWav, parse(file));
    bytes[44] = 4;
    bytes[52] = 5;
    try file.pwriteAll(&bytes, 0);
    try std.testing.expectError(error.TruncatedWav, parse(file));
}
