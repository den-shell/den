const std = @import("std");
const builtin = @import("builtin");
const shell = @import("shell.zig");
const Completion = @import("utils/completion.zig").Completion;
const ShellCompletion = @import("shell_completion.zig").ShellCompletion;
const env_utils = @import("utils/env.zig");
const IO = @import("utils/io.zig").IO;

fn eprint(comptime fmt: []const u8, args: anytype) void {
    IO.eprint(fmt, args) catch {};
}
const LspServer = @import("lsp/server.zig").LspServer;
const function_definition = @import("shell/function_definition.zig");
const net_session = @import("net/session.zig");
const daemon_client = @import("net/daemon_client.zig");
const build_options = @import("build_options");
const upgrade = @import("upgrade.zig");
const import_zsh = @import("import_zsh.zig");
const compound = @import("parser/compound.zig");

/// Den Shell CLI
/// Provides command-line interface and subcommand handling
pub const VERSION = build_options.version;

pub const Command = enum {
    interactive, // Default: start interactive shell
    shell, // Explicit: start interactive shell
    exec, // Execute single command
    complete, // Get completions (JSON output)
    completion, // Generate shell completion script
    dev_setup, // Create development shim
    setup, // Install wrapper script
    set_shell, // Set as default shell
    uninstall, // Remove wrapper
    upgrade, // Install the latest GitHub release
    import_zsh, // Copy a zsh setup into den's startup files
    version, // Show version
    help, // Show help
    script, // Execute script file (implicit)
    command_string, // -c "command" - run command string
    lsp, // Start LSP server for IDE integration
    serve, // Start a distributed shell session server (--serve [addr])
    connect, // Connect to a remote shell session (--connect addr)
    session, // Manage persistent dend PTY + libghostty-vt sessions (den session ...)
};

pub const CliArgs = struct {
    command: Command,
    args: []const []const u8,
    allocator: std.mem.Allocator,
    config_path: ?[]const u8 = null, // Custom config path from --config flag
    json_output: bool = false, // Output results in JSON format (for -c commands)
    norc: bool = false, // Skip loading configuration files (--norc)
    restricted: bool = false, // Start in restricted mode (invoked as rden)
    login: bool = false, // -l/--login, or argv[0] beginning with `-`
    want_interactive: bool = false, // -i/--interactive, forcing the rc even with -c
    pantry_override: ?bool = null, // --pantry / --no-pantry session override
    // Ownership tracking: the heap-allocated argv slice (args may be a sub-slice of this)
    // and the process args iterator whose backing memory those slices borrow.
    _owned_argv: ?[]const []const u8 = null,
    _args_iter: ?std.process.Args.Iterator = null,

    pub fn deinit(self: *CliArgs) void {
        if (self._owned_argv) |owned| {
            self.allocator.free(owned);
            self._owned_argv = null;
        }
        if (self._args_iter) |*iter| {
            iter.deinit();
            self._args_iter = null;
        }
    }
};

/// Parse command line arguments
const ShortShellFlags = struct {
    interactive: bool = false,
    login: bool = false,
    command: bool = false,
};

fn shortShellFlags(arg: []const u8) ?ShortShellFlags {
    if (arg.len < 2 or arg[0] != '-') return null;
    var flags: ShortShellFlags = .{};
    for (arg[1..]) |flag| {
        switch (flag) {
            'i' => flags.interactive = true,
            'l' => flags.login = true,
            'c' => flags.command = true,
            else => return null,
        }
    }
    return flags;
}

