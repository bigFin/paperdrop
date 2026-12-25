// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const posix = std.posix;
const socket = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("sys/time.h");
    @cInclude("time.h");
});

pub const default_port: u16 = 41920;
pub const max_packet: usize = 256;
pub const stale_ns: u64 = 2 * std.time.ns_per_s;
pub const fade_ns: u64 = 250 * std.time.ns_per_ms;

pub const Packet = struct {
    bpm: f64,
    beat: f64,
    quantum: f64,
    playing: bool,
    source_ts_ns: u64,
};

const Invalid = error{InvalidPacket};

pub fn parse(bytes: []const u8) Invalid!Packet {
    if (bytes.len == 0 or bytes.len > max_packet or !printable(bytes)) return error.InvalidPacket;
    const input = std.mem.trim(u8, bytes, " ");
    const packet = if (std.mem.startsWith(u8, input, "{")) try parseJson(input) else try parseText(input);
    if (!std.math.isFinite(packet.bpm) or packet.bpm < 20 or packet.bpm > 300 or
        !std.math.isFinite(packet.beat) or std.math.signbit(packet.beat) or
        !std.math.isFinite(packet.quantum) or packet.quantum < 1 or packet.quantum > 16) return error.InvalidPacket;
    return packet;
}

fn printable(bytes: []const u8) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var iter = view.iterator();
    while (iter.nextCodepoint()) |cp| {
        switch (cp) {
            0...31, 127...159, 0x2028, 0x2029 => return false,
            else => {},
        }
    }
    return true;
}

fn decimal(bytes: []const u8) Invalid!f64 {
    for (bytes) |c| switch (c) {
        '0'...'9', '.', '+', '-', 'e', 'E' => {},
        else => return error.InvalidPacket,
    };
    return std.fmt.parseFloat(f64, bytes) catch error.InvalidPacket;
}

fn timestamp(bytes: []const u8) Invalid!u64 {
    for (bytes) |c| if (!std.ascii.isDigit(c)) return error.InvalidPacket;
    return std.fmt.parseInt(u64, bytes, 10) catch error.InvalidPacket;
}

fn parseText(input: []const u8) Invalid!Packet {
    var tokens = std.mem.tokenizeScalar(u8, input, ' ');
    if (!std.mem.eql(u8, tokens.next() orelse return error.InvalidPacket, "PAPERBEAT/1")) return error.InvalidPacket;
    const bpm = try decimal(tokens.next() orelse return error.InvalidPacket);
    const beat = try decimal(tokens.next() orelse return error.InvalidPacket);
    const quantum = try decimal(tokens.next() orelse return error.InvalidPacket);
    const playing = tokens.next() orelse return error.InvalidPacket;
    if (playing.len != 1 or (playing[0] != '0' and playing[0] != '1')) return error.InvalidPacket;
    const ts = try timestamp(tokens.next() orelse return error.InvalidPacket);
    _ = tokens.next(); // Optional source name is diagnostic metadata only.
    if (tokens.next() != null) return error.InvalidPacket;
    return .{ .bpm = bpm, .beat = beat, .quantum = quantum, .playing = playing[0] == '1', .source_ts_ns = ts };
}

fn jsonNumber(scanner: *std.json.Scanner) Invalid![]const u8 {
    return switch (scanner.next() catch return error.InvalidPacket) {
        .number => |value| value,
        else => error.InvalidPacket,
    };
}

fn parseJson(input: []const u8) Invalid!Packet {
    // The scanner's single object and any decoded strings use only fixed
    // stack storage. No packet can allocate heap memory, even on errors.
    var scratch: [2 * max_packet]u8 = undefined;
    var storage = std.heap.FixedBufferAllocator.init(&scratch);
    const allocator = storage.allocator();
    var scanner = std.json.Scanner.initCompleteInput(allocator, input);
    defer scanner.deinit();
    if ((scanner.next() catch return error.InvalidPacket) != .object_begin) return error.InvalidPacket;
    const Key = enum { v, bpm, beat, quantum, playing, ts_ns, source };
    var seen = std.EnumSet(Key).initEmpty();
    var packet: Packet = undefined;
    while (true) {
        const key = switch (scanner.nextAllocMax(allocator, .alloc_if_needed, max_packet) catch return error.InvalidPacket) {
            .object_end => break,
            .string, .allocated_string => |name| std.meta.stringToEnum(Key, name) orelse return error.InvalidPacket,
            else => return error.InvalidPacket,
        };
        if (seen.contains(key)) return error.InvalidPacket;
        seen.insert(key);
        switch (key) {
            .v => if (!std.mem.eql(u8, try jsonNumber(&scanner), "1")) return error.InvalidPacket,
            .bpm => packet.bpm = try decimal(try jsonNumber(&scanner)),
            .beat => packet.beat = try decimal(try jsonNumber(&scanner)),
            .quantum => packet.quantum = try decimal(try jsonNumber(&scanner)),
            .playing => packet.playing = switch (scanner.next() catch return error.InvalidPacket) {
                .true => true,
                .false => false,
                else => return error.InvalidPacket,
            },
            .ts_ns => packet.source_ts_ns = try timestamp(try jsonNumber(&scanner)),
            .source => switch (scanner.nextAllocMax(allocator, .alloc_if_needed, max_packet) catch return error.InvalidPacket) {
                .string, .allocated_string => |name| if (!printable(name)) return error.InvalidPacket,
                else => return error.InvalidPacket,
            },
        }
    }
    if ((scanner.next() catch return error.InvalidPacket) != .end_of_document) return error.InvalidPacket;
    seen.insert(.source); // The only optional field.
    if (seen.count() != std.meta.fields(Key).len) return error.InvalidPacket;
    return packet;
}

