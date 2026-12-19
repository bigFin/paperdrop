// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;

/// Owns one direct Linux child and its stdout. Only the renderer reaps it.
pub const Child = struct {
    pid: posix.pid_t,
    stdout: posix.fd_t,
    pidfd: posix.fd_t = -1,
    status: ?u32 = null,

    pub fn spawn(args: []const [:0]const u8, quiet: bool) !Child {
        var argv: [32:null]?[*:0]const u8 = @splat(null);
        for (args, 0..) |arg, i| argv[i] = arg.ptr;
        const null_fd = try posix.openZ("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        defer posix.close(null_fd);
        const pipe = try posix.pipe2(.{ .CLOEXEC = true });
        errdefer posix.close(pipe[0]);
        defer posix.close(pipe[1]);
        const flags = try posix.fcntl(pipe[0], posix.F.GETFL, 0);
        _ = try posix.fcntl(pipe[0], posix.F.SETFL, flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
        const parent = linux.getpid();
        const pid = try posix.fork();
        if (pid == 0) {
            // Installing the death signal alone has a fork-to-prctl race.
            if (linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), posix.SIG.KILL, 0, 0, 0) != 0 or linux.getppid() != parent)
                std.c._exit(126);
            const mask = posix.sigemptyset();
            posix.sigprocmask(posix.SIG.SETMASK, &mask, null);
            posix.sigaction(posix.SIG.PIPE, &.{ .handler = .{ .handler = posix.SIG.DFL }, .mask = mask, .flags = 0 }, null);
            posix.dup2(null_fd, posix.STDIN_FILENO) catch std.c._exit(126);
            posix.dup2(pipe[1], posix.STDOUT_FILENO) catch std.c._exit(126);
            if (quiet) posix.dup2(null_fd, posix.STDERR_FILENO) catch std.c._exit(126);
            const err = posix.execvpeZ(argv[0].?, &argv, std.c.environ);
            std.c._exit(if (err == error.FileNotFound) 127 else 126);
        }
        const fd = linux.pidfd_open(pid, 0);
        return .{ .pid = pid, .stdout = pipe[0], .pidfd = if (linux.E.init(fd) == .SUCCESS) @intCast(fd) else -1 };
    }

    pub fn reap(self: *Child) void {
        if (self.status != null) return;
        const result = posix.waitpid(self.pid, posix.W.NOHANG);
        if (result.pid != 0) self.status = result.status;
    }

    pub fn deinit(self: *Child) void {
        if (self.status == null) {
            posix.kill(self.pid, posix.SIG.KILL) catch {};
            _ = posix.waitpid(self.pid, 0);
        }
        posix.close(self.stdout);
        if (self.pidfd >= 0) posix.close(self.pidfd);
    }
};

pub fn watched(fd: posix.fd_t, events: i16) posix.pollfd {
    return .{ .fd = fd, .events = events, .revents = 0 };
}

pub fn inspect(object: [:0]const u8, signal: posix.fd_t, output: []u8) ![]const u8 {
    var child = try Child.spawn(&.{ "wpctl", "inspect", object }, true);
    defer child.deinit();
    var timer = try std.time.Timer.start();
    const limit = 2 * std.time.ns_per_s;
    var used: usize = 0;
    var eof = false;
    while (true) {
        const remaining = limit -| timer.read();
        if (remaining == 0) return error.WpctlTimeout;
        var fds = [_]posix.pollfd{
            watched(signal, posix.POLL.IN),
            watched(if (eof) -1 else child.stdout, posix.POLL.IN),
            watched(child.pidfd, posix.POLL.IN),
        };
        const timeout: i32 = @intCast((remaining + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
        _ = try posix.poll(&fds, if (child.pidfd < 0) @min(timeout, 100) else timeout);
        if (fds[0].revents != 0) return error.Shutdown;
        child.reap();
        if (!eof and (fds[1].revents != 0 or child.status != null)) {
            while (true) {
                // Reserve one byte so exactly filling the limit is allowed.
                if (used == output.len) return error.WpctlTooMuchOutput;
                const n = posix.read(child.stdout, output[used..]) catch |err| switch (err) {
                    error.WouldBlock => break,
                    else => return err,
                };
                if (n == 0) {
                    eof = true;
                    break;
                }
                used += n;
            }
        }
        if (child.status) |status| {
            if (!posix.W.IFEXITED(status)) return error.WpctlFailed;
            return switch (posix.W.EXITSTATUS(status)) {
                0 => output[0..used],
                127 => error.WpctlNotFound,
                else => error.WpctlFailed,
            };
        }
    }
}