pub fn parseArgs(allocator: std.mem.Allocator, process_args: std.process.Args) !CliArgs {
    var args = try process_args.iterateAllocator(allocator);
    errdefer args.deinit();

    // Capture program name and check for restricted mode (invoked as "rden")
    const prog_name = args.next() orelse "";
    const restricted_from_argv0 = blk: {
        // Get basename of program name
        const basename = if (std.mem.lastIndexOfScalar(u8, prog_name, '/')) |pos|
            prog_name[pos + 1 ..]
        else
            prog_name;
        break :blk std.mem.eql(u8, basename, "rden");
    };

    // login(1), Terminal.app and every other login launcher mark a login shell
    // by prefixing argv[0] with a dash (`-den`, the way zsh sees `-zsh`). There
    // is no flag in that case, so this is the only signal.
    const login_from_argv0 = blk: {
        const basename = if (std.mem.lastIndexOfScalar(u8, prog_name, '/')) |pos|
            prog_name[pos + 1 ..]
        else
            prog_name;
        break :blk basename.len > 0 and basename[0] == '-';
    };

    // Collect all arguments into a heap-allocated list so they survive this function
    var argv_list = std.ArrayList([]const u8).empty;
    defer argv_list.deinit(allocator);

    while (args.next()) |arg| {
        try argv_list.append(allocator, arg);
    }

    const argv = argv_list.items;

    // Parse global flags first (--config, --json, --norc)
    var config_path: ?[]const u8 = null;
    var json_output: bool = false;
    var norc: bool = false;
    var login: bool = false;
    var want_interactive: bool = false;
    var pantry_override: ?bool = null;
    var remaining_list = std.ArrayList([]const u8).empty;
    errdefer remaining_list.deinit(allocator);
    var i: usize = 0;

    while (i < argv.len) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            // End of Den global options; forward all remaining args verbatim.
            try remaining_list.appendSlice(allocator, argv[i + 1 ..]);
            break;
        } else if (std.mem.eql(u8, arg, "--config")) {
            // Next argument is the config path
            if (i + 1 < argv.len) {
                config_path = argv[i + 1];
                i += 2;
                continue;
            } else {
                eprint("Error: --config requires a path argument\n", .{});
                return error.MissingConfigPath;
            }
        } else if (std.mem.startsWith(u8, arg, "--config=")) {
            // --config=path format
            config_path = arg["--config=".len..];
            i += 1;
            continue;
        } else if (std.mem.eql(u8, arg, "--json")) {
            // Enable JSON output mode
            json_output = true;
            i += 1;
            continue;
        } else if (std.mem.eql(u8, arg, "--norc")) {
            // Skip loading configuration files
            norc = true;
            i += 1;
            continue;
        } else if (std.mem.eql(u8, arg, "--pantry")) {
            pantry_override = true;
            i += 1;
            continue;
        } else if (std.mem.eql(u8, arg, "--no-pantry")) {
            pantry_override = false;
            i += 1;
            continue;
        } else if (std.mem.eql(u8, arg, "-l") or std.mem.eql(u8, arg, "--login")) {
            login = true;
            i += 1;
            continue;
        } else if (std.mem.eql(u8, arg, "-i") or std.mem.eql(u8, arg, "--interactive")) {
            want_interactive = true;
            i += 1;
            continue;
        } else if (shortShellFlags(arg)) |flags| {
            // Grouped short shell flags like `-ilc` or `-lc`.
            login = login or flags.login;
            want_interactive = want_interactive or flags.interactive;
            i += 1;
            if (!flags.command) continue;
            try remaining_list.append(allocator, "-c");
            try remaining_list.appendSlice(allocator, argv[i..]);
            break;
        }
        // First subcommand, script path, or non-global flag: stop parsing Den
        // global flags so flags meant for subcommands/scripts (e.g.
        // `den exec rm -i file` or `den script.sh --config foo`) are never stripped.
        try remaining_list.appendSlice(allocator, argv[i..]);
        break;
    }

    const remaining_argv = try remaining_list.toOwnedSlice(allocator);

    // No arguments = interactive shell
    if (remaining_argv.len == 0) {
        allocator.free(remaining_argv);
        return CliArgs{
            .command = .interactive,
            .args = &[_][]const u8{},
            .allocator = allocator,
            .config_path = config_path,
            .json_output = json_output,
            .norc = norc,
            .restricted = restricted_from_argv0,
            .login = login or login_from_argv0,
            .want_interactive = want_interactive,
            .pantry_override = pantry_override,
            ._args_iter = args,
        };
    }

    const first_arg = remaining_argv[0];
    const sub_args = if (remaining_argv.len > 1) remaining_argv[1..] else &[_][]const u8{};

    var result = CliArgs{
        .command = .script,
        .args = remaining_argv,
        .allocator = allocator,
        .config_path = config_path,
        .json_output = json_output,
        .norc = norc,
        .restricted = restricted_from_argv0,
        .login = login or login_from_argv0,
        .want_interactive = want_interactive,
        .pantry_override = pantry_override,
        ._owned_argv = remaining_argv,
        ._args_iter = args,
    };

    if (std.mem.eql(u8, first_arg, "shell")) {
        result.command = .shell;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "exec")) {
        result.command = .exec;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "complete")) {
        result.command = .complete;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "completion")) {
        result.command = .completion;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "dev-setup")) {
        result.command = .dev_setup;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "setup")) {
        result.command = .setup;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "set-shell")) {
        result.command = .set_shell;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "uninstall")) {
        result.command = .uninstall;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "import-zsh")) {
        result.command = .import_zsh;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "upgrade")) {
        result.command = .upgrade;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "version") or std.mem.eql(u8, first_arg, "--version") or std.mem.eql(u8, first_arg, "-v")) {
        result.command = .version;
        result.args = &[_][]const u8{};
    } else if (std.mem.eql(u8, first_arg, "help") or std.mem.eql(u8, first_arg, "--help") or std.mem.eql(u8, first_arg, "-h")) {
        result.command = .help;
        result.args = &[_][]const u8{};
    } else if (std.mem.eql(u8, first_arg, "--lsp")) {
        result.command = .lsp;
        result.args = &[_][]const u8{};
    } else if (std.mem.eql(u8, first_arg, "--serve")) {
        result.command = .serve;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "--connect")) {
        result.command = .connect;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "session")) {
        result.command = .session;
        result.args = sub_args;
    } else if (std.mem.eql(u8, first_arg, "-c")) {
        result.command = .command_string;
        result.args = sub_args;
    }

    return result;
}

