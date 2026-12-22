const std = @import("std");
const builtin = @import("builtin");
const process = @import("process.zig");
const signals = @import("signals.zig");
const posix = std.posix;

const is_windows = builtin.os.tag == .windows;

// =============================================================================
// Types
// =============================================================================

pub const SpawnOptions = struct {
    argv: []const []const u8,
    stdin_fd: ?process.FileHandle = null,
    stdout_fd: ?process.FileHandle = null,
    stderr_fd: ?process.FileHandle = null,
    /// Cross-platform stdio shortcuts honored on both POSIX and Windows.
    stdout_ignore: bool = false,
    stderr_ignore: bool = false,
    stdout_to_stderr: bool = false,
    cwd: ?[]const u8 = null,
    env: ?[*:null]const ?[*:0]const u8 = null,
};

pub const CaptureResult = struct {
    stdout: []const u8,
    exit_code: i32,

    pub fn deinit(self: CaptureResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
    }
};

// =============================================================================
// Platform Constants
// =============================================================================

pub fn getDefaultShell() []const u8 {
    return if (is_windows) "cmd.exe" else "/bin/sh";
}

pub fn getShellFlag() []const u8 {
    return if (is_windows) "/c" else "-c";
}

pub fn getDevNull() []const u8 {
    return if (is_windows) "NUL" else "/dev/null";
}

// =============================================================================
// Core Spawn Functions
// =============================================================================

/// Fork+exec+wait: spawn a process and wait for it to exit.
/// Returns the exit code.
pub fn spawnAndWait(allocator: std.mem.Allocator, opts: SpawnOptions) !i32 {
    if (is_windows) {
        return spawnAndWaitWindows(allocator, opts);
    } else {
        return spawnAndWaitPosix(allocator, opts);
    }
}

/// Fork+exec without waiting: spawn a background process.
/// Returns the process ID. Caller is responsible for waiting.
pub fn spawnBackground(allocator: std.mem.Allocator, opts: SpawnOptions) !process.ProcessId {
    if (is_windows) {
        return spawnBackgroundWindows(allocator, opts);
    } else {
        return spawnBackgroundPosix(allocator, opts);
    }
}

/// Fork+exec+capture stdout: spawn a process and capture its stdout output.
pub fn captureOutput(allocator: std.mem.Allocator, opts: SpawnOptions) !CaptureResult {
    if (is_windows) {
        return captureOutputWindows(allocator, opts);
    } else {
        return captureOutputPosix(allocator, opts);
    }
}

/// Execute a shell command string via the system shell.
/// On POSIX: /bin/sh -c "command"
/// On Windows: cmd.exe /c "command"
pub fn shellExec(allocator: std.mem.Allocator, cmd_str: []const u8) !i32 {
    return spawnAndWait(allocator, .{
        .argv = &.{ getDefaultShell(), getShellFlag(), cmd_str },
    });
}

/// Execute a shell command and capture its stdout.
pub fn shellCapture(allocator: std.mem.Allocator, cmd_str: []const u8) !CaptureResult {
    return captureOutput(allocator, .{
        .argv = &.{ getDefaultShell(), getShellFlag(), cmd_str },
    });
}

// =============================================================================
// POSIX Implementation
// =============================================================================

fn spawnAndWaitPosix(allocator: std.mem.Allocator, opts: SpawnOptions) !i32 {
    const pid = try forkAndExecPosix(allocator, opts);

    var wait_status: c_int = 0;
    if (comptime builtin.os.tag != .windows) {
        _ = process.waitpidIntr(pid, &wait_status, 0);
    }
    const status_u32: u32 = @bitCast(wait_status);

    if (posix.W.IFEXITED(status_u32)) {
        return @intCast(posix.W.EXITSTATUS(status_u32));
    } else if (posix.W.IFSIGNALED(status_u32)) {
        const sig: i32 = @intCast(@backingInt(posix.W.TERMSIG(status_u32)));
        return 128 + sig;
    }
    return 1;
}

fn spawnBackgroundPosix(allocator: std.mem.Allocator, opts: SpawnOptions) !process.ProcessId {
    return forkAndExecPosix(allocator, opts);
}