pub const Sample = struct {
    locked: bool = false,
    playing: bool = false,
    weight: f32 = 0,
    bpm: f64 = 120,
    quantum: f64 = 4,
    beat_phase: f64 = 0,
    bar_phase: f64 = 0,
    bar_index: u64 = 0,
    beat_rate: f64 = 0,
    beat: f32 = 0,
    impact: f32 = 0,
    bar_accent: f32 = 0,
    energy: f32 = 0,
    crossfade: f32 = 0,
    seek_gen: u64 = 0,
};

pub const BarTracker = struct {
    last_bar: ?u64 = null,
    last_seek_gen: u64 = 0,
    bars_since_switch: u32 = 0,

    /// Rebase after a manual preset command so the next rendered frame
    /// establishes a fresh baseline without firing on an already-passed bar.
    pub fn rebase(self: *BarTracker) void {
        self.last_bar = null;
        self.bars_since_switch = 0;
    }

    /// Reset only the rollover counter after an automatic preset rotation.
    pub fn reset(self: *BarTracker) void {
        self.bars_since_switch = 0;
    }

    pub fn update(self: *BarTracker, sample: Sample, cycle_bars: u32) bool {
        if (!sample.locked or !sample.playing or cycle_bars == 0) {
            self.last_bar = null;
            return false;
        }
        const prev = self.last_bar;
        self.last_bar = sample.bar_index;
        if (prev == null or self.last_seek_gen != sample.seek_gen) {
            self.last_seek_gen = sample.seek_gen;
            return false;
        }
        if (sample.bar_index <= prev.?) return false;
        const crossed = sample.bar_index - prev.?;
        const total = @as(u64, self.bars_since_switch) + crossed;
        if (total >= cycle_bars) {
            self.bars_since_switch = 0;
            return true;
        }
        self.bars_since_switch = @intCast(total);
        return false;
    }
};

fn floorBars(unwrapped_bar: f64, quantum: f64) u64 {
    const bars = @floor(unwrapped_bar / quantum);
    if (!std.math.isFinite(bars) or bars < 0) return 0;
    return @intFromFloat(@min(bars, @as(f64, 1 << 52)));
}

pub const Oscillator = struct {
    anchor: ?Anchor = null,
    seek_gen: u64 = 0,

    const Anchor = struct {
        beat: f64,
        start_bar_phase: f64,
        base_bars: u64 = 0,
        bpm: f64,
        quantum: f64,
        playing: bool,
        rx_ns: u64,
        correction: f64 = 0,
        slew_seconds: f64 = 1,

        fn advance(self: Anchor, now_ns: u64) f64 {
            if (!self.playing) return 0;
            const elapsed = @as(f64, @floatFromInt(now_ns -| self.rx_ns)) / std.time.ns_per_s;
            return elapsed * (self.bpm / 60) + self.correction * @min(1, elapsed / self.slew_seconds);
        }

        fn rate(self: Anchor, now_ns: u64) f64 {
            if (!self.playing) return 0;
            const elapsed = @as(f64, @floatFromInt(now_ns -| self.rx_ns)) / std.time.ns_per_s;
            const nominal = self.bpm / 60;
            return if (elapsed < self.slew_seconds) nominal + self.correction / self.slew_seconds else nominal;
        }
    };

    pub fn receive(self: *Oscillator, packet: Packet, rx_ns: u64) void {
        const packet_q = @max(1.0, packet.quantum);
        var next: Anchor = .{
            .beat = packet.beat,
            .start_bar_phase = @mod(packet.beat, packet_q),
            .bpm = packet.bpm,
            .quantum = packet.quantum,
            .playing = packet.playing,
            .rx_ns = rx_ns,
        };
        var slewed = false;
        if (self.anchor) |prior| {
            if (prior.playing and next.playing and rx_ns -| prior.rx_ns < stale_ns) {
                const predicted = prior.beat + prior.advance(rx_ns);
                const difference = packet.beat - predicted;
                if (@abs(difference) <= 0.5 and prior.quantum == next.quantum) {
                    const q = @max(1.0, prior.quantum);
                    const prior_unwrapped = prior.start_bar_phase + prior.advance(rx_ns);
                    next.beat = predicted;
                    next.start_bar_phase = @mod(prior_unwrapped, q);
                    next.base_bars = prior.base_bars +% floorBars(prior_unwrapped, q);
                    next.correction = difference;
                    // Spread jitter over at least 250 ms and never subtract
                    // more than half the nominal rate, even at 20 BPM.
                    next.slew_seconds = @max(0.25, @abs(difference) / (next.bpm / 120));
                    slewed = true;
                }
            }
        }
        if (!slewed) self.seek_gen +%= 1;
        self.anchor = next;
    }

    pub fn sample(self: Oscillator, now_ns: u64) Sample {
        const anchor = self.anchor orelse return .{};
        const age = now_ns -| anchor.rx_ns;
        if (age >= stale_ns + fade_ns) return .{};
        const weight = 1 - @as(f32, @floatFromInt(age -| stale_ns)) / fade_ns;
        var out: Sample = .{
            .locked = age < stale_ns,
            .playing = anchor.playing,
            .weight = weight,
            .bpm = anchor.bpm,
            .quantum = anchor.quantum,
            .seek_gen = self.seek_gen,
        };
        if (!anchor.playing) return out;

        const delta = anchor.advance(now_ns);
        const q = @max(1.0, anchor.quantum);
        const unwrapped_bar = anchor.start_bar_phase + delta;
        // Reduce the anchor first so even a large finite beat position can
        // advance a fractional phase without losing it to f64 rounding.
        const beat_phase = @mod(@mod(anchor.beat, 1) + delta, 1);
        const bar_phase = @mod(unwrapped_bar, q);
        const phase_f: f32 = @floatCast(beat_phase);
        const bar_f: f32 = @floatCast(bar_phase);
        const beat = @exp(-phase_f * 28);
        const impact = @exp(-phase_f * 16);
        const accent = if (bar_f < 1) @exp(-bar_f * 16) else 0;
        out.beat_phase = beat_phase;
        out.bar_phase = bar_phase;
        out.bar_index = anchor.base_bars +% floorBars(unwrapped_bar, q);
        out.beat_rate = anchor.rate(now_ns);
        out.beat = beat;
        out.impact = impact;
        out.bar_accent = accent;
        out.energy = @max(0.5 * impact, 0.8 * accent);
        out.crossfade = @max(accent, 0.6 * impact);
        return out;
    }
};

