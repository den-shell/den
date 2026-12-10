//! Process Builtins Implementation
//!
//! This module implements process-related shell builtins:
//! - exec: replace shell with command
//! - kill: send signals to processes

const std = @import("std");
const signal_builtins = @import("../executor/builtins/signal_builtins.zig");
const builtin = @import("builtin");
const IO = @import("../utils/io.zig").IO;
const types = @import("../types/mod.zig");
const executor_mod = @import("../executor/mod.zig");

// Forward declaration for Shell type
const Shell = @import("../shell.zig").Shell;

/// Builtin: exec - replace shell with command
pub fn builtinExec(self: *Shell, cmd: *types.ParsedCommand) !void {
    // Restricted mode: exec is not allowed
    if (self.option_restricted) {
        try IO.eprint("den: exec: restricted\n", .{});
        self.last_exit_code = 1;
        return;
    }

    if (cmd.args.len == 0) {
        try IO.eprint("den: exec: command required\n", .{});
        self.last_exit_code = 1;
        return;
    }

    // In a full implementation, this would use execvpe to replace the shell process
    // For now, execute the command and set running=false to exit the shell
    const new_cmd = types.ParsedCommand{
        .name = cmd.args[0],
        .args = if (cmd.args.len > 1) cmd.args[1..] else &[_][]const u8{},
        .redirections = &[_]types.Redirection{},
    };

    const cmds = [_]types.ParsedCommand{new_cmd};
    const ops = [_]types.Operator{};
    var chain = types.CommandChain{
        .commands = @constCast(&cmds),
        .operators = @constCast(&ops),
    };

    // Execute the command
    var executor = executor_mod.Executor.init(self.allocator, &self.environment);
    defer executor.deinit();
    const exit_code = try executor.executeChain(&chain);
    self.last_exit_code = exit_code;

    // Mark shell as not running to exit after this command
    self.running = false;
    self.exit_requested = true;
}

