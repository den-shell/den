//! Command Execution Module
//! Handles fast path optimization, error traps, and background execution

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types/mod.zig");
const parser_mod = @import("../parser/mod.zig");
const executor_mod = @import("../executor/mod.zig");
const IO = @import("../utils/io.zig").IO;
const dir_hooks = @import("dir_hooks.zig");
const Shell = @import("../shell.zig").Shell;

/// Try to execute a command via the fast path (for simple commands)
/// Returns exit code if handled, null if should fall back to full parser
pub fn tryFastPath(self: *Shell, input: []const u8) ?i32 {
    // Quick check: use OptimizedParser's simple command check
    if (!parser_mod.OptimizedParser.isSimpleCommand(input)) {
        return null;
    }

    // Additional checks for features that require full parser
    for (input) |c| {
        switch (c) {
            // Variable expansion
            '$' => return null,
            // Command substitution
            '`' => return null,
            // Process substitution, grouping
            '(' => return null,
            ')' => return null,
            // Glob patterns
            '*' => return null,
            '?' => return null,
            '[' => return null,
            // Brace expansion
            '{' => return null,
            '}' => return null,
            // Escape sequences
            '\\' => return null,
            else => {},
        }
    }

    // Parse with optimized parser
    var opt_parser = parser_mod.OptimizedParser.init(self.allocator, input);
    const simple_cmd = opt_parser.parseSimpleCommand() catch return null;
    if (simple_cmd == null) return null;
    const cmd = simple_cmd.?;

    // Skip empty commands
    if (cmd.name.len == 0) return null;

    // Check if this is an alias - fall back to full parser for alias expansion
    if (self.aliases.contains(cmd.name)) {
        return null;
    }

    // Check if this is a function - fall back to full parser for function calls
    if (self.function_manager.hasFunction(cmd.name)) {
        return null;
    }

    // Handle trivial builtins directly (no I/O, no state changes except exit)
    if (std.mem.eql(u8, cmd.name, "true")) {
        return 0;
    }

    if (std.mem.eql(u8, cmd.name, "false")) {
        return 1;
    }

    if (std.mem.eql(u8, cmd.name, ":")) {
        // Bash no-op command
        return 0;
    }

    if (std.mem.eql(u8, cmd.name, "exit")) {
        const args = cmd.getArgs();
        if (args.len > 0) {
            self.last_exit_code = std.fmt.parseInt(i32, args[0], 10) catch 0;
        }
        self.running = false;
        self.exit_requested = true;
        return self.last_exit_code;
    }

    // For all other commands (cd, echo, externals, etc.)
    // fall back to full parser to ensure correct handling
    return null;
}

/// Execute ERR trap if one is set
pub fn executeErrTrap(self: *Shell) void {
    // Prevent infinite recursion when a command inside the ERR trap fails.
    if (self.in_err_trap) return;

    // Check if ERR trap is set and clone before running (the trap may call `trap - ERR`).
    const handler = self.signal_handlers.get("ERR") orelse return;
    if (handler.len == 0) return;
    const handler_copy = self.allocator.dupe(u8, handler) catch return;
    defer self.allocator.free(handler_copy);

    self.in_err_trap = true;
    defer self.in_err_trap = false;

    // Save and restore last_exit_code to preserve $? for the trap
    const saved_exit_code = self.last_exit_code;
    defer self.last_exit_code = saved_exit_code;

    // Parse and execute the trap handler command
    var tokenizer = parser_mod.Tokenizer.init(self.allocator, handler_copy);
    const tokens = tokenizer.tokenize() catch return;
    defer tokenizer.deinitTokens(tokens);

    if (tokens.len == 0) return;

    var parser = parser_mod.Parser.init(self.allocator, tokens);
    var chain = parser.parse() catch return;
    defer chain.deinit(self.allocator);

    // Expand the command chain (for $?, etc)
    self.expandCommandChain(&chain) catch return;

    // Execute the trap handler (guarded by in_err_trap against recursion)
    var executor = executor_mod.Executor.initWithShell(self.allocator, &self.environment, self);
    defer executor.deinit();
    _ = executor.executeChain(&chain) catch {};
}

/// Execute EXIT trap if one is set (called when shell is about to exit)
pub fn executeExitTrap(self: *Shell) void {
    // Clone handler before running in case the trap modifies or unsets itself (`trap - EXIT`).
    if (self.signal_handlers.get("EXIT")) |handler| {
        if (handler.len > 0) {
            if (self.allocator.dupe(u8, handler)) |handler_copy| {
                defer self.allocator.free(handler_copy);
                self.executeCommand(handler_copy) catch {};
            } else |_| {}
        }
    }

    // zsh's equivalent, which `add-zsh-hook zshexit` registers on. Every exit
    // path already funnels through here, so this is the one place it belongs.
    dir_hooks.runZshExitHooks(self);
}

/// Execute a command chain in the background
pub fn executeInBackground(self: *Shell, chain: *types.CommandChain, original_input: []const u8) !void {
    if (builtin.os.tag == .windows) {
        // Windows: background jobs not yet fully implemented
        try IO.print("background jobs: not fully implemented on Windows\n", .{});
        self.last_exit_code = 0;
        return;
    }

    // Fork the process
    const fork_ret = std.c.fork();
    if (fork_ret < 0) return error.Unexpected;
    const pid: std.posix.pid_t = @intCast(fork_ret);

    if (pid == 0) {
        // Child process: reset signal handlers and isolate into its own process group
        @import("../utils/signals.zig").resetHandlers() catch {};
        _ = std.c.setpgid(0, 0);

        // Child process - execute the chain.
        //
        // The executor needs the shell: without it, a shell-level builtin such
        // as `sleep` or `basename` is recognised and then reported as "builtin
        // not implemented", so `sleep 1 &` failed while `sleep 1` worked. This
        // is a forked child that exits, so anything the builtin changes stays
        // here rather than reaching the parent.
        var executor = executor_mod.Executor.initWithShell(self.allocator, &self.environment, self);
        defer executor.deinit();

        // The `&` that sent us here is still on the chain. Leaving it there made
        // the child background its own last command and report 0 whatever that
        // command did, so `cd /tmp && false &` looked successful while a bare
        // `false &` did not. Drop it: in here the chain runs to completion, and
        // its status is what the job exited with. Only this child's view of the
        // slice changes, and it exits immediately afterwards.
        if (chain.operators.len > 0 and chain.operators[chain.operators.len - 1] == .background) {
            chain.operators = chain.operators[0 .. chain.operators.len - 1];
        }

        const exit_code = executor.executeChain(chain) catch 1;
        std.c._exit(@intCast(@as(u32, @bitCast(exit_code)) & 0xff));
    } else {
        // Parent process - assign child to its own process group (race-free) and track job
        _ = std.c.setpgid(pid, pid);
        try self.job_manager.add(pid, original_input);
    }
}
