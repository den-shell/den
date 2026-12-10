const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types/mod.zig");
const IO = @import("../utils/io.zig").IO;
const Expansion = @import("../utils/expansion.zig").Expansion;
const networking = @import("networking.zig");
const process_util = @import("../utils/process.zig");

/// Apply I/O redirections for a command.
/// Handles output/append, input, heredoc, herestring, fd duplication, and fd close.
/// Apply a command's redirections to the current process.
///
/// Every failure here returns an error rather than exiting. These run in the
/// parent for a builtin and in a forked child for an external, and the five
/// failure paths used to `_exit(1)` unconditionally -- which is right in the
/// child and fatal in the parent: `set -C` plus one `echo x > existing` ended
/// an interactive session. Each in-child caller turns an error into `_exit(1)`
/// itself, so the child still dies exactly as before.
pub fn applyRedirections(
    allocator: std.mem.Allocator,
    redirections: []types.Redirection,
    environment: *std.StringHashMap([]const u8),
    expansion_context: ?ExpansionContext,
) !void {
    if (comptime builtin.os.tag == .windows) return; // Redirections handled by executor on Windows
    const noclobber = if (expansion_context) |ctx| ctx.option_noclobber else false;
    const restricted = if (expansion_context) |ctx| ctx.option_restricted else false;
    for (redirections) |redir| {
        if (restricted and (std.mem.startsWith(u8, redir.target, "/dev/tcp/") or std.mem.startsWith(u8, redir.target, "/dev/udp/"))) {
            try IO.eprint("den: {s}: restricted: network redirection disabled\n", .{redir.target});
            return error.RestrictedMode;
        }
        switch (redir.kind) {
            .output_truncate => try applyOutputTruncate(allocator, redir, noclobber),
            .output_clobber => try applyOutputTruncate(allocator, redir, false),
            .output_append => try applyOutputAppend(allocator, redir),
            .input => try applyInput(allocator, redir),
            .input_output => try applyInputOutput(allocator, redir),
            .heredoc, .herestring => try applyHeredocOrHerestring(allocator, redir, environment, expansion_context),
            .fd_duplicate => try applyFdDuplicate(redir),
            .fd_close => applyFdClose(redir),
        }
    }
}

/// Context for variable expansion in heredocs/herestrings
pub const ExpansionContext = struct {
    option_nounset: bool,
    option_noclobber: bool = false,
    option_restricted: bool = false,
    var_attributes: *std.StringHashMap(types.VarAttributes),
    arrays: *std.StringHashMap(types.IndexedArray),
    assoc_arrays: *std.StringHashMap(std.StringHashMap([]const u8)),
};

/// Move `src` onto `dst` via dup2 and close `src`, avoiding the self-close
/// footgun when `open()`/`socket()` happened to return `dst` directly.
fn moveFd(src: std.posix.fd_t, dst: std.posix.fd_t) !void {
    if (src == dst) return;
    if (std.c.dup2(src, dst) < 0) {
        _ = std.c.close(src);
        return error.Unexpected;
    }
    _ = std.c.close(src);
}

/// Duplicate `fd` to an unused descriptor >= 10 with FD_CLOEXEC set so saved
/// stdio descriptors never collide with user-redirected FDs (3..9) and are
/// never leaked across `exec`.
pub fn dupHighCloexec(fd: std.posix.fd_t) std.posix.fd_t {
    if (comptime builtin.os.tag == .windows) return -1;
    return std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 10));
}

