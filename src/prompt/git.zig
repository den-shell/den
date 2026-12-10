const std = @import("std");
const builtin = @import("builtin");
const spawn = @import("../utils/spawn.zig");

/// Git repository information
pub const GitInfo = struct {
    branch: ?[]const u8,
    commit_hash: ?[]const u8,
    is_dirty: bool,
    staged_count: usize,
    unstaged_count: usize,
    untracked_count: usize,
    ahead: usize,
    behind: usize,
    stash_count: usize,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) GitInfo {
        return .{
            .branch = null,
            .commit_hash = null,
            .is_dirty = false,
            .staged_count = 0,
            .unstaged_count = 0,
            .untracked_count = 0,
            .ahead = 0,
            .behind = 0,
            .stash_count = 0,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *GitInfo) void {
        if (self.branch) |b| self.allocator.free(b);
        if (self.commit_hash) |h| self.allocator.free(h);
    }
};

/// Ahead/behind counts
pub const AheadBehind = struct {
    ahead: usize,
    behind: usize,
};

/// Git integration module — branch/commit/stash are read straight from .git/;
/// working-tree status (dirty/staged/unstaged/untracked, ahead/behind) comes from
/// one `git status` call via spawn.captureOutput (see populateStatus).
pub const GitModule = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) GitModule {
        return .{ .allocator = allocator };
    }

    /// Get Git information for current directory
    pub fn getInfo(self: *GitModule, cwd: []const u8) !GitInfo {
        var info = GitInfo.init(self.allocator);

        // Find the .git directory by walking up from cwd
        const git_dir = self.findGitDir(cwd) orelse return info;
        defer self.allocator.free(git_dir);

        // Read branch from .git/HEAD
        info.branch = self.readBranch(git_dir) catch null;

        // Read commit hash
        if (info.branch) |_| {
            info.commit_hash = self.readCommitHash(git_dir) catch null;
        }

        // Check for stash
        info.stash_count = self.countStashes(git_dir) catch 0;

        // Working-tree status: staged/unstaged/untracked counts and ahead/behind.
        self.populateStatus(cwd, &info);

        return info;
    }

    /// Fill in working-tree status (staged/unstaged/untracked) and ahead/behind
    /// Fill in working-tree status (staged/unstaged/untracked) and ahead/behind
    /// by running `git status` with a bounded timeout so giant repos or hung
    /// network filesystems never stall the prompt or AsyncGitFetcher.join().
    fn populateStatus(self: *GitModule, cwd: []const u8, info: *GitInfo) void {
        const stdout = runGitStatusBounded(self.allocator, cwd, 400) catch return;
        defer self.allocator.free(stdout);

        var iter = std.mem.splitScalar(u8, stdout, '\n');
        while (iter.next()) |line| {
            if (line.len == 0) continue;
            if (std.mem.startsWith(u8, line, "## ")) {
                // Parse ahead/behind ONLY inside the trailing `[...]` bracket
                // (e.g. "## main...origin/main [ahead 1, behind 2]"), so branch
                // names containing "behind " or "[ahead " are never misparsed.
                if (std.mem.lastIndexOfScalar(u8, line, '[')) |open_bracket| {
                    if (std.mem.endsWith(u8, line, "]") and open_bracket + 1 < line.len - 1) {
                        const bracket = line[open_bracket + 1 .. line.len - 1];
                        if (std.mem.indexOf(u8, bracket, "ahead ")) |pos| {
                            info.ahead = parseLeadingUint(bracket[pos + "ahead ".len ..]);
                        }
                        if (std.mem.indexOf(u8, bracket, "behind ")) |pos| {
                            info.behind = parseLeadingUint(bracket[pos + "behind ".len ..]);
                        }
                    }
                }
                continue;
            }
            if (line.len < 2) continue;
            const x = line[0]; // index (staged) status
            const y = line[1]; // working-tree (unstaged) status
            if (x == '?' and y == '?') {
                info.untracked_count += 1;
            } else {
                if (x != ' ') info.staged_count += 1;
                if (y != ' ') info.unstaged_count += 1;
            }
        }
        info.is_dirty = info.staged_count > 0 or info.unstaged_count > 0 or info.untracked_count > 0;
    }

    fn runGitStatusBounded(allocator: std.mem.Allocator, cwd: []const u8, timeout_ms: i64) ![]u8 {
        if (comptime builtin.os.tag == .windows) {
            const cap = try spawn.captureOutput(allocator, .{
                .argv = &[_][]const u8{ "git", "status", "--porcelain=v1", "--branch" },
                .cwd = cwd,
            });
            errdefer cap.deinit(allocator);
            if (cap.exit_code != 0) {
                cap.deinit(allocator);
                return error.GitStatusFailed;
            }
            const out = try allocator.dupe(u8, cap.stdout);
            cap.deinit(allocator);
            return out;
        }

        var child = try std.process.spawn(std.Options.debug_io, .{
            .argv = &[_][]const u8{ "git", "-C", cwd, "status", "--porcelain=v1", "--branch" },
            .stdout = .pipe,
            .stderr = .ignore,
        });
        var waited = false;
        defer {
            if (!waited) {
                if (child.id) |pid| {
                    _ = std.posix.kill(pid, std.posix.SIG.KILL) catch {};
                }
                _ = child.wait(std.Options.debug_io) catch {};
            }
        }

        const stdout_file = child.stdout orelse return error.NoStdout;
        var out_buf: std.ArrayList(u8) = .empty;
        errdefer out_buf.deinit(allocator);

        const max_bytes: usize = 512 * 1024;
        const deadline = monotonicMs() + timeout_ms;
        var read_buf: [4096]u8 = undefined;
        while (out_buf.items.len < max_bytes) {
            const remaining = deadline - monotonicMs();
            if (remaining <= 0) return error.Timeout;

            var fds = [_]std.posix.pollfd{.{
                .fd = stdout_file.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const wait_ms: i32 = @intCast(@min(remaining, @as(i64, std.math.maxInt(i32))));
            const ready = std.posix.poll(&fds, wait_ms) catch |err| {
                if (err == error.Interrupted) continue;
                break;
            };
            if (ready == 0) return error.Timeout;

            if ((fds[0].revents & std.posix.POLL.IN) != 0) {
                const n = std.posix.read(stdout_file.handle, &read_buf) catch |err| {
                    if (err == error.WouldBlock or err == error.Interrupted) continue;
                    break;
                };
                if (n == 0) break;
                const take = @min(n, max_bytes - out_buf.items.len);
                try out_buf.appendSlice(allocator, read_buf[0..take]);
            } else if ((fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                break;
            }
        }

        const term = child.wait(std.Options.debug_io) catch return error.GitStatusFailed;
        waited = true;
        const ok = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!ok) return error.GitStatusFailed;
        return try out_buf.toOwnedSlice(allocator);
    }

    fn monotonicMs() i64 {
        if (comptime builtin.os.tag == .windows) return 0;
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(.MONOTONIC, &ts) == 0) {
            return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
        }
        return 0;
    }

    /// Parse the run of leading ASCII digits of `s` as a usize (0 if none).
    fn parseLeadingUint(s: []const u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
            n = n *| 10 +| (s[i] - '0');
        }
        return n;
    }

    /// Find .git directory by walking up from cwd, supporting standard `.git/`
    /// directories as well as git worktrees and submodules (`.git` files with
    /// `gitdir: <path>`).
    fn findGitDir(self: *GitModule, cwd: []const u8) ?[]const u8 {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (cwd.len == 0 or cwd.len > path_buf.len) return null;
        var current = path_buf[0..cwd.len];
        @memcpy(current, cwd);

        while (true) {
            var git_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const git_entry_path = std.fmt.bufPrint(&git_path_buf, "{s}/.git", .{current}) catch return null;

            // 1. Standard .git directory containing HEAD
            var head_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (std.fmt.bufPrint(&head_buf, "{s}/HEAD", .{git_entry_path})) |head_path| {
                if (std.Io.Dir.cwd().openFile(std.Options.debug_io, head_path, .{})) |file| {
                    file.close(std.Options.debug_io);
                    return self.allocator.dupe(u8, git_entry_path) catch null;
                } else |_| {}
            } else |_| {}

            // 2. Git worktree / submodule: .git is a regular file containing "gitdir: <path>"
            if (self.readFileContentBounded(git_entry_path, 4096)) |dot_git_content| {
                defer self.allocator.free(dot_git_content);
                const trimmed = std.mem.trim(u8, dot_git_content, &std.ascii.whitespace);
                if (std.mem.startsWith(u8, trimmed, "gitdir:")) {
                    const raw_target = std.mem.trim(u8, trimmed["gitdir:".len..], &std.ascii.whitespace);
                    if (raw_target.len > 0) {
                        var resolved_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                        const resolved = if (std.fs.path.isAbsolute(raw_target))
                            raw_target
                        else
                            std.fmt.bufPrint(&resolved_buf, "{s}/{s}", .{ current, raw_target }) catch null;
                        if (resolved) |gitdir| {
                            if (std.fmt.bufPrint(&head_buf, "{s}/HEAD", .{gitdir})) |wt_head| {
                                if (std.Io.Dir.cwd().openFile(std.Options.debug_io, wt_head, .{})) |file| {
                                    file.close(std.Options.debug_io);
                                    return self.allocator.dupe(u8, gitdir) catch null;
                                } else |_| {}
                            } else |_| {}
                        }
                    }
                }
            } else |_| {}

            // Go up one level
            const parent = std.fs.path.dirname(current) orelse return null;
            if (parent.len == current.len) return null;
            current = path_buf[0..parent.len];
        }
    }

    fn isSafeGitRef(ref: []const u8) bool {
        if (ref.len == 0 or ref[0] == '/' or ref[0] == '\\') return false;
        if (std.mem.indexOfScalar(u8, ref, 0) != null) return false;
        if (std.mem.indexOf(u8, ref, "..") != null) return false;
        return true;
    }

    /// Read current branch name from .git/HEAD
    fn readBranch(self: *GitModule, git_dir: []const u8) ![]const u8 {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const head_path = try std.fmt.bufPrint(&path_buf, "{s}/HEAD", .{git_dir});

        const content = try self.readFileContentBounded(head_path, 4096);
        defer self.allocator.free(content);

        const trimmed = std.mem.trim(u8, content, &std.ascii.whitespace);

        // HEAD contains "ref: refs/heads/<branch>" for a normal branch
        const prefix = "ref: refs/heads/";
        if (std.mem.startsWith(u8, trimmed, prefix)) {
            return try self.allocator.dupe(u8, trimmed[prefix.len..]);
        }

        // Detached HEAD — return short hash
        if (trimmed.len >= 7) {
            return try self.allocator.dupe(u8, trimmed[0..7]);
        }

        return error.InvalidHead;
    }

    /// Read current commit hash (supports loose refs, worktree commondir, and packed-refs)
    fn readCommitHash(self: *GitModule, git_dir: []const u8) ![]const u8 {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const head_path = try std.fmt.bufPrint(&path_buf, "{s}/HEAD", .{git_dir});

        const head_content = try self.readFileContentBounded(head_path, 4096);
        defer self.allocator.free(head_content);

        const trimmed = std.mem.trim(u8, head_content, &std.ascii.whitespace);

        // If HEAD is a ref, validate it and resolve loose ref or packed-refs
        const prefix = "ref: ";
        if (std.mem.startsWith(u8, trimmed, prefix)) {
            const ref = std.mem.trim(u8, trimmed[prefix.len..], &std.ascii.whitespace);
            if (!isSafeGitRef(ref)) return error.InvalidHash;

            // Try loose ref in git_dir first
            var ref_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (std.fmt.bufPrint(&ref_path_buf, "{s}/{s}", .{ git_dir, ref })) |ref_path| {
                if (self.readFileContentBounded(ref_path, 128)) |hash_content| {
                    defer self.allocator.free(hash_content);
                    const hash = std.mem.trim(u8, hash_content, &std.ascii.whitespace);
                    if (hash.len >= 7) return try self.allocator.dupe(u8, hash[0..7]);
                } else |_| {}
            } else |_| {}

            // Fall back to packed-refs in git_dir
            if (self.lookupPackedRef(git_dir, ref)) |hash| return hash;

            // For git worktrees, check commondir (loose ref and packed-refs)
            if (self.resolveCommonDir(git_dir)) |common_dir| {
                defer self.allocator.free(common_dir);
                if (std.fmt.bufPrint(&ref_path_buf, "{s}/{s}", .{ common_dir, ref })) |ref_path| {
                    if (self.readFileContentBounded(ref_path, 128)) |hash_content| {
                        defer self.allocator.free(hash_content);
                        const hash = std.mem.trim(u8, hash_content, &std.ascii.whitespace);
                        if (hash.len >= 7) return try self.allocator.dupe(u8, hash[0..7]);
                    } else |_| {}
                } else |_| {}
                if (self.lookupPackedRef(common_dir, ref)) |hash| return hash;
            }

            return error.InvalidHash;
        }

        // Detached HEAD — hash is directly in HEAD
        if (trimmed.len >= 7) {
            return try self.allocator.dupe(u8, trimmed[0..7]);
        }

        return error.InvalidHash;
    }

    fn resolveCommonDir(self: *GitModule, git_dir: []const u8) ?[]u8 {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const commondir_path = std.fmt.bufPrint(&path_buf, "{s}/commondir", .{git_dir}) catch return null;
        const content = self.readFileContentBounded(commondir_path, 4096) catch return null;
        defer self.allocator.free(content);
        const rel = std.mem.trim(u8, content, &std.ascii.whitespace);
        if (rel.len == 0) return null;
        if (std.fs.path.isAbsolute(rel)) return self.allocator.dupe(u8, rel) catch null;
        return std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ git_dir, rel }) catch null;
    }

    fn lookupPackedRef(self: *GitModule, base_dir: []const u8, target_ref: []const u8) ?[]const u8 {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const packed_path = std.fmt.bufPrint(&path_buf, "{s}/packed-refs", .{base_dir}) catch return null;
        const content = self.readFileContentBounded(packed_path, 2 * 1024 * 1024) catch return null;
        defer self.allocator.free(content);

        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, &std.ascii.whitespace);
            if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
            const sep = std.mem.indexOfAny(u8, line, " \t") orelse continue;
            const hash = line[0..sep];
            const ref = std.mem.trim(u8, line[sep + 1 ..], " \t");
            if (std.mem.eql(u8, ref, target_ref) and hash.len >= 7) {
                return self.allocator.dupe(u8, hash[0..7]) catch null;
            }
        }
        return null;
    }

    /// Count stash entries from .git/logs/refs/stash without a 4 KB cap.
    fn countStashes(self: *GitModule, git_dir: []const u8) !usize {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const stash_log_path = try std.fmt.bufPrint(&path_buf, "{s}/logs/refs/stash", .{git_dir});

        const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, stash_log_path, .{}) catch {
            // Worktrees keep logs/refs/stash in commondir
            const common = self.resolveCommonDir(git_dir) orelse return 0;
            defer self.allocator.free(common);
            const common_stash = std.fmt.bufPrint(&path_buf, "{s}/logs/refs/stash", .{common}) catch return 0;
            const cf = std.Io.Dir.cwd().openFile(std.Options.debug_io, common_stash, .{}) catch return 0;
            defer cf.close(std.Options.debug_io);
            return countNonEmptyLines(cf);
        };
        defer file.close(std.Options.debug_io);
        return countNonEmptyLines(file);
    }

    fn countNonEmptyLines(file: std.Io.File) usize {
        var buf: [4096]u8 = undefined;
        var count: usize = 0;
        var line_has_bytes = false;
        while (true) {
            const n = file.readStreaming(std.Options.debug_io, &.{&buf}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => break,
            };
            if (n == 0) break;
            for (buf[0..n]) |c| {
                if (c == '\n') {
                    if (line_has_bytes) count += 1;
                    line_has_bytes = false;
                } else if (c != '\r') {
                    line_has_bytes = true;
                }
            }
        }
        if (line_has_bytes) count += 1;
        return count;
    }

    /// Read file content into an allocated buffer up to `max_bytes`
    fn readFileContentBounded(self: *GitModule, path: []const u8, max_bytes: usize) ![]const u8 {
        const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, path, .{}) catch return error.FileNotFound;
        defer file.close(std.Options.debug_io);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        var buf: [4096]u8 = undefined;
        while (out.items.len < max_bytes) {
            const want = @min(buf.len, max_bytes - out.items.len);
            const n = file.readStreaming(std.Options.debug_io, &.{buf[0..want]}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => break,
            };
            if (n == 0) break;
            try out.appendSlice(self.allocator, buf[0..n]);
        }

        return try out.toOwnedSlice(self.allocator);
    }

    /// Find git repository root from a given path
    pub fn findRepositoryRoot(self: *GitModule, start_path: []const u8) !?[]const u8 {
        var current_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const current_path = blk: {
            var path_z: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (start_path.len >= path_z.len) return error.NameTooLong;
            @memcpy(path_z[0..start_path.len], start_path);
            path_z[start_path.len] = 0;
            const result = std.c.realpath(path_z[0..start_path.len :0], &current_path_buf) orelse return error.FileNotFound;
            break :blk std.mem.span(@as([*:0]const u8, @ptrCast(result)));
        };

        var path = try self.allocator.dupe(u8, current_path);
        defer self.allocator.free(path);

        while (true) {
            var dir = std.Io.Dir.openDirAbsolute(std.Options.debug_io, path, .{}) catch break;
            defer dir.close(std.Options.debug_io);

            dir.access(std.Options.debug_io, ".git", .{}) catch {
                const parent = std.fs.path.dirname(path) orelse break;
                const parent_copy = try self.allocator.dupe(u8, parent);
                self.allocator.free(path);
                path = parent_copy;
                continue;
            };

            return try self.allocator.dupe(u8, path);
        }

        return null;
    }
};