fn captureOutputPosix(allocator: std.mem.Allocator, opts: SpawnOptions) !CaptureResult {
    var pipe_fds: [2]posix.fd_t = undefined;
    if (std.c.pipe(&pipe_fds) != 0) return error.Unexpected;
    const read_end = pipe_fds[0];
    const write_end = pipe_fds[1];

    // Create modified opts with stdout redirected to pipe
    var modified_opts = opts;
    modified_opts.stdout_fd = write_end;
    // Also redirect stderr to /dev/null if not explicitly set
    // (matching the pattern from expansion.zig)

    const pid = forkAndExecPosix(allocator, modified_opts) catch |err| {
        _ = std.c.close(read_end);
        _ = std.c.close(write_end);
        return err;
    };

    // Parent: close write end, read from read end
    _ = std.c.close(write_end);

    var output = std.ArrayList(u8).empty;
    errdefer output.deinit(allocator);

    var buf: [4096]u8 = undefined;
    while (true) {
        const n = posix.read(read_end, &buf) catch break;
        if (n == 0) break;
        try output.appendSlice(allocator, buf[0..n]);
    }
    _ = std.c.close(read_end);

    // Wait for child
    var wait_status: c_int = 0;
    if (comptime builtin.os.tag != .windows) {
        _ = process.waitpidIntr(pid, &wait_status, 0);
    }
    const status_u32: u32 = @bitCast(wait_status);

    var exit_code: i32 = 1;
    if (posix.W.IFEXITED(status_u32)) {
        exit_code = @intCast(posix.W.EXITSTATUS(status_u32));
    }

    // Trim trailing newlines (matching expansion.zig behavior) BEFORE taking
    // ownership: re-slicing the owned slice would leave its length out of sync
    // with the underlying allocation, tripping the allocator's free-size check.
    while (output.items.len > 0 and output.items[output.items.len - 1] == '\n') {
        _ = output.pop();
    }
    const result = try output.toOwnedSlice(allocator);

    return CaptureResult{
        .stdout = result,
        .exit_code = exit_code,
    };
}