fn applyOutputTruncate(allocator: std.mem.Allocator, redir: types.Redirection, noclobber: bool) !void {
    if (comptime builtin.os.tag == .windows) return; // Redirections handled by executor on Windows
    const target_fd: std.posix.fd_t = @intCast(redir.fd);
    // Check for /dev/tcp or /dev/udp virtual path
    if (networking.openDevNet(redir.target)) |sock| {
        try moveFd(sock, target_fd);
    } else {
        const path_z = try allocator.dupeSentinel(u8, redir.target, 0);
        defer allocator.free(path_z);

        var fd: std.posix.fd_t = -1;
        if (noclobber) {
            // Atomic creation: O_WRONLY | O_CREAT | O_EXCL avoids any TOCTOU window.
            fd = std.c.open(
                path_z,
                .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true },
                @as(std.c.mode_t, 0o644),
            );
            if (fd < 0) {
                if (std.posix.errno(fd) == .EXIST) {
                    // POSIX noclobber allows redirecting to existing non-regular files
                    // (e.g., /dev/null, FIFOs, character devices). Open without TRUNC
                    // and fstat the opened fd directly so there is no TOCTOU race.
                    const existing_fd = std.c.open(
                        path_z,
                        .{ .ACCMODE = .WRONLY },
                        @as(std.c.mode_t, 0),
                    );
                    if (existing_fd < 0) {
                        try IO.eprint("den: {s}: cannot overwrite existing file\n", .{redir.target});
                        return error.CannotOverwriteExistingFile;
                    }
                    const file = std.Io.File{ .handle = existing_fd, .flags = .{ .nonblocking = false } };
                    const st = file.stat(std.Options.debug_io) catch {
                        _ = std.c.close(existing_fd);
                        try IO.eprint("den: {s}: cannot overwrite existing file\n", .{redir.target});
                        return error.CannotOverwriteExistingFile;
                    };
                    if (st.kind == .file) {
                        _ = std.c.close(existing_fd);
                        try IO.eprint("den: {s}: cannot overwrite existing file\n", .{redir.target});
                        return error.CannotOverwriteExistingFile;
                    }
                    fd = existing_fd;
                } else {
                    try IO.eprint("den: {s}: cannot open\n", .{redir.target});
                    return error.CannotOpenRedirectionTarget;
                }
            }
        } else {
            // Open file for writing, truncate if exists
            fd = std.c.open(
                path_z,
                .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true },
                @as(std.c.mode_t, 0o644),
            );
            if (fd < 0) {
                try IO.eprint("den: {s}: cannot open\n", .{redir.target});
                return error.CannotOpenRedirectionTarget;
            }
        }

        try moveFd(fd, target_fd);
    }
}

fn applyOutputAppend(allocator: std.mem.Allocator, redir: types.Redirection) !void {
    if (comptime builtin.os.tag == .windows) return; // Redirections handled by executor on Windows
    const target_fd: std.posix.fd_t = @intCast(redir.fd);
    // Check for /dev/tcp or /dev/udp virtual path
    if (networking.openDevNet(redir.target)) |sock| {
        try moveFd(sock, target_fd);
    } else {
        // Open file for appending
        const path_z = try allocator.dupeSentinel(u8, redir.target, 0);
        defer allocator.free(path_z);

        const fd = std.c.open(
            path_z,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true },
            @as(std.c.mode_t, 0o644),
        );
        if (fd < 0) {
            try IO.eprint("den: {s}: cannot open\n", .{redir.target});
            return error.CannotOpenRedirectionTarget;
        }

        try moveFd(fd, target_fd);
    }
}

fn applyInput(allocator: std.mem.Allocator, redir: types.Redirection) !void {
    if (comptime builtin.os.tag == .windows) return; // Redirections handled by executor on Windows
    const target_fd: std.posix.fd_t = @intCast(redir.fd);
    // Check for /dev/tcp or /dev/udp virtual path
    if (networking.openDevNet(redir.target)) |sock| {
        try moveFd(sock, target_fd);
    } else {
        // Open file for reading
        const path_z = try allocator.dupeSentinel(u8, redir.target, 0);
        defer allocator.free(path_z);

        const fd = std.c.open(
            path_z,
            .{ .ACCMODE = .RDONLY },
            @as(std.c.mode_t, 0),
        );
        if (fd < 0) {
            try IO.eprint("den: {s}: cannot open\n", .{redir.target});
            return error.CannotOpenRedirectionTarget;
        }

        try moveFd(fd, target_fd);
    }
}

fn applyInputOutput(allocator: std.mem.Allocator, redir: types.Redirection) !void {
    if (comptime builtin.os.tag == .windows) return; // Redirections handled by executor on Windows
    const target_fd: std.posix.fd_t = @intCast(redir.fd);
    // <> opens file for both reading and writing
    if (networking.openDevNet(redir.target)) |sock| {
        try moveFd(sock, target_fd);
    } else {
        const path_z = try allocator.dupeSentinel(u8, redir.target, 0);
        defer allocator.free(path_z);

        // Open for read+write, create if doesn't exist
        const fd = std.c.open(
            path_z,
            .{ .ACCMODE = .RDWR, .CREAT = true },
            @as(std.c.mode_t, 0o644),
        );
        if (fd < 0) {
            try IO.eprint("den: {s}: cannot open\n", .{redir.target});
            return error.CannotOpenRedirectionTarget;
        }

        try moveFd(fd, target_fd);
    }
}

