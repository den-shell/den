const std = @import("std");
const types = @import("../types/mod.zig");
const IO = @import("../utils/io.zig").IO;
const Expansion = @import("../utils/expansion.zig").Expansion;
const expansion_mod = @import("../utils/expansion.zig");
const builtin = @import("builtin");
const common = @import("builtins/common.zig");
const c = common.c_exec;
const process = @import("../utils/process.zig");
const signals = @import("../utils/signals.zig");
const TypoCorrection = @import("../utils/typo_correction.zig").TypoCorrection;
const env_utils = @import("../utils/env.zig");
const networking = @import("networking.zig");
const redirection = @import("redirection.zig");
const builtins = @import("builtins/mod.zig");
const utilities = builtins.utilities;
const file_ops = builtins.file_ops;
const test_builtins = builtins.test_builtins;
const io_builtins = builtins.io_builtins;
const shell_builtins = builtins.shell_builtins;
const env_builtins = builtins.env_builtins;
const dir_builtins = builtins.dir_builtins;
const alias_builtins = builtins.alias_builtins;
const BuiltinContext = builtins.BuiltinContext;

// Forward declaration for Shell type
const Shell = @import("../shell.zig").Shell;
const autoload_builtin = @import("../shell/autoload_builtin.zig");
const variable_handling = @import("../shell/variable_handling.zig");
const platform = @import("../utils/platform.zig");
const builtin_names = @import("../utils/builtin_names.zig");
const shell_builtins_mod = @import("../shell/builtins.zig");
const shell_mod_for_arrays = variable_handling;

// Plugin hook types for command_not_found hook
const HookType = @import("../plugins/interface.zig").HookType;
const HookContext = @import("../plugins/interface.zig").HookContext;

// Re-export networking functions for use in this module
const openDevNet = networking.openDevNet;
const parseDevNetPath = networking.parseDevNetPath;
const parseIPv4 = networking.parseIPv4;
const parseIPv6 = networking.parseIPv6;

// C library extern declarations for environment manipulation (POSIX only)
pub const libc_env = if (builtin.os.tag != .windows) struct {
    pub extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    pub extern "c" fn unsetenv(name: [*:0]const u8) c_int;
} else struct {};

// Windows process access rights (for job control)
const PROCESS_TERMINATE: u32 = 0x0001;

// Networking code moved to networking.zig

/// Helper to execute control flow commands in a pipeline child process.
/// Isolated as a standalone function to avoid inferred error set conflicts.
fn executeControlFlowInPipeline(shell: *Shell, command: []const u8) void {
    shell.executeCommand(command) catch {};
}

/// Whether a word is even a candidate for auto-cd.
///
/// zsh's AUTO_CD applies to a bare word, so anything carrying arguments is a
/// command being run, not a directory being named.
pub fn shouldConsiderAutoCd(arg_count: usize) bool {
    return arg_count == 0;
}

/// Whether to auto-cd, given what the word turned out to be.
///
/// A real command always wins. Otherwise a directory in the working directory
/// silently swallows a command of the same name, which is how `pantry`,
/// `docs`, `build` and `test` stopped working inside checkouts that have a
/// directory by that name.
pub fn shouldAutoCd(is_directory: bool, exists_in_path: bool) bool {
    return is_directory and !exists_in_path;
}

/// Return true if `word` is a valid POSIX shell variable assignment `NAME=...`.
fn isAssignmentWord(word: []const u8) bool {
    const eq_pos = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    if (eq_pos == 0) return false;
    const name = word[0..eq_pos];
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    }
    return true;
}

fn isRestrictedVarName(name: []const u8) bool {
    return std.mem.eql(u8, name, "PATH") or
        std.mem.eql(u8, name, "SHELL") or
        std.mem.eql(u8, name, "ENV") or
        std.mem.eql(u8, name, "BASH_ENV");
}