pub fn synthSample(beat_phase: f64, bar_phase: f64, bpm: f64, weight: f32) [2]f32 {
    if (weight <= 0) return .{ 0, 0 };
    const tau: f32 = 2 * std.math.pi;
    const t: f32 = @floatCast(beat_phase * (60.0 / bpm));
    const is_downbeat = bar_phase < 1.0;
    const gain: f32 = weight * (if (is_downbeat) @as(f32, 1.0) else @as(f32, 0.78));
    // Phase-locked low-end kick sweep + sub body + subtle stereo downbeat punch.
    const kick = 0.64 * @exp(-t * 16.0) * @sin(tau * (50.0 * t + 2.2 * (1.0 - @exp(-t * 40.0))));
    const sub = 0.22 * @exp(-t * 4.0) * @sin(tau * 40.0 * t);
    const punch = if (is_downbeat) 0.09 * @exp(-t * 75.0) * @sin(tau * 180.0 * t) else 0.0;
    return .{
        std.math.clamp(gain * (kick + sub + punch), -1.0, 1.0),
        std.math.clamp(gain * (kick + sub - 0.7 * punch), -1.0, 1.0),
    };
}

/// Fills or blends interleaved stereo PCM with phase-locked low-end kick bursts.
pub fn synthesize(pcm: []f32, clock: Sample, sample_rate: u32, blend: bool) void {
    const frames = pcm.len / 2;
    if (frames == 0) return;
    if (!clock.playing or clock.weight <= 0) {
        if (!blend) @memset(pcm[0 .. frames * 2], 0);
        return;
    }
    const step = clock.beat_rate / @as(f64, @floatFromInt(sample_rate));
    const live_scale: f32 = 1.0 - 0.25 * clock.weight;
    var beat_phase = clock.beat_phase;
    var bar_phase = clock.bar_phase;
    for (0..frames) |i| {
        const kick = synthSample(beat_phase, bar_phase, clock.bpm, clock.weight);
        if (blend) {
            pcm[2 * i] = std.math.clamp(pcm[2 * i] * live_scale + kick[0] * 0.55, -1.0, 1.0);
            pcm[2 * i + 1] = std.math.clamp(pcm[2 * i + 1] * live_scale + kick[1] * 0.55, -1.0, 1.0);
        } else {
            pcm[2 * i] = kick[0];
            pcm[2 * i + 1] = kick[1];
        }
        beat_phase = @mod(beat_phase + step, 1.0);
        bar_phase = @mod(bar_phase + step, clock.quantum);
    }
}

pub const Receiver = struct {
    fd: posix.socket_t,
    clocks: Clocks,
    oscillator: Oscillator = .{},

    // Linux has nanosecond timestamps; BSD/Darwin also support kernel
    // receive timestamps via SO_TIMESTAMP (microsecond precision).
    const timestamp_ns = @hasDecl(socket, "SO_TIMESTAMPNS");
    const Timestamp = if (timestamp_ns) socket.struct_timespec else socket.struct_timeval;
    const timestamp_option = if (timestamp_ns) socket.SO_TIMESTAMPNS else socket.SO_TIMESTAMP;
    const timestamp_type = if (timestamp_ns) socket.SCM_TIMESTAMPNS else socket.SCM_TIMESTAMP;
    const timestamp_offset = socket.CMSG_LEN(0);
    const control_size = socket.CMSG_SPACE(@sizeOf(Timestamp));

    pub fn init(port: u16) !Receiver {
        const fd = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
        errdefer posix.close(fd);
        try posix.setsockopt(fd, socket.SOL_SOCKET, timestamp_option, std.mem.asBytes(&@as(c_int, 1)));
        const clocks = try Clocks.read();
        const loopback = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port);
        try posix.bind(fd, &loopback.any, loopback.getOsSockLen());
        return .{ .fd = fd, .clocks = clocks };
    }

    pub fn deinit(self: Receiver) void {
        posix.close(self.fd);
    }

    pub fn drain(self: *Receiver) !void {
        const before = try Clocks.read();
        // Only the latest valid packet matters. Empty the receive queue so a
        // burst doesn't carry old transport positions into later frames, while
        // remembering any valid stop so a coalesced stop/restart snaps.
        var bytes: [max_packet + 1]u8 = undefined;
        var newest: ?struct { packet: Packet, timestamp: i128 } = null;
        var saw_stop = false;
        while (true) {
            var control: [control_size]u8 align(@alignOf(socket.struct_cmsghdr)) = undefined;
            var iov = [1]posix.iovec{.{ .base = &bytes, .len = bytes.len }};
            var msg: posix.msghdr = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = iov.len,
                .control = &control,
                .controllen = control.len,
                .flags = 0,
            };
            const rc = std.c.recvmsg(self.fd, &msg, 0);
            switch (posix.errno(rc)) {
                .SUCCESS => {},
                .AGAIN => break,
                .INTR => continue,
                else => |err| return posix.unexpectedErrno(err),
            }
            if (rc > max_packet or msg.flags & (posix.MSG.TRUNC | posix.MSG.CTRUNC) != 0 or
                msg.controllen < timestamp_offset + @sizeOf(Timestamp)) continue;
            // Timestamping is the only ancillary-data option on this socket.
            const header: *const socket.struct_cmsghdr = @ptrCast(&control);
            if (header.cmsg_level != socket.SOL_SOCKET or header.cmsg_type != timestamp_type or
                header.cmsg_len != timestamp_offset + @sizeOf(Timestamp)) continue;
            const ts = std.mem.bytesToValue(Timestamp, control[timestamp_offset..][0..@sizeOf(Timestamp)]);
            const subsecond = if (timestamp_ns) @as(i128, ts.tv_nsec) else @as(i128, ts.tv_usec) * std.time.ns_per_us;
            if (ts.tv_sec < 0 or subsecond < 0 or subsecond >= std.time.ns_per_s) continue;
            const packet = parse(bytes[0..@intCast(rc)]) catch continue;
            if (!packet.playing) saw_stop = true;
            newest = .{ .packet = packet, .timestamp = @as(i128, ts.tv_sec) * std.time.ns_per_s + subsecond };
        }

        const after = try Clocks.read();
        const coherent = self.clocks.agrees(before) and before.agrees(after);
        self.clocks = after;
        // Kernel timestamps use realtime, while oscillator expiry uses boottime
        // (monotonic fallback on non-Linux). A clock step invalidates both any
        // prior anchor and pending timestamps unconditionally, even on empty
        // batches, until a fresh tick arrives under the new clock relation.
        if (!coherent) {
            self.oscillator.anchor = null;
            return;
        }
        if (newest) |received| {
            const age = after.realtime - received.timestamp;
            if (age < 0 or age >= stale_ns or age > after.boottime) return;
            if (saw_stop) self.oscillator.anchor = null;
            self.oscillator.receive(received.packet, after.boottime - @as(u64, @intCast(age)));
        }
    }

    pub fn sampleNow(self: *Receiver) !Sample {
        try self.drain();
        return self.oscillator.sample(try boottimeNs());
    }
};

