//! Portable POSIX PTY allocation and child process spawning (macOS, Linux, FreeBSD).
//!
//! Uses `posix_openpt` + `grantpt` + `unlockpt` + `ptsname` so no extra link
//! libraries (`-lutil`) are required on any Unix platform.

const std = @import("std");
const posix = std.posix;
const builtin = @import("builtin");

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
extern "c" fn setsid() std.c.pid_t;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern "c" fn open(path: [*:0]const u8, oflag: c_int, ...) c_int;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn tcgetpgrp(fd: c_int) std.c.pid_t;
extern "c" fn proc_name(pid: c_int, buffer: [*]u8, buffersize: u32) c_int;
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, buffersize: c_int) c_int;
extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;

const TIOCSCTTY: c_ulong = switch (builtin.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => 0x20007461,
    .linux => 0x540E,
    else => 0x540E,
};
const TIOCSWINSZ: c_ulong = switch (builtin.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => 0x80087467,
    .linux => 0x5414,
    else => 0x5414,
};

const O_RDWR_C: c_int = 0x0002;
const O_NOCTTY_C: c_int = switch (builtin.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => 0x20000,
    .linux => 0x0100,
    else => 0x0100,
};
const O_NONBLOCK_C: c_int = switch (builtin.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => 0x0004,
    .linux => 0x0800,
    else => 0x0800,
};
const F_GETFL_C: c_int = 3;
const F_SETFL_C: c_int = 4;
const F_SETFD_C: c_int = 2;
const FD_CLOEXEC_C: c_int = 1;

