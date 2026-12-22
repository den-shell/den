const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli.zig");
const Shell = @import("shell.zig").Shell;

/// Disable the 256 KB per-thread alternate signal stack and Mach-O/ELF stack
/// trace symbolizer in stripped release builds (kept enabled in Debug builds).
pub const std_options: std.Options = .{
    .enable_segfault_handler = builtin.mode == .debug,
    .signal_stack_size = if (builtin.mode == .debug) (1 << 18) else null,
    .log_level = if (builtin.mode == .debug) .debug else .err,
};

// Use the lightweight `Init.Minimal` entry point. The full `std.process.Init`
// eagerly constructs an arena, a general-purpose allocator, an Io implementation,
// and an `environ_map` of *every* environment variable before main() runs — about
// 1ms of startup. Den builds its own environment from C `environ` and uses the
// libc allocator, so it needs none of that; Minimal gives just the args.
pub fn main(init: std.process.Init.Minimal) !u8 {
    // Drop setgid/setuid privileges before touching any config files or CLI args.
    Shell.dropPrivilegesIfElevated();

    if (builtin.mode == .debug) {
        // Keep leak detection in Debug builds.
        var gpa: std.heap.DebugAllocator(.{}) = .{};
        defer _ = gpa.deinit();
        return run(gpa.allocator(), init.args);
    } else {
        // Release: the libc allocator (malloc) — lean and fast, libc is always linked.
        return run(std.heap.c_allocator, init.args);
    }
}

fn run(allocator: std.mem.Allocator, args: std.process.Args) !u8 {
    var cli_args = try cli.parseArgs(allocator, args);
    defer cli_args.deinit();
    return cli.execute(cli_args);
}

test {
    std.testing.refAllDecls(@This());
    // Modules whose tests no other step pulls in.
    _ = @import("parser/compound.zig");
    _ = @import("utils/syntax_highlight.zig");
    _ = @import("utils/typo_correction.zig");
    _ = @import("upgrade.zig");
    _ = @import("utils/signals.zig");
    _ = @import("utils/terminal/escape.zig");
    _ = @import("types/config.zig");
    _ = @import("pantry/mod.zig");
}