const Clocks = struct {
    realtime: i128,
    boottime: u64,

    fn read() !Clocks {
        const start = try boottimeNs();
        const wall = try posix.clock_gettime(.REALTIME);
        const end = try boottimeNs();
        return .{
            .realtime = @as(i128, wall.sec) * std.time.ns_per_s + wall.nsec,
            .boottime = start + (end - start) / 2,
        };
    }

    fn agrees(a: Clocks, b: Clocks) bool {
        return @abs((a.realtime - a.boottime) - (b.realtime - b.boottime)) <= 5 * std.time.ns_per_ms;
    }
};

const expiry_clock: posix.CLOCK = if (@hasField(posix.CLOCK, "BOOTTIME")) .BOOTTIME else .MONOTONIC;

fn boottimeNs() !u64 {
    const ts = try posix.clock_gettime(expiry_clock);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

const testing = std.testing;
const ms = std.time.ns_per_ms;
const downbeat: Packet = .{ .bpm = 120, .beat = 64, .quantum = 4, .playing = true, .source_ts_ns = 0 };

test "PAPERBEAT/1 text and JSON agree on fields and accept optional UTF-8 names" {
    const expected: Packet = .{ .bpm = 124, .beat = 64.5, .quantum = 4, .playing = true, .source_ts_ns = 18492038412000 };
    for ([_][]const u8{
        "PAPERBEAT/1 124.000 64.500 4.000 1 18492038412000",
        "PAPERBEAT/1 124 64.5 4 1 18492038412000 artère",
        \\{"v":1,"bpm":124.0,"beat":64.5,"quantum":4.0,"playing":true,"ts_ns":18492038412000,"source":"art\u00e8re"}
        ,
        \\{"ts_ns":18492038412000,"playing":true,"beat":64.5,"quantum":4,"bpm":1.24e2,"v":1}
        ,
    }) |bytes| try testing.expectEqual(expected, try parse(bytes));
    const stopped = try parse("PAPERBEAT/1 20 0 16 0 18446744073709551615");
    try testing.expect(!stopped.playing and stopped.source_ts_ns == std.math.maxInt(u64));
    try testing.expect(!(try parse("{\"v\":1,\"bpm\":300,\"beat\":0,\"quantum\":1,\"playing\":false,\"ts_ns\":0}")).playing);
    const prefix = "PAPERBEAT/1 300 0 1 1 0 ";
    try testing.expectEqual(@as(f64, 300), (try parse(prefix ++ "a" ** (max_packet - prefix.len))).bpm);
}

test "PAPERBEAT/1 rejects malformed text, non-finite fields, bad UTF-8, controls and oversize" {
    for ([_][]const u8{
        "",                                              " ",                             "PAPERBEAT/2 120 0 4 1 0",                    "PAPERBEAT/1 120 0 4 1",            "PAPERBEAT/1 120 0 4 1 0 a b",
        "PAPERBEAT/1 NaN 0 4 1 0",                       "PAPERBEAT/1 120 Inf 4 1 0",     "PAPERBEAT/1 120 0 -inf 1 0",                 "PAPERBEAT/1 120 1e500 4 1 0",      "PAPERBEAT/1 19.99 0 4 1 0",
        "PAPERBEAT/1 300.01 0 4 1 0",                    "PAPERBEAT/1 120 -1e-500 4 1 0", "PAPERBEAT/1 120 0 0.99 1 0",                 "PAPERBEAT/1 120 0 16.01 1 0",      "PAPERBEAT/1 120 0 4 2 0",
        "PAPERBEAT/1 120 0 4 true 0",                    "PAPERBEAT/1 120 0 4 1 -1",      "PAPERBEAT/1 120 0 4 1 18446744073709551616", "PAPERBEAT/1 120 0 4 1 1_0",        "PAPERBEAT/1 120 0 4 1 0\n",
        "PAPERBEAT/1\t120 0 4 1 0",                      "PAPERBEAT/1 120 0 4 1 0 x\x00", "PAPERBEAT/1 120 0 4 1 0 \xff",               "PAPERBEAT/1 120 0 4 1 0 \u{0085}", "PAPERBEAT/1 120 0 4 1 0 \u{2028}",
        "PAPERBEAT/1 120 0 4 1 0 " ++ "s" ** max_packet,
    }) |bad| try testing.expectError(error.InvalidPacket, parse(bad));
}

test "PAPERBEAT/1 rejects invalid JSON structure, version, types, bounds and escaped controls" {
    for ([_][]const u8{
        "{}", "{", "[]", "{\"v\":1}",
        \\{"v":2,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":1,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":"0"}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0.5}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0,"source":"a\u0000"}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0,"source":"a\u0080"}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0,"source":{}}
        ,
        \\{"v":1,"bpm":120,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0} {}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0,}
        ,
        \\{"v":1,"bpm":1e999,"beat":0,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":NaN,"beat":0,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":-1,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":20,"playing":true,"ts_ns":0}
        ,
    }) |bad| try testing.expectError(error.InvalidPacket, parse(bad));
}