/// Execute the CLI command
pub fn execute(cli_args: CliArgs) !u8 {
    // When --norc is set, skip config loading by passing null config_path
    // and signaling the shell to use defaults only
    const effective_config_path = if (cli_args.norc) null else cli_args.config_path;
    switch (cli_args.command) {
        .interactive, .shell => return runInteractiveShell(cli_args.allocator, effective_config_path, cli_args.norc, cli_args.restricted, .{ .login = cli_args.login, .interactive = true, .pantry_override = cli_args.pantry_override }),
        .exec => return execCommand(cli_args.allocator, cli_args.args, effective_config_path, cli_args.norc, cli_args.restricted, .{ .login = cli_args.login, .interactive = cli_args.want_interactive, .pantry_override = cli_args.pantry_override }),
        .complete => try getCompletions(cli_args.allocator, cli_args.args),
        .completion => try generateCompletion(cli_args.allocator, cli_args.args),
        .dev_setup => try devSetup(cli_args.allocator),
        .setup => try setup(cli_args.allocator),
        .set_shell => try setShell(cli_args.allocator),
        .uninstall => try uninstall(cli_args.allocator),
        .upgrade => try upgrade.run(cli_args.allocator, cli_args.args, VERSION),
        .import_zsh => try import_zsh.run(cli_args.allocator, cli_args.args),
        .version => try showVersion(cli_args.allocator),
        .help => try showHelp(),
        .script => return runScript(cli_args.allocator, cli_args.args, effective_config_path, cli_args.norc, cli_args.restricted, .{ .login = cli_args.login, .interactive = cli_args.want_interactive, .pantry_override = cli_args.pantry_override }),
        .command_string => return runCommandString(cli_args.allocator, cli_args.args, effective_config_path, cli_args.json_output, cli_args.norc, cli_args.restricted, .{ .login = cli_args.login, .interactive = cli_args.want_interactive, .pantry_override = cli_args.pantry_override }),
        .lsp => try runLspServer(cli_args.allocator),
        .serve => try runSessionServer(cli_args.allocator, cli_args.args, effective_config_path, cli_args.norc),
        .connect => try runSessionClient(cli_args.args),
        .session => return daemon_client.runCli(cli_args.allocator, cli_args.args),
    }
    return 0;
}

/// Start a distributed shell-session server. Forks an authenticated Den shell per connection.
fn runSessionServer(allocator: std.mem.Allocator, args: []const []const u8, config_path: ?[]const u8, norc: bool) !void {
    if (comptime builtin.os.tag == .windows) {
        try IO.eprint("den: --serve is not supported on Windows\n", .{});
        return;
    }

    const spec = if (args.len > 0) args[0] else "";
    const addr = net_session.parseAddress(spec) orelse {
        try IO.eprint("den: --serve: invalid address '{s}' (expected host:port)\n", .{spec});
        return;
    };

    // Refuse non-loopback binds unless explicitly allowed.
    if (!net_session.isLoopback(addr.ip)) {
        const allow = std.c.getenv("DEN_ALLOW_REMOTE");
        const allowed = allow != null and std.mem.eql(u8, std.mem.span(allow.?), "1");
        if (!allowed) {
            try IO.eprint("den: --serve: refusing to bind non-loopback address {s} without DEN_ALLOW_REMOTE=1\n", .{addr.host});
            return;
        }
    }

    // Require token authentication on every connection (use DEN_SERVE_TOKEN or generate a random 256-bit token).
    var generated_token: [64]u8 = undefined;
    const auth_token: []const u8 = if (std.c.getenv("DEN_SERVE_TOKEN")) |tok_ptr| blk: {
        const s = std.mem.span(tok_ptr);
        if (s.len > 0) break :blk s;
        net_session.generateToken(&generated_token);
        break :blk &generated_token;
    } else blk: {
        net_session.generateToken(&generated_token);
        break :blk &generated_token;
    };

    const listener = net_session.bindListen(addr.ip, addr.port) catch |err| {
        try IO.eprint("den: --serve: {s}:{d}: {s}\n", .{ addr.host, addr.port, @errorName(err) });
        return;
    };
    defer _ = std.c.close(listener);

    try IO.print("den session server listening on {s}:{d}\n", .{ addr.host, addr.port });
    if (std.c.getenv("DEN_SERVE_TOKEN") == null) {
        try IO.eprint("den: --serve: generated session token (export DEN_SERVE_TOKEN before running den --connect): {s}\n", .{auth_token});
    }

    var active_sessions: usize = 0;

    while (true) {
        // Reap any finished session children to avoid zombie accumulation.
        while (true) {
            var st: c_int = 0;
            const reaped = std.c.waitpid(-1, &st, std.c.W.NOHANG);
            if (reaped > 0) {
                active_sessions -|= 1;
            } else {
                break;
            }
        }

        const conn = net_session.acceptConn(listener) catch continue;

        if (active_sessions >= net_session.max_concurrent_sessions) {
            net_session.writeAll(conn, "den: too many active sessions\n") catch {};
            _ = std.c.close(conn);
            continue;
        }

        const pid = std.c.fork();
        if (pid < 0) {
            _ = std.c.close(conn);
            continue;
        }
        if (pid == 0) {
            // Child: authenticate before wiring stdio and spawning shell.
            _ = std.c.close(listener);
            if (!net_session.verifyClientToken(conn, auth_token)) {
                net_session.writeAll(conn, "den: authentication failed\n") catch {};
                _ = std.c.close(conn);
                std.c._exit(1);
            }
            _ = std.c.dup2(conn, 0);
            _ = std.c.dup2(conn, 1);
            _ = std.c.dup2(conn, 2);
            if (conn > 2) _ = std.c.close(conn);
            const exit_code = runInteractiveShell(allocator, config_path, norc, false, .{ .interactive = true }) catch 1;
            std.c._exit(exit_code);
        } else {
            // Parent: hand the connection to the child and track active count.
            active_sessions += 1;
            _ = std.c.close(conn);
        }
    }
}