/// The core POSIX fork+exec. Returns the child PID.
fn forkAndExecPosix(allocator: std.mem.Allocator, opts: SpawnOptions) !posix.pid_t {
    // Build null-terminated argv
    const argv_buf = try allocator.alloc(?[*:0]const u8, opts.argv.len + 1);
    defer allocator.free(argv_buf);

    var arg_zs = try allocator.alloc([:0]u8, opts.argv.len);
    var arg_zs_filled: usize = 0;
    defer {
        for (arg_zs[0..arg_zs_filled]) |z| allocator.free(z);
        allocator.free(arg_zs);
    }

    for (opts.argv, 0..) |arg, i| {
        arg_zs[i] = try allocator.dupeSentinel(u8, arg, 0);
        arg_zs_filled = i + 1;
        argv_buf[i] = arg_zs[i].ptr;
    }
    argv_buf[opts.argv.len] = null;

    const argv_ptr: [*:null]const ?[*:0]const u8 = @ptrCast(argv_buf.ptr);

    const fork_ret = std.c.fork();
    if (fork_ret < 0) return error.Unexpected;
    const pid: posix.pid_t = @intCast(fork_ret);

    if (pid == 0) {
        // Child process: restore default signal handlers and apply redirections
        signals.resetHandlers() catch {};
        // Apply cross-platform stdio shortcuts when explicit fds aren't supplied
        var opened_devnull: ?posix.fd_t = null;
        if ((opts.stdout_ignore and opts.stdout_fd == null) or (opts.stderr_ignore and opts.stderr_fd == null)) {
            const dn = std.c.open("/dev/null", .{ .ACCMODE = .RDWR }, @as(std.c.mode_t, 0));
            if (dn >= 0) opened_devnull = dn;
        }
        const effective_stdout_fd: ?posix.fd_t = opts.stdout_fd orelse if (opts.stdout_to_stderr)
            posix.STDERR_FILENO
        else if (opts.stdout_ignore)
            opened_devnull
        else
            null;
        const effective_stderr_fd: ?posix.fd_t = opts.stderr_fd orelse if (opts.stderr_ignore)
            opened_devnull
        else
            null;

        if (opts.stdin_fd) |fd| {
            if (fd != posix.STDIN_FILENO) {
                if (std.c.dup2(fd, posix.STDIN_FILENO) < 0) std.c._exit(1);
            }
        }
        if (effective_stdout_fd) |fd| {
            if (fd != posix.STDOUT_FILENO) {
                if (std.c.dup2(fd, posix.STDOUT_FILENO) < 0) std.c._exit(1);
            }
        }
        if (effective_stderr_fd) |fd| {
            if (fd != posix.STDERR_FILENO) {
                if (std.c.dup2(fd, posix.STDERR_FILENO) < 0) std.c._exit(1);
            }
        }
        // Close extra (non-stdio) source descriptors after all dup2 calls complete,
        // so sharing one fd (e.g. /dev/null for stdout+stderr) or redirecting
        // stdout to stderr works reliably.
        if (opts.stdin_fd) |fd| {
            if (fd > posix.STDERR_FILENO) _ = std.c.close(fd);
        }
        if (effective_stdout_fd) |fd| {
            if (fd > posix.STDERR_FILENO and (opts.stdin_fd == null or fd != opts.stdin_fd.?)) {
                _ = std.c.close(fd);
            }
        }
        if (effective_stderr_fd) |fd| {
            if (fd > posix.STDERR_FILENO and
                (opts.stdin_fd == null or fd != opts.stdin_fd.?) and
                (effective_stdout_fd == null or fd != effective_stdout_fd.?))
            {
                _ = std.c.close(fd);
            }
        }

        // Change cwd if requested
        if (opts.cwd) |cwd| {
            const cwd_z = allocator.dupeSentinel(u8, cwd, 0) catch std.c._exit(1);
            _ = std.c.chdir(cwd_z.ptr);
        }

        // Exec
        if (opts.env) |env| {
            // Set environ directly in child process, then execvp
            // (execvpe is a GNU extension, not portable)
            const c_environ = @extern(*[*:null]?[*:0]u8, .{ .name = "environ" });
            c_environ.* = @ptrCast(@constCast(env));
            _ = cExecvp(argv_buf[0].?, argv_ptr);
        } else {
            _ = cExecvp(argv_buf[0].?, argv_ptr);
        }
        // exec failed
        std.c._exit(127);
    }

    // Parent
    return pid;
}

// C extern for execvp
const cExecvp = if (is_windows) struct {
    fn execvp(_: [*:0]const u8, _: [*:null]const ?[*:0]const u8) c_int {
        return -1;
    }
}.execvp else struct {
    extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
}.execvp;

// =============================================================================
// Windows Implementation (uses Zig 0.16 std.process.spawn API)
// =============================================================================

fn spawnAndWaitWindows(allocator: std.mem.Allocator, opts: SpawnOptions) !i32 {
    _ = allocator;
    var spawn_opts = buildSpawnOptions(opts);
    if (opts.stdout_to_stderr) {
        spawn_opts.stdout = .pipe;
    }
    var child = try std.process.spawn(std.Options.debug_io, spawn_opts);
    if (opts.stdout_to_stderr) {
        if (child.stdout) |stdout| {
            const stderr = std.Io.File.stderr();
            var buf: [4096]u8 = undefined;
            while (true) {
                const n = stdout.readStreaming(std.Options.debug_io, &.{&buf}) catch break;
                if (n == 0) break;
                stderr.writeStreamingAll(std.Options.debug_io, buf[0..n]) catch {};
            }
        }
    }
    const term = try child.wait(std.Options.debug_io);
    return switch (term) {
        .exited => |code| @as(i32, @intCast(code)),
        .signal => 128,
        .stopped => 128,
        .unknown => 1,
    };
}

fn spawnBackgroundWindows(allocator: std.mem.Allocator, opts: SpawnOptions) !process.ProcessId {
    _ = allocator;
    const child = try std.process.spawn(std.Options.debug_io, buildSpawnOptions(opts));
    return child.id orelse return error.Unexpected;
}