test "interpolates crisp beat envelopes at 60, 120, and 240 fps and marks only downbeats" {
    var clock: Oscillator = .{};
    clock.receive(downbeat, 0);
    for ([_]u64{ 60, 120, 240 }) |fps| {
        for (0..fps) |i| {
            const ns = i * std.time.ns_per_s / fps;
            const phase: f32 = @floatCast(@mod(@as(f64, @floatFromInt(ns)) / std.time.ns_per_s * 2, 1));
            const s = clock.sample(ns);
            try testing.expectApproxEqAbs(@exp(-phase * 28), s.beat, 0.00001);
            try testing.expectApproxEqAbs(@exp(-phase * 16), s.impact, 0.00001);
            try testing.expect(s.locked and s.playing and s.weight == 1);
        }
    }
    try testing.expectEqual(@as(f32, 1), clock.sample(0).bar_accent);
    try testing.expectEqual(@as(f32, 1), clock.sample(0).crossfade);
    try testing.expectEqual(@as(f32, 0), clock.sample(500 * ms).bar_accent);
    try testing.expectApproxEqAbs(@as(f32, 0.6), clock.sample(500 * ms).crossfade, 0.00001);
    var triple = downbeat;
    triple.beat = 66;
    triple.quantum = 3;
    clock.receive(triple, 500 * ms);
    try testing.expectEqual(@as(f32, 1), clock.sample(500 * ms).bar_accent);
    try testing.expectEqual(@as(f32, 0), clock.sample(1000 * ms).bar_accent);
    triple.beat = 1e308;
    clock.receive(triple, 1000 * ms);
    try testing.expect(clock.sample(1010 * ms).beat < 0.6);
}

test "small phase errors slew without a discontinuity but a seek or restart snaps" {
    var clock: Oscillator = .{};
    clock.receive(downbeat, 0);
    var packet = downbeat;
    packet.beat = 65.2;
    const tick = 500 * ms;
    try testing.expectEqual(@as(f32, 1), clock.sample(tick).beat);
    clock.receive(packet, tick);
    try testing.expectEqual(@as(f32, 1), clock.sample(tick).beat);
    try testing.expectApproxEqAbs(@exp(@as(f32, -0.35 * 28)), clock.sample(tick + 125 * ms).beat, 0.000001);
    try testing.expectApproxEqAbs(@exp(@as(f32, -0.7 * 28)), clock.sample(tick + 250 * ms).beat, 0.000001);
    packet.beat = 16;
    clock.receive(packet, tick + 300 * ms);
    try testing.expectEqual(@as(f32, 1), clock.sample(tick + 300 * ms).bar_accent);
    packet.playing = false;
    clock.receive(packet, tick + 350 * ms);
    const paused = clock.sample(tick + 375 * ms);
    try testing.expect(paused.locked and !paused.playing and paused.beat == 0 and paused.crossfade == 0);
    packet.playing = true;
    clock.receive(packet, tick + 400 * ms);
    try testing.expectEqual(@as(f32, 1), clock.sample(tick + 400 * ms).bar_accent);

    clock = .{};
    packet.bpm = 20;
    packet.beat = 10;
    clock.receive(packet, 0);
    packet.beat = 9.75;
    clock.receive(packet, 500 * ms);
    try testing.expect(clock.anchor.?.advance(600 * ms) > 0);
    try testing.expect(clock.sample(600 * ms).beat_rate > 0);
}