pub const Executor = struct {
    allocator: std.mem.Allocator,
    environment: *std.StringHashMap([]const u8),
    shell: ?*Shell, // Optional reference to shell for options

    fn setCEnv(self: *Executor, name: []const u8, value: []const u8) void {
        if (comptime builtin.os.tag == .windows) return;
        const nz = self.allocator.dupeSentinel(u8, name, 0) catch return;
        defer self.allocator.free(nz);
        const vz = self.allocator.dupeSentinel(u8, value, 0) catch return;
        defer self.allocator.free(vz);
        _ = libc_env.setenv(nz, vz, 1);
    }

    fn unsetCEnv(self: *Executor, name: []const u8) void {
        if (comptime builtin.os.tag == .windows) return;
        const nz = self.allocator.dupeSentinel(u8, name, 0) catch return;
        defer self.allocator.free(nz);
        _ = libc_env.unsetenv(nz);
    }

    /// Initialize an executor without a shell reference.
    /// Used for standalone command execution.
    pub fn init(allocator: std.mem.Allocator, environment: *std.StringHashMap([]const u8)) Executor {
        return .{
            .allocator = allocator,
            .environment = environment,
            .shell = null,
        };
    }

    /// Initialize an executor with a shell reference.
    /// Provides access to shell state like directory stack, aliases, and options.
    pub fn initWithShell(allocator: std.mem.Allocator, environment: *std.StringHashMap([]const u8), shell: *Shell) Executor {
        return .{
            .allocator = allocator,
            .environment = environment,
            .shell = shell,
        };
    }

    /// Cleanup resources
    pub fn deinit(_: *Executor) void {}

    /// Execute a command chain, handling operators like && and ||.
    /// Returns the exit code of the last executed command.
    pub fn executeChain(self: *Executor, chain: *types.CommandChain) !i32 {
        if (chain.commands.len == 0) return 0;

        // Determine if this chain contains && or || operators (AND-OR list).
        // Per POSIX, errexit should not apply to the result of an AND-OR list.
        if (self.shell) |shell| {
            var has_and_or = false;
            for (chain.operators) |op| {
                if (op == .and_op or op == .or_op) {
                    has_and_or = true;
                    break;
                }
            }
            shell.last_chain_had_and_or = has_and_or;
        }

        // Single command - execute directly
        if (chain.commands.len == 1) {
            const exit_code = try self.executeCommand(&chain.commands[0]);

            // Update shell's last_exit_code and execute ERR trap if command failed
            if (self.shell) |shell| {
                shell.last_exit_code = exit_code;
                // A simple command sets PIPESTATUS to a one-element array == $?.
                const ps = [_]i32{exit_code};
                shell.setPipeStatus(&ps);
                if (exit_code != 0) {
                    shell.executeErrTrap();
                }
            }

            return exit_code;
        }

        // Multiple commands - handle operators
        var last_exit_code: i32 = 0;
        var i: usize = 0;

        while (i < chain.commands.len) {
            // Nothing after an `exit` runs.
            if (self.shell) |shell| {
                if (shell.exit_requested) break;
            }

            // Check if we should execute this command based on previous operator
            if (i > 0) {
                const prev_op = chain.operators[i - 1];
                switch (prev_op) {
                    .and_op => {
                        // && - only execute if previous succeeded
                        if (last_exit_code != 0) {
                            // Skip this command but continue checking subsequent operators
                            i += 1;
                            continue;
                        }
                    },
                    .or_op => {
                        // || - only execute if previous failed
                        if (last_exit_code == 0) {
                            // Skip this command but continue checking subsequent operators
                            i += 1;
                            continue;
                        }
                    },
                    .pipe => {
                        // Pipe handling - execute pipeline
                        const pipeline_start = i - 1;
                        var pipeline_end = i;

                        // Find the end of the pipeline
                        while (pipeline_end < chain.operators.len and
                            chain.operators[pipeline_end] == .pipe)
                        {
                            pipeline_end += 1;
                        }

                        // Execute the pipeline
                        last_exit_code = try self.executePipeline(chain.commands[pipeline_start .. pipeline_end + 1]);

                        // Skip to the end of the pipeline
                        i = pipeline_end + 1;

                        // Update $? and fire ERR trap / errexit (SH-4)
                        if (self.shell) |shell| {
                            shell.last_exit_code = last_exit_code;
                            const in_and_or_chain = (pipeline_start > 0 and (chain.operators[pipeline_start - 1] == .and_op or chain.operators[pipeline_start - 1] == .or_op)) or
                                (pipeline_end < chain.operators.len and (chain.operators[pipeline_end] == .and_op or chain.operators[pipeline_end] == .or_op));
                            if (last_exit_code != 0 and !in_and_or_chain) {
                                shell.executeErrTrap();
                                if (shell.option_errexit) {
                                    try IO.eprint("den: command failed with exit code {d} (errexit enabled)\n", .{last_exit_code});
                                    if (shell.current_line > 0) {
                                        try IO.eprint("den: line {d}\n", .{shell.current_line});
                                    }
                                    return last_exit_code;
                                }
                            }
                        }
                        continue;
                    },
                    .semicolon, .background => {
                        // ; and & - always execute next command
                        // Background handling is implemented below in the execute logic
                    },
                }
            }

            // Check if this command starts a pipeline
            if (i < chain.operators.len and chain.operators[i] == .pipe) {
                const pipeline_start = i;
                var pipeline_end = i;

                // Find the end of the pipeline
                while (pipeline_end < chain.operators.len and
                    chain.operators[pipeline_end] == .pipe)
                {
                    pipeline_end += 1;
                }

                // Execute the pipeline
                last_exit_code = try self.executePipeline(chain.commands[pipeline_start .. pipeline_end + 1]);

                // Skip to the end of the pipeline
                i = pipeline_end + 1;

                // Update $? and fire ERR trap / errexit (SH-4)
                if (self.shell) |shell| {
                    shell.last_exit_code = last_exit_code;
                    const in_and_or_chain = (pipeline_start > 0 and (chain.operators[pipeline_start - 1] == .and_op or chain.operators[pipeline_start - 1] == .or_op)) or
                        (pipeline_end < chain.operators.len and (chain.operators[pipeline_end] == .and_op or chain.operators[pipeline_end] == .or_op));
                    if (last_exit_code != 0 and !in_and_or_chain) {
                        shell.executeErrTrap();
                        if (shell.option_errexit) {
                            try IO.eprint("den: command failed with exit code {d} (errexit enabled)\n", .{last_exit_code});
                            if (shell.current_line > 0) {
                                try IO.eprint("den: line {d}\n", .{shell.current_line});
                            }
                            return last_exit_code;
                        }
                    }
                }
                continue;
            }

            // Check if this command should run in background
            const run_in_background = i < chain.operators.len and chain.operators[i] == .background;

            if (run_in_background) {
                // Execute command in background (don't wait for it)
                try self.executeCommandBackground(&chain.commands[i]);
                last_exit_code = 0; // Background commands always return 0
            } else {
                // Execute single command normally
                last_exit_code = try self.executeCommand(&chain.commands[i]);

                // Update shell's last_exit_code and execute ERR trap if command failed
                if (self.shell) |shell| {
                    shell.last_exit_code = last_exit_code;
                    // A simple command sets PIPESTATUS to a one-element array == $?.
                    const ps = [_]i32{last_exit_code};
                    shell.setPipeStatus(&ps);
                    if (last_exit_code != 0) {
                        shell.executeErrTrap();
                    }

                    // Propagate break/continue from builtins up to enclosing loop
                    if (shell.break_levels > 0 or shell.continue_levels > 0) {
                        return last_exit_code;
                    }
                }

                // Check for errexit option (set -e)
                // Per POSIX, errexit should NOT trigger for commands that are
                // part of an && or || list — those operators handle errors themselves.
                if (self.shell) |shell| {
                    if (shell.option_errexit and last_exit_code != 0) {
                        const in_and_or_chain = (i > 0 and (chain.operators[i - 1] == .and_op or chain.operators[i - 1] == .or_op)) or
                            (i < chain.operators.len and (chain.operators[i] == .and_op or chain.operators[i] == .or_op));
                        if (!in_and_or_chain) {
                            // Exit on error if errexit is enabled
                            try IO.eprint("den: command failed with exit code {d} (errexit enabled)\n", .{last_exit_code});
                            if (shell.current_line > 0) {
                                try IO.eprint("den: line {d}\n", .{shell.current_line});
                            }
                            return last_exit_code;
                        }
                    }
                }
            }

            i += 1;
        }

        return last_exit_code;
    }

    /// Execute a pipeline of commands (e.g., "cmd1 | cmd2 | cmd3").
    /// Connects stdout of each command to stdin of the next.
    fn executePipeline(self: *Executor, commands: []types.ParsedCommand) !i32 {
        if (commands.len == 0) return 0;
        if (self.shell) |shell| {
            if (shell.line_editor) |editor| editor.reportWorkingDirectory(false);
        }
        // Expand every stage up-front (in the parent, before any fork) so each
        // segment sees variables set by earlier segments of the chain.
        for (commands) |*cmd| try self.ensureExpanded(cmd);
        if (commands.len == 1) return try self.executeCommand(&commands[0]);

        if (builtin.os.tag == .windows) {
            return try self.executePipelineWindows(commands);
        }
        return try self.executePipelinePosix(commands);
    }

    /// Windows-specific pipeline implementation using std.process.Child.
    fn executePipelineWindows(self: *Executor, commands: []types.ParsedCommand) !i32 {
        // Windows implementation using std.process.Child with pipes
        const num_pipes = commands.len - 1;
        if (num_pipes > 16) return error.TooManyPipes;

        // Spawn all commands as Child processes with pipe behavior
        var children_buffer: [17]std.process.Child = undefined;
        var argv_lists: [17]std.ArrayList([]const u8) = undefined;

        // Initialize argv lists
        for (0..commands.len) |i| {
            argv_lists[i] = .empty;
        }
        defer {
            for (0..commands.len) |i| {
                argv_lists[i].deinit(self.allocator);
            }
        }

        // Build argv and spawn children
        for (commands, 0..) |*cmd, i| {
            // Build argv list
            try argv_lists[i].append(self.allocator, cmd.name);
            for (cmd.args) |arg| {
                try argv_lists[i].append(self.allocator, arg);
            }

            // Determine behaviors
            var stdin_behavior: std.process.SpawnOptions.StdIo = if (i > 0) .pipe else .inherit;
            var stdout_behavior: std.process.SpawnOptions.StdIo = if (i < num_pipes) .pipe else .inherit;
            var stderr_behavior: std.process.SpawnOptions.StdIo = .inherit;

            // Handle explicit redirections to determine behaviors
            for (cmd.redirections) |redir| {
                switch (redir.kind) {
                    .output_truncate, .output_append, .output_clobber => {
                        if (redir.fd == 1) {
                            stdout_behavior = .ignore;
                        } else if (redir.fd == 2) {
                            stderr_behavior = .ignore;
                        }
                    },
                    .input => {
                        stdin_behavior = .ignore;
                    },
                    .input_output => {
                        if (redir.fd == 0) {
                            stdin_behavior = .ignore;
                        } else if (redir.fd == 1) {
                            stdout_behavior = .ignore;
                        }
                    },
                    .fd_duplicate => {
                        // Handle 2>&1 (stderr to stdout)
                        if (redir.fd == 2 and std.mem.eql(u8, redir.target, "1")) {
                            stderr_behavior = .inherit; // Will inherit stdout's destination
                        }
                    },
                    else => {},
                }
            }

            children_buffer[i] = std.process.spawn(std.Options.debug_io, .{
                .argv = argv_lists[i].items,
                .stdin = stdin_behavior,
                .stdout = stdout_behavior,
                .stderr = stderr_behavior,
            }) catch |err| return err;

            // Handle explicit file redirections after spawn
            for (cmd.redirections) |redir| {
                switch (redir.kind) {
                    .output_truncate, .output_append, .output_clobber => {
                        const file = try std.Io.Dir.cwd().createFile(std.Options.debug_io, redir.target, .{
                            .truncate = (redir.kind == .output_truncate or redir.kind == .output_clobber),
                        });
                        if (redir.fd == 1) {
                            children_buffer[i].stdout = file;
                        } else if (redir.fd == 2) {
                            children_buffer[i].stderr = file;
                        }
                    },
                    .input => {
                        const file = try std.Io.Dir.cwd().openFile(std.Options.debug_io, redir.target, .{});
                        children_buffer[i].stdin = file;
                    },
                    .input_output => {
                        const file = try std.Io.Dir.cwd().openFile(std.Options.debug_io, redir.target, .{ .mode = .read_write });
                        // For <> the fd defaults to 0 (stdin) but can be specified
                        if (redir.fd == 0) {
                            children_buffer[i].stdin = file;
                        } else if (redir.fd == 1) {
                            children_buffer[i].stdout = file;
                        }
                    },
                    else => {},
                }
            }

            // Connect pipes between processes
            if (i > 0 and children_buffer[i - 1].stdout != null) {
                children_buffer[i].stdin = children_buffer[i - 1].stdout.?;
            }
        }

        // Wait for all children
        var last_status: i32 = 0;
        var pipefail_status: i32 = 0;
        for (0..commands.len) |i| {
            const term = try children_buffer[i].wait(std.Options.debug_io);
            const status: i32 = switch (term) {
                .exited => |code| code,
                else => 1,
            };
            last_status = status;
            // For pipefail: track rightmost non-zero exit status
            if (status != 0) {
                pipefail_status = status;
            }
        }

        // Handle pipefail option
        if (self.shell) |shell| {
            if (shell.option_pipefail and pipefail_status != 0) {
                return pipefail_status;
            }
        }

        return last_status;
    }

    fn executePipelinePosix(self: *Executor, commands: []types.ParsedCommand) !i32 {
        const num_pipes = commands.len - 1;
        const pipes = try self.allocator.alloc([2]std.posix.fd_t, num_pipes);
        defer self.allocator.free(pipes);
        var pipes_created: usize = 0;
        errdefer {
            for (pipes[0..pipes_created]) |fds| {
                _ = std.c.close(fds[0]);
                _ = std.c.close(fds[1]);
            }
        }

        // Create all pipes
        for (0..num_pipes) |i| {
            var fds: [2]std.posix.fd_t = undefined;
            if (std.c.pipe(&fds) != 0) return error.Unexpected;
            pipes[i] = fds;
            pipes_created = i + 1;
        }

        const pids = try self.allocator.alloc(std.posix.pid_t, commands.len);
        defer self.allocator.free(pids);
        var spawned: usize = 0;
        errdefer {
            // Reap any children already forked before returning an error
            for (pids[0..spawned]) |pid| {
                var st: c_int = 0;
                _ = process.waitpidIntr(pid, &st, 0);
            }
        }

        const is_interactive = if (self.shell) |s| s.is_interactive else false;
        const shell_pgid: std.posix.pid_t = if (is_interactive) (process.getProcessGroup(0) catch std.c.getpid()) else 0;
        var pipeline_pgid: std.posix.pid_t = 0;

        defer if (is_interactive and pipeline_pgid > 0) {
            signals.setForegroundPgrp(shell_pgid);
        };

        for (commands, 0..) |*cmd, i| {
            const fork_ret = std.c.fork();
            if (fork_ret < 0) return error.Unexpected;
            const pid: std.posix.pid_t = @intCast(fork_ret);

            if (pid == 0) {
                // Child process: join pipeline process group BEFORE resetting SIGTTOU/handlers
                if (is_interactive) {
                    const target_pgid = if (i == 0) std.c.getpid() else pipeline_pgid;
                    _ = std.c.setpgid(0, target_pgid);
                    if (i == 0) signals.setForegroundPgrp(target_pgid);
                }
                signals.resetHandlers() catch {};

                // Child process — dup2 failures must terminate immediately;
                // returning an error would continue with unredirected fds.

                // Set up stdin from previous pipe
                if (i > 0) {
                    if (std.c.dup2(pipes[i - 1][0], std.posix.STDIN_FILENO) < 0) std.c._exit(1);
                }

                // Set up stdout to next pipe
                if (i < num_pipes) {
                    if (std.c.dup2(pipes[i][1], std.posix.STDOUT_FILENO) < 0) std.c._exit(1);
                }

                // Close all pipe fds in child
                for (0..num_pipes) |j| {
                    _ = std.c.close(pipes[j][0]);
                    _ = std.c.close(pipes[j][1]);
                }

                // Execute the command
                // Check if this is a control flow construct (while, for, if, until, case)
                if (self.isControlFlowKeyword(cmd.name)) {
                    if (cmd.redirections.len > 0) {
                        self.applyRedirections(cmd.redirections) catch {
                            std.c._exit(1);
                        };
                    }
                    // Reconstruct the full command string and execute via shell
                    if (self.shell) |shell| {
                        var buf = std.ArrayList(u8).empty;
                        defer buf.deinit(self.allocator);
                        buf.appendSlice(self.allocator, cmd.name) catch std.c._exit(1);
                        for (cmd.args) |arg| {
                            buf.append(self.allocator, ' ') catch std.c._exit(1);
                            buf.appendSlice(self.allocator, arg) catch std.c._exit(1);
                        }
                        executeControlFlowInPipeline(shell, buf.items);
                        std.c._exit(@intCast(if (shell.last_exit_code >= 0) @as(u32, @intCast(shell.last_exit_code)) & 0xff else 1));
                    } else {
                        std.c._exit(1);
                    }
                } else if (self.shell != null and
                    (self.shell.?.function_manager.hasFunction(cmd.name) or
                        self.shell.?.resolveAutoload(cmd.name) == .defined))
                {
                    if (cmd.redirections.len > 0) {
                        self.applyRedirections(cmd.redirections) catch {
                            std.c._exit(1);
                        };
                    }
                    // User-defined function in pipeline
                    const shell = self.shell.?;
                    const exit_code = shell.function_manager.executeFunction(shell, cmd.name, cmd.args) catch 1;
                    std.c._exit(@intCast(if (exit_code >= 0) @as(u32, @intCast(exit_code)) & 0xff else 1));
                } else if (self.isBuiltin(cmd.name)) {
                    // Apply redirections for builtins in pipelines
                    if (cmd.redirections.len > 0) {
                        self.applyRedirections(cmd.redirections) catch {
                            std.c._exit(1);
                        };
                    }
                    const exit_code = self.executeBuiltin(cmd) catch 1;
                    std.c._exit(@intCast(@as(u32, @bitCast(exit_code)) & 0xff));
                } else if (isAssignmentWord(cmd.name)) {
                    // Prefix assignment in a pipeline stage (e.g. `FOO=1 env | cat`)
                    const exit_code = self.executeCommand(cmd) catch 1;
                    std.c._exit(@intCast(@as(u32, @bitCast(exit_code)) & 0xff));
                } else {
                    _ = try self.executeExternalInChild(cmd);
                    // executeExternalInChild normally execves and never returns;
                    // if it does return, exit explicitly.
                    std.c._exit(0);
                }
            } else {
                // Parent - store pid and assign to shared pipeline process group
                pids[i] = pid;
                spawned = i + 1;
                if (is_interactive) {
                    if (i == 0) {
                        pipeline_pgid = pid;
                        _ = std.c.setpgid(pid, pid);
                        signals.setForegroundPgrp(pid);
                    } else {
                        _ = std.c.setpgid(pid, pipeline_pgid);
                    }
                }
            }
        }

        // Parent: close all pipes before waiting so children observe EOF/SIGPIPE
        for (pipes[0..num_pipes]) |fds| {
            _ = std.c.close(fds[0]);
            _ = std.c.close(fds[1]);
        }
        pipes_created = 0;

        // Wait for all children and collect PIPESTATUS
        var last_status: i32 = 0;
        var pipefail_status: i32 = 0;
        const pipestatus = try self.allocator.alloc(i32, commands.len);
        defer self.allocator.free(pipestatus);
        for (pids[0..commands.len], 0..) |pid, pi| {
            var wait_status: c_int = 0;
            if (comptime builtin.os.tag != .windows) {
                _ = process.waitpidIntr(pid, &wait_status, 0);
            }
            const raw: u32 = @bitCast(wait_status);
            const status: i32 = if (std.posix.W.IFSIGNALED(raw))
                128 + @as(i32, @intCast(@backingInt(std.posix.W.TERMSIG(raw))))
            else
                @intCast(std.posix.W.EXITSTATUS(raw));
            last_status = status;
            pipestatus[pi] = status;
            if (status != 0) {
                pipefail_status = status;
            }
        }
        spawned = 0;

        // Set PIPESTATUS array in the shell (one element per pipeline stage).
        if (self.shell) |shell| {
            shell.setPipeStatus(pipestatus);

            if (shell.option_pipefail and pipefail_status != 0) {
                return pipefail_status;
            }
        }

        return last_status;
    }

    fn executeExternalInChild(self: *Executor, command: *types.ParsedCommand) !void {
        // Apply redirections before exec. This runs in a forked child, so a
        // failed redirection has to end the child rather than propagate: the
        // caller's `try` would unwind into parent-shaped code with the child
        // still running the shell.
        self.applyRedirections(command.redirections) catch {
            std.c._exit(1);
        };

        // Build argv (command name + args)
        const argv_len = 1 + command.args.len;
        var argv = try self.allocator.alloc(?[*:0]const u8, argv_len + 1);
        defer self.allocator.free(argv);

        // Allocate command name as null-terminated string
        const cmd_z = try self.allocator.dupeSentinel(u8, command.name, 0);
        defer self.allocator.free(cmd_z);
        argv[0] = cmd_z.ptr;

        // Allocate args as null-terminated strings
        var arg_zs = try self.allocator.alloc([:0]u8, command.args.len);
        var arg_zs_filled: usize = 0;
        defer {
            for (arg_zs[0..arg_zs_filled]) |arg_z| {
                self.allocator.free(arg_z);
            }
            self.allocator.free(arg_zs);
        }

        for (command.args, 0..) |arg, i| {
            arg_zs[i] = try self.allocator.dupeSentinel(u8, arg, 0);
            arg_zs_filled = i + 1;
            argv[i + 1] = arg_zs[i].ptr;
        }
        argv[argv_len] = null;

        // Exec (no fork - we're already in child)
        // Use C's environ directly which is updated by setenv/unsetenv
        _ = c.execvp(cmd_z.ptr, @ptrCast(argv.ptr));
        // execvp failed. Which way it failed matters: a directory or a file
        // without its executable bit is 126, not 127.
        std.c._exit(@intCast(reportUnrunnable(command.name)));
    }

    /// Report a command that could not be run, and give the status POSIX asks
    /// for: 126 when the file is there but cannot be executed, 127 only when
    /// nothing was found.
    ///
    /// den reported 127 for everything, so `./script.sh` without its executable
    /// bit looked like a misspelling rather than a permissions problem.
    ///
    /// Only a name containing a slash is examined. A bare word is a PATH lookup,
    /// and a non-executable file of that name sitting in the working directory
    /// was never a candidate -- bash says `command not found` there too.
    fn reportUnrunnable(name: []const u8) i32 {
        if (std.mem.indexOfScalar(u8, name, '/') != null and platform.fileExists(name)) {
            if (platform.isDirectory(name)) {
                IO.eprint("den: {s}: is a directory\n", .{name}) catch {};
                return 126;
            }
            if (!platform.isExecutable(name)) {
                IO.eprint("den: {s}: Permission denied\n", .{name}) catch {};
                return 126;
            }
        }
        IO.eprint("den: {s}: command not found\n", .{name}) catch {};
        return 127;
    }

    fn applyRedirections(self: *Executor, redirections: []types.Redirection) !void {
        // Restricted mode: block output redirections
        if (self.shell) |shell| {
            if (shell.option_restricted) {
                for (redirections) |redir| {
                    switch (redir.kind) {
                        .output_truncate, .output_append, .output_clobber => {
                            IO.eprint("den: output redirection restricted\n", .{}) catch {};
                            return error.RestrictedMode;
                        },
                        .fd_duplicate => {
                            // Block >&N redirections for stdout/stderr
                            if (redir.fd == 1 or redir.fd == 2) {
                                IO.eprint("den: output redirection restricted\n", .{}) catch {};
                                return error.RestrictedMode;
                            }
                        },
                        else => {},
                    }
                }
            }
        }

        // Build expansion context from shell if available (for heredocs/herestrings)
        const expansion_context: ?redirection.ExpansionContext = if (self.shell) |shell|
            .{
                .option_nounset = shell.option_nounset,
                .option_noclobber = shell.option_noclobber,
                .option_restricted = shell.option_restricted,
                .var_attributes = &shell.var_attributes,
                .arrays = &shell.arrays,
                .assoc_arrays = &shell.assoc_arrays,
            }
        else
            null;

        try redirection.applyRedirections(
            self.allocator,
            redirections,
            self.environment,
            expansion_context,
        );
    }

    /// Execute a single command, either as a builtin or external program.
    /// Handles shell options like xtrace (-x) and noexec (-n).
    /// Lazily expand a command's variables/braces/globs immediately before it
    /// executes. Multi-segment foreground chains defer expansion to here so a
    /// variable set in an earlier segment is visible to a later one
    /// (`export FOO=bar && echo $FOO`). Idempotent (guarded by command.expanded)
    /// and a no-op without a shell reference, e.g. backgrounded chains that were
    /// already expanded up-front.
    fn ensureExpanded(self: *Executor, command: *types.ParsedCommand) !void {
        if (command.expanded) return;
        if (self.shell) |shell| {
            try shell.expandCommand(command);
        }
    }

    pub fn executeCommand(self: *Executor, command: *types.ParsedCommand) !i32 {
        if (self.shell) |shell| {
            if (shell.line_editor) |editor| editor.reportWorkingDirectory(false);
        }

        // Expand this segment now (deferred from the shell for chains) so it
        // sees the environment mutated by earlier segments.
        try self.ensureExpanded(command);

        // Handle set -x (xtrace): print command before execution
        if (self.shell) |shell| {
            if (shell.option_xtrace) {
                // Print command with + prefix (like bash)
                try IO.eprint("+ {s}", .{command.name});
                for (command.args) |arg| {
                    try IO.eprint(" {s}", .{arg});
                }
                try IO.eprint("\n", .{});
            }

            // Handle set -n (noexec): don't execute, just return success
            if (shell.option_noexec) {
                return 0;
            }
        }

        // Empty command name (e.g. from $(exit 42) expanding to "") is a no-op.
        // Preserve the current exit code like bash does.
        // Exception: bare redirections like "> file" should still be applied.
        if (command.name.len == 0) {
            if (command.redirections.len > 0) {
                // Restricted mode: block output redirections even for bare redirections
                if (self.shell) |shell| {
                    if (shell.option_restricted) {
                        for (command.redirections) |redir| {
                            switch (redir.kind) {
                                .output_truncate, .output_append, .output_clobber, .input_output => {
                                    IO.eprint("den: output redirection restricted\n", .{}) catch {};
                                    return 1;
                                },
                                else => {},
                            }
                        }
                    }
                }

                // Bare redirections: apply through applyRedirections so noclobber,
                // clobber (>|), read-write (<>), custom FDs, and /dev/tcp all work
                // consistently, then restore stdio.
                if (comptime builtin.os.tag != .windows) {
                    var saved = redirection.SavedFds.save();
                    defer saved.restore();
                    self.applyRedirections(command.redirections) catch {
                        return 1;
                    };
                }
                return 0;
            }
            if (self.shell) |shell| {
                return shell.last_exit_code;
            }
            return 0;
        }

        // `!` negates the command that follows it.
        //
        // This was handled only when `!` was the first word of the whole input,
        // so it worked for `! false` and not for `true && ! false`, where `!`
        // was looked up as a command and reported as not found with status 127.
        // Done here so it applies wherever a command can appear.
        if (std.mem.eql(u8, command.name, "!") and command.args.len > 0) {
            // Shares the argument and redirection slices with `command`, which
            // still owns them; this is a view for dispatch, not a copy to free.
            var inner = command.*;
            inner.name = command.args[0];
            inner.args = command.args[1..];

            const status = try self.executeCommand(&inner);
            return if (status == 0) 1 else 0;
        }

        // `name=(...)` and `name+=(...)`: an array assignment. The tokenizer keeps
        // it as a single word, so it reaches here wherever a command can appear --
        // in an and-or chain, a pipeline, a loop body. Before this it only worked
        // as a whole line, recognised by the shell before the parser saw it, so
        // `true && a=(x) && echo done` assigned nothing and ran nothing.
        if (self.shell) |shell| {
            if (variable_handling.isArrayAssignment(command.name)) {
                shell_mod_for_arrays.executeArrayAssignment(shell, command.name) catch {
                    IO.eprint("den: {s}: invalid array assignment\n", .{command.name}) catch {};
                    return 1;
                };
                return shell.last_exit_code;
            }
        }

        // Handle leading variable assignment(s):
        //   - Bare assignments: `A=1 B=2` (persist in shell; only sync C env if exported or allexport)
        //   - Prefix assignments: `FOO=1 BAR=2 cmd args...` (scoped ONLY to `cmd` and its child env)
        if (isAssignmentWord(command.name)) {
            // Count how many leading args are also assignment words
            var cmd_arg_idx: usize = 0;
            while (cmd_arg_idx < command.args.len and isAssignmentWord(command.args[cmd_arg_idx])) : (cmd_arg_idx += 1) {}

            const total_assigns = 1 + cmd_arg_idx;

            if (cmd_arg_idx == command.args.len) {
                // Pure assignment command (no command word follows): persist in shell.
                if (command.redirections.len > 0 and builtin.os.tag != .windows) {
                    var saved = redirection.SavedFds.save();
                    defer saved.restore();
                    self.applyRedirections(command.redirections) catch return 1;
                }
                for (0..total_assigns) |ai| {
                    const word = if (ai == 0) command.name else command.args[ai - 1];
                    const eq_pos = std.mem.indexOfScalar(u8, word, '=').?;
                    const var_name = word[0..eq_pos];
                    const value = word[eq_pos + 1 ..];

                    if (self.shell) |shell| {
                        if (shell.option_restricted and isRestrictedVarName(var_name)) {
                            IO.eprint("den: {s}: restricted: cannot modify in restricted mode\n", .{var_name}) catch {};
                            return 1;
                        }
                        shell.setVariableValue(var_name, value) catch |err| {
                            if (err == error.ReadonlyVariable) return 1;
                            return 1;
                        };
                        // Only export to C environ if the variable is already exported
                        const is_exported = (if (shell.var_attributes.get(var_name)) |a| a.exported else false) or
                            (if (builtin.os.tag != .windows) blk: {
                                const nz = self.allocator.dupeSentinel(u8, var_name, 0) catch break :blk false;
                                defer self.allocator.free(nz);
                                break :blk std.c.getenv(nz) != null;
                            } else false);
                        if (is_exported) {
                            self.setCEnv(var_name, value);
                        }
                    }
                }
                return command.cmd_sub_exit_code orelse 0;
            }

            // Prefix assignments before a command (`FOO=1 BAR=2 cmd args...`):
            // Temporarily apply assignments for ONLY this command, then restore both
            // shell environment and C environ unconditionally.
            const SavedVar = struct {
                name: []const u8,
                had_shell_val: bool,
                old_shell_val: ?[]u8,
                had_local_val: bool,
                old_local_val: ?[]u8,
                had_c_env: bool,
                old_c_env: ?[]u8,
            };
            const saved_vars = try self.allocator.alloc(SavedVar, total_assigns);
            defer self.allocator.free(saved_vars);
            var applied_count: usize = 0;

            defer {
                // Restore in reverse order so duplicate prefix assignments (FOO=1 FOO=2 cmd)
                // unwind back to the original pre-command state.
                var ri = applied_count;
                while (ri > 0) {
                    ri -= 1;
                    const sv = saved_vars[ri];
                    if (self.shell) |shell| {
                        if (sv.had_local_val) {
                            if (shell.function_manager.currentFrame()) |frame| {
                                if (frame.local_vars.getPtr(sv.name)) |vp| {
                                    if (sv.old_local_val) |ov| {
                                        const copy = self.allocator.dupe(u8, ov) catch null;
                                        if (copy) |c_val| {
                                            self.allocator.free(vp.*);
                                            vp.* = c_val;
                                        }
                                    }
                                }
                            }
                        }
                        if (sv.had_shell_val) {
                            if (sv.old_shell_val) |ov| {
                                if (shell.environment.getPtr(sv.name)) |vp| {
                                    if (self.allocator.dupe(u8, ov)) |c_val| {
                                        self.allocator.free(vp.*);
                                        vp.* = c_val;
                                    } else |_| {}
                                } else {
                                    const k = self.allocator.dupe(u8, sv.name) catch null;
                                    const v = self.allocator.dupe(u8, ov) catch null;
                                    if (k != null and v != null) {
                                        shell.environment.put(k.?, v.?) catch {
                                            self.allocator.free(k.?);
                                            self.allocator.free(v.?);
                                        };
                                    } else {
                                        if (k) |kk| self.allocator.free(kk);
                                        if (v) |vv| self.allocator.free(vv);
                                    }
                                }
                            }
                        } else {
                            if (shell.environment.fetchRemove(sv.name)) |removed| {
                                self.allocator.free(removed.key);
                                self.allocator.free(removed.value);
                            }
                        }
                    }
                    if (sv.had_c_env) {
                        if (sv.old_c_env) |oc| self.setCEnv(sv.name, oc);
                    } else {
                        self.unsetCEnv(sv.name);
                    }
                    if (sv.old_shell_val) |ov| self.allocator.free(ov);
                    if (sv.old_local_val) |ov| self.allocator.free(ov);
                    if (sv.old_c_env) |oc| self.allocator.free(oc);
                }
            }

            for (0..total_assigns) |ai| {
                const word = if (ai == 0) command.name else command.args[ai - 1];
                const eq_pos = std.mem.indexOfScalar(u8, word, '=').?;
                const var_name = word[0..eq_pos];
                const value = word[eq_pos + 1 ..];

                if (self.shell) |shell| {
                    if (shell.option_restricted and isRestrictedVarName(var_name)) {
                        IO.eprint("den: {s}: restricted: cannot modify in restricted mode\n", .{var_name}) catch {};
                        return 1;
                    }
                    if (shell.var_attributes.get(var_name)) |attrs| {
                        if (attrs.readonly) {
                            IO.eprint("den: {s}: readonly variable\n", .{var_name}) catch {};
                            return 1;
                        }
                    }
                }

                var sv = SavedVar{
                    .name = var_name,
                    .had_shell_val = false,
                    .old_shell_val = null,
                    .had_local_val = false,
                    .old_local_val = null,
                    .had_c_env = false,
                    .old_c_env = null,
                };
                if (self.shell) |shell| {
                    if (shell.function_manager.currentFrame()) |frame| {
                        if (frame.local_vars.get(var_name)) |lv| {
                            sv.had_local_val = true;
                            sv.old_local_val = try self.allocator.dupe(u8, lv);
                        }
                    }
                    if (shell.environment.get(var_name)) |ev| {
                        sv.had_shell_val = true;
                        sv.old_shell_val = try self.allocator.dupe(u8, ev);
                    }
                }
                if (comptime builtin.os.tag != .windows) {
                    const nz = try self.allocator.dupeSentinel(u8, var_name, 0);
                    defer self.allocator.free(nz);
                    if (std.c.getenv(nz)) |cv| {
                        sv.had_c_env = true;
                        sv.old_c_env = try self.allocator.dupe(u8, std.mem.span(@as([*:0]const u8, @ptrCast(cv))));
                    }
                }

                saved_vars[ai] = sv;
                applied_count = ai + 1;

                if (self.shell) |shell| {
                    shell.setVariableValue(var_name, value) catch |err| {
                        if (err == error.ReadonlyVariable) return 1;
                        return 1;
                    };
                }
                self.setCEnv(var_name, value);
            }

            var sub_cmd = command.*;
            sub_cmd.name = command.args[cmd_arg_idx];
            sub_cmd.args = command.args[cmd_arg_idx + 1 ..];
            return try self.executeCommand(&sub_cmd);
        }

        // Check if it's a user-defined function (POSIX: functions before builtins)
        if (self.shell) |shell| {
            // An `autoload`ed name is not a function until something calls it,
            // so its `fpath` file is read here, on that first call. Costs one
            // `count()` when nothing was ever autoloaded.
            if (!shell.function_manager.hasFunction(command.name)) {
                if (shell.resolveAutoload(command.name) == .missing_file) {
                    // zsh reports this rather than `command not found`, which is
                    // the more useful failure: the name was known, the path is
                    // wrong.
                    autoload_builtin.reportMissing(command.name);
                    return 1;
                }
            }
            if (shell.function_manager.hasFunction(command.name)) {
                // If function has redirections, save/restore fds around execution
                if (command.redirections.len > 0) {
                    var saved = redirection.SavedFds.save();
                    defer saved.restore();
                    self.applyRedirections(command.redirections) catch {
                        return 1;
                    };
                    const exit_code = shell.function_manager.executeFunction(shell, command.name, command.args) catch |err| {
                        try IO.eprint("den: function error: {}\n", .{err});
                        return 1;
                    };
                    return exit_code;
                }
                const exit_code = shell.function_manager.executeFunction(shell, command.name, command.args) catch |err| {
                    try IO.eprint("den: function error: {}\n", .{err});
                    return 1;
                };
                return exit_code;
            }
        }

        // Check if it's a builtin
        if (self.isBuiltin(command.name)) {
            // If builtin has redirections, save/restore file descriptors around execution.
            // We must NOT fork because builtins like cd, pushd, popd, export, etc.
            // need to affect the parent process state (working directory, environment, etc.).
            if (command.redirections.len > 0) {
                if (builtin.os.tag == .windows) {
                    // Windows: save/restore stdout/stderr instead of fork
                    return try self.executeBuiltinWithRedirectionsWindows(command);
                }

                var saved = redirection.SavedFds.save();
                self.applyRedirections(command.redirections) catch {
                    saved.restore();
                    return 1;
                };
                const result = self.executeBuiltin(command) catch 1;
                // exec with no args + redirections returns -2 to signal
                // that redirections should be kept permanent (not restored).
                if (result == -2) {
                    saved.discard();
                    return 0;
                }
                saved.restore();
                return result;
            }
            return try self.executeBuiltin(command);
        }

        // Auto-cd (like zsh): a bare directory name cds into it. Also handles
        // the multi-dot shorthand `...` -> `../..`, `....` -> `../../..` by
        // expanding it first so the directory check (and cd) see a real path.
        //
        // Only for a bare word with no arguments that is not also a command,
        // which is what zsh's AUTO_CD does. Without those two conditions a
        // directory in the working directory swallows a real command of the
        // same name: in a checkout holding `pantry/`, `pantry shell:lookup ...`
        // changed directory and exited 0 without running anything, and the same
        // went for `docs`, `build`, `test`, `git` and every other name a
        // directory commonly has. The command vanished silently, which is the
        // worst way for it to fail.
        if (shouldConsiderAutoCd(command.args.len)) {
            const many = try expansion_mod.expandManyDots(self.allocator, command.name);
            defer if (many) |m| self.allocator.free(m);
            const autocd_target = many orelse command.name;

            if (shouldAutoCd(try self.isDirectory(autocd_target), self.commandExistsInPath(command.name))) {
                var args = [_][]const u8{autocd_target};
                var redirections = [_]types.Redirection{};
                var cd_command = types.ParsedCommand{
                    .name = "cd",
                    .args = args[0..],
                    .redirections = redirections[0..],
                    .type = .builtin,
                };
                return try self.executeBuiltin(&cd_command);
            }
        }

        // Check for suffix alias (zsh-style: typing "hello.ts" runs "bun hello.ts")
        if (self.shell) |shell| {
            if (self.trySuffixAlias(shell, command)) |new_command| {
                var suffix_cmd = new_command;
                defer {
                    self.allocator.free(suffix_cmd.name);
                    for (suffix_cmd.args) |a| self.allocator.free(a);
                    self.allocator.free(suffix_cmd.args);
                }
                return try self.executeExternal(&suffix_cmd);
            }
        }

        // Execute external command
        return try self.executeExternal(command);
    }

    fn isDirectory(self: *Executor, path: []const u8) !bool {
        _ = self;

        // Handle special directory shortcuts
        if (std.mem.eql(u8, path, "..") or
            std.mem.eql(u8, path, "../") or
            std.mem.eql(u8, path, ".") or
            std.mem.eql(u8, path, "./") or
            std.mem.eql(u8, path, "-"))
        {
            return true;
        }

        // Handle tilde expansion
        if (path.len > 0 and path[0] == '~') {
            return true;
        }

        // Check if it's a valid directory path
        // Try to open as directory
        var dir = std.Io.Dir.cwd().openDir(std.Options.debug_io, path, .{}) catch {
            // Not a directory or doesn't exist
            return false;
        };
        dir.close(std.Options.debug_io);
        return true;
    }

    /// Check for suffix alias and return a transformed command if applicable.
    /// Suffix aliases allow typing "hello.ts" to run "bun hello.ts" (zsh-style).
    fn trySuffixAlias(self: *Executor, shell: *Shell, command: *types.ParsedCommand) ?types.ParsedCommand {
        const cmd_name = command.name;

        // Get file extension (everything after the last dot)
        const dot_pos = std.mem.lastIndexOfScalar(u8, cmd_name, '.') orelse return null;
        if (dot_pos == cmd_name.len - 1) return null; // Ends with dot, no extension

        const extension = cmd_name[dot_pos + 1 ..];

        // Look up the extension in suffix aliases
        const alias_cmd = shell.suffix_aliases.get(extension) orelse return null;

        // Check if the file exists (either as absolute path, relative path, or in current directory)
        const file_exists = blk: {
            // Check if it's an absolute path or relative path that exists
            std.Io.Dir.cwd().access(std.Options.debug_io, cmd_name, .{}) catch {
                break :blk false;
            };
            break :blk true;
        };

        // Only apply suffix alias if the file exists
        if (!file_exists) return null;

        // Build new args: [original_filename] + original args
        // We need to create a new args array with the filename as first arg
        var new_args = self.allocator.alloc([]const u8, command.args.len + 1) catch return null;

        // First arg is the original command name (the filename)
        new_args[0] = self.allocator.dupe(u8, cmd_name) catch {
            self.allocator.free(new_args);
            return null;
        };

        // Copy remaining original args
        for (command.args, 0..) |arg, i| {
            new_args[i + 1] = self.allocator.dupe(u8, arg) catch {
                // Clean up on error
                for (new_args[0 .. i + 1]) |a| self.allocator.free(a);
                self.allocator.free(new_args);
                return null;
            };
        }

        // Create new command with suffix alias as the command name
        const new_cmd_name = self.allocator.dupe(u8, alias_cmd) catch {
            for (new_args) |a| self.allocator.free(a);
            self.allocator.free(new_args);
            return null;
        };

        return types.ParsedCommand{
            .name = new_cmd_name,
            .args = new_args,
            .redirections = command.redirections,
            .type = .external,
        };
    }

    /// Check if a command name is a shell builtin.
    ///
    /// Differs from `isBuiltinStatic` only in also accepting a loadable builtin,
    /// which needs the shell. It used to carry a third copy of the name list,
    /// which is how `setopt` in a chain once resolved as a builtin here and then
    /// reported "not implemented".
    fn isBuiltin(self: *Executor, name: []const u8) bool {
        if (builtin_names.contains(name)) return true;
        if (self.shell) |shell| {
            if (shell.loadable_builtins.isEnabled(name)) return true;
        }
        return false;
    }

    /// Get a BuiltinContext for calling extracted builtins
    fn getBuiltinContext(self: *Executor) BuiltinContext {
        return BuiltinContext.initWithExecutor(
            self.allocator,
            self.environment,
            self.shell,
            isBuiltinStatic,
            executeCommandCallback,
            executeBuiltinCallback,
            executeExternalCallback,
            @ptrCast(self),
        );
    }

    /// Public static check for whether a name is a known builtin
    pub fn isBuiltinName(name: []const u8) bool {
        return isBuiltinStatic(name);
    }

    /// Static wrapper for isBuiltin callback
    fn isBuiltinStatic(name: []const u8) bool {
        // One list for every builtin, shell-level ones included. This held its
        // own ~134 names and then asked the Shell about the rest; both halves are
        // in `builtin_names` now, and `builtin_dispatch` has a test keeping its
        // routing list a subset of it.
        return builtin_names.contains(name);
    }

    /// Check if a command name is a control flow keyword (while, for, if, until, case, select)
    fn isControlFlowKeyword(_: *Executor, name: []const u8) bool {
        const cf_keywords = [_][]const u8{ "while", "for", "until", "if", "case", "select" };
        for (cf_keywords) |kw| {
            if (std.mem.eql(u8, name, kw)) return true;
        }
        return false;
    }

    /// Callback wrapper for command execution
    fn executeCommandCallback(ctx_ptr: *anyopaque, name: []const u8, args: [][]const u8) anyerror!i32 {
        const self: *Executor = @ptrCast(@alignCast(ctx_ptr));
        var cmd = types.ParsedCommand{
            .name = name,
            .args = args,
            .redirections = &[_]types.Redirection{},
        };
        return self.executeCommand(&cmd);
    }

    /// Callback wrapper for builtin execution
    fn executeBuiltinCallback(ctx_ptr: *anyopaque, cmd: *types.ParsedCommand) anyerror!i32 {
        const self: *Executor = @ptrCast(@alignCast(ctx_ptr));
        return self.executeBuiltin(cmd);
    }

    /// Callback wrapper for external command execution
    fn executeExternalCallback(ctx_ptr: *anyopaque, cmd: *types.ParsedCommand) anyerror!i32 {
        const self: *Executor = @ptrCast(@alignCast(ctx_ptr));
        return self.executeExternal(cmd);
    }

    /// Dispatch and execute a builtin command.
    pub fn executeBuiltin(self: *Executor, command: *types.ParsedCommand) !i32 {
        var ctx = self.getBuiltinContext();

        if (std.mem.eql(u8, command.name, "echo")) {
            return try io_builtins.echo(command);
        } else if (std.mem.eql(u8, command.name, "pwd")) {
            return try shell_builtins.pwd(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "cd")) {
            return try shell_builtins.cd(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "env")) {
            return try env_builtins.envCmd(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "export")) {
            return try env_builtins.exportBuiltin(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "set")) {
            return try env_builtins.set(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "unset")) {
            return try env_builtins.unset(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "true")) {
            return 0;
        } else if (std.mem.eql(u8, command.name, "false")) {
            return 1;
        } else if (std.mem.eql(u8, command.name, "test") or std.mem.eql(u8, command.name, "[")) {
            if (self.shell) |shell| {
                if (try shell.dispatchShellBuiltin(command)) |code| return code;
            }
            return try test_builtins.testBuiltin(command);
        } else if (std.mem.eql(u8, command.name, "[[")) {
            return try test_builtins.extendedTest(command, self.shell);
        } else if (std.mem.eql(u8, command.name, "which")) {
            return try builtins.command_builtins.which(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "type")) {
            return try builtins.command_builtins.typeBuiltin(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "help")) {
            // A topic goes to the per-command entries here. A bare `help` prints
            // the shell's own listing, which covers every builtin -- this one
            // covers about a third of them, and reaching it meant `help | less`
            // showed different, shorter output than plain `help`.
            if (command.args.len == 0) {
                if (self.shell) |shell| {
                    try shell_builtins_mod.builtinHelp(shell, command);
                    return shell.last_exit_code;
                }
            }
            return try builtins.help_system.helpCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "alias")) {
            return try alias_builtins.alias(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "unalias")) {
            return try alias_builtins.unalias(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "read")) {
            if (self.shell) |shell| {
                if (try shell.dispatchShellBuiltin(command)) |code| return code;
            }
            return try shell_builtins.read(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "printf")) {
            if (self.shell) |shell| {
                if (try shell.dispatchShellBuiltin(command)) |code| return code;
            }
            return try io_builtins.printf(command);
        } else if (std.mem.eql(u8, command.name, "source") or std.mem.eql(u8, command.name, ".")) {
            return try shell_builtins.source(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "history")) {
            return try shell_builtins.history(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "pushd")) {
            return try dir_builtins.pushd(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "popd")) {
            return try dir_builtins.popd(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "dirs")) {
            return try dir_builtins.dirs(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "eval")) {
            return try builtins.exec_builtins.eval(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "exec")) {
            return try builtins.exec_builtins.exec(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "command")) {
            return try builtins.exec_builtins.command(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "builtin")) {
            if (self.shell) |shell| {
                if (try shell.dispatchShellBuiltin(command)) |code| return code;
            }
            return try builtins.exec_builtins.builtinCmd(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "jobs")) {
            return try builtins.job_builtins.jobs(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "fg")) {
            return try builtins.job_builtins.fg(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "bg")) {
            return try builtins.job_builtins.bg(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "wait")) {
            return try builtins.job_builtins.wait(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "disown")) {
            return try builtins.job_builtins.disown(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "kill")) {
            if (self.shell) |shell| {
                if (try shell.dispatchShellBuiltin(command)) |code| return code;
            }
            return try builtins.signal_builtins.kill(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "trap")) {
            return try builtins.state_builtins.trap(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "times")) {
            return try builtins.process_builtins.times(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "umask")) {
            if (self.shell) |shell| {
                if (try shell.dispatchShellBuiltin(command)) |code| return code;
            }
            return try builtins.process_builtins.umask(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "getopts")) {
            return try builtins.state_builtins.getopts(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "clear")) {
            return try utilities.clear(command);
        } else if (std.mem.eql(u8, command.name, "time")) {
            return try builtins.process_builtins.time(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "timeout")) {
            return try builtins.process_builtins.timeout(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "hash")) {
            return try builtins.command_builtins.hash(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "yes")) {
            return try utilities.yes(command);
        } else if (std.mem.eql(u8, command.name, "reload")) {
            return try builtins.state_builtins.reload(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "watch")) {
            if (self.shell) |shell| {
                if (shell.option_restricted) {
                    try IO.eprint("den: watch: restricted\n", .{});
                    return 1;
                }
            }
            return try builtins.watch_builtins.watchCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "tree")) {
            return try file_ops.tree(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "grep")) {
            return file_ops.grep(self.allocator, command) catch |err| {
                if (err == error.FallbackToExternal) return try self.executeExternal(command);
                return err;
            };
        } else if (std.mem.eql(u8, command.name, "find")) {
            return file_ops.find(self.allocator, command) catch |err| {
                if (err == error.FallbackToExternal) return try self.executeExternal(command);
                return err;
            };
        } else if (std.mem.eql(u8, command.name, "ft")) {
            return try file_ops.ft(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "calc")) {
            return try file_ops.calc(command);
        } else if (std.mem.eql(u8, command.name, "json")) {
            return try file_ops.json(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "ls")) {
            return file_ops.ls(self.allocator, command) catch |err| {
                if (err == error.FallbackToExternal) return try self.executeExternal(command);
                return err;
            };
        } else if (std.mem.eql(u8, command.name, "seq")) {
            return builtins.seq_builtins.seqCmd(self.allocator, command) catch |err| {
                if (err == error.FallbackToExternal) return try self.executeExternal(command);
                return err;
            };
        } else if (std.mem.eql(u8, command.name, "seq-char")) {
            return try builtins.seq_builtins.seqCharCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "date")) {
            // Use enhanced date builtins for the den-specific subcommands only.
            if (command.args.len > 0) {
                const sub = command.args[0];
                if (std.mem.eql(u8, sub, "now") or std.mem.eql(u8, sub, "format") or
                    std.mem.eql(u8, sub, "to-record") or std.mem.eql(u8, sub, "humanize") or
                    std.mem.eql(u8, sub, "to-table"))
                {
                    return try builtins.date_builtins.dateCmd(self.allocator, command);
                }
            }
            // Standard Unix usage (bare `date`, `date +%Y`, `date -u`, …) is not
            // covered by the builtin, so defer to the real date on PATH.
            return try self.executeExternal(command);
        } else if (std.mem.eql(u8, command.name, "parallel")) {
            return try builtins.process_builtins.parallel(command);
        } else if (std.mem.eql(u8, command.name, "http")) {
            return try builtins.http_builtins.httpCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "base64")) {
            return utilities.base64(self.allocator, command) catch |err| {
                if (err == error.FallbackToExternal) return try self.executeExternal(command);
                return err;
            };
        } else if (std.mem.eql(u8, command.name, "uuid")) {
            return try utilities.uuid(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "localip")) {
            return try utilities.localip(command);
        } else if (std.mem.eql(u8, command.name, "ip")) {
            return try utilities.ip(command);
        } else if (std.mem.eql(u8, command.name, "shrug")) {
            return try utilities.shrug(command);
        } else if (std.mem.eql(u8, command.name, "web")) {
            return try utilities.web(command);
        } else if (std.mem.eql(u8, command.name, "return")) {
            return try builtins.state_builtins.returnBuiltin(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "local")) {
            return try builtins.state_builtins.local(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "copyssh")) {
            return try builtins.macos_builtins.copyssh(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "reloaddns")) {
            return try builtins.macos_builtins.reloaddns(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "emptytrash")) {
            return try builtins.macos_builtins.emptytrash(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "wip")) {
            return try builtins.dev_builtins.wip(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "bookmark")) {
            return try builtins.state_builtins.bookmark(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "code")) {
            return try builtins.dev_builtins.code(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "pstorm")) {
            return try builtins.dev_builtins.pstorm(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "show")) {
            return try builtins.macos_builtins.show(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "hide")) {
            return try builtins.macos_builtins.hide(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "sys-stats")) {
            return try builtins.monitoring_builtins.sysStats(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "netstats")) {
            return try builtins.monitoring_builtins.netstats(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "net-check")) {
            return try builtins.monitoring_builtins.netCheck(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "log-tail")) {
            return try builtins.monitoring_builtins.logTail(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "proc-monitor")) {
            return try builtins.monitoring_builtins.procMonitor(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "log-parse")) {
            return try builtins.monitoring_builtins.logParse(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "dotfiles")) {
            return try builtins.macos_builtins.dotfiles(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "library")) {
            return try builtins.macos_builtins.library(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "hook")) {
            return try builtins.state_builtins.hook(command);
        } else if (std.mem.eql(u8, command.name, "ifind")) {
            return try builtins.interactive_builtins.ifind(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "coproc")) {
            if (self.shell) |shell| {
                if (shell.option_restricted) {
                    try IO.eprint("den: coproc: restricted\n", .{});
                    return 1;
                }
            }
            return try builtins.exec_builtins.coproc(&ctx, command);
        } else if (std.mem.eql(u8, command.name, "exit")) {
            // `exit` reached through a chain (`true && exit 3`); a lone `exit`
            // takes the shell's fast path. Either way the shell stops after it.
            if (self.shell) |shell| {
                if (command.args.len > 0) {
                    shell.last_exit_code = std.fmt.parseInt(i32, command.args[0], 10) catch 0;
                }
                shell.running = false;
                shell.exit_requested = true;
                return shell.last_exit_code;
            }
            return 0;
        } else if (std.mem.eql(u8, command.name, "break")) {
            if (self.shell) |shell| {
                const levels = if (command.args.len > 0)
                    std.fmt.parseInt(u32, command.args[0], 10) catch 1
                else
                    1;
                shell.last_exit_code = 0;
                if (shell.loop_depth > 0) {
                    shell.break_levels = @min(if (levels > 0) levels else 1, shell.loop_depth);
                }
            }
            return 0;
        } else if (std.mem.eql(u8, command.name, "continue")) {
            if (self.shell) |shell| {
                const levels = if (command.args.len > 0)
                    std.fmt.parseInt(u32, command.args[0], 10) catch 1
                else
                    1;
                shell.last_exit_code = 0;
                if (shell.loop_depth > 0) {
                    shell.continue_levels = @min(if (levels > 0) levels else 1, shell.loop_depth);
                }
            }
            return 0;
        } else if (std.mem.eql(u8, command.name, ":")) {
            return 0; // No-op
        }

        // Nushell-inspired structured data commands
        if (std.mem.eql(u8, command.name, "from")) {
            return try builtins.data_builtins.fromCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "to")) {
            return try builtins.data_builtins.toCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "table")) {
            return try builtins.data_builtins.tableCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "grid")) {
            return try builtins.data_builtins.gridCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "where")) {
            return try builtins.pipeline_builtins.whereCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "select")) {
            return try builtins.pipeline_builtins.selectCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "reject")) {
            return try builtins.pipeline_builtins.rejectCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "get")) {
            return try builtins.pipeline_builtins.getCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "first")) {
            return try builtins.pipeline_builtins.firstCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "last")) {
            return try builtins.pipeline_builtins.lastCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "skip")) {
            return try builtins.pipeline_builtins.skipCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "take")) {
            return try builtins.pipeline_builtins.takeCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "length")) {
            return try builtins.pipeline_builtins.lengthCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "flatten")) {
            return try builtins.pipeline_builtins.flattenCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "uniq")) {
            return try builtins.pipeline_builtins.uniqCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "sort-by")) {
            return try builtins.pipeline_builtins.sortByCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "reverse")) {
            return try builtins.pipeline_builtins.reverseCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "transpose")) {
            return try builtins.pipeline_builtins.transposeCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "group-by")) {
            return try builtins.pipeline_builtins.groupByCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "enumerate")) {
            return try builtins.pipeline_builtins.enumerateCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "wrap")) {
            return try builtins.pipeline_builtins.wrapCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "columns")) {
            return try builtins.pipeline_builtins.columnsCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "values")) {
            return try builtins.pipeline_builtins.valuesCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "headers")) {
            return try builtins.pipeline_builtins.headersCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "compact")) {
            return try builtins.pipeline_builtins.compactCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "rename")) {
            return try builtins.pipeline_builtins.renameCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "append")) {
            return try builtins.pipeline_builtins.appendCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "prepend")) {
            return try builtins.pipeline_builtins.prependCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "str")) {
            return try builtins.str_builtins.strCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "path")) {
            return try builtins.path_builtins.pathCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "math")) {
            return try builtins.math_builtins.mathCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "into")) {
            return try builtins.convert_builtins.intoCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "encode")) {
            return try builtins.encode_builtins.encodeCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "decode")) {
            return try builtins.encode_builtins.decodeCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "detect")) {
            return try builtins.detect_builtins.detectColumns(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "bench")) {
            return try builtins.bench_builtins.bench(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "generate")) {
            if (self.shell) |shell| {
                if (shell.option_restricted) {
                    try IO.eprint("den: generate: restricted\n", .{});
                    return 1;
                }
            }
            return try builtins.pipeline_builtins.generateCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "par-each")) {
            if (self.shell) |shell| {
                if (shell.option_restricted) {
                    try IO.eprint("den: par-each: restricted\n", .{});
                    return 1;
                }
            }
            return try builtins.pipeline_builtins.parEachCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "explore")) {
            return try builtins.explore_builtins.exploreCmd(self.allocator, command);
        } else if (std.mem.eql(u8, command.name, "use")) {
            return try shell_builtins.useModule(&ctx, command);
        }

        // Shell-level builtins (bindkey, setopt, ...) are implemented on the
        // Shell rather than here. Without this they resolve as builtins and then
        // fall through to "not implemented" anywhere the executor runs the
        // command, such as the right-hand side of `&&` or inside a pipeline.
        if (self.shell) |shell| {
            if (try shell.dispatchShellBuiltin(command)) |code| return code;
        }

        // Check for loadable builtins
        if (self.shell) |shell| {
            if (shell.loadable_builtins.isEnabled(command.name)) {
                return shell.loadable_builtins.execute(self.allocator, command.name, command.args) catch |err| {
                    switch (err) {
                        error.NotLoaded => try IO.eprint("den: {s}: not a loadable builtin\n", .{command.name}),
                        error.Disabled => try IO.eprint("den: {s}: loadable builtin is disabled\n", .{command.name}),
                        else => try IO.eprint("den: {s}: execution error\n", .{command.name}),
                    }
                    return 1;
                };
            }
        }

        try IO.eprint("den: builtin not implemented: {s}\n", .{command.name});
        return 1;
    }

    fn executeExternal(self: *Executor, command: *types.ParsedCommand) !i32 {
        // Check if command exists before forking to provide better error messages
        if (!self.commandExistsInPath(command.name)) {
            // Fire command_not_found hook - if a plugin handles it, skip the error
            if (self.shell) |shell| {
                var cmd_name_copy = @as([]const u8, command.name);
                var hook_ctx = HookContext{
                    .hook_type = .command_not_found,
                    .data = @ptrCast(@alignCast(&cmd_name_copy)),
                    .user_data = null,
                    .allocator = self.allocator,
                };
                if (shell.plugin_registry.executeHooksHandled(.command_not_found, &hook_ctx)) {
                    return 0; // Hook handled the missing command
                }
            }

            // Auto-cd: if command name is a directory, cd into it.
            //
            // Only for a bare word with no arguments, which is what zsh's
            // AUTO_CD does. Without that check a directory in the working
            // directory shadows a real command of the same name: in a project
            // holding a `pantry/` directory, `pantry shell:lookup ...` silently
            // changed directory and exited 0 instead of running anything, and
            // the same went for `docs`, `build`, `test` and every other common
            // directory name.
            if (self.shell) |shell| {
                if (shell.shopt_autocd and command.args.len == 0) {
                    var dir = std.Io.Dir.cwd().openDir(std.Options.debug_io, command.name, .{}) catch null;
                    if (dir) |*d| {
                        d.close(std.Options.debug_io);
                        // Save OLDPWD, change directory, update PWD. Use
                        // setVariableValue (which dupes) rather than raw .put —
                        // cwd_buf is a stack buffer that would otherwise be
                        // referenced by the hashmap after this frame returns.
                        var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                        const cwd_len = std.process.currentPath(std.Options.debug_io, &cwd_buf) catch 0;
                        if (cwd_len > 0) {
                            shell.setVariableValue("OLDPWD", cwd_buf[0..cwd_len]) catch {};
                        }
                        std.process.setCurrentPath(std.Options.debug_io, command.name) catch {
                            try IO.eprint("den: cd: {s}: No such file or directory\n", .{command.name});
                            return 1;
                        };
                        // Update PWD
                        const new_len = std.process.currentPath(std.Options.debug_io, &cwd_buf) catch 0;
                        if (new_len > 0) {
                            shell.setVariableValue("PWD", cwd_buf[0..new_len]) catch {};
                        }
                        return 0;
                    }
                }
            }

            // Reported in the parent, which has not applied the command's
            // redirections -- a child would have. Without this, `./x 2>/dev/null`
            // still printed, where every other shell stays quiet.
            const status = blk: {
                if (command.redirections.len == 0 or builtin.os.tag == .windows) {
                    break :blk reportUnrunnable(command.name);
                }
                var saved = redirection.SavedFds.save();
                self.applyRedirections(command.redirections) catch {
                    saved.restore();
                    break :blk reportUnrunnable(command.name);
                };
                const s2 = reportUnrunnable(command.name);
                saved.restore();
                break :blk s2;
            };

            // Suggestions only help when the name was not found at all; a file
            // that is simply not executable is not a misspelling.
            if (status == 127) {
                var tc = TypoCorrection.init(self.allocator);
                if (tc.formatSuggestionMessage(command.name)) |maybe_msg| {
                    if (maybe_msg) |suggestion_msg| {
                        defer self.allocator.free(suggestion_msg);
                        try IO.eprint("{s}\n", .{suggestion_msg});
                    }
                } else |_| {}
            }

            return status;
        }

        if (builtin.os.tag == .windows) {
            return try self.executeExternalWindows(command);
        }
        return try self.executeExternalPosix(command);
    }

    /// Check if a command exists in PATH or as an absolute/relative path
    fn commandExistsInPath(self: *Executor, cmd: []const u8) bool {
        _ = self;

        // If command contains a slash, it's a path - check directly
        if (std.mem.indexOf(u8, cmd, "/") != null or
            (builtin.os.tag == .windows and std.mem.indexOf(u8, cmd, "\\") != null))
        {
            const stat = std.Io.Dir.cwd().statFile(std.Options.debug_io, cmd, .{}) catch return false;
            // Check if it's executable (Unix) or just exists (Windows)
            if (builtin.os.tag == .windows) {
                return stat.kind == .file;
            }
            return (stat.permissions.toMode() & 0o111) != 0;
        }

        // Search in PATH
        const path = env_utils.getEnv("PATH") orelse return false;
        var path_iter = std.mem.splitScalar(u8, path, if (builtin.os.tag == .windows) ';' else ':');

        while (path_iter.next()) |dir_path| {
            if (dir_path.len == 0) continue;

            // Try to open the directory and check for the file
            var dir = std.Io.Dir.cwd().openDir(std.Options.debug_io, dir_path, .{}) catch continue;
            defer dir.close(std.Options.debug_io);

            const stat = dir.statFile(std.Options.debug_io, cmd, .{}) catch continue;

            // Check if it's executable
            if (builtin.os.tag == .windows) {
                // On Windows, also check common extensions
                if (stat.kind == .file) return true;
            } else {
                if ((stat.permissions.toMode() & 0o111) != 0) return true;
            }
        }

        // On Windows, also try with common extensions
        if (builtin.os.tag == .windows) {
            const extensions = [_][]const u8{ ".exe", ".cmd", ".bat", ".com" };
            for (extensions) |ext| {
                var buf: [512]u8 = undefined;
                const cmd_with_ext = std.fmt.bufPrint(&buf, "{s}{s}", .{ cmd, ext }) catch continue;

                path_iter = std.mem.splitScalar(u8, path, ';');
                while (path_iter.next()) |dir_path| {
                    if (dir_path.len == 0) continue;

                    var dir = std.Io.Dir.cwd().openDir(std.Options.debug_io, dir_path, .{}) catch continue;
                    defer dir.close(std.Options.debug_io);

                    _ = dir.statFile(std.Options.debug_io, cmd_with_ext, .{}) catch continue;
                    return true;
                }
            }
        }

        return false;
    }

    fn executeExternalWindows(self: *Executor, command: *types.ParsedCommand) !i32 {
        // Build argv list
        var argv_list: std.ArrayList([]const u8) = .empty;
        defer argv_list.deinit(self.allocator);

        try argv_list.append(self.allocator, command.name);
        for (command.args) |arg| {
            try argv_list.append(self.allocator, arg);
        }

        // Determine behaviors from redirections
        var stdin_behavior: std.process.SpawnOptions.StdIo = .inherit;
        var stdout_behavior: std.process.SpawnOptions.StdIo = .inherit;
        var stderr_behavior: std.process.SpawnOptions.StdIo = .inherit;
        var has_stdout_file = false;

        // First pass: determine behaviors
        for (command.redirections) |redir| {
            switch (redir.kind) {
                .output_truncate, .output_append, .output_clobber => {
                    if (redir.fd == 1) {
                        stdout_behavior = .ignore;
                        has_stdout_file = true;
                    } else if (redir.fd == 2) {
                        stderr_behavior = .ignore;
                    }
                },
                .input => {
                    stdin_behavior = .ignore;
                },
                .fd_duplicate => {
                    if (redir.fd == 2 and std.mem.eql(u8, redir.target, "1")) {
                        if (!has_stdout_file) {
                            stderr_behavior = stdout_behavior;
                        }
                    }
                },
                else => {},
            }
        }

        // Create child process
        var child = std.process.spawn(std.Options.debug_io, .{
            .argv = argv_list.items,
            .stdin = stdin_behavior,
            .stdout = stdout_behavior,
            .stderr = stderr_behavior,
        }) catch |err| return err;

        // Second pass: set file handles after spawn
        var stdout_file: ?std.Io.File = null;
        for (command.redirections) |redir| {
            switch (redir.kind) {
                .output_truncate, .output_append, .output_clobber => {
                    const file = try std.Io.Dir.cwd().createFile(std.Options.debug_io, redir.target, .{
                        .truncate = (redir.kind == .output_truncate or redir.kind == .output_clobber),
                    });
                    if (redir.fd == 1) {
                        child.stdout = file;
                        stdout_file = file;
                    } else if (redir.fd == 2) {
                        child.stderr = file;
                    }
                },
                .input => {
                    const file = try std.Io.Dir.cwd().openFile(std.Options.debug_io, redir.target, .{});
                    child.stdin = file;
                },
                .fd_duplicate => {
                    // Handle 2>&1 (redirect stderr to stdout)
                    if (redir.fd == 2 and std.mem.eql(u8, redir.target, "1")) {
                        if (stdout_file) |f| {
                            child.stderr = f;
                        }
                    }
                },
                else => {},
            }
        }

        const term = try child.wait(std.Options.debug_io);

        return switch (term) {
            .exited => |code| code,
            else => 1,
        };
    }

    fn executeExternalPosix(self: *Executor, command: *types.ParsedCommand) !i32 {
        // Build argv (command name + args), avoiding heap allocations for common small commands
        const argv_len = 1 + command.args.len;
        var stack_argv: [32]?[*:0]const u8 = undefined;
        const heap_argv: ?[]?[*:0]const u8 = if (argv_len + 1 > stack_argv.len)
            try self.allocator.alloc(?[*:0]const u8, argv_len + 1)
        else
            null;
        defer if (heap_argv) |ha| self.allocator.free(ha);
        const argv: []?[*:0]const u8 = if (heap_argv) |ha| ha else stack_argv[0 .. argv_len + 1];

        // Null-terminate command name on the stack when <= 255 bytes
        var stack_cmd: [256]u8 = undefined;
        var heap_cmd: ?[:0]u8 = null;
        defer if (heap_cmd) |hc| self.allocator.free(hc);
        const cmd_ptr: [*:0]const u8 = if (command.name.len < stack_cmd.len) blk_cmd: {
            @memcpy(stack_cmd[0..command.name.len], command.name);
            stack_cmd[command.name.len] = 0;
            break :blk_cmd stack_cmd[0..command.name.len :0].ptr;
        } else blk_cmd: {
            heap_cmd = try self.allocator.dupeSentinel(u8, command.name, 0);
            break :blk_cmd heap_cmd.?.ptr;
        };
        argv[0] = cmd_ptr;

        // Allocate args as null-terminated strings only when args are present
        var arg_zs: [][:0]u8 = &.{};
        var arg_zs_filled: usize = 0;
        if (command.args.len > 0) {
            arg_zs = try self.allocator.alloc([:0]u8, command.args.len);
        }
        defer {
            for (arg_zs[0..arg_zs_filled]) |arg_z| {
                self.allocator.free(arg_z);
            }
            if (arg_zs.len > 0) self.allocator.free(arg_zs);
        }

        for (command.args, 0..) |arg, i| {
            arg_zs[i] = try self.allocator.dupeSentinel(u8, arg, 0);
            arg_zs_filled = i + 1;
            argv[i + 1] = arg_zs[i].ptr;
        }
        argv[argv_len] = null;

        const is_interactive = if (self.shell) |s| s.is_interactive else false;
        const has_signal_traps = if (self.shell) |s| s.signal_handlers.count() > 0 else false;

        // Fast path: non-interactive simple external command with no redirections and
        // no custom signal traps. Uses posix_spawnp() to avoid fork()'s page-table
        // duplication (especially impactful on macOS, ~2x faster external spawns).
        if (!is_interactive and command.redirections.len == 0 and !has_signal_traps) {
            const c_posix_spawnp = struct {
                extern "c" fn posix_spawnp(
                    pid: *std.posix.pid_t,
                    file: [*:0]const u8,
                    file_actions: ?*const anyopaque,
                    attrp: ?*const anyopaque,
                    argv_p: [*:null]const ?[*:0]const u8,
                    envp_p: [*:null]const ?[*:0]const u8,
                ) c_int;
            }.posix_spawnp;
            const c_environ = @extern(*[*:null]?[*:0]u8, .{ .name = "environ" });

            var spawn_pid: std.posix.pid_t = 0;
            const spawn_rc = c_posix_spawnp(
                &spawn_pid,
                cmd_ptr,
                null,
                null,
                @ptrCast(argv.ptr),
                c_environ.*,
            );
            if (spawn_rc == 0) {
                var wait_status_spawn: c_int = 0;
                _ = process.waitpidIntr(spawn_pid, &wait_status_spawn, 0);
                const raw_s: u32 = @bitCast(wait_status_spawn);
                if (std.posix.W.IFSIGNALED(raw_s)) {
                    return 128 + @as(i32, @intCast(@backingInt(std.posix.W.TERMSIG(raw_s))));
                }
                return @intCast(std.posix.W.EXITSTATUS(raw_s));
            } else if (spawn_rc != @backingInt(std.posix.E.NOEXEC)) {
                // Report ENOENT (127) / EACCES / EISDIR (126) directly without forking.
                // ENOEXEC falls through to fork()+execvp() so #!-less POSIX scripts run via /bin/sh.
                return reportUnrunnable(command.name);
            }
        }

        const shell_pgid: std.posix.pid_t = if (is_interactive) (process.getProcessGroup(0) catch std.c.getpid()) else 0;

        // Fork and exec
        const fork_ret = std.c.fork();
        if (fork_ret < 0) return error.Unexpected;
        const pid: std.posix.pid_t = @intCast(fork_ret);

        if (pid == 0) {
            // Child process: place in own process group BEFORE resetting SIGTTOU/handlers
            if (is_interactive) {
                const self_pid = std.c.getpid();
                _ = std.c.setpgid(0, self_pid);
                signals.setForegroundPgrp(self_pid);
            }
            signals.resetHandlers() catch {};

            // Apply redirections before exec
            self.applyRedirections(command.redirections) catch {
                std.c._exit(1);
            };

            // Use C's environ directly which is updated by setenv/unsetenv
            _ = c.execvp(cmd_ptr, @ptrCast(argv.ptr));
            // If execvp returns, it failed. Which way it failed matters: a
            // directory or a file without its executable bit is 126, not 127.
            std.c._exit(@intCast(reportUnrunnable(command.name)));
        } else {
            // Parent process: race-free process group setup + foreground terminal transfer
            if (is_interactive) {
                _ = std.c.setpgid(pid, pid);
                signals.setForegroundPgrp(pid);
            }
            defer if (is_interactive) {
                signals.setForegroundPgrp(shell_pgid);
            };

            // Wait for child (WUNTRACED in interactive mode so Ctrl+Z suspends instead of hanging)
            var wait_status_exec: c_int = 0;
            if (comptime builtin.os.tag != .windows) {
                const wait_flags: c_int = if (is_interactive) std.c.W.UNTRACED else 0;
                _ = process.waitpidIntr(pid, &wait_status_exec, wait_flags);
                const raw: u32 = @bitCast(wait_status_exec);
                if (is_interactive and std.posix.W.IFSTOPPED(raw)) {
                    const stop_sig: i32 = @intCast(@backingInt(std.posix.W.STOPSIG(raw)));
                    if (self.shell) |shell| {
                        const job_id = shell.job_manager.addStopped(pid, command.name) catch 0;
                        if (job_id > 0) {
                            IO.eprint("\n[{d}]+ Stopped    {s}\n", .{ job_id, command.name }) catch {};
                        }
                    }
                    return 128 + stop_sig;
                } else if (std.posix.W.IFSIGNALED(raw)) {
                    return 128 + @as(i32, @intCast(@backingInt(std.posix.W.TERMSIG(raw))));
                } else {
                    return @intCast(std.posix.W.EXITSTATUS(raw));
                }
            }
            return 0;
        }
    }

    /// Execute command in background (don't wait for it to complete)
    /// Register a background child so `$!` and `wait <pid>` can see it, and
    /// announce it the way an interactive shell does.
    ///
    /// Neither happened before: the job was never added, so `$!` kept whatever
    /// value it already had -- reporting a pid that was not the job's -- and
    /// `wait $!` said "no such job". The notice also went to stdout, where it
    /// corrupted the output of anything reading the command's results; zsh and
    /// bash print it to stderr and only when interactive.
    fn registerBackgroundJob(self: *Executor, pid: std.posix.pid_t, command: *types.ParsedCommand) !void {
        if (self.shell) |shell| {
            shell.job_manager.add(pid, command.name) catch {};
            if (shell.is_interactive) try IO.eprint("[{d}]\n", .{pid});
            return;
        }
        try IO.eprint("[{d}]\n", .{pid});
    }

    fn executeCommandBackground(self: *Executor, command: *types.ParsedCommand) !void {
        // Expand now (deferred from the shell for chains) before forking.
        try self.ensureExpanded(command);

        // A builtin in the background runs in a forked child, as zsh and bash
        // both do: `echo hi &` prints, it does not report an error. There is
        // nothing to exec, so the child runs the builtin and exits; anything it
        // changes stays in the child, which is what backgrounding means.
        if (self.isBuiltin(command.name)) {
            if (builtin.os.tag == .windows) {
                // No fork on Windows; run it in the foreground rather than
                // failing outright.
                _ = try self.executeBuiltin(command);
                return;
            }
            const builtin_fork = std.c.fork();
            if (builtin_fork < 0) return error.Unexpected;
            const builtin_pid: std.posix.pid_t = @intCast(builtin_fork);
            if (builtin_pid == 0) {
                signals.resetHandlers() catch {};
                _ = std.c.setpgid(0, 0);
                self.applyRedirections(command.redirections) catch {
                    std.c._exit(1);
                };
                const code = self.executeBuiltin(command) catch 1;
                std.c._exit(@intCast(@as(u32, @bitCast(code)) & 0xff));
            }
            _ = std.c.setpgid(builtin_pid, builtin_pid);
            try self.registerBackgroundJob(builtin_pid, command);
            return;
        }

        if (builtin.os.tag == .windows) {
            return try self.executeCommandBackgroundWindows(command);
        }

        // Build argv (command name + args)
        const argv_len = 1 + command.args.len;
        var argv = try self.allocator.alloc(?[*:0]const u8, argv_len + 1);
        defer self.allocator.free(argv);

        // Allocate command name as null-terminated string
        const cmd_z = try self.allocator.dupeSentinel(u8, command.name, 0);
        defer self.allocator.free(cmd_z);
        argv[0] = cmd_z.ptr;

        // Allocate args as null-terminated strings
        var arg_zs = try self.allocator.alloc([:0]u8, command.args.len);
        var arg_zs_filled: usize = 0;
        defer {
            for (arg_zs[0..arg_zs_filled]) |arg_z| {
                self.allocator.free(arg_z);
            }
            self.allocator.free(arg_zs);
        }

        for (command.args, 0..) |arg, i| {
            arg_zs[i] = try self.allocator.dupeSentinel(u8, arg, 0);
            arg_zs_filled = i + 1;
            argv[i + 1] = arg_zs[i].ptr;
        }
        argv[argv_len] = null;

        // Fork and exec
        const fork_ret = std.c.fork();
        if (fork_ret < 0) return error.Unexpected;
        const pid: std.posix.pid_t = @intCast(fork_ret);

        if (pid == 0) {
            // Child process: reset signal handlers and place in its own process group
            // so foreground Ctrl+C does not kill background jobs.
            signals.resetHandlers() catch {};
            _ = std.c.setpgid(0, 0);

            // Apply redirections before exec
            self.applyRedirections(command.redirections) catch {
                std.c._exit(1);
            };

            // Use C's environ directly which is updated by setenv/unsetenv
            _ = c.execvp(cmd_z.ptr, @ptrCast(argv.ptr));
            // If execvp returns, it failed. Which way it failed matters: a
            // directory or a file without its executable bit is 126, not 127.
            std.c._exit(@intCast(reportUnrunnable(command.name)));
        } else {
            // Parent process - set child's process group (race-free) and record job
            _ = std.c.setpgid(pid, pid);
            try self.registerBackgroundJob(pid, command);
        }
    }

    fn executeBuiltinWithRedirectionsWindows(self: *Executor, command: *types.ParsedCommand) !i32 {
        // Windows SetStdHandle is not exposed in Zig std lib yet
        // Note: Full builtin redirection support requires refactoring all builtin functions
        // to accept File parameters instead of using the global IO module. This is a
        // significant architectural change deferred to post-1.0. Current builtins work
        // correctly without redirections, which covers the majority of use cases.

        // Check if there are redirections and warn if so
        if (command.redirections.len > 0) {
            try IO.print("Warning: Builtin redirections not yet fully supported on Windows\n", .{});
        }

        return try self.executeBuiltin(command);
    }

    fn executeCommandBackgroundWindows(self: *Executor, command: *types.ParsedCommand) !void {
        // Build argv list
        var argv_list: std.ArrayList([]const u8) = .empty;
        defer argv_list.deinit(self.allocator);

        try argv_list.append(self.allocator, command.name);
        for (command.args) |arg| {
            try argv_list.append(self.allocator, arg);
        }

        // Create detached child process
        var child = std.process.spawn(std.Options.debug_io, .{
            .argv = argv_list.items,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| return err;

        // Handle redirections after spawn
        for (command.redirections) |redir| {
            switch (redir.kind) {
                .output_truncate, .output_append, .output_clobber => {
                    const file = try std.Io.Dir.cwd().createFile(std.Options.debug_io, redir.target, .{
                        .truncate = (redir.kind == .output_truncate or redir.kind == .output_clobber),
                    });
                    if (redir.fd == 1) {
                        child.stdout = file;
                    } else if (redir.fd == 2) {
                        child.stderr = file;
                    }
                },
                .input => {
                    const file = try std.Io.Dir.cwd().openFile(std.Options.debug_io, redir.target, .{});
                    child.stdin = file;
                },
                else => {},
            }
        }

        // On Windows, process handle serves as the ID
        const handle = child.id;
        try IO.print("[{d}]\n", .{@intFromPtr(handle)});

        // Detach - don't wait for completion
        // The process will continue running independently
    }
};

// ========================================
// Tests for /dev/tcp and /dev/udp support
// ========================================

test "parseDevNetPath - valid IPv4 TCP" {
    const result = parseDevNetPath("/dev/tcp/127.0.0.1/80");
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("127.0.0.1", result.?.host);
    try std.testing.expectEqual(@as(u16, 80), result.?.port);
    try std.testing.expect(result.?.is_tcp);
}

test "parseDevNetPath - valid IPv4 UDP" {
    const result = parseDevNetPath("/dev/udp/192.168.1.1/53");
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("192.168.1.1", result.?.host);
    try std.testing.expectEqual(@as(u16, 53), result.?.port);
    try std.testing.expect(!result.?.is_tcp);
}

test "parseDevNetPath - valid IPv6 TCP" {
    const result = parseDevNetPath("/dev/tcp/[::1]/8080");
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("::1", result.?.host);
    try std.testing.expectEqual(@as(u16, 8080), result.?.port);
    try std.testing.expect(result.?.is_tcp);
}

test "parseDevNetPath - valid IPv6 full address" {
    const result = parseDevNetPath("/dev/tcp/[2001:db8::1]/443");
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("2001:db8::1", result.?.host);
    try std.testing.expectEqual(@as(u16, 443), result.?.port);
}

test "parseDevNetPath - invalid: not /dev/tcp or /dev/udp" {
    try std.testing.expect(parseDevNetPath("/dev/null") == null);
    try std.testing.expect(parseDevNetPath("/dev/tty") == null);
    try std.testing.expect(parseDevNetPath("/tmp/foo") == null);
    try std.testing.expect(parseDevNetPath("") == null);
}

test "parseDevNetPath - invalid: missing port" {
    try std.testing.expect(parseDevNetPath("/dev/tcp/127.0.0.1") == null);
    try std.testing.expect(parseDevNetPath("/dev/tcp/127.0.0.1/") == null);
}

test "parseDevNetPath - invalid: missing host" {
    try std.testing.expect(parseDevNetPath("/dev/tcp//80") == null);
    try std.testing.expect(parseDevNetPath("/dev/tcp/") == null);
}

test "parseDevNetPath - invalid: port 0" {
    try std.testing.expect(parseDevNetPath("/dev/tcp/127.0.0.1/0") == null);
}

test "parseDevNetPath - invalid: non-numeric port" {
    try std.testing.expect(parseDevNetPath("/dev/tcp/127.0.0.1/abc") == null);
}

test "parseDevNetPath - invalid: port too large" {
    try std.testing.expect(parseDevNetPath("/dev/tcp/127.0.0.1/65536") == null);
}

test "parseIPv4 - valid addresses" {
    const result1 = parseIPv4("127.0.0.1");
    try std.testing.expect(result1 != null);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, result1.?);

    const result2 = parseIPv4("192.168.1.1");
    try std.testing.expect(result2 != null);
    try std.testing.expectEqual([4]u8{ 192, 168, 1, 1 }, result2.?);

    const result3 = parseIPv4("0.0.0.0");
    try std.testing.expect(result3 != null);
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, result3.?);

    const result4 = parseIPv4("255.255.255.255");
    try std.testing.expect(result4 != null);
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, result4.?);
}