fn captureOutputWindows(allocator: std.mem.Allocator, opts: SpawnOptions) !CaptureResult {
    var spawn_opts = buildSpawnOptions(opts);
    spawn_opts.stdout = .pipe;
    spawn_opts.stderr = .ignore;

    var child = try std.process.spawn(std.Options.debug_io, spawn_opts);

    // Read stdout
    var output = std.ArrayList(u8).empty;
    errdefer output.deinit(allocator);

    if (child.stdout) |stdout| {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = stdout.readStreaming(std.Options.debug_io, &.{&buf}) catch break;
            if (n == 0) break;
            try output.appendSlice(allocator, buf[0..n]);
        }
    }

    const term = child.wait(std.Options.debug_io) catch {
        return CaptureResult{ .stdout = try output.toOwnedSlice(allocator), .exit_code = 1 };
    };
    const exit_code: i32 = switch (term) {
        .exited => |code| @intCast(code),
        else => 1,
    };

    // Trim trailing newlines BEFORE toOwnedSlice so allocation length matches slice len
    while (output.items.len > 0 and output.items[output.items.len - 1] == '\n') {
        _ = output.pop();
    }
    const result = try output.toOwnedSlice(allocator);

    return CaptureResult{
        .stdout = result,
        .exit_code = exit_code,
    };
}

fn buildSpawnOptions(opts: SpawnOptions) std.process.SpawnOptions {
    return .{
        .argv = opts.argv,
        .cwd = if (opts.cwd) |cwd| .{ .path = cwd } else .inherit,
        .stdin = .inherit,
        .stdout = if (opts.stdout_ignore) .ignore else .inherit,
        .stderr = if (opts.stderr_ignore) .ignore else .inherit,
    };
}

// =============================================================================
// Pipeline Helpers
// =============================================================================

/// Spawn a pipeline of processes connected by pipes.
/// POSIX: uses fork/pipe/dup2. Windows: uses std.process.Child with pipes.
pub fn spawnPipeline(
    allocator: std.mem.Allocator,
    commands: []const SpawnOptions,
) !PipelineResult {
    if (is_windows) {
        return spawnPipelineWindows(allocator, commands);
    } else {
        return spawnPipelinePosix(allocator, commands);
    }
}

pub const PipelineResult = struct {
    exit_code: i32,
    pipefail_code: i32,
};

fn spawnPipelinePosix(allocator: std.mem.Allocator, commands: []const SpawnOptions) !PipelineResult {
    if (commands.len == 0) return PipelineResult{ .exit_code = 0, .pipefail_code = 0 };
    if (commands.len == 1) {
        const code = try spawnAndWaitPosix(allocator, commands[0]);
        return PipelineResult{ .exit_code = code, .pipefail_code = if (code != 0) code else 0 };
    }

    const num_pipes = commands.len - 1;
    const pipes = try allocator.alloc([2]posix.fd_t, num_pipes);
    defer allocator.free(pipes);
    var pipes_created: usize = 0;
    errdefer {
        for (pipes[0..pipes_created]) |fds| {
            _ = std.c.close(fds[0]);
            _ = std.c.close(fds[1]);
        }
    }

    for (0..num_pipes) |i| {
        var fds: [2]posix.fd_t = undefined;
        if (std.c.pipe(&fds) != 0) return error.Unexpected;
        pipes[i] = fds;
        pipes_created = i + 1;
    }

    const pids = try allocator.alloc(posix.pid_t, commands.len);
    defer allocator.free(pids);
    var spawned: usize = 0;
    errdefer {
        for (pids[0..spawned]) |pid| {
            var st: c_int = 0;
            _ = process.waitpidIntr(pid, &st, 0);
        }
    }

    for (commands, 0..) |cmd, i| {
        var modified = cmd;
        if (i > 0) modified.stdin_fd = pipes[i - 1][0];
        if (i < num_pipes) modified.stdout_fd = pipes[i][1];

        pids[i] = try forkAndExecPosix(allocator, modified);
        spawned = i + 1;
    }

    // Parent: close all pipe fds
    for (pipes[0..num_pipes]) |fds| {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
    }
    pipes_created = 0;

    // Wait for all children
    var last_status: i32 = 0;
    var pipefail_status: i32 = 0;
    for (pids[0..commands.len]) |pid| {
        var wait_status: c_int = 0;
        if (comptime builtin.os.tag != .windows) {
            _ = process.waitpidIntr(pid, &wait_status, 0);
        }
        const status_u32: u32 = @bitCast(wait_status);
        const status: i32 = if (posix.W.IFSIGNALED(status_u32))
            128 + @as(i32, @intCast(@backingInt(posix.W.TERMSIG(status_u32))))
        else
            @intCast(posix.W.EXITSTATUS(status_u32));
        last_status = status;
        if (status != 0) pipefail_status = status;
    }
    spawned = 0;

    return PipelineResult{
        .exit_code = last_status,
        .pipefail_code = pipefail_status,
    };
}