pub const PtyProcess = struct {
    master_fd: posix.fd_t,
    child_pid: std.c.pid_t,
    alive: bool = true,
    exit_code: ?i32 = null,

    pub const EnvPair = struct {
        key: []const u8,
        value: []const u8,
    };

    pub const SpawnOptions = struct {
        /// Shell or executable to launch. If null, uses sibling `den`, `$SHELL`, or `/bin/sh`.
        shell: ?[]const u8 = null,
        /// Optional command string executed via `<shell> -c <cmd>`.
        cmd: ?[]const u8 = null,
        /// Optional working directory for the child process.
        cwd: ?[]const u8 = null,
        /// Initial terminal dimensions.
        cols: u16 = 80,
        rows: u16 = 24,
        /// Session ID exported in `DEN_DAEMON_SESSION`.
        session_id: []const u8 = "",
        /// Optional extra environment variables applied in child before exec.
        extra_env: []const EnvPair = &.{},
    };

    pub fn spawn(allocator: std.mem.Allocator, opts: SpawnOptions) !PtyProcess {
        if (comptime builtin.os.tag == .windows) return error.UnsupportedPlatform;

        const master_fd = posix_openpt(O_RDWR_C | O_NOCTTY_C);
        if (master_fd < 0) return error.OpenPtyFailed;
        errdefer _ = std.c.close(master_fd);

        if (grantpt(master_fd) != 0) return error.GrantPtyFailed;
        if (unlockpt(master_fd) != 0) return error.UnlockPtyFailed;

        const slave_name_ptr = ptsname(master_fd) orelse return error.PtsNameFailed;
        const slave_name = try allocator.dupeSentinel(u8, std.mem.span(slave_name_ptr), 0);
        defer allocator.free(slave_name);

        // Set initial window size before spawning so child starts with exact geometry.
        var ws: posix.winsize = .{
            .row = opts.rows,
            .col = opts.cols,
            .xpixel = opts.cols * 8,
            .ypixel = opts.rows * 16,
        };
        _ = ioctl(master_fd, TIOCSWINSZ, &ws);

        // Ensure master fd is cloexec + non-blocking in parent.
        _ = fcntl(master_fd, F_SETFD_C, FD_CLOEXEC_C);
        const cur_flags = fcntl(master_fd, F_GETFL_C);
        if (cur_flags >= 0) {
            _ = fcntl(master_fd, F_SETFL_C, cur_flags | O_NONBLOCK_C);
        }

        // Prepare null-terminated strings in parent BEFORE fork (async-signal safe in child).
        const shell_path = try resolveShellZ(allocator, opts.shell);
        defer allocator.free(shell_path);

        const cmd_z: ?[:0]u8 = if (opts.cmd) |c|
            (if (c.len > 0) try allocator.dupeSentinel(u8, c, 0) else null)
        else
            null;
        defer if (cmd_z) |c| allocator.free(c);

        const cwd_z: ?[:0]u8 = if (opts.cwd) |c|
            (if (c.len > 0) try allocator.dupeSentinel(u8, c, 0) else null)
        else
            null;
        defer if (cwd_z) |c| allocator.free(c);

        const sid_z = try allocator.dupeSentinel(u8, opts.session_id, 0);
        defer allocator.free(sid_z);

        const EnvPairZ = struct { k: [:0]u8, v: [:0]u8 };
        var env_z = std.ArrayList(EnvPairZ).empty;
        defer {
            for (env_z.items) |pair| {
                allocator.free(pair.k);
                allocator.free(pair.v);
            }
            env_z.deinit(allocator);
        }
        for (opts.extra_env) |pair| {
            if (env_z.items.len >= 32) break;
            if (!isSafeEnvKey(pair.key)) continue;
            const kz = try allocator.dupeSentinel(u8, pair.key, 0);
            errdefer allocator.free(kz);
            const vz = try allocator.dupeSentinel(u8, pair.value, 0);
            try env_z.append(allocator, .{ .k = kz, .v = vz });
        }

        const pid = std.c.fork();
        if (pid < 0) return error.ForkFailed;

        if (pid == 0) {
            // Child process: establish new session & controlling terminal on slave PTY.
            _ = std.c.close(master_fd);
            _ = setsid();

            const slave_fd = open(slave_name.ptr, O_RDWR_C);
            if (slave_fd < 0) std.c._exit(126);

            _ = ioctl(slave_fd, TIOCSCTTY, @as(c_int, 0));
            _ = ioctl(slave_fd, TIOCSWINSZ, &ws);

            _ = std.c.dup2(slave_fd, 0);
            _ = std.c.dup2(slave_fd, 1);
            _ = std.c.dup2(slave_fd, 2);
            if (slave_fd > 2) _ = std.c.close(slave_fd);

            // Restore default signal dispositions.
            resetSignalsChild();

            // Set terminal environment for full Ghostty/truecolor/shell-integration support.
            _ = setenv("TERM", "xterm-256color", 1);
            _ = setenv("COLORTERM", "truecolor", 1);
            _ = setenv("TERM_PROGRAM", "den", 1);
            _ = setenv("TERM_PROGRAM_VERSION", "1.0", 1);
            _ = setenv("DEN_SHELL_INTEGRATION", "1", 1);
            if (std.c.getenv("LANG") == null) {
                _ = setenv("LANG", "en_US.UTF-8", 0);
            }
            if (sid_z.len > 0) {
                _ = setenv("DEN_DAEMON_SESSION", sid_z.ptr, 1);
            }
            for (env_z.items) |pair| {
                _ = setenv(pair.k.ptr, pair.v.ptr, 1);
            }

            if (cwd_z) |dir| {
                _ = chdir(dir.ptr);
            }

            if (cmd_z) |c| {
                var argv = [_:null]?[*:0]const u8{ shell_path.ptr, "-c", c.ptr, null };
                _ = execvp(shell_path.ptr, &argv);
            } else {
                var argv = [_:null]?[*:0]const u8{ shell_path.ptr, null };
                _ = execvp(shell_path.ptr, &argv);
            }
            std.c._exit(127);
        }

        return .{
            .master_fd = master_fd,
            .child_pid = pid,
        };
    }

    pub fn resize(self: *PtyProcess, cols: u16, rows: u16) void {
        if (comptime builtin.os.tag == .windows) return;
        if (cols == 0 or rows == 0) return;
        var ws: posix.winsize = .{
            .row = rows,
            .col = cols,
            .xpixel = cols * 8,
            .ypixel = rows * 16,
        };
        _ = ioctl(self.master_fd, TIOCSWINSZ, &ws);
        // Notify foreground process group of the resize.
        _ = std.c.kill(-self.child_pid, std.c.SIG.WINCH);
    }

    /// Write bytes into the PTY master fd (non-blocking retry loop with bounded wait).
    pub fn writeAll(self: *PtyProcess, data: []const u8) !void {
        if (data.len == 0) return;
        var written: usize = 0;
        var retries: usize = 0;
        while (written < data.len) {
            const n = std.c.write(self.master_fd, data[written..].ptr, data.len - written);
            if (n < 0) {
                const e = posix.errno(n);
                if (e == .INTR) continue;
                if (e == .AGAIN and retries < 5) {
                    retries += 1;
                    var fds = [_]posix.pollfd{.{ .fd = self.master_fd, .events = posix.POLL.OUT, .revents = 0 }};
                    _ = posix.poll(&fds, 2) catch {};
                    continue;
                }
                return error.WriteFailed;
            }
            if (n == 0) return error.WriteFailed;
            written += @intCast(n);
            retries = 0;
        }
    }

    /// Non-blocking read from PTY master fd. Returns null on EAGAIN, 0 on EOF/EIO.
    pub fn readNonBlocking(self: *PtyProcess, buf: []u8) ?usize {
        while (true) {
            const n = std.c.read(self.master_fd, buf.ptr, buf.len);
            if (n < 0) {
                const e = posix.errno(n);
                if (e == .INTR) continue;
                if (e == .AGAIN) return null;
                // On Linux/macOS, EIO on PTY master means the slave side closed.
                return 0;
            }
            return @intCast(n);
        }
    }

    /// Check if child has exited (non-blocking). Returns true if exited now.
    pub fn pollExit(self: *PtyProcess) bool {
        if (!self.alive) return false;
        var status: c_int = 0;
        const r = std.c.waitpid(self.child_pid, &status, std.c.W.NOHANG);
        if (r == self.child_pid) {
            self.alive = false;
            if (std.c.W.IFEXITED(@bitCast(status))) {
                self.exit_code = @intCast(std.c.W.EXITSTATUS(@bitCast(status)));
            } else if (std.c.W.IFSIGNALED(@bitCast(status))) {
                self.exit_code = 128 + @as(i32, @intCast(@backingInt(std.c.W.TERMSIG(@bitCast(status)))));
            } else {
                self.exit_code = 0;
            }
            return true;
        }
        return false;
    }

    /// Close only the master fd once the child has exited so `poll()` stops waking on POLLHUP.
    pub fn closeMaster(self: *PtyProcess) void {
        if (self.master_fd >= 0) {
            _ = std.c.close(self.master_fd);
            self.master_fd = -1;
        }
    }

    /// Send a POSIX signal to the active foreground process group of this PTY
    /// (falling back to the shell process group if `tcgetpgrp` is unavailable).
    pub fn signalForeground(self: *const PtyProcess, sig: std.c.SIG) void {
        if (!self.alive) return;
        const pgid: std.c.pid_t = blk: {
            if (self.master_fd >= 0) {
                const fg = tcgetpgrp(self.master_fd);
                if (fg > 0) break :blk fg;
            }
            break :blk self.child_pid;
        };
        if (pgid > 0) {
            _ = std.c.kill(-pgid, sig);
        }
    }

    /// Query the live foreground process name running inside this PTY (e.g. `claude`,
    /// `node`, `vite`, `vim`, `git`, `den`) using OS process inspection without spawning subprocesses.
    pub fn foregroundProcessName(self: *const PtyProcess, out: []u8) []const u8 {
        if (!self.alive or out.len == 0) return "";
        const fg_pid: std.c.pid_t = blk: {
            if (self.master_fd >= 0) {
                const pg = tcgetpgrp(self.master_fd);
                if (pg > 0) break :blk pg;
            }
            break :blk self.child_pid;
        };
        if (fg_pid <= 0) return "";

        if (comptime builtin.os.tag == .macos) {
            var tmp: [256]u8 = undefined;
            const n = proc_name(@intCast(fg_pid), &tmp, tmp.len);
            if (n > 0) {
                const len = @min(@as(usize, @intCast(n)), out.len);
                @memcpy(out[0..len], tmp[0..len]);
                return out[0..len];
            }
            return "";
        } else if (comptime builtin.os.tag == .linux) {
            var path_buf: [64]u8 = undefined;
            const path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/comm", .{fg_pid}) catch return "";
            const fd = open(path.ptr, 0);
            if (fd < 0) return "";
            defer _ = std.c.close(fd);
            const n = std.c.read(fd, out.ptr, out.len);
            if (n <= 0) return "";
            return std.mem.trimEnd(u8, out[0..@intCast(n)], "\r\n\x00");
        }
        return "";
    }

    /// Query the live working directory of the foreground (or shell) process as a fallback
    /// when a running program/shell does not emit OSC 7.
    pub fn liveWorkingDir(self: *const PtyProcess, out: []u8) []const u8 {
        if (!self.alive or out.len == 0) return "";
        const target_pid: std.c.pid_t = blk: {
            if (self.master_fd >= 0) {
                const pg = tcgetpgrp(self.master_fd);
                if (pg > 0) break :blk pg;
            }
            break :blk self.child_pid;
        };
        if (target_pid <= 0) return "";

        if (comptime builtin.os.tag == .macos) {
            // Verified macOS ABI: sizeof(struct proc_vnodepathinfo)=2352,
            // offsetof(pvi_cdir.vip_path)=152, pathlen=1024, PROC_PIDVNODEPATHINFO=9.
            var info: [2352]u8 align(8) = undefined;
            const rc = proc_pidinfo(@intCast(target_pid), 9, 0, &info, info.len);
            if (rc >= 152 + 1) {
                const raw_path = info[152 .. 152 + 1024];
                const end = std.mem.indexOfScalar(u8, raw_path, 0) orelse raw_path.len;
                const path_slice = raw_path[0..end];
                if (path_slice.len > 0) {
                    const len = @min(path_slice.len, out.len);
                    @memcpy(out[0..len], path_slice[0..len]);
                    return out[0..len];
                }
            }
            return "";
        } else if (comptime builtin.os.tag == .linux) {
            var path_buf: [64]u8 = undefined;
            const path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/cwd", .{target_pid}) catch return "";
            const n = readlink(path.ptr, out.ptr, out.len);
            if (n > 0) return out[0..@intCast(n)];
            return "";
        }
        return "";
    }

    /// Terminate the entire process group cleanly (SIGHUP -> SIGKILL) and close master fd.
    pub fn terminateAndClose(self: *PtyProcess) void {
        if (self.alive) {
            _ = std.c.kill(-self.child_pid, std.c.SIG.HUP);
            _ = std.c.kill(-self.child_pid, std.c.SIG.TERM);
            // Brief wait for graceful exit, then hard kill process group so no orphans remain.
            var i: usize = 0;
            while (i < 10) : (i += 1) {
                if (self.pollExit()) break;
                var dummy = [_]posix.pollfd{};
                _ = posix.poll(&dummy, 10) catch {};
            }
            if (self.alive) {
                _ = std.c.kill(-self.child_pid, std.c.SIG.KILL);
                var status: c_int = 0;
                _ = std.c.waitpid(self.child_pid, &status, 0);
                self.alive = false;
                self.exit_code = 137;
            }
        }
        if (self.master_fd >= 0) {
            _ = std.c.close(self.master_fd);
            self.master_fd = -1;
        }
    }
};

