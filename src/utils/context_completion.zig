const std = @import("std");
const builtin = @import("builtin");

fn getenv(key: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(key) orelse return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(value)));
}

fn monotonicMs() i64 {
    if (comptime builtin.os.tag == .windows) return 0;
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) == 0) {
        return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    }
    return 0;
}

/// Run an external completion helper command with a bounded timeout and stdout
/// cap so unreachable daemons (docker, kubectl, slow git) never freeze typing.
pub fn runCommandWithTimeout(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    timeout_ms: i64,
    max_bytes: usize,
) ![]u8 {
    var child = try std.process.spawn(std.Options.debug_io, .{
        .argv = args,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    var waited = false;
    defer {
        if (!waited) {
            if (comptime builtin.os.tag != .windows) {
                if (child.id) |pid| {
                    _ = std.posix.kill(pid, std.posix.SIG.KILL) catch {};
                }
            }
            _ = child.wait(std.Options.debug_io) catch {};
        }
    }

    const stdout = child.stdout orelse return error.NoStdout;

    var output_buf = std.ArrayList(u8).empty;
    errdefer output_buf.deinit(allocator);

    if (comptime builtin.os.tag != .windows) {
        const deadline = monotonicMs() + timeout_ms;
        var read_buf: [4096]u8 = undefined;
        while (output_buf.items.len < max_bytes) {
            const remaining = deadline - monotonicMs();
            if (remaining <= 0) return error.Timeout;

            var fds = [_]std.posix.pollfd{.{
                .fd = stdout.handle,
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
                const n = std.posix.read(stdout.handle, &read_buf) catch |err| {
                    if (err == error.WouldBlock or err == error.Interrupted) continue;
                    break;
                };
                if (n == 0) break;
                const to_take = @min(n, max_bytes - output_buf.items.len);
                try output_buf.appendSlice(allocator, read_buf[0..to_take]);
            } else if ((fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                break;
            }
        }
    } else {
        var read_buf: [4096]u8 = undefined;
        while (output_buf.items.len < max_bytes) {
            const bytes_read = stdout.readStreaming(std.Options.debug_io, &.{&read_buf}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => break,
            };
            if (bytes_read == 0) break;
            const to_take = @min(bytes_read, max_bytes - output_buf.items.len);
            try output_buf.appendSlice(allocator, read_buf[0..to_take]);
        }
    }

    const term = child.wait(std.Options.debug_io) catch return error.WaitFailed;
    waited = true;
    const ok = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) return error.CommandFailed;

    return try output_buf.toOwnedSlice(allocator);
}

/// Context-Aware Completion
/// Provides intelligent completions based on the command being typed
pub const ContextCompletion = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) ContextCompletion {
        return .{ .allocator = allocator };
    }

    /// Detect the context and return appropriate completions
    pub fn complete(self: *ContextCompletion, line: []const u8, cursor_pos: usize) ![]CompletionItem {
        // Parse the line to understand context
        const context = self.parseContext(line, cursor_pos);

        return switch (context.kind) {
            .git_branch => try self.completeGitBranches(context.prefix),
            .git_remote => try self.completeGitRemotes(context.prefix),
            .git_file => try self.completeGitFiles(context.prefix),
            .git_tag => try self.completeGitTags(context.prefix),
            .git_subcommand => try self.completeGitSubcommands(context.prefix),
            .npm_script => try self.completeNpmScripts(context.prefix),
            .npm_subcommand => try self.completeNpmSubcommands(context.prefix),
            .docker_container => try self.completeDockerContainers(context.prefix),
            .docker_image => try self.completeDockerImages(context.prefix),
            .docker_subcommand => try self.completeDockerSubcommands(context.prefix),
            .kubectl_subcommand => try self.completeKubectlSubcommands(context.prefix),
            .kubectl_resource => try self.completeKubectlResources(context.prefix),
            .kubectl_namespace => try self.completeKubectlNamespaces(context.prefix),
            .pantry_env_subcommand => try self.completePantryEnvSubcommands(context.prefix),
            .pantry_subcommand => try self.completePantrySubcommands(context.prefix),
            .pantry_service => try self.completePantryServices(context.prefix),
            .environment_variable => try self.completeEnvVars(context.prefix),
            .variable_name => try self.completeVariableNames(context.prefix),
            .hostname => try self.completeHostnames(context.prefix),
            .option_flag => try self.completeOptions(context.command, context.prefix),
            .unknown => &[_]CompletionItem{},
        };
    }

    const Context = struct {
        kind: ContextKind,
        command: []const u8,
        prefix: []const u8,
    };

    const ContextKind = enum {
        git_branch,
        git_remote,
        git_file,
        git_tag,
        git_subcommand,
        npm_script,
        npm_subcommand,
        docker_container,
        docker_image,
        docker_subcommand,
        kubectl_subcommand,
        kubectl_resource,
        kubectl_namespace,
        pantry_env_subcommand,
        pantry_subcommand,
        pantry_service,
        environment_variable,
        variable_name,
        hostname,
        option_flag,
        unknown,
    };

    /// Parse command line to determine completion context
    fn parseContext(self: *ContextCompletion, line: []const u8, cursor_pos: usize) Context {
        _ = self;
        const raw_slice = line[0..@min(cursor_pos, line.len)];
        const has_trailing_space = raw_slice.len > 0 and (raw_slice[raw_slice.len - 1] == ' ' or raw_slice[raw_slice.len - 1] == '\t');
        const trimmed = std.mem.trim(u8, raw_slice, " \t");
        if (trimmed.len == 0) {
            return .{ .kind = .unknown, .command = "", .prefix = "" };
        }

        // Split into words
        var words_buf: [32][]const u8 = undefined;
        var word_count: usize = 0;
        var iter = std.mem.tokenizeAny(u8, trimmed, " \t");
        while (iter.next()) |word| {
            if (word_count < words_buf.len) {
                words_buf[word_count] = word;
                word_count += 1;
            }
        }

        if (word_count == 0) {
            return .{ .kind = .unknown, .command = "", .prefix = "" };
        }

        const words = words_buf[0..word_count];
        const cmd = words[0];
        const current_word = if (has_trailing_space)
            ""
        else if (word_count > 1)
            words[word_count - 1]
        else
            "";

        // Check for environment variable completion ($)
        if (current_word.len > 0 and current_word[0] == '$') {
            return .{
                .kind = .environment_variable,
                .command = cmd,
                .prefix = if (current_word.len > 1) current_word[1..] else "",
            };
        }

        // Check for option flag completion (-)
        if (current_word.len > 0 and current_word[0] == '-') {
            return .{
                .kind = .option_flag,
                .command = cmd,
                .prefix = current_word,
            };
        }

        // Git context
        if (std.mem.eql(u8, cmd, "git")) {
            if (word_count == 1 or (word_count == 2 and !has_trailing_space)) {
                return .{
                    .kind = .git_subcommand,
                    .command = "git",
                    .prefix = if (word_count > 1) words[1] else "",
                };
            }

            if (word_count >= 2) {
                const subcmd = words[1];

                // Branch operations
                if (std.mem.eql(u8, subcmd, "checkout") or
                    std.mem.eql(u8, subcmd, "switch") or
                    std.mem.eql(u8, subcmd, "merge") or
                    std.mem.eql(u8, subcmd, "rebase") or
                    std.mem.eql(u8, subcmd, "branch"))
                {
                    return .{
                        .kind = .git_branch,
                        .command = "git",
                        .prefix = current_word,
                    };
                }

                // Remote operations
                if (std.mem.eql(u8, subcmd, "push") or
                    std.mem.eql(u8, subcmd, "pull") or
                    std.mem.eql(u8, subcmd, "fetch"))
                {
                    if (word_count == 2 or (word_count == 3 and !has_trailing_space)) {
                        return .{
                            .kind = .git_remote,
                            .command = "git",
                            .prefix = if (word_count > 2) words[2] else "",
                        };
                    }
                    return .{
                        .kind = .git_branch,
                        .command = "git",
                        .prefix = current_word,
                    };
                }

                // Tag operations
                if (std.mem.eql(u8, subcmd, "tag")) {
                    return .{
                        .kind = .git_tag,
                        .command = "git",
                        .prefix = current_word,
                    };
                }

                // File operations
                if (std.mem.eql(u8, subcmd, "add") or
                    std.mem.eql(u8, subcmd, "diff") or
                    std.mem.eql(u8, subcmd, "restore") or
                    std.mem.eql(u8, subcmd, "rm"))
                {
                    return .{
                        .kind = .git_file,
                        .command = "git",
                        .prefix = current_word,
                    };
                }
            }
        }

        // npm context
        if (std.mem.eql(u8, cmd, "npm") or std.mem.eql(u8, cmd, "bun") or std.mem.eql(u8, cmd, "yarn") or std.mem.eql(u8, cmd, "pnpm")) {
            if (word_count == 1 or (word_count == 2 and !has_trailing_space)) {
                return .{
                    .kind = .npm_subcommand,
                    .command = cmd,
                    .prefix = if (word_count > 1) words[1] else "",
                };
            }

            if (word_count >= 2) {
                const subcmd = words[1];
                if (std.mem.eql(u8, subcmd, "run") or std.mem.eql(u8, subcmd, "run-script")) {
                    return .{
                        .kind = .npm_script,
                        .command = cmd,
                        .prefix = current_word,
                    };
                }
            }
        }

        // Docker context
        if (std.mem.eql(u8, cmd, "docker")) {
            if (word_count == 1 or (word_count == 2 and !has_trailing_space)) {
                return .{
                    .kind = .docker_subcommand,
                    .command = "docker",
                    .prefix = if (word_count > 1) words[1] else "",
                };
            }

            if (word_count >= 2) {
                const subcmd = words[1];

                // Container operations
                if (std.mem.eql(u8, subcmd, "start") or
                    std.mem.eql(u8, subcmd, "stop") or
                    std.mem.eql(u8, subcmd, "restart") or
                    std.mem.eql(u8, subcmd, "rm") or
                    std.mem.eql(u8, subcmd, "logs") or
                    std.mem.eql(u8, subcmd, "exec") or
                    std.mem.eql(u8, subcmd, "attach"))
                {
                    return .{
                        .kind = .docker_container,
                        .command = "docker",
                        .prefix = current_word,
                    };
                }

                // Image operations
                if (std.mem.eql(u8, subcmd, "run") or
                    std.mem.eql(u8, subcmd, "pull") or
                    std.mem.eql(u8, subcmd, "push") or
                    std.mem.eql(u8, subcmd, "rmi") or
                    std.mem.eql(u8, subcmd, "tag"))
                {
                    return .{
                        .kind = .docker_image,
                        .command = "docker",
                        .prefix = current_word,
                    };
                }
            }
        }

        // kubectl context
        if (std.mem.eql(u8, cmd, "kubectl") or std.mem.eql(u8, cmd, "k")) {
            if (word_count == 1 or (word_count == 2 and !has_trailing_space)) {
                return .{
                    .kind = .kubectl_subcommand,
                    .command = "kubectl",
                    .prefix = if (word_count > 1) words[1] else "",
                };
            }

            if (word_count >= 2) {
                const subcmd = words[1];

                // Resource operations
                if (std.mem.eql(u8, subcmd, "get") or
                    std.mem.eql(u8, subcmd, "describe") or
                    std.mem.eql(u8, subcmd, "delete") or
                    std.mem.eql(u8, subcmd, "edit") or
                    std.mem.eql(u8, subcmd, "apply") or
                    std.mem.eql(u8, subcmd, "create"))
                {
                    // Check for -n / --namespace flag right before current position
                    const prev_flag_opt: ?[]const u8 = if (has_trailing_space and word_count >= 2)
                        words[word_count - 1]
                    else if (!has_trailing_space and word_count >= 3)
                        words[word_count - 2]
                    else
                        null;
                    if (prev_flag_opt) |prev_word| {
                        if (std.mem.eql(u8, prev_word, "-n") or std.mem.eql(u8, prev_word, "--namespace")) {
                            return .{
                                .kind = .kubectl_namespace,
                                .command = "kubectl",
                                .prefix = current_word,
                            };
                        }
                    }
                    return .{
                        .kind = .kubectl_resource,
                        .command = "kubectl",
                        .prefix = current_word,
                    };
                }

                // Namespace selection
                if (std.mem.eql(u8, subcmd, "-n") or std.mem.eql(u8, subcmd, "--namespace")) {
                    return .{
                        .kind = .kubectl_namespace,
                        .command = "kubectl",
                        .prefix = current_word,
                    };
                }
            }
        }

        // pantry-env builtin context
        if (std.mem.eql(u8, cmd, "pantry-env")) {
            if (word_count == 1 or (word_count == 2 and !has_trailing_space)) {
                return .{
                    .kind = .pantry_env_subcommand,
                    .command = "pantry-env",
                    .prefix = if (word_count > 1) words[1] else "",
                };
            }
        }

        // pantry CLI context
        if (std.mem.eql(u8, cmd, "pantry")) {
            if (word_count == 1 or (word_count == 2 and !has_trailing_space)) {
                return .{
                    .kind = .pantry_subcommand,
                    .command = "pantry",
                    .prefix = if (word_count > 1) words[1] else "",
                };
            }

            if (word_count >= 2) {
                const subcmd = words[1];
                if (std.mem.eql(u8, subcmd, "start") or
                    std.mem.eql(u8, subcmd, "stop") or
                    std.mem.eql(u8, subcmd, "restart") or
                    std.mem.eql(u8, subcmd, "status") or
                    std.mem.eql(u8, subcmd, "logs") or
                    std.mem.eql(u8, subcmd, "enable") or
                    std.mem.eql(u8, subcmd, "disable") or
                    std.mem.eql(u8, subcmd, "inspect") or
                    std.mem.eql(u8, subcmd, "services:remove"))
                {
                    return .{
                        .kind = .pantry_service,
                        .command = "pantry",
                        .prefix = current_word,
                    };
                }
            }
        }

        // ssh/scp hostname completion
        if (std.mem.eql(u8, cmd, "ssh") or std.mem.eql(u8, cmd, "scp") or std.mem.eql(u8, cmd, "rsync")) {
            if (word_count >= 2) {
                // Check if current word might be a hostname
                if (!std.mem.startsWith(u8, current_word, "-")) {
                    return .{
                        .kind = .hostname,
                        .command = cmd,
                        .prefix = current_word,
                    };
                }
            }
        }

        return .{ .kind = .unknown, .command = cmd, .prefix = current_word };
    }

    // ========================================================================
    // Git Completions
    // ========================================================================

    fn completeGitBranches(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        var items_buf: [128]CompletionItem = undefined;
        var count: usize = 0;

        // Run: git branch --format='%(refname:short)'
        const result = self.runCommand(&[_][]const u8{ "git", "branch", "--format=%(refname:short)" }) catch return &[_]CompletionItem{};
        defer self.allocator.free(result);

        var line_iter = std.mem.splitScalar(u8, result, '\n');
        while (line_iter.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t*");
            if (trimmed.len > 0 and std.mem.startsWith(u8, trimmed, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, trimmed),
                    .description = "branch",
                    .kind = .git_branch,
                };
                count += 1;
            }
        }

        // Also add remote branches
        const remote_result = self.runCommand(&[_][]const u8{ "git", "branch", "-r", "--format=%(refname:short)" }) catch "";
        defer if (remote_result.len > 0) self.allocator.free(remote_result);

        if (remote_result.len > 0) {
            var remote_iter = std.mem.splitScalar(u8, remote_result, '\n');
            while (remote_iter.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \t");
                if (trimmed.len > 0 and std.mem.startsWith(u8, trimmed, prefix)) {
                    if (count >= items_buf.len) break;
                    items_buf[count] = .{
                        .text = try self.allocator.dupe(u8, trimmed),
                        .description = "remote",
                        .kind = .git_remote,
                    };
                    count += 1;
                }
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    fn completeGitRemotes(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        var items_buf: [32]CompletionItem = undefined;
        var count: usize = 0;

        const result = self.runCommand(&[_][]const u8{ "git", "remote" }) catch return &[_]CompletionItem{};
        defer self.allocator.free(result);

        var line_iter = std.mem.splitScalar(u8, result, '\n');
        while (line_iter.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len > 0 and std.mem.startsWith(u8, trimmed, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, trimmed),
                    .description = "remote",
                    .kind = .git_remote,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    fn completeGitTags(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        var items_buf: [128]CompletionItem = undefined;
        var count: usize = 0;

        const result = self.runCommand(&[_][]const u8{ "git", "tag" }) catch return &[_]CompletionItem{};
        defer self.allocator.free(result);

        var line_iter = std.mem.splitScalar(u8, result, '\n');
        while (line_iter.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len > 0 and std.mem.startsWith(u8, trimmed, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, trimmed),
                    .description = "tag",
                    .kind = .git_tag,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    fn completeGitFiles(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        var items_buf: [128]CompletionItem = undefined;
        var count: usize = 0;

        // Get modified files
        const status_result = self.runCommand(&[_][]const u8{ "git", "status", "--porcelain" }) catch "";
        defer if (status_result.len > 0) self.allocator.free(status_result);

        if (status_result.len > 0) {
            var line_iter = std.mem.splitScalar(u8, status_result, '\n');
            while (line_iter.next()) |line| {
                if (line.len < 4) continue;
                const file = std.mem.trim(u8, line[3..], " \t");
                if (file.len > 0 and std.mem.startsWith(u8, file, prefix)) {
                    if (count >= items_buf.len) break;
                    const status = line[0..2];
                    const desc = if (std.mem.eql(u8, status, "M ") or std.mem.eql(u8, status, " M"))
                        "modified"
                    else if (std.mem.eql(u8, status, "A ") or std.mem.eql(u8, status, "AM"))
                        "staged"
                    else if (std.mem.eql(u8, status, "??"))
                        "untracked"
                    else if (std.mem.eql(u8, status, "D ") or std.mem.eql(u8, status, " D"))
                        "deleted"
                    else
                        "changed";

                    items_buf[count] = .{
                        .text = try self.allocator.dupe(u8, file),
                        .description = desc,
                        .kind = .git_file,
                    };
                    count += 1;
                }
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    fn completeGitSubcommands(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        const subcommands = [_]struct { name: []const u8, desc: []const u8 }{
            .{ .name = "add", .desc = "Add file contents to index" },
            .{ .name = "bisect", .desc = "Binary search for bad commit" },
            .{ .name = "branch", .desc = "List, create, or delete branches" },
            .{ .name = "checkout", .desc = "Switch branches or restore files" },
            .{ .name = "cherry-pick", .desc = "Apply changes from commits" },
            .{ .name = "clone", .desc = "Clone a repository" },
            .{ .name = "commit", .desc = "Record changes to repository" },
            .{ .name = "diff", .desc = "Show changes between commits" },
            .{ .name = "fetch", .desc = "Download from remote" },
            .{ .name = "init", .desc = "Create empty repository" },
            .{ .name = "log", .desc = "Show commit logs" },
            .{ .name = "merge", .desc = "Join branches together" },
            .{ .name = "pull", .desc = "Fetch and merge remote" },
            .{ .name = "push", .desc = "Update remote refs" },
            .{ .name = "rebase", .desc = "Reapply commits on top" },
            .{ .name = "remote", .desc = "Manage remotes" },
            .{ .name = "reset", .desc = "Reset current HEAD" },
            .{ .name = "restore", .desc = "Restore working tree files" },
            .{ .name = "revert", .desc = "Revert commits" },
            .{ .name = "show", .desc = "Show objects" },
            .{ .name = "stash", .desc = "Stash changes" },
            .{ .name = "status", .desc = "Show working tree status" },
            .{ .name = "switch", .desc = "Switch branches" },
            .{ .name = "tag", .desc = "Create, list, or delete tags" },
        };

        var items_buf: [32]CompletionItem = undefined;
        var count: usize = 0;

        for (subcommands) |cmd| {
            if (std.mem.startsWith(u8, cmd.name, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, cmd.name),
                    .description = cmd.desc,
                    .kind = .command,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    // ========================================================================
    // npm Completions
    // ========================================================================

    pub fn completeNpmScripts(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        var items_buf: [64]CompletionItem = undefined;
        var count: usize = 0;

        // Try to read package.json
        const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, "package.json", .{}) catch return &[_]CompletionItem{};
        defer file.close(std.Options.debug_io);

        var buf: [16384]u8 = undefined;
        var total_read: usize = 0;
        while (total_read < buf.len) {
            const bytes_read = file.readStreaming(std.Options.debug_io, &.{buf[total_read..]}) catch break;
            if (bytes_read == 0) break;
            total_read += bytes_read;
        }
        const content = buf[0..total_read];

        // Find "scripts" section
        if (std.mem.indexOf(u8, content, "\"scripts\"")) |scripts_start| {
            if (std.mem.indexOfPos(u8, content, scripts_start, "{")) |brace_start| {
                if (std.mem.indexOfPos(u8, content, brace_start, "}")) |brace_end| {
                    const scripts_content = content[brace_start + 1 .. brace_end];

                    // Parse script names (simple parsing)
                    var iter = std.mem.splitScalar(u8, scripts_content, '\n');
                    while (iter.next()) |line| {
                        const trimmed = std.mem.trim(u8, line, " \t\",");
                        if (std.mem.indexOf(u8, trimmed, ":")) |colon_pos| {
                            const name = std.mem.trim(u8, trimmed[0..colon_pos], " \t\"");
                            if (name.len > 0 and std.mem.startsWith(u8, name, prefix)) {
                                if (count >= items_buf.len) break;
                                items_buf[count] = .{
                                    .text = try self.allocator.dupe(u8, name),
                                    .description = "script",
                                    .kind = .npm_script,
                                };
                                count += 1;
                            }
                        }
                    }
                }
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    fn completeNpmSubcommands(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        const subcommands = [_]struct { name: []const u8, desc: []const u8 }{
            .{ .name = "add", .desc = "Add a package" },
            .{ .name = "audit", .desc = "Security audit" },
            .{ .name = "build", .desc = "Build a package" },
            .{ .name = "ci", .desc = "Install from lock file" },
            .{ .name = "clean", .desc = "Clean cache" },
            .{ .name = "config", .desc = "Manage config" },
            .{ .name = "create", .desc = "Create a package" },
            .{ .name = "dedupe", .desc = "Reduce duplication" },
            .{ .name = "dev", .desc = "Development mode" },
            .{ .name = "exec", .desc = "Run a command" },
            .{ .name = "init", .desc = "Create package.json" },
            .{ .name = "install", .desc = "Install dependencies" },
            .{ .name = "link", .desc = "Symlink a package" },
            .{ .name = "list", .desc = "List installed packages" },
            .{ .name = "outdated", .desc = "Check for outdated" },
            .{ .name = "pack", .desc = "Create tarball" },
            .{ .name = "prune", .desc = "Remove unused" },
            .{ .name = "publish", .desc = "Publish package" },
            .{ .name = "remove", .desc = "Remove a package" },
            .{ .name = "run", .desc = "Run a script" },
            .{ .name = "search", .desc = "Search packages" },
            .{ .name = "start", .desc = "Start the app" },
            .{ .name = "test", .desc = "Run tests" },
            .{ .name = "uninstall", .desc = "Remove a package" },
            .{ .name = "update", .desc = "Update packages" },
            .{ .name = "version", .desc = "Bump version" },
        };

        var items_buf: [32]CompletionItem = undefined;
        var count: usize = 0;

        for (subcommands) |cmd| {
            if (std.mem.startsWith(u8, cmd.name, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, cmd.name),
                    .description = cmd.desc,
                    .kind = .command,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    // ========================================================================
    // Docker Completions
    // ========================================================================

    pub fn completeDockerContainers(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        var items_buf: [64]CompletionItem = undefined;
        var count: usize = 0;

        const result = self.runCommand(&[_][]const u8{ "docker", "ps", "-a", "--format", "{{.Names}}" }) catch return &[_]CompletionItem{};
        defer self.allocator.free(result);

        var line_iter = std.mem.splitScalar(u8, result, '\n');
        while (line_iter.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len > 0 and std.mem.startsWith(u8, trimmed, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, trimmed),
                    .description = "container",
                    .kind = .docker_container,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    pub fn completeDockerImages(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        var items_buf: [64]CompletionItem = undefined;
        var count: usize = 0;

        const result = self.runCommand(&[_][]const u8{ "docker", "images", "--format", "{{.Repository}}:{{.Tag}}" }) catch return &[_]CompletionItem{};
        defer self.allocator.free(result);

        var line_iter = std.mem.splitScalar(u8, result, '\n');
        while (line_iter.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len > 0 and !std.mem.eql(u8, trimmed, "<none>:<none>") and std.mem.startsWith(u8, trimmed, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, trimmed),
                    .description = "image",
                    .kind = .docker_image,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    fn completeDockerSubcommands(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        const subcommands = [_]struct { name: []const u8, desc: []const u8 }{
            .{ .name = "attach", .desc = "Attach to container" },
            .{ .name = "build", .desc = "Build an image" },
            .{ .name = "commit", .desc = "Create image from container" },
            .{ .name = "compose", .desc = "Docker Compose" },
            .{ .name = "cp", .desc = "Copy files" },
            .{ .name = "create", .desc = "Create container" },
            .{ .name = "exec", .desc = "Run command in container" },
            .{ .name = "images", .desc = "List images" },
            .{ .name = "info", .desc = "System info" },
            .{ .name = "inspect", .desc = "Return low-level info" },
            .{ .name = "kill", .desc = "Kill container" },
            .{ .name = "logs", .desc = "Fetch logs" },
            .{ .name = "network", .desc = "Manage networks" },
            .{ .name = "ps", .desc = "List containers" },
            .{ .name = "pull", .desc = "Pull image" },
            .{ .name = "push", .desc = "Push image" },
            .{ .name = "restart", .desc = "Restart container" },
            .{ .name = "rm", .desc = "Remove container" },
            .{ .name = "rmi", .desc = "Remove image" },
            .{ .name = "run", .desc = "Run a container" },
            .{ .name = "start", .desc = "Start container" },
            .{ .name = "stats", .desc = "Container stats" },
            .{ .name = "stop", .desc = "Stop container" },
            .{ .name = "system", .desc = "Manage Docker" },
            .{ .name = "tag", .desc = "Tag an image" },
            .{ .name = "top", .desc = "Display processes" },
            .{ .name = "volume", .desc = "Manage volumes" },
        };

        var items_buf: [32]CompletionItem = undefined;
        var count: usize = 0;

        for (subcommands) |cmd| {
            if (std.mem.startsWith(u8, cmd.name, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, cmd.name),
                    .description = cmd.desc,
                    .kind = .command,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    // ========================================================================
    // Environment Variable Completions
    // ========================================================================

    pub fn completeEnvVars(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        var items_buf: [128]CompletionItem = undefined;
        var count: usize = 0;

        // Common environment variables
        const common_vars = [_]struct { name: []const u8, desc: []const u8 }{
            .{ .name = "HOME", .desc = "Home directory" },
            .{ .name = "PATH", .desc = "Command search path" },
            .{ .name = "USER", .desc = "Current user" },
            .{ .name = "SHELL", .desc = "Current shell" },
            .{ .name = "PWD", .desc = "Current directory" },
            .{ .name = "OLDPWD", .desc = "Previous directory" },
            .{ .name = "TERM", .desc = "Terminal type" },
            .{ .name = "EDITOR", .desc = "Default editor" },
            .{ .name = "VISUAL", .desc = "Visual editor" },
            .{ .name = "LANG", .desc = "Language setting" },
            .{ .name = "LC_ALL", .desc = "Locale override" },
            .{ .name = "DISPLAY", .desc = "X display" },
            .{ .name = "SSH_AUTH_SOCK", .desc = "SSH agent socket" },
            .{ .name = "HOSTNAME", .desc = "Machine hostname" },
            .{ .name = "LOGNAME", .desc = "Login name" },
            .{ .name = "UID", .desc = "User ID" },
            .{ .name = "GID", .desc = "Group ID" },
            .{ .name = "TMPDIR", .desc = "Temp directory" },
            .{ .name = "XDG_CONFIG_HOME", .desc = "Config directory" },
            .{ .name = "XDG_DATA_HOME", .desc = "Data directory" },
            .{ .name = "XDG_CACHE_HOME", .desc = "Cache directory" },
        };

        for (common_vars) |v| {
            if (std.mem.startsWith(u8, v.name, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, v.name),
                    .description = v.desc,
                    .kind = .env_variable,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    // ========================================================================
    // Option/Flag Completions
    // ========================================================================

    /// Type for option definitions used by completion
    const OptionDef = struct { name: []const u8, desc: []const u8 };

    pub fn completeOptions(self: *ContextCompletion, command: []const u8, prefix: []const u8) ![]CompletionItem {
        var items_buf: [32]CompletionItem = undefined;
        var count: usize = 0;

        // Get the appropriate options array based on command
        const options: []const OptionDef = if (std.mem.eql(u8, command, "ls"))
            &ls_options
        else if (std.mem.eql(u8, command, "grep"))
            &grep_options
        else if (std.mem.eql(u8, command, "find"))
            &find_options
        else if (std.mem.eql(u8, command, "curl"))
            &curl_options
        else if (std.mem.eql(u8, command, "pantry-env"))
            &pantry_env_options
        else if (std.mem.eql(u8, command, "pantry"))
            &pantry_options
        else if (std.mem.eql(u8, command, "den"))
            &den_options
        else
            return &[_]CompletionItem{};

        for (options) |opt| {
            if (std.mem.startsWith(u8, opt.name, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, opt.name),
                    .description = opt.desc,
                    .kind = .option_flag,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    const ls_options = [_]OptionDef{
        .{ .name = "-a", .desc = "Include hidden files" },
        .{ .name = "-l", .desc = "Long format" },
        .{ .name = "-h", .desc = "Human readable sizes" },
        .{ .name = "-R", .desc = "Recursive listing" },
        .{ .name = "-t", .desc = "Sort by time" },
        .{ .name = "-S", .desc = "Sort by size" },
        .{ .name = "-r", .desc = "Reverse order" },
        .{ .name = "-1", .desc = "One file per line" },
        .{ .name = "--color", .desc = "Colorized output" },
        .{ .name = "--all", .desc = "Include hidden files" },
        .{ .name = "--human-readable", .desc = "Human readable sizes" },
    };

    const grep_options = [_]OptionDef{
        .{ .name = "-i", .desc = "Case insensitive" },
        .{ .name = "-r", .desc = "Recursive search" },
        .{ .name = "-n", .desc = "Show line numbers" },
        .{ .name = "-v", .desc = "Invert match" },
        .{ .name = "-c", .desc = "Count matches" },
        .{ .name = "-l", .desc = "List files only" },
        .{ .name = "-E", .desc = "Extended regex" },
        .{ .name = "-o", .desc = "Show only matching" },
        .{ .name = "--color", .desc = "Colorized output" },
        .{ .name = "--include", .desc = "Include pattern" },
        .{ .name = "--exclude", .desc = "Exclude pattern" },
    };

    const find_options = [_]OptionDef{
        .{ .name = "-name", .desc = "Name pattern" },
        .{ .name = "-type", .desc = "File type" },
        .{ .name = "-size", .desc = "File size" },
        .{ .name = "-mtime", .desc = "Modified time" },
        .{ .name = "-exec", .desc = "Execute command" },
        .{ .name = "-print", .desc = "Print path" },
        .{ .name = "-delete", .desc = "Delete files" },
        .{ .name = "-maxdepth", .desc = "Max depth" },
        .{ .name = "-mindepth", .desc = "Min depth" },
    };

    const curl_options = [_]OptionDef{
        .{ .name = "-X", .desc = "HTTP method" },
        .{ .name = "-H", .desc = "Header" },
        .{ .name = "-d", .desc = "Data" },
        .{ .name = "-o", .desc = "Output file" },
        .{ .name = "-O", .desc = "Save as remote name" },
        .{ .name = "-L", .desc = "Follow redirects" },
        .{ .name = "-s", .desc = "Silent mode" },
        .{ .name = "-v", .desc = "Verbose" },
        .{ .name = "-i", .desc = "Include headers" },
        .{ .name = "--json", .desc = "JSON content type" },
    };

    // ========================================================================
    // kubectl Completions
    // ========================================================================

    fn completeKubectlSubcommands(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        const subcommands = [_]struct { name: []const u8, desc: []const u8 }{
            .{ .name = "get", .desc = "Display resources" },
            .{ .name = "describe", .desc = "Show details" },
            .{ .name = "create", .desc = "Create resource" },
            .{ .name = "apply", .desc = "Apply configuration" },
            .{ .name = "delete", .desc = "Delete resources" },
            .{ .name = "edit", .desc = "Edit resource" },
            .{ .name = "logs", .desc = "Print pod logs" },
            .{ .name = "exec", .desc = "Execute in container" },
            .{ .name = "port-forward", .desc = "Forward ports" },
            .{ .name = "cp", .desc = "Copy files" },
            .{ .name = "run", .desc = "Run image" },
            .{ .name = "expose", .desc = "Expose as service" },
            .{ .name = "scale", .desc = "Scale resources" },
            .{ .name = "rollout", .desc = "Manage rollouts" },
            .{ .name = "set", .desc = "Set values" },
            .{ .name = "label", .desc = "Update labels" },
            .{ .name = "annotate", .desc = "Update annotations" },
            .{ .name = "config", .desc = "Modify kubeconfig" },
            .{ .name = "cluster-info", .desc = "Cluster info" },
            .{ .name = "top", .desc = "Resource usage" },
            .{ .name = "auth", .desc = "Authorization" },
            .{ .name = "debug", .desc = "Debug cluster" },
            .{ .name = "diff", .desc = "Diff configurations" },
            .{ .name = "kustomize", .desc = "Kustomize build" },
            .{ .name = "wait", .desc = "Wait for condition" },
        };

        var items_buf: [32]CompletionItem = undefined;
        var count: usize = 0;

        for (subcommands) |cmd| {
            if (std.mem.startsWith(u8, cmd.name, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, cmd.name),
                    .description = cmd.desc,
                    .kind = .command,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    fn completeKubectlResources(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        const resources = [_]struct { name: []const u8, desc: []const u8 }{
            .{ .name = "pods", .desc = "Pod resources" },
            .{ .name = "pod", .desc = "Pod resource" },
            .{ .name = "po", .desc = "Pod (short)" },
            .{ .name = "services", .desc = "Service resources" },
            .{ .name = "service", .desc = "Service resource" },
            .{ .name = "svc", .desc = "Service (short)" },
            .{ .name = "deployments", .desc = "Deployment resources" },
            .{ .name = "deployment", .desc = "Deployment resource" },
            .{ .name = "deploy", .desc = "Deployment (short)" },
            .{ .name = "replicasets", .desc = "ReplicaSet resources" },
            .{ .name = "rs", .desc = "ReplicaSet (short)" },
            .{ .name = "statefulsets", .desc = "StatefulSet resources" },
            .{ .name = "sts", .desc = "StatefulSet (short)" },
            .{ .name = "daemonsets", .desc = "DaemonSet resources" },
            .{ .name = "ds", .desc = "DaemonSet (short)" },
            .{ .name = "configmaps", .desc = "ConfigMap resources" },
            .{ .name = "cm", .desc = "ConfigMap (short)" },
            .{ .name = "secrets", .desc = "Secret resources" },
            .{ .name = "namespaces", .desc = "Namespace resources" },
            .{ .name = "ns", .desc = "Namespace (short)" },
            .{ .name = "nodes", .desc = "Node resources" },
            .{ .name = "no", .desc = "Node (short)" },
            .{ .name = "ingresses", .desc = "Ingress resources" },
            .{ .name = "ing", .desc = "Ingress (short)" },
            .{ .name = "persistentvolumes", .desc = "PV resources" },
            .{ .name = "pv", .desc = "PV (short)" },
            .{ .name = "persistentvolumeclaims", .desc = "PVC resources" },
            .{ .name = "pvc", .desc = "PVC (short)" },
            .{ .name = "jobs", .desc = "Job resources" },
            .{ .name = "cronjobs", .desc = "CronJob resources" },
            .{ .name = "cj", .desc = "CronJob (short)" },
            .{ .name = "events", .desc = "Event resources" },
            .{ .name = "all", .desc = "All resources" },
        };

        var items_buf: [64]CompletionItem = undefined;
        var count: usize = 0;

        for (resources) |res| {
            if (std.mem.startsWith(u8, res.name, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, res.name),
                    .description = res.desc,
                    .kind = .command,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    fn completeKubectlNamespaces(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        var items_buf: [64]CompletionItem = undefined;
        var count: usize = 0;

        // Try to get namespaces from kubectl
        const result = self.runCommand(&[_][]const u8{ "kubectl", "get", "namespaces", "-o", "jsonpath={.items[*].metadata.name}" }) catch "";
        defer if (result.len > 0) self.allocator.free(result);

        if (result.len > 0) {
            var ns_iter = std.mem.splitScalar(u8, result, ' ');
            while (ns_iter.next()) |ns| {
                const trimmed = std.mem.trim(u8, ns, " \t\n");
                if (trimmed.len > 0 and std.mem.startsWith(u8, trimmed, prefix)) {
                    if (count >= items_buf.len) break;
                    items_buf[count] = .{
                        .text = try self.allocator.dupe(u8, trimmed),
                        .description = "namespace",
                        .kind = .command,
                    };
                    count += 1;
                }
            }
        }

        // Add common namespaces as fallback
        if (count == 0) {
            const common_ns = [_][]const u8{ "default", "kube-system", "kube-public", "kube-node-lease" };
            for (common_ns) |ns| {
                if (std.mem.startsWith(u8, ns, prefix)) {
                    if (count >= items_buf.len) break;
                    items_buf[count] = .{
                        .text = try self.allocator.dupe(u8, ns),
                        .description = "namespace",
                        .kind = .command,
                    };
                    count += 1;
                }
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    const pantry_env_options = [_]OptionDef{
        .{ .name = "--no-install", .desc = "Skip automatic pantry install on activate" },
        .{ .name = "--install", .desc = "Allow automatic pantry install on activate" },
        .{ .name = "-h", .desc = "Show pantry-env help" },
        .{ .name = "--help", .desc = "Show pantry-env help" },
    };

    const pantry_options = [_]OptionDef{
        .{ .name = "-h", .desc = "Show help" },
        .{ .name = "--help", .desc = "Show help" },
        .{ .name = "-V", .desc = "Show version" },
        .{ .name = "--version", .desc = "Show version" },
        .{ .name = "--json", .desc = "Output machine-readable JSON" },
        .{ .name = "--no-install", .desc = "Skip installing missing packages" },
        .{ .name = "--dir", .desc = "Target project directory" },
        .{ .name = "--yes", .desc = "Skip interactive confirmations" },
        .{ .name = "--global", .desc = "Operate on global packages" },
    };

    const den_options = [_]OptionDef{
        .{ .name = "--pantry", .desc = "Enable optional Pantry integration" },
        .{ .name = "--no-pantry", .desc = "Disable Pantry integration" },
        .{ .name = "--config", .desc = "Load explicit den.jsonc config file" },
        .{ .name = "--norc", .desc = "Skip loading startup/config files" },
        .{ .name = "-c", .desc = "Execute command string and exit" },
        .{ .name = "-i", .desc = "Force interactive mode" },
        .{ .name = "-l", .desc = "Start as a login shell" },
        .{ .name = "--login", .desc = "Start as a login shell" },
        .{ .name = "-v", .desc = "Print version" },
        .{ .name = "--version", .desc = "Print version" },
        .{ .name = "-h", .desc = "Show help" },
        .{ .name = "--help", .desc = "Show help" },
        .{ .name = "--serve", .desc = "Start distributed session server" },
        .{ .name = "--connect", .desc = "Connect to distributed session server" },
        .{ .name = "--lsp", .desc = "Run language server over stdio" },
    };

    fn completePantryEnvSubcommands(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        const subcommands = [_]struct { name: []const u8, desc: []const u8 }{
            .{ .name = "status", .desc = "Show integration status and active project" },
            .{ .name = "on", .desc = "Enable Pantry integration for this session" },
            .{ .name = "enable", .desc = "Enable Pantry integration for this session" },
            .{ .name = "off", .desc = "Deactivate and disable Pantry for this session" },
            .{ .name = "disable", .desc = "Deactivate and disable Pantry for this session" },
            .{ .name = "activate", .desc = "Explicitly activate a project directory" },
            .{ .name = "deactivate", .desc = "Deactivate the active project environment" },
            .{ .name = "reload", .desc = "Re-evaluate and reload the current project" },
            .{ .name = "help", .desc = "Show pantry-env usage" },
        };

        var items_buf: [16]CompletionItem = undefined;
        var count: usize = 0;

        for (subcommands) |sub| {
            if (std.mem.startsWith(u8, sub.name, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, sub.name),
                    .description = sub.desc,
                    .kind = .command,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    fn completePantrySubcommands(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        const subcommands = [_]struct { name: []const u8, desc: []const u8 }{
            .{ .name = "install", .desc = "Install project dependencies" },
            .{ .name = "add", .desc = "Add and install a package" },
            .{ .name = "remove", .desc = "Remove a package" },
            .{ .name = "update", .desc = "Update packages" },
            .{ .name = "outdated", .desc = "Check outdated dependencies" },
            .{ .name = "list", .desc = "List installed packages" },
            .{ .name = "tree", .desc = "Show dependency tree" },
            .{ .name = "why", .desc = "Explain why a package is installed" },
            .{ .name = "which", .desc = "Locate an executable" },
            .{ .name = "search", .desc = "Search package registry" },
            .{ .name = "info", .desc = "Show package info" },
            .{ .name = "run", .desc = "Run a project script" },
            .{ .name = "dev", .desc = "Run development script" },
            .{ .name = "build", .desc = "Run build script" },
            .{ .name = "test", .desc = "Run test script" },
            .{ .name = "scripts", .desc = "List project scripts" },
            .{ .name = "env", .desc = "Emit project environment" },
            .{ .name = "services", .desc = "List available services" },
            .{ .name = "start", .desc = "Start a managed service or group" },
            .{ .name = "stop", .desc = "Stop a managed service or group" },
            .{ .name = "restart", .desc = "Restart a managed service or group" },
            .{ .name = "status", .desc = "Show service status" },
            .{ .name = "logs", .desc = "View service logs" },
            .{ .name = "enable", .desc = "Enable service auto-start" },
            .{ .name = "disable", .desc = "Disable service auto-start" },
            .{ .name = "inspect", .desc = "Inspect service config and status" },
            .{ .name = "exec", .desc = "Run command in service environment" },
            .{ .name = "services:ports", .desc = "Show per-project service port assignments" },
            .{ .name = "services:prune", .desc = "Remove orphaned service units" },
            .{ .name = "services:remove", .desc = "Unload and delete a service unit" },
            .{ .name = "shell:integrate", .desc = "Install shell integration" },
            .{ .name = "init", .desc = "Initialize a new Pantry project" },
            .{ .name = "doctor", .desc = "Check Pantry environment health" },
            .{ .name = "clean", .desc = "Clean project artifacts" },
            .{ .name = "upgrade", .desc = "Upgrade Pantry CLI" },
        };

        var items_buf: [48]CompletionItem = undefined;
        var count: usize = 0;

        for (subcommands) |sub| {
            if (std.mem.startsWith(u8, sub.name, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, sub.name),
                    .description = sub.desc,
                    .kind = .command,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    fn completePantryServices(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        const services = [_]struct { name: []const u8, desc: []const u8 }{
            .{ .name = "postgres", .desc = "PostgreSQL database" },
            .{ .name = "redis", .desc = "Redis cache/store" },
            .{ .name = "mysql", .desc = "MySQL database" },
            .{ .name = "mariadb", .desc = "MariaDB database" },
            .{ .name = "mongodb", .desc = "MongoDB database" },
            .{ .name = "meilisearch", .desc = "Meilisearch engine" },
            .{ .name = "memcached", .desc = "Memcached cache" },
            .{ .name = "nginx", .desc = "Nginx web server" },
            .{ .name = "caddy", .desc = "Caddy web server" },
            .{ .name = "typesense", .desc = "Typesense search engine" },
            .{ .name = "valkey", .desc = "Valkey key-value store" },
            .{ .name = "nats", .desc = "NATS messaging" },
            .{ .name = "minio", .desc = "MinIO object storage" },
            .{ .name = "mailpit", .desc = "Mailpit email testing" },
            .{ .name = "ollama", .desc = "Ollama local LLM server" },
            .{ .name = "db", .desc = "Service group: databases" },
            .{ .name = "web", .desc = "Service group: web servers" },
            .{ .name = "queue", .desc = "Service group: message queues" },
            .{ .name = "monitoring", .desc = "Service group: observability" },
        };

        var items_buf: [32]CompletionItem = undefined;
        var count: usize = 0;

        for (services) |svc| {
            if (std.mem.startsWith(u8, svc.name, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, svc.name),
                    .description = svc.desc,
                    .kind = .command,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    // ========================================================================
    // Variable Name Completions
    // ========================================================================

    fn completeVariableNames(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        var items_buf: [128]CompletionItem = undefined;
        var count: usize = 0;

        // Shell special variables
        const special_vars = [_]struct { name: []const u8, desc: []const u8 }{
            .{ .name = "?", .desc = "Last exit status" },
            .{ .name = "$", .desc = "Current PID" },
            .{ .name = "!", .desc = "Last background PID" },
            .{ .name = "_", .desc = "Last argument" },
            .{ .name = "0", .desc = "Script name" },
            .{ .name = "#", .desc = "Argument count" },
            .{ .name = "@", .desc = "All arguments" },
            .{ .name = "*", .desc = "All arguments (single)" },
            .{ .name = "-", .desc = "Shell options" },
            .{ .name = "RANDOM", .desc = "Random number" },
            .{ .name = "SECONDS", .desc = "Seconds since start" },
            .{ .name = "LINENO", .desc = "Line number" },
            .{ .name = "PPID", .desc = "Parent PID" },
            .{ .name = "IFS", .desc = "Field separator" },
            .{ .name = "PS1", .desc = "Primary prompt" },
            .{ .name = "PS2", .desc = "Secondary prompt" },
            .{ .name = "HISTSIZE", .desc = "History size" },
            .{ .name = "HISTFILE", .desc = "History file" },
        };

        for (special_vars) |v| {
            if (std.mem.startsWith(u8, v.name, prefix)) {
                if (count >= items_buf.len) break;
                items_buf[count] = .{
                    .text = try self.allocator.dupe(u8, v.name),
                    .description = v.desc,
                    .kind = .env_variable,
                };
                count += 1;
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    // ========================================================================
    // Hostname Completions
    // ========================================================================

    fn completeHostnames(self: *ContextCompletion, prefix: []const u8) ![]CompletionItem {
        var items_buf: [128]CompletionItem = undefined;
        var count: usize = 0;

        // Try to read known hosts from ~/.ssh/known_hosts
        const home = getenv("HOME") orelse "";
        if (home.len > 0) {
            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const known_hosts_path = std.fmt.bufPrint(&path_buf, "{s}/.ssh/known_hosts", .{home}) catch "";

            if (known_hosts_path.len > 0) {
                const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, known_hosts_path, .{}) catch null;
                if (file) |f| {
                    defer f.close(std.Options.debug_io);

                    var buf: [8192]u8 = undefined;
                    var total_read: usize = 0;
                    while (total_read < buf.len) {
                        const n = f.readStreaming(std.Options.debug_io, &.{buf[total_read..]}) catch break;
                        if (n == 0) break;
                        total_read += n;
                    }

                    var line_iter = std.mem.splitScalar(u8, buf[0..total_read], '\n');
                    while (line_iter.next()) |line| {
                        // Skip hashed hosts (start with |)
                        if (line.len == 0 or line[0] == '#' or line[0] == '|') continue;

                        // Extract hostname (first field, comma-separated for multiple names)
                        const space_pos = std.mem.indexOfScalar(u8, line, ' ');
                        if (space_pos) |pos| {
                            const host_field = line[0..pos];
                            var host_iter = std.mem.splitScalar(u8, host_field, ',');
                            while (host_iter.next()) |host| {
                                // Remove [host]:port format
                                var hostname = host;
                                if (std.mem.startsWith(u8, hostname, "[")) {
                                    if (std.mem.indexOfScalar(u8, hostname, ']')) |bracket| {
                                        hostname = hostname[1..bracket];
                                    }
                                }

                                if (std.mem.startsWith(u8, hostname, prefix)) {
                                    if (count >= items_buf.len) break;
                                    // Check for duplicates
                                    var is_dup = false;
                                    for (items_buf[0..count]) |item| {
                                        if (std.mem.eql(u8, item.text, hostname)) {
                                            is_dup = true;
                                            break;
                                        }
                                    }
                                    if (!is_dup) {
                                        items_buf[count] = .{
                                            .text = try self.allocator.dupe(u8, hostname),
                                            .description = "known host",
                                            .kind = .command,
                                        };
                                        count += 1;
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Also try ~/.ssh/config for Host entries
            const config_path = std.fmt.bufPrint(&path_buf, "{s}/.ssh/config", .{home}) catch "";
            if (config_path.len > 0) {
                const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, config_path, .{}) catch null;
                if (file) |f| {
                    defer f.close(std.Options.debug_io);

                    var buf: [8192]u8 = undefined;
                    var total_read: usize = 0;
                    while (total_read < buf.len) {
                        const n = f.readStreaming(std.Options.debug_io, &.{buf[total_read..]}) catch break;
                        if (n == 0) break;
                        total_read += n;
                    }

                    var line_iter = std.mem.splitScalar(u8, buf[0..total_read], '\n');
                    while (line_iter.next()) |line| {
                        const trimmed = std.mem.trim(u8, line, " \t");
                        if (std.mem.startsWith(u8, trimmed, "Host ") or std.mem.startsWith(u8, trimmed, "Host\t")) {
                            const host_part = std.mem.trim(u8, trimmed["Host".len..], " \t");
                            // Skip patterns with wildcards
                            if (std.mem.indexOf(u8, host_part, "*") != null) continue;
                            if (std.mem.indexOf(u8, host_part, "?") != null) continue;

                            if (std.mem.startsWith(u8, host_part, prefix)) {
                                if (count >= items_buf.len) break;
                                // Check for duplicates
                                var is_dup = false;
                                for (items_buf[0..count]) |item| {
                                    if (std.mem.eql(u8, item.text, host_part)) {
                                        is_dup = true;
                                        break;
                                    }
                                }
                                if (!is_dup) {
                                    items_buf[count] = .{
                                        .text = try self.allocator.dupe(u8, host_part),
                                        .description = "ssh config",
                                        .kind = .command,
                                    };
                                    count += 1;
                                }
                            }
                        }
                    }
                }
            }
        }

        const items = try self.allocator.alloc(CompletionItem, count);
        @memcpy(items, items_buf[0..count]);
        return items;
    }

    // ========================================================================
    // Helper Functions
    // ========================================================================

    fn runCommand(self: *ContextCompletion, args: []const []const u8) ![]const u8 {
        return runCommandWithTimeout(self.allocator, args, 500, 256 * 1024);
    }
};

/// Completion item with description and kind
pub const CompletionItem = struct {
    text: []const u8,
    description: []const u8,
    kind: CompletionKind,
};

pub const CompletionKind = enum {
    command,
    file,
    directory,
    git_branch,
    git_remote,
    git_tag,
    git_file,
    npm_script,
    docker_container,
    docker_image,
    kubectl_resource,
    kubectl_namespace,
    env_variable,
    hostname,
    option_flag,
};

// Tests
test "ContextCompletion: parse git branch context" {
    const allocator = std.testing.allocator;
    var completer = ContextCompletion.init(allocator);

    const context = completer.parseContext("git checkout ma", 15);
    try std.testing.expect(context.kind == .git_branch);
    try std.testing.expectEqualStrings("ma", context.prefix);
}

test "ContextCompletion: parse git subcommand context" {
    const allocator = std.testing.allocator;
    var completer = ContextCompletion.init(allocator);

    const context = completer.parseContext("git co", 6);
    try std.testing.expect(context.kind == .git_subcommand);
    try std.testing.expectEqualStrings("co", context.prefix);
}

test "ContextCompletion: parse npm run context" {
    const allocator = std.testing.allocator;
    var completer = ContextCompletion.init(allocator);

    const context = completer.parseContext("npm run te", 10);
    try std.testing.expect(context.kind == .npm_script);
    try std.testing.expectEqualStrings("te", context.prefix);
}

test "ContextCompletion: parse docker container context" {
    const allocator = std.testing.allocator;
    var completer = ContextCompletion.init(allocator);

    const context = completer.parseContext("docker stop web", 15);
    try std.testing.expect(context.kind == .docker_container);
    try std.testing.expectEqualStrings("web", context.prefix);
}

test "ContextCompletion: parse env variable context" {
    const allocator = std.testing.allocator;
    var completer = ContextCompletion.init(allocator);

    const context = completer.parseContext("echo $HO", 8);
    try std.testing.expect(context.kind == .environment_variable);
    try std.testing.expectEqualStrings("HO", context.prefix);
}

test "ContextCompletion: parse option context" {
    const allocator = std.testing.allocator;
    var completer = ContextCompletion.init(allocator);

    const context = completer.parseContext("ls -l", 5);
    try std.testing.expect(context.kind == .option_flag);
    try std.testing.expectEqualStrings("-l", context.prefix);
}

test "ContextCompletion: pantry-env, pantry, and den completions" {
    const allocator = std.testing.allocator;
    var completer = ContextCompletion.init(allocator);

    // pantry-env subcommands
    const pe_ctx = completer.parseContext("pantry-env ac", 13);
    try std.testing.expect(pe_ctx.kind == .pantry_env_subcommand);
    try std.testing.expectEqualStrings("ac", pe_ctx.prefix);
    const pe_items = try completer.complete("pantry-env ac", 13);
    defer {
        for (pe_items) |item| allocator.free(item.text);
        allocator.free(pe_items);
    }
    try std.testing.expectEqual(@as(usize, 1), pe_items.len);
    try std.testing.expectEqualStrings("activate", pe_items[0].text);

    // pantry-env flags
    const pe_flag_items = try completer.complete("pantry-env activate --no", 24);
    defer {
        for (pe_flag_items) |item| allocator.free(item.text);
        allocator.free(pe_flag_items);
    }
    try std.testing.expectEqual(@as(usize, 1), pe_flag_items.len);
    try std.testing.expectEqualStrings("--no-install", pe_flag_items[0].text);

    // pantry subcommands
    const p_items = try completer.complete("pantry inst", 11);
    defer {
        for (p_items) |item| allocator.free(item.text);
        allocator.free(p_items);
    }
    try std.testing.expectEqual(@as(usize, 1), p_items.len);
    try std.testing.expectEqualStrings("install", p_items[0].text);

    // pantry services
    const svc_items = try completer.complete("pantry start red", 16);
    defer {
        for (svc_items) |item| allocator.free(item.text);
        allocator.free(svc_items);
    }
    try std.testing.expectEqual(@as(usize, 1), svc_items.len);
    try std.testing.expectEqualStrings("redis", svc_items[0].text);

    // den CLI flags
    const den_items = try completer.complete("den --pan", 9);
    defer {
        for (den_items) |item| allocator.free(item.text);
        allocator.free(den_items);
    }
    try std.testing.expectEqual(@as(usize, 1), den_items.len);
    try std.testing.expectEqualStrings("--pantry", den_items[0].text);
}