test "clock fades smoothly after two seconds and synthesizes bounded phase-locked kick PCM" {
    var clock: Oscillator = .{};
    clock.receive(downbeat, 0);
    try testing.expect(clock.sample(stale_ns - 1).locked);
    try testing.expect(!clock.sample(stale_ns).locked);
    try testing.expectEqual(@as(f32, 1), clock.sample(stale_ns).weight);
    try testing.expectEqual(@as(f32, 0.5), clock.sample(stale_ns + fade_ns / 2).weight);
    try testing.expectEqual(@as(f32, 0), clock.sample(stale_ns + fade_ns).weight);

    // Phase-locked kick burst peaks near the downbeat, decays mid-beat, and
    // hits harder on bar downbeats than on inner beats.
    var downbeat_pcm: [1600]f32 = undefined;
    var beat2_pcm: [1600]f32 = undefined;
    var offbeat_pcm: [1600]f32 = undefined;
    synthesize(&downbeat_pcm, clock.sample(0), 48000, false);
    synthesize(&beat2_pcm, clock.sample(500 * ms), 48000, false);
    synthesize(&offbeat_pcm, clock.sample(250 * ms), 48000, false);

    var peak_down: f32 = 0;
    var peak_beat2: f32 = 0;
    var peak_off: f32 = 0;
    for (downbeat_pcm, beat2_pcm, offbeat_pcm) |d, b, o| {
        try testing.expect(@abs(d) <= 1 and @abs(b) <= 1 and @abs(o) <= 1);
        peak_down = @max(peak_down, @abs(d));
        peak_beat2 = @max(peak_beat2, @abs(b));
        peak_off = @max(peak_off, @abs(o));
    }
    try testing.expect(peak_down > 0.6 and peak_down > peak_beat2 and peak_beat2 > 0.45);
    try testing.expect(peak_off < 0.2);

    // Hybrid blend preserves boundedness and leaves live audio untouched once faded.
    var live = [_]f32{ 0.9, -0.9 } ** 400;
    synthesize(&live, clock.sample(0), 48000, true);
    for (live) |v| try testing.expect(@abs(v) <= 1);
    var untouched = [_]f32{ 0.4, -0.3 } ** 16;
    const expected = untouched;
    synthesize(&untouched, clock.sample(stale_ns + fade_ns), 48000, true);
    try testing.expectEqualSlices(f32, &expected, &untouched);
}

test "real nonblocking UDP receiver binds ephemeral IPv4 loopback and locks, expires, and relocks" {
    var receiver = try Receiver.init(0);
    defer receiver.deinit();
    var address: std.net.Address = undefined;
    var address_len: posix.socklen_t = @sizeOf(std.net.Address);
    try posix.getsockname(receiver.fd, &address.any, &address_len);
    const port = address.getPort();
    try testing.expect(port != 0);
    try testing.expectEqual(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port).in.sa.addr, address.in.sa.addr);
    try testing.expectError(error.AddressInUse, Receiver.init(port));
    const sender = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    defer posix.close(sender);
    try posix.connect(sender, &address.any, address_len);
    const text = "PAPERBEAT/1 120 64 4 1 987 artery";
    _ = try posix.send(sender, text ++ " " ** 280, 0);
    try waitForDatagram(receiver.fd);
    try testing.expectEqual(@as(f32, 0), (try receiver.sampleNow()).weight);
    _ = try posix.send(sender, text, 0);
    try waitForDatagram(receiver.fd);
    const locked = try receiver.sampleNow();
    try testing.expect(locked.locked and locked.playing and locked.weight == 1);
    const rx = receiver.oscillator.anchor.?.rx_ns;
    try testing.expectEqual(@as(f32, 1), receiver.oscillator.sample(rx + 500 * ms).beat);
    try testing.expect(receiver.oscillator.sample(rx + 125 * ms).beat < 0.001);
    _ = try posix.send(sender, "PAPERBEAT/1 nan 0 4 1 0", 0);
    try waitForDatagram(receiver.fd);
    try receiver.drain();
    try testing.expectEqual(rx, receiver.oscillator.anchor.?.rx_ns);
    try testing.expect(!receiver.oscillator.sample(rx + stale_ns).locked);
    std.Thread.sleep(stale_ns + fade_ns);
    try testing.expectEqual(@as(f32, 0), (try receiver.sampleNow()).weight);
    _ = try posix.send(sender, "{\"v\":1,\"bpm\":120,\"beat\":32,\"quantum\":4,\"playing\":true,\"ts_ns\":0}", 0);
    try waitForDatagram(receiver.fd);
    const relocked = try receiver.sampleNow();
    try testing.expect(relocked.locked and relocked.playing and relocked.weight == 1);
    const recovered = receiver.oscillator.anchor.?;
    try testing.expect(recovered.rx_ns >= rx and recovered.beat == 32);
}

fn waitForDatagram(fd: posix.socket_t) !void {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 1), try posix.poll(&fds, 1000));
    try testing.expect(fds[0].revents & posix.POLL.IN != 0);
}

test "UDP drains past 64 queued packets and cannot relock from a stalled receive queue" {
    var receiver = try Receiver.init(0);
    defer receiver.deinit();
    var address: std.net.Address = undefined;
    var address_len: posix.socklen_t = @sizeOf(std.net.Address);
    try posix.getsockname(receiver.fd, &address.any, &address_len);
    const sender = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    defer posix.close(sender);
    try posix.connect(sender, &address.any, address_len);

    const burst = 96;
    for (0..burst) |beat| {
        var buf: [64]u8 = undefined;
        const packet = try std.fmt.bufPrint(&buf, "PAPERBEAT/1 120 {d} 4 1 0", .{beat});
        _ = try posix.send(sender, packet, 0);
    }
    try waitForDatagram(receiver.fd);
    // Allow loopback delivery to finish before asserting which pending
    // packet was latest; readability alone proves only one queued packet.
    std.Thread.sleep(100 * ms);
    try testing.expect((try receiver.sampleNow()).locked);
    const rx = receiver.oscillator.anchor.?.rx_ns;
    try testing.expectEqual(@as(f64, burst - 1), receiver.oscillator.anchor.?.beat);

    for (0..burst) |_| _ = try posix.send(sender, "PAPERBEAT/1 120 64 4 1 18446744073709551615", 0);
    try waitForDatagram(receiver.fd);
    std.Thread.sleep(stale_ns + fade_ns + 25 * ms);
    try testing.expectEqual(@as(f32, 0), (try receiver.sampleNow()).weight);
    try testing.expectEqual(rx, receiver.oscillator.anchor.?.rx_ns);
    try testing.expect(!receiver.oscillator.sample(try boottimeNs()).locked);
    var fds = [_]posix.pollfd{.{ .fd = receiver.fd, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 0), try posix.poll(&fds, 0));

    _ = try posix.send(sender, "PAPERBEAT/1 120 256 4 1 0", 0);
    try waitForDatagram(receiver.fd);
    try testing.expect((try receiver.sampleNow()).locked);
    try testing.expectEqual(@as(f64, 256), receiver.oscillator.anchor.?.beat);
}