/// Connect the local terminal to a remote Den session.
fn runSessionClient(args: []const []const u8) !void {
    const spec = if (args.len > 0) args[0] else "";
    const addr = net_session.parseAddress(spec) orelse {
        try IO.eprint("den: --connect: invalid address '{s}' (expected host:port)\n", .{spec});
        return;
    };
    net_session.runClient(addr.host, addr.port) catch |err| {
        try IO.eprint("den: --connect: {s}:{d}: {s}\n", .{ addr.host, addr.port, @errorName(err) });
    };
}

/// Start LSP server for IDE integration
fn runLspServer(allocator: std.mem.Allocator) !void {
    var server = LspServer.init(allocator);
    defer server.deinit();
    try server.run();
}

/// Start interactive shell
fn runInteractiveShell(allocator: std.mem.Allocator, config_path: ?[]const u8, norc: bool, restricted: bool, mode: shell.StartupMode) !u8 {
    const den_shell = try allocator.create(shell.Shell);
    defer allocator.destroy(den_shell);
    den_shell.* = try shell.Shell.initWithMode(allocator, config_path, norc, mode);
    defer den_shell.deinit();
    if (restricted) den_shell.option_restricted = true;

    // ~/.denenv, then ~/.denprofile for a login shell, then ~/.denrc.
    if (!norc) den_shell.sourceStartupFiles(mode);
    den_shell.pantry.onStartup(den_shell);

    try den_shell.run();
    return @truncate(@as(u32, @bitCast(den_shell.last_exit_code)));
}

/// Execute a single command
fn execCommand(allocator: std.mem.Allocator, args: []const []const u8, config_path: ?[]const u8, norc: bool, restricted: bool, mode: shell.StartupMode) !u8 {
    if (args.len == 0) {
        eprint("Error: 'exec' requires a command argument\n", .{});
        eprint("Usage: den exec <command>\n", .{});
        return error.MissingCommand;
    }

    // Join arguments dynamically (no 4 KB silent truncation)
    var cmd_list: std.ArrayListUnmanaged(u8) = .empty;
    defer cmd_list.deinit(allocator);
    for (args, 0..) |arg, i| {
        if (i > 0) try cmd_list.append(allocator, ' ');
        try cmd_list.appendSlice(allocator, arg);
    }
    const command = cmd_list.items;

    const den_shell = try allocator.create(shell.Shell);
    defer allocator.destroy(den_shell);
    den_shell.* = try shell.Shell.initWithMode(allocator, config_path, norc, mode);
    defer den_shell.deinit();
    if (restricted) den_shell.option_restricted = true;

    // Startup files, before the command runs: ~/.denenv always, ~/.denprofile
    // for a login shell, ~/.denrc only when -i asked for an interactive shell.
    if (!norc) den_shell.sourceStartupFiles(mode);
    den_shell.pantry.onStartup(den_shell);

    // Execute the command
    den_shell.executeCommand(command) catch |err| {
        den_shell.executeExitTrap();
        eprint("Error executing command: {}\n", .{err});
        return err;
    };
    den_shell.executeExitTrap();
    return @truncate(@as(u32, @bitCast(den_shell.last_exit_code)));
}