fn isSafeEnvKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 64) return false;
    for (key, 0..) |c, i| {
        const ok = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or c == '_' or (i > 0 and c >= '0' and c <= '9');
        if (!ok) return false;
    }
    return true;
}

fn resetSignalsChild() void {
    const sigs = [_]std.c.SIG{ .INT, .QUIT, .PIPE, .TSTP, .TTIN, .TTOU, .HUP, .CHLD };
    for (sigs) |sig| {
        var sa: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(sig, &sa, null);
    }
}

fn resolveShellZ(allocator: std.mem.Allocator, requested: ?[]const u8) ![:0]u8 {
    if (requested) |s| {
        if (s.len > 0) return allocator.dupeSentinel(u8, s, 0);
    }
    if (std.c.getenv("DEN_DAEMON_SHELL")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return allocator.dupeSentinel(u8, s, 0);
    }
    // Prefer sibling `den` next to `dend` so newly created sessions default to Den shell.
    var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (std.process.executablePath(std.Options.debug_io, &exe_buf)) |exe_len| {
        const exe_path = exe_buf[0..exe_len];
        if (std.mem.lastIndexOfScalar(u8, exe_path, '/')) |slash| {
            const dir = exe_path[0..slash];
            if (allocator.allocSentinel(u8, dir.len + 4, 0)) |candidate| {
                @memcpy(candidate[0..dir.len], dir);
                @memcpy(candidate[dir.len..], "/den");
                if (access(candidate.ptr, 1) == 0) return candidate;
                allocator.free(candidate);
            } else |_| {}
        }
    } else |_| {}
    if (std.c.getenv("SHELL")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return allocator.dupeSentinel(u8, s, 0);
    }
    return allocator.dupeSentinel(u8, "/bin/sh", 0);
}