test "suspend over 2.25s and empty-batch clock discontinuity expire immediately until fresh tick" {
    if (@import("builtin").os.tag == .linux) try testing.expectEqual(posix.CLOCK.BOOTTIME, expiry_clock);
    var receiver = try Receiver.init(0);
    defer receiver.deinit();
    var address: std.net.Address = undefined;
    var address_len: posix.socklen_t = @sizeOf(std.net.Address);
    try posix.getsockname(receiver.fd, &address.any, &address_len);
    const sender = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    defer posix.close(sender);
    try posix.connect(sender, &address.any, address_len);

    // Lock initially on a valid packet.
    _ = try posix.send(sender, "PAPERBEAT/1 120 64 4 1 0 suspend-test", 0);
    try waitForDatagram(receiver.fd);
    const locked = try receiver.sampleNow();
    try testing.expect(locked.locked and locked.weight == 1);

    // Simulate a > 2.25s system suspend where CLOCK_BOOTTIME advances past stale_ns + fade_ns.
    const suspend_ns = stale_ns + fade_ns + 50 * ms;
    const rx_before = receiver.oscillator.anchor.?.rx_ns;
    const post_suspend = receiver.oscillator.sample(rx_before + suspend_ns);
    try testing.expect(!post_suspend.locked and post_suspend.weight == 0);
    receiver.oscillator.anchor.?.rx_ns = rx_before -| suspend_ns;
    const expired = try receiver.sampleNow();
    try testing.expect(!expired.locked and expired.weight == 0);

    // Relock with a fresh tick after resume.
    _ = try posix.send(sender, "PAPERBEAT/1 120 72 4 1 0 resume-test", 0);
    try waitForDatagram(receiver.fd);
    const relocked = try receiver.sampleNow();
    try testing.expect(relocked.locked and relocked.weight == 1);
    try testing.expectEqual(@as(f64, 72), receiver.oscillator.anchor.?.beat);

    // A wall-clock discontinuity must invalidate anchor unconditionally even with no queued packets.
    receiver.clocks.realtime += 10 * std.time.ns_per_s;
    const invalidated = try receiver.sampleNow();
    try testing.expect(!invalidated.locked and invalidated.weight == 0);
    try testing.expect(receiver.oscillator.anchor == null);

    // Subsequent fresh tick under the coherent clock relocks cleanly.
    _ = try posix.send(sender, "PAPERBEAT/1 124 80 4 1 0 post-step", 0);
    try waitForDatagram(receiver.fd);
    const recovered = try receiver.sampleNow();
    try testing.expect(recovered.locked and recovered.weight == 1);
    try testing.expectEqual(@as(f64, 80), receiver.oscillator.anchor.?.beat);
}

test "coalesced stop and restart in one UDP drain snaps instead of slewing within 0.5 beat" {
    var receiver = try Receiver.init(0);
    defer receiver.deinit();
    var address: std.net.Address = undefined;
    var address_len: posix.socklen_t = @sizeOf(std.net.Address);
    try posix.getsockname(receiver.fd, &address.any, &address_len);
    const sender = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    defer posix.close(sender);
    try posix.connect(sender, &address.any, address_len);

    // Lock at beat 64.0, 120 BPM.
    _ = try posix.send(sender, "PAPERBEAT/1 120 64.0 4 1 0 snap-test", 0);
    try waitForDatagram(receiver.fd);
    try testing.expect((try receiver.sampleNow()).locked);

    // Queue playing=0 followed by playing=1 within 0.5 beat (64.35) before draining.
    _ = try posix.send(sender, "PAPERBEAT/1 120 64.0 4 0 0 snap-test", 0);
    _ = try posix.send(sender, "PAPERBEAT/1 120 64.35 4 1 0 snap-test", 0);
    try waitForDatagram(receiver.fd);
    std.Thread.sleep(20 * ms);

    const snapped = try receiver.sampleNow();
    try testing.expect(snapped.locked and snapped.playing and snapped.weight == 1);
    const anchor = receiver.oscillator.anchor.?;
    try testing.expectEqual(@as(f64, 64.35), anchor.beat);
    try testing.expectEqual(@as(f64, 0), anchor.correction);
}