/// Get completions for input (JSON output)
fn getCompletions(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len == 0) {
        eprint("Error: 'complete' requires input argument\n", .{});
        eprint("Usage: den complete <input>\n", .{});
        return error.MissingInput;
    }

    // For simplicity, just use the first argument as the input to complete
    const input = args[0];

    // Initialize completion system
    var comp = Completion.init(allocator);

    // Determine what to complete
    var completions: [][]const u8 = &[_][]const u8{};
    defer {
        for (completions) |c| allocator.free(c);
        allocator.free(completions);
    }

    // Extract the word being completed (after the last space, if any).
    const last_space = std.mem.lastIndexOfScalar(u8, input, ' ');
    const word_to_complete = if (last_space) |idx| input[idx + 1 ..] else input;

    // If completing a path argument (contains '/' or starts with '.') or any
    // non-first word, complete files; otherwise complete commands.
    if (std.mem.indexOf(u8, word_to_complete, "/") != null or std.mem.startsWith(u8, word_to_complete, ".") or last_space != null) {
        completions = comp.completeFile(word_to_complete) catch &[_][]const u8{};
    } else {
        completions = comp.completeCommand(word_to_complete) catch &[_][]const u8{};
    }

    // Output as valid JSON array with proper string escaping
    var json_out: std.ArrayListUnmanaged(u8) = .empty;
    defer json_out.deinit(allocator);
    try json_out.append(allocator, '[');
    for (completions, 0..) |completion, ci| {
        if (ci > 0) try json_out.append(allocator, ',');
        try appendJsonEscapedString(allocator, &json_out, completion);
    }
    try json_out.appendSlice(allocator, "]\n");
    IO.print("{s}", .{json_out.items}) catch {};
}

fn appendJsonEscapedString(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0c => try out.appendSlice(allocator, "\\f"),
            else => {
                if (c < 0x20) {
                    var esc: [6]u8 = undefined;
                    const formatted = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{c}) catch unreachable;
                    try out.appendSlice(allocator, formatted);
                } else {
                    try out.append(allocator, c);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

fn formatShellWrapperScript(allocator: std.mem.Allocator, exe_path: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "#!/bin/sh\nexec '");
    for (exe_path) |c| {
        if (c == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, c);
        }
    }
    try out.appendSlice(allocator, "' \"$@\"\n");
    return out.toOwnedSlice(allocator);
}

/// Generate shell completion script
fn generateCompletion(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len == 0) {
        eprint("Error: 'completion' requires shell type argument\n", .{});
        eprint("Usage: den completion <bash|zsh|fish>\n", .{});
        eprint("\nExamples:\n", .{});
        eprint("  den completion bash > ~/.local/share/bash-completion/completions/den\n", .{});
        eprint("  den completion zsh > ~/.zsh/completions/_den\n", .{});
        eprint("  den completion fish > ~/.config/fish/completions/den.fish\n", .{});
        return error.MissingShellType;
    }

    const shell_type = args[0];

    // Validate shell type
    if (!std.mem.eql(u8, shell_type, "bash") and
        !std.mem.eql(u8, shell_type, "zsh") and
        !std.mem.eql(u8, shell_type, "fish"))
    {
        eprint("Error: Unsupported shell type '{s}'\n", .{shell_type});
        eprint("Supported shells: bash, zsh, fish\n", .{});
        return error.UnsupportedShell;
    }

    var comp = ShellCompletion.init(allocator);
    const script = try comp.generate(shell_type);

    IO.print("{s}", .{script}) catch {};
}

/// Create development shim
fn devSetup(allocator: std.mem.Allocator) !void {
    eprint("Creating development shim...\n", .{});

    // Get current executable path
    var exe_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe_path_len = try std.process.executablePath(std.Options.debug_io, &exe_path_buf);
    const exe_path = exe_path_buf[0..exe_path_len];

    // Create shim in ~/.local/bin/den
    const home = env_utils.getEnv("HOME") orelse {
        eprint("Error: HOME environment variable not set\n", .{});
        return error.NoHomeDir;
    };

    var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const shim_path = try std.fmt.bufPrint(&home_buf, "{s}/.local/bin/den", .{home});

    // Ensure ~/.local/bin exists
    var local_bin_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const local_bin_dir = try std.fmt.bufPrint(&local_bin_dir_buf, "{s}/.local/bin", .{home});
    std.Io.Dir.cwd().createDirPath(std.Options.debug_io, local_bin_dir) catch |err| {
        return err;
    };

    // Create shim file
    const shim_file = try std.Io.Dir.cwd().createFile(std.Options.debug_io, shim_path, .{ .truncate = true });
    defer shim_file.close(std.Options.debug_io);

    const shim_content = try formatShellWrapperScript(allocator, exe_path);
    defer allocator.free(shim_content);

    try shim_file.writeStreamingAll(std.Options.debug_io, shim_content);

    // Make executable
    if (builtin.os.tag != .windows) {
        try shim_file.setPermissions(std.Options.debug_io, std.Io.File.Permissions.fromMode(0o755));
    }

    eprint("Development shim created at: {s}\n", .{shim_path});
    eprint("Make sure ~/.local/bin is in your PATH\n", .{});
}