/// Builtin: kill - send signal to job or process
pub fn builtinKill(self: *Shell, cmd: *types.ParsedCommand) !void {
    if (comptime builtin.os.tag == .windows) {
        // Windows: kill command not yet fully implemented
        try IO.print("kill: not fully implemented on Windows\n", .{});
        self.last_exit_code = 0;
        return;
    }

    // Check for -l flag (list signals)
    if (cmd.args.len >= 1) {
        const first_arg = cmd.args[0];
        if (std.mem.eql(u8, first_arg, "-l") or std.mem.eql(u8, first_arg, "-L")) {
            // Platform-accurate signal table derived from std.posix.SIG.*
            const SIG = std.posix.SIG;
            const signal_table = [_]struct { num: u8, name: []const u8 }{
                .{ .num = @intCast(@backingInt(SIG.HUP)), .name = "HUP" },
                .{ .num = @intCast(@backingInt(SIG.INT)), .name = "INT" },
                .{ .num = @intCast(@backingInt(SIG.QUIT)), .name = "QUIT" },
                .{ .num = @intCast(@backingInt(SIG.ILL)), .name = "ILL" },
                .{ .num = @intCast(@backingInt(SIG.TRAP)), .name = "TRAP" },
                .{ .num = @intCast(@backingInt(SIG.ABRT)), .name = "ABRT" },
                .{ .num = @intCast(@backingInt(SIG.BUS)), .name = "BUS" },
                .{ .num = @intCast(@backingInt(SIG.FPE)), .name = "FPE" },
                .{ .num = @intCast(@backingInt(SIG.KILL)), .name = "KILL" },
                .{ .num = @intCast(@backingInt(SIG.USR1)), .name = "USR1" },
                .{ .num = @intCast(@backingInt(SIG.SEGV)), .name = "SEGV" },
                .{ .num = @intCast(@backingInt(SIG.USR2)), .name = "USR2" },
                .{ .num = @intCast(@backingInt(SIG.PIPE)), .name = "PIPE" },
                .{ .num = @intCast(@backingInt(SIG.ALRM)), .name = "ALRM" },
                .{ .num = @intCast(@backingInt(SIG.TERM)), .name = "TERM" },
                .{ .num = @intCast(@backingInt(SIG.CHLD)), .name = "CHLD" },
                .{ .num = @intCast(@backingInt(SIG.CONT)), .name = "CONT" },
                .{ .num = @intCast(@backingInt(SIG.STOP)), .name = "STOP" },
                .{ .num = @intCast(@backingInt(SIG.TSTP)), .name = "TSTP" },
                .{ .num = @intCast(@backingInt(SIG.TTIN)), .name = "TTIN" },
                .{ .num = @intCast(@backingInt(SIG.TTOU)), .name = "TTOU" },
                .{ .num = @intCast(@backingInt(SIG.URG)), .name = "URG" },
                .{ .num = @intCast(@backingInt(SIG.XCPU)), .name = "XCPU" },
                .{ .num = @intCast(@backingInt(SIG.XFSZ)), .name = "XFSZ" },
                .{ .num = @intCast(@backingInt(SIG.VTALRM)), .name = "VTALRM" },
                .{ .num = @intCast(@backingInt(SIG.PROF)), .name = "PROF" },
                .{ .num = @intCast(@backingInt(SIG.WINCH)), .name = "WINCH" },
                .{ .num = @intCast(@backingInt(SIG.IO)), .name = "IO" },
                .{ .num = @intCast(@backingInt(SIG.SYS)), .name = "SYS" },
            };

            // If a signal number is given after -l, print just that signal name
            if (cmd.args.len >= 2) {
                const raw_num = std.fmt.parseInt(u16, cmd.args[1], 10) catch {
                    try IO.eprint("den: kill: {s}: invalid signal specification\n", .{cmd.args[1]});
                    self.last_exit_code = 1;
                    return;
                };
                const sig_num: u8 = if (raw_num > 128 and raw_num <= 255) @intCast(raw_num - 128) else if (raw_num <= 255) @intCast(raw_num) else 0;
                for (signal_table) |sig| {
                    if (sig.num == sig_num) {
                        try IO.print("{s}\n", .{sig.name});
                        self.last_exit_code = 0;
                        return;
                    }
                }
                try IO.eprint("den: kill: {d}: invalid signal specification\n", .{raw_num});
                self.last_exit_code = 1;
                return;
            }

            // Print all signals
            var col: usize = 0;
            for (signal_table) |sig| {
                try IO.print("{d:>2}) SIG{s: <8}", .{ sig.num, sig.name });
                col += 1;
                if (col >= 4) {
                    try IO.print("\n", .{});
                    col = 0;
                }
            }
            if (col > 0) {
                try IO.print("\n", .{});
            }
            self.last_exit_code = 0;
            return;
        }
    }

    if (cmd.args.len == 0) {
        try IO.eprint("den: kill: usage: kill [-s sigspec | -n signum | -sigspec] pid | jobspec ...\n", .{});
        self.last_exit_code = 1;
        return;
    }

    var signal: std.posix.SIG = .TERM; // Default signal
    var arg_idx: usize = 0;

    // Parse signal specification.
    //
    // The names come from `signalFromName`, which `kill -l` already used, rather
    // than a second shorter list: this one held six signals, so `kill -SEGV`
    // was refused here while the same command inside a chain -- which reaches
    // the executor's copy -- worked. A leading `SIG` is accepted too, and `-s`
    // and `-n`, all three of which the usage line below already promised.
    if (cmd.args.len > 1 and cmd.args[0].len > 0 and cmd.args[0][0] == '-') {
        const sig_arg = cmd.args[0];
        if (sig_arg.len > 1) {
            // `-s NAME` and `-n NUM` take the following argument.
            const takes_operand = std.mem.eql(u8, sig_arg, "-s") or std.mem.eql(u8, sig_arg, "-n");
            if (takes_operand and cmd.args.len < 3) {
                try IO.eprint("den: kill: {s}: option requires an argument\n", .{sig_arg});
                self.last_exit_code = 1;
                return;
            }

            const spec = if (takes_operand) cmd.args[1] else sig_arg[1..];
            const bare = if (std.mem.startsWith(u8, spec, "SIG")) spec[3..] else spec;

            if (signal_builtins.signalFromName(bare)) |num| {
                signal = @fromBackingInt(@intCast(num));
            } else if (std.fmt.parseInt(u32, spec, 10)) |sig_num| {
                if (sig_num > 64) {
                    try IO.eprint("den: kill: {s}: invalid signal specification\n", .{spec});
                    self.last_exit_code = 1;
                    return;
                }
                signal = @fromBackingInt(@intCast(sig_num));
            } else |_| {
                try IO.eprint("den: kill: {s}: invalid signal specification\n", .{spec});
                self.last_exit_code = 1;
                return;
            }
            arg_idx = if (takes_operand) 2 else 1;
        }
    }

    // Send signal to each specified process/job and preserve failure exit status
    var any_failed = false;
    while (arg_idx < cmd.args.len) : (arg_idx += 1) {
        const target = cmd.args[arg_idx];
        if (target.len == 0) {
            try IO.eprint("den: kill: '': arguments must be process or job IDs\n", .{});
            any_failed = true;
            continue;
        }

        if (target[0] == '%') {
            // Job specification
            const job_id = std.fmt.parseInt(usize, target[1..], 10) catch {
                try IO.eprint("den: kill: {s}: invalid job specification\n", .{target});
                any_failed = true;
                continue;
            };

            // Find job by ID and get its PID
            if (self.job_manager.findByJobId(job_id)) |slot| {
                if (self.job_manager.get(slot)) |job| {
                    std.posix.kill(job.pid, signal) catch {
                        try IO.eprint("den: kill: ({d}) - No such process\n", .{job.pid});
                        any_failed = true;
                        continue;
                    };
                }
            } else {
                try IO.eprint("den: kill: %{d}: no such job\n", .{job_id});
                any_failed = true;
                continue;
            }
        } else {
            // PID specification
            const pid = std.fmt.parseInt(i32, target, 10) catch {
                try IO.eprint("den: kill: {s}: arguments must be process or job IDs\n", .{target});
                any_failed = true;
                continue;
            };

            std.posix.kill(pid, signal) catch {
                try IO.eprint("den: kill: ({d}) - No such process\n", .{pid});
                any_failed = true;
                continue;
            };
        }
    }

    self.last_exit_code = if (any_failed) 1 else 0;
}