test "BarTracker counts locked bar crossings and ignores pauses, seeks, and stale drops" {
    var clock: Oscillator = .{};
    var tracker: BarTracker = .{};
    clock.receive(downbeat, 0); // 120 BPM, 4/4 => 2.0 s per bar.

    // Initial lock arms phase without triggering a switch.
    try testing.expect(!tracker.update(clock.sample(0), 2));
    try testing.expect(!tracker.update(clock.sample(1500 * ms), 2));
    // Smooth slew packet near the boundary does not bump seek_gen.
    var jitter = downbeat;
    jitter.beat = 67.85;
    clock.receive(jitter, 1800 * ms);
    try testing.expect(!tracker.update(clock.sample(1800 * ms), 2));
    // Crossing bar 1 (at ~2000 ms) increments count to 1 of 2.
    try testing.expect(!tracker.update(clock.sample(2200 * ms), 2));
    try testing.expectEqual(@as(u32, 1), tracker.bars_since_switch);

    // Seeking across a bar boundary bumps seek_gen and re-arms without switching.
    var seek = downbeat;
    seek.beat = 100.1;
    clock.receive(seek, 2300 * ms);
    try testing.expect(!tracker.update(clock.sample(2300 * ms), 2));
    try testing.expectEqual(@as(u32, 1), tracker.bars_since_switch);

    // Pause drops phase tracking without firing or erasing progress.
    var paused = seek;
    paused.playing = false;
    clock.receive(paused, 2400 * ms);
    try testing.expect(!tracker.update(clock.sample(2400 * ms), 2));
    try testing.expect(tracker.last_bar == null);

    // Resume and cross one real bar boundary to hit 2 of 2.
    var resumed = downbeat;
    resumed.beat = 107.8;
    clock.receive(resumed, 2500 * ms);
    try testing.expect(!tracker.update(clock.sample(2500 * ms), 2));
    try testing.expect(tracker.update(clock.sample(2700 * ms), 2));
    try testing.expectEqual(@as(u32, 0), tracker.bars_since_switch);

    // Stale clock never triggers.
    try testing.expect(!tracker.update(clock.sample(2500 * ms + stale_ns), 1));
    try testing.expect(tracker.last_bar == null);

    // Manual rebase clears both the counter and anchor so a switch arriving
    // between a pre-boundary sample and a post-boundary frame does not fire.
    var before_manual: Oscillator = .{};
    var manual_tracker: BarTracker = .{};
    before_manual.receive(downbeat, 0);
    try testing.expect(!manual_tracker.update(before_manual.sample(1500 * ms), 1));
    manual_tracker.rebase();
    try testing.expect(manual_tracker.last_bar == null);
    try testing.expectEqual(@as(u32, 0), manual_tracker.bars_since_switch);
    before_manual.receive(.{ .bpm = 120, .beat = 67, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 1500 * ms);
    try testing.expect(!manual_tracker.update(before_manual.sample(2100 * ms), 1));
    before_manual.receive(.{ .bpm = 120, .beat = 70, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 3000 * ms);
    try testing.expect(manual_tracker.update(before_manual.sample(4100 * ms), 1));
}

test "BarTracker catches bar boundaries at 1 fps (120 and 240 BPM), skipped frames, and multi-bar jumps" {
    // 120 BPM, 4/4 at 1 fps: bar_phase sequence is 0, 2, 0, 2, 0.
    var clock120: Oscillator = .{};
    var t120: BarTracker = .{};
    clock120.receive(downbeat, 0);
    try testing.expect(!t120.update(clock120.sample(0), 1));
    clock120.receive(.{ .bpm = 120, .beat = 66, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 1000 * ms);
    try testing.expect(!t120.update(clock120.sample(1000 * ms), 1));
    clock120.receive(.{ .bpm = 120, .beat = 68, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 2000 * ms);
    try testing.expect(t120.update(clock120.sample(2000 * ms), 1));
    clock120.receive(.{ .bpm = 120, .beat = 70, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 3000 * ms);
    try testing.expect(!t120.update(clock120.sample(3000 * ms), 1));
    clock120.receive(.{ .bpm = 120, .beat = 72, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 4000 * ms);
    try testing.expect(t120.update(clock120.sample(4000 * ms), 1));

    // 240 BPM, 4/4 at 1 fps: bar_phase sequence is 0, 0, 0 (one full bar per frame).
    var clock240: Oscillator = .{};
    var t240: BarTracker = .{};
    clock240.receive(.{ .bpm = 240, .beat = 0, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 0);
    try testing.expect(!t240.update(clock240.sample(0), 1));
    try testing.expect(t240.update(clock240.sample(1000 * ms), 1));
    clock240.receive(.{ .bpm = 240, .beat = 4, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 1000 * ms);
    try testing.expect(t240.update(clock240.sample(2000 * ms), 1));
    clock240.receive(.{ .bpm = 240, .beat = 8, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 2000 * ms);
    try testing.expect(t240.update(clock240.sample(3000 * ms), 1));

    // Skipped frames and multi-bar jumps accumulate crossings cleanly.
    var skip: Oscillator = .{};
    var tskip: BarTracker = .{};
    skip.receive(.{ .bpm = 240, .beat = 0, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 0);
    try testing.expect(!tskip.update(skip.sample(0), 4));
    // Keep the clock fresh across a 3-bar frame skip, then cross 1 more bar.
    skip.receive(.{ .bpm = 240, .beat = 6, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 1500 * ms);
    skip.receive(.{ .bpm = 240, .beat = 12, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 3000 * ms);
    try testing.expect(!tskip.update(skip.sample(3100 * ms), 4));
    try testing.expectEqual(@as(u32, 3), tskip.bars_since_switch);
    try testing.expect(tskip.update(skip.sample(4100 * ms), 4));
    try testing.expectEqual(@as(u32, 0), tskip.bars_since_switch);

    // Jumping >= cycle_bars in a single update fires once and keeps the new baseline.
    var tjump: BarTracker = .{};
    try testing.expect(!tjump.update(skip.sample(0), 2));
    skip.receive(.{ .bpm = 240, .beat = 0, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 4200 * ms);
    try testing.expect(!tjump.update(skip.sample(4200 * ms), 2));
    skip.receive(.{ .bpm = 240, .beat = 6, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 5700 * ms);
    skip.receive(.{ .bpm = 240, .beat = 12, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 7200 * ms);
    try testing.expect(tjump.update(skip.sample(7200 * ms), 2));
    try testing.expectEqual(@as(u32, 0), tjump.bars_since_switch);
    try testing.expect(!tjump.update(skip.sample(7300 * ms), 2));
}