/// Install wrapper script
fn setup(allocator: std.mem.Allocator) !void {
    // Using std.debug.print instead

    eprint("Installing Den shell wrapper...\n", .{});

    // Get current executable path
    var exe_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe_path_len = try std.process.executablePath(std.Options.debug_io, &exe_path_buf);
    const exe_path = exe_path_buf[0..exe_path_len];

    const home = env_utils.getEnv("HOME") orelse {
        eprint("Error: HOME environment variable not set\n", .{});
        return error.NoHomeDir;
    };

    var wrapper_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const wrapper_path = try std.fmt.bufPrint(&wrapper_path_buf, "{s}/.local/bin/den", .{home});

    // Ensure ~/.local/bin exists
    var local_bin_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const local_bin_dir = try std.fmt.bufPrint(&local_bin_dir_buf, "{s}/.local/bin", .{home});
    std.Io.Dir.cwd().createDirPath(std.Options.debug_io, local_bin_dir) catch |err| {
        return err;
    };

    // Create wrapper script
    const wrapper_file = try std.Io.Dir.cwd().createFile(std.Options.debug_io, wrapper_path, .{ .truncate = true });
    defer wrapper_file.close(std.Options.debug_io);

    const wrapper_content = try formatShellWrapperScript(allocator, exe_path);
    defer allocator.free(wrapper_content);

    try wrapper_file.writeStreamingAll(std.Options.debug_io, wrapper_content);
    if (builtin.os.tag != .windows) {
        try wrapper_file.setPermissions(std.Options.debug_io, std.Io.File.Permissions.fromMode(0o755));
    }

    eprint("Wrapper installed at: {s}\n", .{wrapper_path});
    eprint("\nTo use Den shell:\n", .{});
    eprint("  1. Make sure ~/.local/bin is in your PATH\n", .{});
    eprint("  2. Run 'den set-shell' to set it as your default shell\n", .{});
}

/// Set Den as default shell
fn setShell(_: std.mem.Allocator) !void {
    // Using std.debug.print instead

    eprint("Setting Den as default shell...\n", .{});

    const home = env_utils.getEnv("HOME") orelse {
        eprint("Error: HOME environment variable not set\n", .{});
        return error.NoHomeDir;
    };

    var den_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const den_path = try std.fmt.bufPrint(&den_path_buf, "{s}/.local/bin/den", .{home});

    // Check if den wrapper exists
    std.Io.Dir.cwd().access(std.Options.debug_io, den_path, .{}) catch {
        eprint("Error: Den wrapper not found. Run 'den setup' first.\n", .{});
        return error.WrapperNotFound;
    };

    eprint("\nTo set Den as your default shell, run:\n", .{});
    eprint("  chsh -s {s}\n", .{den_path});
    eprint("\nNote: You may need to add the shell path to /etc/shells first:\n", .{});
    eprint("  echo '{s}' | sudo tee -a /etc/shells\n", .{den_path});
}

/// Uninstall Den wrapper
fn uninstall(_: std.mem.Allocator) !void {
    // Using std.debug.print instead

    eprint("Uninstalling Den shell wrapper...\n", .{});

    const home = env_utils.getEnv("HOME") orelse {
        eprint("Error: HOME environment variable not set\n", .{});
        return error.NoHomeDir;
    };

    var wrapper_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const wrapper_path = try std.fmt.bufPrint(&wrapper_path_buf, "{s}/.local/bin/den", .{home});

    // Remove wrapper
    std.Io.Dir.cwd().deleteFile(std.Options.debug_io, wrapper_path) catch |err| {
        if (err == error.FileNotFound) {
            eprint("Wrapper not found (already uninstalled?)\n", .{});
            return;
        }
        return err;
    };

    eprint("Wrapper removed from: {s}\n", .{wrapper_path});
    eprint("\nIf Den was your default shell, remember to change it back:\n", .{});
    eprint("  chsh -s /bin/bash  # or your preferred shell\n", .{});
}

/// Show version (stdout remains exact `Den Shell vX.Y.Z` for scripts and
/// `den upgrade` binary validation; an update hint is printed to stderr only
/// when stderr is an interactive TTY and the local cache has a newer release).
fn showVersion(allocator: std.mem.Allocator) !void {
    IO.print("Den Shell v{s}\n", .{VERSION}) catch {};
    const stderr_is_tty = if (comptime builtin.os.tag == .windows)
        false
    else
        (std.Io.File{ .handle = std.posix.STDERR_FILENO, .flags = .{ .nonblocking = false } }).isTty(std.Options.debug_io) catch false;
    if (stderr_is_tty) {
        if (upgrade.checkCachedUpdateNotice(allocator, VERSION)) |latest| {
            defer allocator.free(latest);
            IO.eprint(
                "\x1b[33mUpdate available:\x1b[0m v{s} -> \x1b[32mv{s}\x1b[0m (run 'den upgrade')\n",
                .{ VERSION, latest },
            ) catch {};
        }
    }
}