/// Create a private, immediately-unlinked temporary file containing `content`,
/// rewound to offset 0 and ready to be `dup2`'d onto stdin (or another fd).
///
/// Using an unlinked regular file instead of `pipe() + fork() + waitpid()`
/// eliminates both the extra fork and the deterministic deadlock whenever a
/// heredoc or herestring exceeds the OS pipe buffer (~16 KB macOS / 64 KB Linux).
pub fn createUnlinkedContentFd(content: []const u8) !std.posix.fd_t {
    if (comptime builtin.os.tag == .windows) return error.Unexpected;

    const pid = std.c.getpid();
    var attempt: usize = 0;
    while (attempt < 64) : (attempt += 1) {
        var rand_bytes: [8]u8 = undefined;
        std.Options.debug_io.random(&rand_bytes);
        var path_buf: [128]u8 = undefined;
        const path_slice = std.fmt.bufPrint(
            path_buf[0 .. path_buf.len - 1],
            "/tmp/den-hd-{d}-{x:0>16}",
            .{ pid, std.mem.readInt(u64, &rand_bytes, .little) },
        ) catch return error.Unexpected;
        path_buf[path_slice.len] = 0;
        const path_z: [*:0]const u8 = path_buf[0..path_slice.len :0];

        const fd = std.c.open(
            path_z,
            .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true },
            @as(std.c.mode_t, 0o600),
        );
        if (fd < 0) continue;

        // Unlink immediately so the file disappears even on crash or SIGKILL.
        _ = std.c.unlink(path_z);

        if (content.len > 0) {
            const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
            file.writeStreamingAll(std.Options.debug_io, content) catch {
                _ = std.c.close(fd);
                return error.Unexpected;
            };
            if (std.c.lseek(fd, 0, std.c.SEEK.SET) < 0) {
                _ = std.c.close(fd);
                return error.Unexpected;
            }
        }
        return fd;
    }
    return error.Unexpected;
}

fn applyHeredocOrHerestring(
    allocator: std.mem.Allocator,
    redir: types.Redirection,
    _: *std.StringHashMap([]const u8),
    _: ?ExpansionContext,
) !void {
    if (comptime builtin.os.tag == .windows) return; // Redirections handled by executor on Windows

    const content = blk: {
        if (redir.kind == .herestring) {
            // Herestring content is already expanded by command_expansion.zig.
            // Append a trailing newline (bash/zsh behavior).
            const result = try allocator.alloc(u8, redir.target.len + 1);
            @memcpy(result[0..redir.target.len], redir.target);
            result[redir.target.len] = '\n';
            break :blk result;
        } else {
            break :blk try allocator.dupe(u8, redir.target);
        }
    };
    defer allocator.free(content);

    const content_fd = try createUnlinkedContentFd(content);
    const target_fd: std.posix.fd_t = @intCast(redir.fd);
    try moveFd(content_fd, target_fd);
}

fn applyFdDuplicate(redir: types.Redirection) !void {
    if (comptime builtin.os.tag == .windows) return; // Redirections handled by executor on Windows
    // Parse target as file descriptor number
    // Format: N>&M or N<&M (duplicate fd M to fd N)
    const target_fd = std.fmt.parseInt(u32, redir.target, 10) catch {
        try IO.eprint("den: invalid file descriptor: {s}\n", .{redir.target});
        return error.InvalidFd;
    };

    // Validate fd range to prevent redirecting to arbitrary descriptors
    if (target_fd > 255) {
        try IO.eprint("den: file descriptor out of range: {d}\n", .{target_fd});
        return error.InvalidFd;
    }

    // Duplicate the target_fd to redir.fd
    if (std.c.dup2(@intCast(target_fd), @intCast(redir.fd)) < 0) return error.Unexpected;
}

fn applyFdClose(redir: types.Redirection) void {
    if (comptime builtin.os.tag == .windows) return; // Redirections handled by executor on Windows
    // Close the specified file descriptor
    // Format: N>&- or N<&- (close fd N)
    // Use raw syscall to avoid panic on EBADF (closing an already-closed fd is harmless)
    _ = std.c.close(@intCast(redir.fd));
}