test "parseIPv4 - invalid addresses" {
    try std.testing.expect(parseIPv4("") == null);
    try std.testing.expect(parseIPv4("127.0.0") == null);
    try std.testing.expect(parseIPv4("127.0.0.1.2") == null);
    try std.testing.expect(parseIPv4("256.0.0.1") == null);
    try std.testing.expect(parseIPv4("127.0.0.256") == null);
    try std.testing.expect(parseIPv4("abc.def.ghi.jkl") == null);
    try std.testing.expect(parseIPv4("127.0.0.1a") == null);
    try std.testing.expect(parseIPv4("127..0.1") == null);
}

test "parseIPv6 - loopback" {
    const result = parseIPv6("::1");
    try std.testing.expect(result != null);
    try std.testing.expectEqual([16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, result.?);
}

test "parseIPv6 - all zeros" {
    const result = parseIPv6("::");
    try std.testing.expect(result != null);
    try std.testing.expectEqual([16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, result.?);
}

test "parseIPv6 - full address" {
    const result = parseIPv6("2001:db8:0:0:0:0:0:1");
    try std.testing.expect(result != null);
    try std.testing.expectEqual([16]u8{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, result.?);
}

test "parseIPv6 - invalid: too many groups" {
    try std.testing.expect(parseIPv6("1:2:3:4:5:6:7:8:9") == null);
}

test "parseIPv6 - invalid: multiple ::" {
    try std.testing.expect(parseIPv6("::1::2") == null);
}

test "auto-cd: only a bare word is a candidate" {
    try std.testing.expect(shouldConsiderAutoCd(0));
    // `pantry shell:lookup <dir>` is a command with arguments, never a cd.
    try std.testing.expect(!shouldConsiderAutoCd(1));
    try std.testing.expect(!shouldConsiderAutoCd(3));
}

test "auto-cd: a real command always beats a same-named directory" {
    // A checkout with a `pantry/` directory must still run the pantry binary.
    try std.testing.expect(!shouldAutoCd(true, true));
}

test "auto-cd: a directory that is not a command still cds" {
    try std.testing.expect(shouldAutoCd(true, false));
}

test "auto-cd: a word that is neither does not cd" {
    try std.testing.expect(!shouldAutoCd(false, false));
    try std.testing.expect(!shouldAutoCd(false, true));
}