/// Show help
fn showHelp() !void {
    IO.print(
        \\Den Shell - A modern shell written in Zig
        \\
        \\Usage:
        \\  den                       Start interactive shell (default)
        \\  den shell                 Start interactive shell (explicit)
        \\  den exec <cmd>            Execute single command
        \\  den complete <input>      Get completions (JSON output)
        \\  den completion <shell>    Generate shell completion script
        \\  den dev-setup             Create development shim
        \\  den setup                 Install wrapper script
        \\  den set-shell             Set as default shell
        \\  den uninstall             Remove wrapper
        \\  den upgrade [--check]     Check for or install the latest GitHub release
        \\  den session <cmd>         Manage persistent PTY + libghostty-vt sessions (dend)
        \\  den version               Show version
        \\  den help                  Show this help
        \\  den <script>              Execute script file
        \\
        \\Options:
        \\  -h, --help                Show help
        \\  -v, --version             Show version
        \\  -c <command>              Execute command string
        \\  --config <path>           Use custom config file
        \\  --norc                    Skip loading configuration files
        \\  --pantry                  Enable Pantry auto-management for this session
        \\  --no-pantry               Disable Pantry auto-management for this session
        \\  --json                    Output results in JSON format (with -c)
        \\  --lsp                     Start Language Server Protocol server
        \\
        \\Completion:
        \\  den completion bash       Generate Bash completion script
        \\  den completion zsh        Generate Zsh completion script
        \\  den completion fish       Generate Fish completion script
        \\
        \\Examples:
        \\  den                                      # Start interactive shell
        \\  den exec echo "Hello, World!"            # Execute command
        \\  den script.sh                            # Run script file
        \\  den setup                                # Install Den
        \\  den upgrade                              # Upgrade to the latest release
        \\  den --config ~/custom.jsonc              # Use custom config
        \\  den completion bash > /etc/bash_completion.d/den   # Install Bash completion
        \\
        \\For more information, visit: https://github.com/den-shell/den
        \\
    , .{}) catch {};
}

/// Run script file
fn runScript(allocator: std.mem.Allocator, args: []const []const u8, config_path: ?[]const u8, norc: bool, restricted: bool, mode: shell.StartupMode) !u8 {
    if (args.len == 0) {
        eprint("Error: script file required\n", .{});
        return error.MissingScriptFile;
    }

    const script_path = args[0];
    const script_args = if (args.len > 1) args[1..] else &[_][]const u8{};

    const den_shell = try allocator.create(shell.Shell);
    defer allocator.destroy(den_shell);
    den_shell.* = try shell.Shell.initWithMode(allocator, config_path, norc, mode);
    defer den_shell.deinit();
    if (restricted) den_shell.option_restricted = true;

    // Startup files, before the command runs: ~/.denenv always, ~/.denprofile
    // for a login shell, ~/.denrc only when -i asked for an interactive shell.
    if (!norc) den_shell.sourceStartupFiles(mode);
    den_shell.pantry.onStartup(den_shell);

    try den_shell.runScript(script_path, "den", script_args);
    den_shell.executeExitTrap();

    return @truncate(@as(u32, @bitCast(den_shell.last_exit_code)));
}