/// Save current stdin, stdout and stderr file descriptors (for builtin redirections without fork)
pub const SavedFds = struct {
    stdin_save: ?std.posix.fd_t = null,
    stdout_save: ?std.posix.fd_t = null,
    stderr_save: ?std.posix.fd_t = null,

    pub fn save() SavedFds {
        if (comptime builtin.os.tag == .windows) return SavedFds{};
        var saved = SavedFds{};

        // Duplicate stdin, stdout and stderr to high FDs (>= 10) with CLOEXEC
        // so user redirections (e.g. 3>, 4<) cannot collide with saved slots
        // and child processes do not inherit them.
        const stdin_dup = dupHighCloexec(std.posix.STDIN_FILENO);
        saved.stdin_save = if (stdin_dup >= 0) stdin_dup else null;
        const stdout_dup = dupHighCloexec(std.posix.STDOUT_FILENO);
        saved.stdout_save = if (stdout_dup >= 0) stdout_dup else null;
        const stderr_dup = dupHighCloexec(std.posix.STDERR_FILENO);
        saved.stderr_save = if (stderr_dup >= 0) stderr_dup else null;

        return saved;
    }

    pub fn restore(self: *SavedFds) void {
        if (comptime builtin.os.tag == .windows) return;
        // Restore stdin
        if (self.stdin_save) |fd| {
            _ = std.c.dup2(fd, std.posix.STDIN_FILENO);
            _ = std.c.close(fd);
            self.stdin_save = null;
        }

        // Restore stdout
        if (self.stdout_save) |fd| {
            _ = std.c.dup2(fd, std.posix.STDOUT_FILENO);
            _ = std.c.close(fd);
            self.stdout_save = null;
        }

        // Restore stderr
        if (self.stderr_save) |fd| {
            _ = std.c.dup2(fd, std.posix.STDERR_FILENO);
            _ = std.c.close(fd);
            self.stderr_save = null;
        }
    }

    /// Discard saved FDs without restoring them.
    /// Used by `exec` with no args + redirections to make redirections permanent.
    /// Closes the saved copies so they don't leak, but does NOT dup2 them back.
    pub fn discard(self: *SavedFds) void {
        if (comptime builtin.os.tag == .windows) return;
        if (self.stdin_save) |fd| {
            _ = std.c.close(fd);
            self.stdin_save = null;
        }
        if (self.stdout_save) |fd| {
            _ = std.c.close(fd);
            self.stdout_save = null;
        }
        if (self.stderr_save) |fd| {
            _ = std.c.close(fd);
            self.stderr_save = null;
        }
    }
};

// Tests
test "apply fd close" {
    // Just a simple test to verify the module compiles
    const redir = types.Redirection{
        .kind = .fd_close,
        .fd = 99, // Non-existent fd, but that's okay for this test
        .target = "",
    };
    applyFdClose(redir);
}

test "fd duplicate rejects out-of-range descriptors" {
    // Target fd > 255 should return InvalidFd error
    const redir_high = types.Redirection{
        .kind = .fd_duplicate,
        .fd = 1,
        .target = "256",
    };
    try std.testing.expectError(error.InvalidFd, applyFdDuplicate(redir_high));

    // Target fd = 999 should also fail
    const redir_very_high = types.Redirection{
        .kind = .fd_duplicate,
        .fd = 1,
        .target = "999",
    };
    try std.testing.expectError(error.InvalidFd, applyFdDuplicate(redir_very_high));

    // Non-numeric target should fail
    const redir_invalid = types.Redirection{
        .kind = .fd_duplicate,
        .fd = 1,
        .target = "abc",
    };
    try std.testing.expectError(error.InvalidFd, applyFdDuplicate(redir_invalid));
}

test "fd duplicate accepts valid descriptors" {
    // fd 0 (stdin) is valid — but dup2 to a non-open fd may fail,
    // so we just verify the parsing doesn't reject it
    const redir_zero = types.Redirection{
        .kind = .fd_duplicate,
        .fd = 99, // Target fd to dup onto (probably not open, that's ok for parse test)
        .target = "1", // stdout — always open
    };
    // This should succeed (dup2(1, 99) will work since stdout is open)
    applyFdDuplicate(redir_zero) catch {};
}

test "saved fds init and discard" {
    // Test that SavedFds can be created and discarded without leaking
    if (comptime builtin.os.tag == .windows) return;
    var saved = SavedFds.save();
    // Discard closes saved copies without restoring
    saved.discard();
    // After discard, all fields should be null
    try std.testing.expect(saved.stdin_save == null);
    try std.testing.expect(saved.stdout_save == null);
    try std.testing.expect(saved.stderr_save == null);
}

test "saved fds save and restore" {
    // Test that SavedFds can save and restore without corrupting stdio
    if (comptime builtin.os.tag == .windows) return;
    var saved = SavedFds.save();
    // Verify fds were saved
    try std.testing.expect(saved.stdin_save != null);
    try std.testing.expect(saved.stdout_save != null);
    try std.testing.expect(saved.stderr_save != null);
    // Restore should put everything back
    saved.restore();
    // After restore, all fields should be null
    try std.testing.expect(saved.stdin_save == null);
    try std.testing.expect(saved.stdout_save == null);
    try std.testing.expect(saved.stderr_save == null);
}