fn spawnPipelineWindows(allocator: std.mem.Allocator, commands: []const SpawnOptions) !PipelineResult {
    // Windows pipeline: spawn each process with pipes connecting them
    if (commands.len == 0) return PipelineResult{ .exit_code = 0, .pipefail_code = 0 };
    if (commands.len == 1) {
        const code = try spawnAndWaitWindows(allocator, commands[0]);
        return PipelineResult{ .exit_code = code, .pipefail_code = if (code != 0) code else 0 };
    }

    // For multi-command pipelines on Windows, use shell to handle piping
    // Build a combined command string
    var cmd_buf = std.ArrayList(u8).empty;
    defer cmd_buf.deinit(allocator);

    for (commands, 0..) |cmd, i| {
        if (i > 0) try cmd_buf.appendSlice(allocator, " | ");
        for (cmd.argv, 0..) |arg, j| {
            if (j > 0) try cmd_buf.append(allocator, ' ');
            try cmd_buf.appendSlice(allocator, arg);
        }
    }

    const cmd_str = try cmd_buf.toOwnedSlice(allocator);
    defer allocator.free(cmd_str);
    const code = try shellExec(allocator, cmd_str);
    return PipelineResult{ .exit_code = code, .pipefail_code = if (code != 0) code else 0 };
}

// =============================================================================
// Tests
// =============================================================================

test "captureOutput trims trailing newlines and frees cleanly" {
    if (is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    // Regression: captureOutput re-sliced the owned buffer to strip the trailing
    // newline, leaving its length out of sync with the allocation so the free
    // tripped the allocator's size check. std.testing.allocator verifies the
    // free here, so a recurrence fails this test.
    const result = try captureOutput(allocator, .{
        .argv = &[_][]const u8{ "/bin/sh", "-c", "printf 'hi\\n\\n'" },
    });
    defer result.deinit(allocator);

    try std.testing.expectEqualStrings("hi", result.stdout);
}

test "getDefaultShell returns valid path" {
    const shell = getDefaultShell();
    if (is_windows) {
        try std.testing.expectEqualStrings("cmd.exe", shell);
    } else {
        try std.testing.expectEqualStrings("/bin/sh", shell);
    }
}

test "getDevNull returns valid path" {
    const devnull = getDevNull();
    if (is_windows) {
        try std.testing.expectEqualStrings("NUL", devnull);
    } else {
        try std.testing.expectEqualStrings("/dev/null", devnull);
    }
}

test "getShellFlag returns valid flag" {
    const flag = getShellFlag();
    if (is_windows) {
        try std.testing.expectEqualStrings("/c", flag);
    } else {
        try std.testing.expectEqualStrings("-c", flag);
    }
}

test "spawnAndWait honors stdout_ignore, stderr_ignore, and stdout_to_stderr" {
    if (is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const code1 = try spawnAndWait(allocator, .{
        .argv = &[_][]const u8{ "/bin/sh", "-c", "echo out; echo err >&2; exit 0" },
        .stdout_ignore = true,
        .stderr_ignore = true,
    });
    try std.testing.expectEqual(@as(i32, 0), code1);

    // stdout_to_stderr must NOT close stderr: both stdout and stderr remain writable
    const code2 = try spawnAndWait(allocator, .{
        .argv = &[_][]const u8{ "/bin/sh", "-c", "printf '' && printf '' >&2" },
        .stdout_to_stderr = true,
    });
    try std.testing.expectEqual(@as(i32, 0), code2);
}