/// Run command string (-c "command")
fn runCommandString(allocator: std.mem.Allocator, args: []const []const u8, config_path: ?[]const u8, json_output: bool, norc: bool, restricted: bool, mode: shell.StartupMode) !u8 {
    if (args.len == 0) {
        if (json_output) {
            try IO.print("{{\"error\":\"missing command string\",\"exit_code\":1}}\n", .{});
        } else {
            eprint("Error: -c requires a command string\n", .{});
        }
        return error.MissingCommandString;
    }

    const raw_command = args[0];

    // Quote-aware backslash-newline continuation removal (dynamically allocated;
    // preserves \<newline> literally inside single quotes, matching POSIX).
    var cmd_list = try std.ArrayListUnmanaged(u8).initCapacity(allocator, raw_command.len);
    defer cmd_list.deinit(allocator);
    {
        var ci: usize = 0;
        var in_sq = false;
        var in_dq = false;
        while (ci < raw_command.len) {
            const c = raw_command[ci];
            if (in_sq) {
                if (c == '\'') in_sq = false;
                try cmd_list.append(allocator, c);
                ci += 1;
            } else if (c == '\\' and ci + 1 < raw_command.len and raw_command[ci + 1] == '\n') {
                ci += 2; // Line continuation outside single quotes
            } else if (c == '\\' and ci + 1 < raw_command.len) {
                try cmd_list.append(allocator, c);
                try cmd_list.append(allocator, raw_command[ci + 1]);
                ci += 2;
            } else {
                if (c == '\'' and !in_dq) {
                    in_sq = true;
                } else if (c == '"') {
                    in_dq = !in_dq;
                }
                try cmd_list.append(allocator, c);
                ci += 1;
            }
        }
    }
    const command = cmd_list.items;

    const den_shell = try allocator.create(shell.Shell);
    defer allocator.destroy(den_shell);
    den_shell.* = try shell.Shell.initWithMode(allocator, config_path, norc, mode);
    defer den_shell.deinit();
    if (restricted) den_shell.option_restricted = true;

    if (args.len > 1) try den_shell.setPositionalArguments(args[1], args[2..]);

    // Startup files, before the command runs: ~/.denenv always, ~/.denprofile
    // for a login shell, ~/.denrc only when -i asked for an interactive shell.
    if (!norc) den_shell.sourceStartupFiles(mode);
    den_shell.pantry.onStartup(den_shell);

    // If multi-line, process line-by-line using script-style execution
    if (std.mem.indexOfScalar(u8, command, '\n') != null) {
        const functions = @import("scripting/functions.zig");

        // Quote-aware line splitting into a dynamic list (no 10k-line silent drop)
        var lines_list: std.ArrayListUnmanaged([]const u8) = .empty;
        defer lines_list.deinit(allocator);
        {
            var line_start: usize = 0;
            var in_sq = false;
            var in_dq = false;
            var escaped = false;
            var ci2: usize = 0;
            while (ci2 < command.len) : (ci2 += 1) {
                if (escaped) {
                    escaped = false;
                    continue;
                }
                const ch = command[ci2];
                if (ch == '\\' and !in_sq) {
                    escaped = true;
                    continue;
                }
                if (ch == '\'' and !in_dq) {
                    in_sq = !in_sq;
                } else if (ch == '"' and !in_sq) {
                    in_dq = !in_dq;
                } else if (ch == '\n' and !in_sq and !in_dq) {
                    try lines_list.append(allocator, command[line_start..ci2]);
                    line_start = ci2 + 1;
                }
            }
            if (line_start <= command.len) {
                try lines_list.append(allocator, command[line_start..command.len]);
            }
        }
        const lines = lines_list.items;

        var line_num: usize = 0;
        var func_parser = functions.FunctionParser.init(allocator);

        while (line_num < lines.len) : (line_num += 1) {
            den_shell.current_line = line_num + 1;
            const trimmed = std.mem.trim(u8, lines[line_num], &std.ascii.whitespace);
            if (trimmed.len == 0 or trimmed[0] == '#') continue;

            // Check function definitions
            const is_func_kw = std.mem.startsWith(u8, trimmed, "function ");
            var is_paren_syntax = false;
            if (function_definition.isFunctionDefinitionStart(trimmed)) {
                if (std.mem.indexOf(u8, trimmed, "{") != null) {
                    is_paren_syntax = true;
                } else if (line_num + 1 < lines.len) {
                    const next_t = std.mem.trim(u8, lines[line_num + 1], &std.ascii.whitespace);
                    if (std.mem.startsWith(u8, next_t, "{")) is_paren_syntax = true;
                }
            }
            if (is_func_kw or is_paren_syntax) {
                const result = func_parser.parseFunction(lines, line_num) catch break;
                defer {
                    allocator.free(result.name);
                    for (result.body) |line| allocator.free(line);
                    allocator.free(result.body);
                }
                den_shell.function_manager.defineFunction(result.name, result.body, false) catch break;
                line_num = result.end;
                continue;
            }

            const collected = try compound.collectCommand(allocator, lines, line_num);
            defer if (collected.owned) allocator.free(collected.text);
            line_num = collected.end;
            den_shell.executeCommand(collected.text) catch {};
            if (den_shell.exit_requested) break;
            if (den_shell.option_errexit and den_shell.last_exit_code != 0) break;
        }
        den_shell.current_line = 0;
    } else {
        // Single-line command
        den_shell.executeCommand(command) catch |err| {
            den_shell.executeExitTrap();
            if (json_output) {
                try IO.print("{{\"error\":\"{s}\",\"exit_code\":{d}}}\n", .{ @errorName(err), den_shell.last_exit_code });
            }
            return err;
        };
    }

    // Fire EXIT trap before leaving
    den_shell.executeExitTrap();

    // Output JSON result if requested
    if (json_output) {
        try IO.print("{{\"exit_code\":{d}}}\n", .{den_shell.last_exit_code});
    }

    return @truncate(@as(u32, @bitCast(den_shell.last_exit_code)));
}

// Tests
test "parseArgs: no arguments" {
    // This test is conceptual - actual testing would require mocking process.args
    // Which is complex in Zig. The logic is simple enough to verify manually.
}

test "parseArgs: version flag" {
    // Conceptual test
}

test "parseArgs: help flag" {
    // Conceptual test
}

test "recognize single and grouped short shell flags" {
    const testing = std.testing;
    const with_command: ShortShellFlags = .{ .login = true, .interactive = true, .command = true };
    try testing.expectEqual(with_command, shortShellFlags("-ilc").?);
    try testing.expectEqual(with_command, shortShellFlags("-cli").?);
    try testing.expectEqual(ShortShellFlags{ .login = true }, shortShellFlags("-ll").?);
    try testing.expectEqual(ShortShellFlags{ .command = true }, shortShellFlags("-c").?);
    try testing.expect(shortShellFlags("--install") == null);
    try testing.expect(shortShellFlags("-iother") == null);
}
