const std = @import("std");
const terminal_mode = @import("utils/terminal/mode.zig");
const types = @import("types/mod.zig");
const parser_mod = @import("parser/mod.zig");
const executor_mod = @import("executor/mod.zig");
const IO = @import("utils/io.zig").IO;
const redirection = @import("executor/redirection.zig");
const process_util = @import("utils/process.zig");

fn getEnvOwned(allocator: std.mem.Allocator, key: [*:0]const u8) ?[]u8 {
    const raw = std.c.getenv(key) orelse return null;
    const value = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
    return allocator.dupe(u8, value) catch null;
}

/// Append `raw` to `list` if it's a non-empty, not-yet-seen path. `list` owns the
/// duplicated string; `seen` borrows the same pointer for dedup.
fn addUniquePath(
    allocator: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    seen: *std.StringHashMap(void),
    raw: []const u8,
) !void {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len == 0) return;
    if (seen.contains(trimmed)) return;
    const owned = try allocator.dupe(u8, trimmed);
    errdefer allocator.free(owned);
    try list.append(allocator, owned);
    try seen.put(owned, {});
}

/// Read a newline-separated path file (e.g. /etc/paths) and append each entry.
/// Missing or unreadable files are silently ignored, matching path_helper.
fn appendPathsFromFile(
    allocator: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    seen: *std.StringHashMap(void),
    path: []const u8,
) void {
    const file = std.Io.Dir.openFileAbsolute(std.Options.debug_io, path, .{}) catch return;
    defer file.close(std.Options.debug_io);
    const content = IO.readFileAlloc(allocator, file, 64 * 1024) catch return;
    defer allocator.free(content);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        addUniquePath(allocator, list, seen, line) catch {};
    }
}

/// macOS GUI terminals launch the login shell with a bare PATH
/// (/usr/bin:/bin:/usr/sbin:/sbin plus the terminal's own dir). The system
/// convention — implemented by /usr/libexec/path_helper and invoked from
/// /etc/zprofile — is to build PATH from /etc/paths and /etc/paths.d/*, then
/// append whatever was already there. We replicate that natively (no subprocess)
/// so Homebrew, ~/.local/bin, cargo, etc. resolve, while keeping startup fast.
fn applySystemPaths(allocator: std.mem.Allocator, env: *std.StringHashMap([]const u8)) !void {
    if (builtin.os.tag != .macos) return;

    var list = std.ArrayList([]const u8).empty;
    defer {
        for (list.items) |p| allocator.free(p);
        list.deinit(allocator);
    }
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    // 1. Base system paths.
    appendPathsFromFile(allocator, &list, &seen, "/etc/paths");

    // 2. Drop-in fragments, applied in sorted filename order (as path_helper does).
    if (std.Io.Dir.openDirAbsolute(std.Options.debug_io, "/etc/paths.d", .{ .iterate = true })) |dir_const| {
        var dir = dir_const;
        defer dir.close(std.Options.debug_io);

        var names = std.ArrayList([]const u8).empty;
        defer {
            for (names.items) |n| allocator.free(n);
            names.deinit(allocator);
        }
        var it = dir.iterate();
        while (it.next(std.Options.debug_io) catch null) |entry| {
            if (entry.kind != .file) continue;
            const name = allocator.dupe(u8, entry.name) catch continue;
            names.append(allocator, name) catch {
                allocator.free(name);
                continue;
            };
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        for (names.items) |name| {
            const full = std.fmt.allocPrint(allocator, "/etc/paths.d/{s}", .{name}) catch continue;
            defer allocator.free(full);
            appendPathsFromFile(allocator, &list, &seen, full);
        }
    } else |_| {}

    // 3. Preserve entries already present in the inherited PATH.
    if (env.get("PATH")) |existing| {
        var it = std.mem.splitScalar(u8, existing, ':');
        while (it.next()) |p| addUniquePath(allocator, &list, &seen, p) catch {};
    }

    if (list.items.len == 0) return;

    const joined = try std.mem.join(allocator, ":", list.items);
    errdefer allocator.free(joined);
    const key = try allocator.dupe(u8, "PATH");
    errdefer allocator.free(key);

    if (env.fetchRemove("PATH")) |old| {
        allocator.free(old.key);
        allocator.free(old.value);
    }
    try env.put(key, joined);
}

const Terminal = @import("utils/terminal.zig");
const LineEditor = Terminal.LineEditor;
const keymap = Terminal.keymap;
const bindkey_spec = @import("compat/bindkey.zig");
const zstyle_mod = @import("compat/zstyle.zig");
const Completion = @import("utils/completion.zig").Completion;
const Expansion = @import("utils/expansion.zig").Expansion;
const Glob = @import("utils/glob.zig").Glob;
const BraceExpander = @import("utils/brace.zig").BraceExpander;
const ScriptManager = @import("scripting/script_manager.zig").ScriptManager;
const FunctionManager = @import("scripting/functions.zig").FunctionManager;
const ControlFlowExecutor = @import("scripting/control_flow.zig").ControlFlowExecutor;
const PluginRegistry = @import("plugins/interface.zig").PluginRegistry;
const PluginManager = @import("plugins/manager.zig").PluginManager;
const HookType = @import("plugins/interface.zig").HookType;
const HookContext = @import("plugins/interface.zig").HookContext;
const AutoSuggestPlugin = @import("plugins/builtin_plugins_advanced.zig").AutoSuggestPlugin;
const HighlightPlugin = @import("plugins/builtin_plugins_advanced.zig").HighlightPlugin;
const ScriptSuggesterPlugin = @import("plugins/builtin_plugins_advanced.zig").ScriptSuggesterPlugin;
const concurrency = @import("utils/concurrency.zig");
const diagnostic = @import("utils/diagnostic.zig");
const config_loader = @import("config_loader.zig");
const builtin = @import("builtin");
const env_utils = @import("utils/env.zig");
const PromptRenderer = @import("prompt/renderer.zig").PromptRenderer;
const PromptContext = @import("prompt/types.zig").PromptContext;
const PromptTemplate = @import("prompt/types.zig").PromptTemplate;
const SystemInfo = @import("prompt/sysinfo.zig").SystemInfo;
const GitModule = @import("prompt/git.zig").GitModule;
const AsyncGitFetcher = @import("prompt/async_git.zig").AsyncGitFetcher;
const ansi = @import("utils/ansi.zig");
const signals = @import("utils/signals.zig");
const HistoryExpansion = @import("utils/history_expansion.zig").HistoryExpansion;
const ContextCompletion = @import("utils/context_completion.zig").ContextCompletion;
const CompletionRegistry = @import("utils/completion_registry.zig").CompletionRegistry;
const CompletionSpec = @import("utils/completion_registry.zig").CompletionSpec;
const LoadableBuiltins = @import("utils/loadable.zig").LoadableBuiltins;
const History = @import("history/history.zig").History;
const StructuredHistory = @import("history/sqlite_history.zig").StructuredHistory;
const jobs_mod = @import("jobs/mod.zig");
const JobManager = jobs_mod.JobManager;
const JobStatus = jobs_mod.JobStatus;
const ProcessId = jobs_mod.ProcessId;
const BackgroundJob = jobs_mod.BackgroundJob;
const regex = @import("utils/regex.zig");
const matchRegexAt = regex.matchRegexAt;
const config_watch = @import("utils/config_watch.zig");
const getConfigMtime = config_watch.getConfigMtime;
const shell_mod = @import("shell/mod.zig");
const compound_exec = @import("shell/compound_execution.zig");
const compound_parser = @import("parser/compound.zig");
const dir_hooks = @import("shell/dir_hooks.zig");
const autoload_builtin = @import("shell/autoload_builtin.zig");
const build_options = @import("build_options");

/// Hard limit for in-memory history entries.
/// This ensures predictable memory usage regardless of config.history.max_entries.
/// The effective max is min(config.history.max_entries, HISTORY_HARD_LIMIT).
const HISTORY_HARD_LIMIT: usize = 1000;

/// Format a parser error into a user-friendly message.
fn formatParseError(err: anyerror) []const u8 {
    return switch (err) {
        error.UnexpectedEndOfInput => "unexpected end of input (missing operand after operator)",
        error.RedirectionMissingTarget => "missing target for redirection",
        error.InvalidFileDescriptor => "invalid file descriptor in redirection",
        error.EmptyCommand => "empty command",
        error.TooManyOperators => "too many operators in command (limit: 31)",
        error.TooManyCommands => "too many commands in pipeline (limit: 32)",
        error.TooManyArguments => "too many arguments (limit: 128)",
        error.TooManyRedirections => "too many redirections (limit: 16)",
        error.TooManyTokens => "command too complex (limit: 1024 tokens)",
        else => "syntax error",
    };
}

/// Extract exit status from wait status (cross-platform)
fn getExitStatus(status: u32) i32 {
    if (builtin.os.tag == .windows) {
        // Windows uses the status directly
        return @intCast(status);
    } else {
        // POSIX systems use WEXITSTATUS macro
        return std.posix.W.EXITSTATUS(status);
    }
}

/// Cross-platform getenv wrapper
fn isValidVarName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

fn getenv(key: []const u8) ?[]const u8 {
    return env_utils.getEnv(key);
}

/// Ensure terminal is ready for prompt after a child process exits.
/// Resets terminal attributes and moves to a fresh line.
fn resetTerminalAfterChild() void {
    if (comptime builtin.os.tag == .windows) return;

    const stdout_fd = std.posix.STDOUT_FILENO;
    const stdin_fd: std.posix.fd_t = std.posix.STDIN_FILENO;

    // Restore sane terminal settings (child may have left raw mode, etc.)
    var termios = terminal_mode.get(stdin_fd) catch return;
    termios.lflag = .{
        .ECHO = true,
        .ICANON = true,
        .ISIG = true,
        .IEXTEN = true,
        .ECHOE = true,
        .ECHOK = true,
        .ECHOCTL = true,
        .ECHOKE = true,
    };
    termios.iflag.ICRNL = true;
    termios.oflag.OPOST = true;
    termios.oflag.ONLCR = true;
    terminal_mode.set(stdin_fd, .NOW, termios) catch {};

    // Move to a new line and clear it — ensures prompt appears
    // below any child output, not on top of it
    _ = std.c.write(stdout_fd, "\n\r\x1b[K", 5);
}

/// Call stack frame for caller builtin
pub const CallFrame = struct {
    line_number: usize,
    function_name: []const u8,
    source_file: []const u8,
};

/// Callback for command substitution in forked child processes.
/// Allows expansion.zig to call shell.executeCommand without circular imports.
pub fn execCommandCallback(shell_opaque: *anyopaque, command: []const u8) void {
    const self: *Shell = @ptrCast(@alignCast(shell_opaque));
    self.executeCommand(command) catch {};
}

/// How the shell was invoked, which is what decides which startup files run.
///
/// Both are needed, and neither implies the other: `den -l -c cmd` is a login
/// shell that is not interactive, and `den -i -c cmd` is interactive without
/// being a login shell.
pub const StartupMode = struct {
    /// Invoked with -l/--login, or as a login shell (argv[0] starting with `-`,
    /// which is how login(1) and Terminal.app mark one).
    login: bool = false,
    /// Reading commands from a terminal, or forced with -i/--interactive.
    interactive: bool = false,
};

pub const Shell = struct {
    allocator: std.mem.Allocator,
    running: bool,
    config: types.DenConfig,
    environment: std.StringHashMap([]const u8),
    aliases: std.StringHashMap([]const u8),
    global_aliases: std.StringHashMap([]const u8), // zsh-style global aliases (expanded anywhere, not just command position)
    suffix_aliases: std.StringHashMap([]const u8), // extension -> command (zsh-style suffix aliases)
    last_exit_code: i32,
    job_manager: JobManager,
    // History buffer: fixed-size array with effective_max from config
    // Note: max hard limit is 1000 for predictable memory; config.history.max_entries
    // can be smaller but not larger than this.
    history: [HISTORY_HARD_LIMIT]?[]const u8,
    history_count: usize,
    history_max: usize, // Effective max from config (capped at HISTORY_HARD_LIMIT)
    history_file_path: []const u8,
    structured_history: ?StructuredHistory,
    history_expander: HistoryExpansion,
    dir_stack: [32]?[]const u8,
    dir_stack_count: usize,
    positional_params: [64]?[]const u8,
    positional_params_count: usize,
    shell_name: []const u8,
    last_arg: []const u8,
    // Shell options
    option_errexit: bool, // set -e: exit on error
    option_errtrace: bool, // set -E: inherit ERR trap
    option_xtrace: bool, // set -x: print commands before execution
    option_nounset: bool, // set -u: error on unset variable
    option_pipefail: bool, // set -o pipefail: pipeline returns rightmost non-zero exit
    option_noexec: bool, // set -n: read commands but don't execute (syntax check)
    option_verbose: bool, // set -v: print input lines as read
    option_noglob: bool, // set -f: disable filename expansion (globbing)
    option_noclobber: bool, // set -C: prevent overwriting files with >
    option_restricted: bool, // set -r: restricted mode (cannot be unset once enabled)
    current_line: usize, // For error reporting
    // Script management
    script_manager: ScriptManager,
    // Function management
    function_manager: FunctionManager,
    // Signal handling
    signal_handlers: std.StringHashMap([]const u8),
    // Command path cache (for hash builtin)
    command_cache: std.StringHashMap([]const u8),
    // Named directories (zsh-style hash -d)
    named_dirs: std.StringHashMap([]const u8),
    // Working directory as of the last prompt, for the chpwd hooks. Null until
    // the first prompt records it.
    last_hook_cwd: ?[]const u8,
    // Array variables (zsh-style arrays); sparse indexed arrays
    arrays: std.StringHashMap(types.IndexedArray),
    // Custom completion specifications (like bash's complete)
    completion_registry: CompletionRegistry,
    // Plugin system
    plugin_registry: PluginRegistry,
    plugin_manager: PluginManager,
    // Builtin plugins (optional)
    auto_suggest: ?AutoSuggestPlugin,
    highlighter: ?HighlightPlugin,
    script_suggester: ?ScriptSuggesterPlugin,
    // Concurrency
    thread_pool: concurrency.ThreadPool,
    // Interactive mode
    is_interactive: bool,
    line_editor: ?LineEditor,
    /// Tracked process substitution handles (`<(...)` / `>(...)`) so parent
    /// pipe FDs are closed and forked children are reaped when the owning
    /// command finishes (eliminating FD exhaustion and zombie leaks).
    process_subs: std.ArrayList(ProcessSub),

    /// Widgets defined by `zle -N`. Append-only while a binding may hold an
    /// index into it; removing one clears its name rather than shifting the rest.
    user_widgets: std.ArrayList(UserWidget),
    /// Set while a user widget's function is running. A widget that reaches
    /// `zle` again must not start a second line editor inside the first.
    in_user_widget: bool = false,

    /// `zstyle` database: values keyed by context pattern and style name.
    zstyles: zstyle_mod.Store,
    /// Names marked by `autoload`, awaiting their first call. Empty for
    /// any shell that never autoloads, which is what keeps the lookup in
    /// the executor's command path free.
    autoloads: std.StringHashMap(void),

    /// Keymaps for the interactive line editor.
    ///
    /// These live here rather than on the editor because `bindkey` has to work
    /// before the editor exists -- it is created lazily at the first interactive
    /// prompt, so ~/.denrc runs while `line_editor` is still null, and `den -c`
    /// never creates one at all. The editor borrows a pointer to this, so a
    /// `bindkey` typed at the prompt takes effect on the next keystroke.
    keymaps: keymap.KeymapSet,
    // Prompt rendering
    prompt_renderer: ?PromptRenderer,
    prompt_context: PromptContext,
    // Async git fetcher for non-blocking prompts
    async_git: AsyncGitFetcher,
    // REPL multiline input state (for function definitions)
    multiline_buffer: [100]?[]const u8,
    multiline_count: usize,
    multiline_brace_count: i32,
    multiline_mode: MultilineMode,
    // Counter for break statement in loops (0 = no break, N = break N levels)
    break_levels: u32,
    // Counter for continue statement in loops (0 = no continue, N = continue N levels)
    continue_levels: u32,
    // Set by `exit`: whatever list, loop or function is running stops, and
    // `den -c` / scripts leave with last_exit_code.
    exit_requested: bool,
    // How many loops (for/while/until/select) are running. `break` and
    // `continue` outside any loop do nothing, and `break 5` in two loops
    // leaves both.
    loop_depth: u32,
    // Flag: last executed chain was an AND-OR list (&&/||), so errexit should not apply
    last_chain_had_and_or: bool,
    // Re-entrancy guard for ERR trap so failing commands inside an ERR trap don't recurse infinitely
    in_err_trap: bool = false,
    // Coprocess tracking
    coproc_pid: ?std.posix.pid_t,
    coproc_read_fd: ?std.posix.fd_t,
    coproc_write_fd: ?std.posix.fd_t,
    // Config hot-reload tracking and arena ownership
    config_source: config_loader.ConfigSource,
    config_arena: ?*std.heap.ArenaAllocator = null,
    config_last_mtime: i128,
    // Variable attributes (for declare/typeset)
    var_attributes: std.StringHashMap(types.VarAttributes),
    // Associative arrays (declare -A)
    assoc_arrays: std.StringHashMap(std.StringHashMap([]const u8)),
    // Shopt options
    shopt_extglob: bool, // Extended glob patterns
    shopt_nullglob: bool, // Patterns that match nothing expand to empty
    shopt_dotglob: bool, // Patterns match dotfiles
    shopt_nocaseglob: bool, // Case-insensitive globbing
    shopt_globstar: bool, // ** matches recursively
    shopt_failglob: bool, // Failed globs cause error
    shopt_expand_aliases: bool, // Expand aliases in non-interactive shells
    shopt_sourcepath: bool, // Search PATH for source command
    shopt_checkwinsize: bool, // Check window size after each command
    shopt_histappend: bool, // Append to history file
    shopt_cmdhist: bool, // Save multi-line commands in history
    shopt_autocd: bool, // Directory names auto-cd
    // Call stack for caller builtin
    call_stack: [64]CallFrame,
    call_stack_depth: usize,
    // Loadable builtins (dynamically loaded shared libraries)
    loadable_builtins: LoadableBuiltins,

    const MultilineMode = enum {
        none,
        function_def,
    };

    pub fn init(allocator: std.mem.Allocator) !Shell {
        return initWithConfig(allocator, null);
    }

    /// Initialize shell without loading any configuration files (--norc mode).
    /// Uses default configuration only, skipping all config file discovery.
    pub fn initNoConfig(allocator: std.mem.Allocator) !Shell {
        return initWithConfigResult(allocator, config_loader.ConfigLoadResult{
            .config = types.DenConfig{},
            .source = .{ .path = null, .source_type = .default },
        });
    }

    /// Drop setgid/setuid privileges immediately and fail closed if the OS
    /// refuses to lower effective IDs back to real IDs.
    pub fn dropPrivilegesIfElevated() void {
        if (comptime builtin.os.tag == .windows) return;

        const real_gid = std.c.getgid();
        const effective_gid = std.c.getegid();
        if (real_gid != effective_gid) {
            IO.eprint("den: warning: running with elevated group privileges, dropping to real gid\n", .{}) catch {};
            if (std.c.setgid(real_gid) != 0 or std.c.getegid() != real_gid) {
                IO.eprint("den: fatal: failed to drop group privileges\n", .{}) catch {};
                std.c._exit(1);
            }
        }

        const real_uid = std.c.getuid();
        const effective_uid = std.c.geteuid();
        if (real_uid != effective_uid) {
            IO.eprint("den: warning: running with elevated privileges, dropping to real uid\n", .{}) catch {};
            if (std.c.setuid(real_uid) != 0 or std.c.geteuid() != real_uid) {
                IO.eprint("den: fatal: failed to drop user privileges\n", .{}) catch {};
                std.c._exit(1);
            }
        }
    }

    /// Initialize shell with a custom config path
    /// If config_path is provided, it takes priority over default search paths
    pub fn initWithConfig(allocator: std.mem.Allocator, config_path: ?[]const u8) !Shell {
        dropPrivilegesIfElevated();
        // Load configuration from files and environment variables (with source tracking)
        const config_result = config_loader.loadConfigWithPathAndSource(allocator, config_path) catch config_loader.ConfigLoadResult{
            .config = types.DenConfig{},
            .source = .{ .path = null, .source_type = .default },
        };
        return initWithConfigResult(allocator, config_result);
    }

    /// Internal: initialize shell with a pre-resolved config result
    fn initWithConfigResult(allocator: std.mem.Allocator, config_result: config_loader.ConfigLoadResult) !Shell {
        dropPrivilegesIfElevated();
        var owned_config = config_result;
        errdefer owned_config.deinit(allocator);
        const config = owned_config.config;
        const config_source = owned_config.source;

        // Get initial mtime for hot-reload
        const config_mtime = getConfigMtime(config_source.path);

        // Initialize environment from system - inherit all parent environment variables.
        // env owns its keys and values; if any subsequent step in init fails, this
        // errdefer drains every populated entry so they don't leak.
        var env = std.StringHashMap([]const u8).init(allocator);
        errdefer {
            var env_it = env.iterator();
            while (env_it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                allocator.free(entry.value_ptr.*);
            }
            env.deinit();
        }

        // Inherit all environment variables from parent process
        if (builtin.os.tag != .windows) {
            const c_environ = @extern(*[*:null]?[*:0]u8, .{ .name = "environ" });
            var i: usize = 0;
            while (c_environ.*[i]) |entry| : (i += 1) {
                const entry_str = std.mem.span(@as([*:0]const u8, @ptrCast(entry)));
                if (std.mem.indexOfScalar(u8, entry_str, '=')) |eq_pos| {
                    const key = try allocator.dupe(u8, entry_str[0..eq_pos]);
                    errdefer allocator.free(key);
                    const val = try allocator.dupe(u8, entry_str[eq_pos + 1 ..]);
                    errdefer allocator.free(val);
                    try env.put(key, val);
                }
            }
        }

        // Ensure critical variables have fallback values
        const home = if (env.get("HOME")) |h|
            try allocator.dupe(u8, h)
        else blk: {
            const fallback = getEnvOwned(allocator, "USERPROFILE") orelse
                try allocator.dupe(u8, "/");
            const home_key = try allocator.dupe(u8, "HOME");
            errdefer allocator.free(home_key);
            const home_val = try allocator.dupe(u8, fallback);
            errdefer allocator.free(home_val);
            try env.put(home_key, home_val);
            break :blk fallback;
        };
        defer allocator.free(home);

        if (!env.contains("PATH")) {
            const path_key = try allocator.dupe(u8, "PATH");
            errdefer allocator.free(path_key);
            const path_val = try allocator.dupe(u8, "/usr/bin:/bin");
            errdefer allocator.free(path_val);
            try env.put(path_key, path_val);
        }

        // PWD has to describe THIS shell's working directory. Inherited from the
        // parent it names wherever the parent happened to be, so `$PWD` was
        // simply wrong until the first cd, and anything reading it (a prompt, a
        // chpwd hook, a script) acted on the wrong directory.
        {
            var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (std.process.currentPath(std.Options.debug_io, &cwd_buf)) |cwd_len| {
                const pwd_key = try allocator.dupe(u8, "PWD");
                errdefer allocator.free(pwd_key);
                const pwd_val = try allocator.dupe(u8, cwd_buf[0..cwd_len]);
                errdefer allocator.free(pwd_val);
                if (env.fetchRemove(pwd_key)) |old| {
                    allocator.free(old.key);
                    allocator.free(old.value);
                }
                try env.put(pwd_key, pwd_val);
            } else |_| {}
        }

        // How a tool knows it is running under den, the same way ZSH_VERSION and
        // BASH_VERSION work. Den's own LSP has always offered $DEN_VERSION as a
        // completion, but nothing set it, so integrations had no way to detect
        // this shell and could not be written for it.
        {
            const version_key = try allocator.dupe(u8, "DEN_VERSION");
            errdefer allocator.free(version_key);
            const version_val = try allocator.dupe(u8, build_options.version);
            errdefer allocator.free(version_val);
            if (env.fetchRemove(version_key)) |old| {
                allocator.free(old.key);
                allocator.free(old.value);
            }
            try env.put(version_key, version_val);

            // Also into the process environment, so child processes see it. A
            // tool asked "which shell are you setting me up for?" runs as a
            // separate process, and den's own map is invisible to it: pantry
            // was handing den the bash integration because DEN_VERSION never
            // reached it.
            var name_buf: [16]u8 = undefined;
            var value_buf: [64]u8 = undefined;
            if (version_val.len < value_buf.len) {
                const name = "DEN_VERSION";
                @memcpy(name_buf[0..name.len], name);
                name_buf[name.len] = 0;
                @memcpy(value_buf[0..version_val.len], version_val);
                value_buf[version_val.len] = 0;
                if (builtin.os.tag == .windows) {
                    _ = @import("windows_compat").SetEnvironmentVariableA(name_buf[0..name.len :0], value_buf[0..version_val.len :0]);
                } else {
                    _ = executor_mod.libc_env.setenv(name_buf[0..name.len :0], value_buf[0..version_val.len :0], 1);
                }
            }
        }

        // On macOS, build the full system PATH from /etc/paths(.d) so commands
        // installed by Homebrew, cargo, npm, ~/.local/bin, etc. resolve even when
        // a GUI terminal launches us with only a minimal PATH. No-op elsewhere.
        applySystemPaths(allocator, &env) catch {};

        // Load default environment variables from config
        if (config.environment.enabled) {
            // First, set defaults (only if not already in environment)
            for (types.EnvironmentConfig.defaults) |default_var| {
                if (!env.contains(default_var.name)) {
                    const key_copy = try allocator.dupe(u8, default_var.name);
                    errdefer allocator.free(key_copy);
                    const value_copy = try allocator.dupe(u8, default_var.value);
                    errdefer allocator.free(value_copy);
                    try env.put(key_copy, value_copy);
                }
            }

            // Then, apply custom environment from config (these override defaults)
            if (config.environment.variables) |custom_vars| {
                for (custom_vars) |env_var| {
                    const value_copy = try allocator.dupe(u8, env_var.value);
                    errdefer allocator.free(value_copy);
                    const key_copy = try allocator.dupe(u8, env_var.name);
                    errdefer allocator.free(key_copy);
                    // Free old key and value if exists
                    if (env.fetchRemove(env_var.name)) |old_kv| {
                        allocator.free(old_kv.key);
                        allocator.free(old_kv.value);
                    }
                    try env.put(key_copy, value_copy);
                }
            }
        }

        // Build history file path from config (expand ~ to home directory)
        var history_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const config_history_file = config.history.file;
        const history_path = if (std.mem.startsWith(u8, config_history_file, "~/"))
            try std.fmt.bufPrint(&history_path_buf, "{s}/{s}", .{ home, config_history_file[2..] })
        else if (std.mem.eql(u8, config_history_file, "~"))
            home
        else
            config_history_file;
        const history_path_owned = try allocator.dupe(u8, history_path);
        errdefer allocator.free(history_path_owned);

        // Initialize thread pool with automatic CPU detection
        var thread_pool = try concurrency.ThreadPool.init(allocator, 0);
        errdefer thread_pool.deinit();

        // Install signal handlers
        signals.installHandlers() catch |err| {
            IO.eprint("den: warning: failed to install signal handlers: {}\n", .{err}) catch {};
        };

        var shell = Shell{
            .allocator = allocator,
            .running = false,
            .config = config,
            .environment = env,
            .aliases = std.StringHashMap([]const u8).init(allocator),
            .global_aliases = std.StringHashMap([]const u8).init(allocator),
            .suffix_aliases = std.StringHashMap([]const u8).init(allocator),
            .last_exit_code = 0,
            .job_manager = JobManager.init(allocator),
            .history = @splat(null),
            .history_count = 0,
            .history_max = @min(config.history.max_entries, HISTORY_HARD_LIMIT),
            .history_file_path = history_path_owned,
            .structured_history = null,
            .history_expander = HistoryExpansion.init(allocator),
            .dir_stack = @splat(null),
            .dir_stack_count = 0,
            .positional_params = @splat(null),
            .positional_params_count = 0,
            .shell_name = "den",
            .last_arg = "",
            .option_errexit = false,
            .option_errtrace = false,
            .option_xtrace = false,
            .option_nounset = false,
            .option_pipefail = false,
            .option_noexec = false,
            .option_verbose = false,
            .option_noglob = false,
            .option_noclobber = false,
            .option_restricted = false,
            .current_line = 0,
            .script_manager = ScriptManager.init(allocator),
            .function_manager = FunctionManager.init(allocator),
            .signal_handlers = std.StringHashMap([]const u8).init(allocator),
            .command_cache = std.StringHashMap([]const u8).init(allocator),
            .named_dirs = std.StringHashMap([]const u8).init(allocator),
            .last_hook_cwd = null,
            .arrays = std.StringHashMap(types.IndexedArray).init(allocator),
            .completion_registry = CompletionRegistry.init(allocator),
            .plugin_registry = PluginRegistry.init(allocator),
            .plugin_manager = PluginManager.init(allocator),
            .auto_suggest = null, // Initialized on demand
            .highlighter = null, // Initialized on demand
            .script_suggester = null, // Initialized on demand
            .thread_pool = thread_pool,
            .is_interactive = false,
            .line_editor = null,
            .prompt_renderer = null,
            .prompt_context = PromptContext.init(allocator),
            .async_git = AsyncGitFetcher.init(allocator),
            .multiline_buffer = @splat(null),
            .multiline_count = 0,
            .multiline_brace_count = 0,
            .multiline_mode = .none,
            .break_levels = 0,
            .continue_levels = 0,
            .exit_requested = false,
            .loop_depth = 0,
            .last_chain_had_and_or = false,
            .coproc_pid = null,
            .coproc_read_fd = null,
            .coproc_write_fd = null,
            .config_source = config_source,
            .config_arena = owned_config.arena,
            .config_last_mtime = config_mtime,
            .var_attributes = std.StringHashMap(types.VarAttributes).init(allocator),
            .assoc_arrays = std.StringHashMap(std.StringHashMap([]const u8)).init(allocator),
            .shopt_extglob = true, // Enabled by default (we implemented it)
            .shopt_nullglob = false,
            .shopt_dotglob = false,
            .shopt_nocaseglob = false,
            .shopt_globstar = false,
            .shopt_failglob = false,
            .shopt_expand_aliases = true,
            .shopt_sourcepath = true,
            .shopt_checkwinsize = true,
            .shopt_histappend = false,
            .shopt_cmdhist = true,
            .shopt_autocd = true,
            .call_stack = @splat(CallFrame{ .line_number = 0, .function_name = "", .source_file = "" }),
            .call_stack_depth = 0,
            .loadable_builtins = LoadableBuiltins.init(allocator),
            .keymaps = keymap.KeymapSet.init(),
            .process_subs = .empty,
            .user_widgets = .empty,
            .zstyles = .{},
            .autoloads = std.StringHashMap(void).init(allocator),
        };

        // Detect if stdin is a TTY
        if (comptime builtin.os.tag != .windows) {
            shell.is_interactive = (std.Io.File{ .handle = std.posix.STDIN_FILENO, .flags = .{ .nonblocking = false } }).isTty(std.Options.debug_io) catch false;
            shell.job_manager.interactive = shell.is_interactive;
        }

        // Load history from file
        shell.loadHistory() catch {
            // Ignore errors loading history (file might not exist yet)
        };

        // Load aliases from config
        shell.loadAliasesFromConfig() catch {
            // Ignore errors loading aliases
        };

        // Keybindings from config. This runs before ~/.denrc is sourced, so a
        // `bindkey` in the rc file overrides a config binding for the same key.
        shell.loadKeybindingsFromConfig() catch {};

        // Execute shell_init hooks
        var init_context = HookContext{
            .hook_type = .shell_init,
            .data = null,
            .user_data = null,
            .allocator = allocator,
        };
        shell.plugin_registry.executeHooks(.shell_init, &init_context) catch {};

        // Set global completion config for tabCompletionFn
        shell_mod.setCompletionConfig(config.completion);

        return shell;
    }

    pub fn deinit(self: *Shell) void {
        // Clean up coprocess
        if (comptime builtin.os.tag != .windows) {
            if (self.coproc_read_fd) |fd| _ = std.c.close(fd);
            if (self.coproc_write_fd) |fd| _ = std.c.close(fd);
            if (self.coproc_pid) |pid| {
                _ = std.posix.kill(pid, std.posix.SIG.HUP) catch {};
                var ws: c_int = 0;
                _ = std.c.waitpid(@intCast(pid), &ws, std.posix.W.NOHANG);
            }
        }
        self.coproc_read_fd = null;
        self.coproc_write_fd = null;
        self.coproc_pid = null;

        // Clean up async git fetcher
        self.async_git.deinit();

        // Clean up prompt renderer
        if (self.prompt_renderer) |*renderer| {
            renderer.deinit();
        }
        self.prompt_context.deinit();

        // Clean up line editor
        if (self.line_editor) |*editor| {
            // Free the prompt string we allocated via getPromptString
            if (editor.prompt.len > 0) {
                self.allocator.free(editor.prompt);
            }
            if (editor.transient_prompt) |tp| {
                self.allocator.free(tp);
            }
            editor.deinit();
        }

        // Execute shell_exit hooks
        var exit_context = HookContext{
            .hook_type = .shell_exit,
            .data = null,
            .user_data = null,
            .allocator = self.allocator,
        };
        self.plugin_registry.executeHooks(.shell_exit, &exit_context) catch {};

        // Save history before cleanup
        self.saveHistory() catch {
            // Ignore errors saving history
        };

        // Clean up builtin plugins
        if (self.script_suggester) |*suggester| {
            suggester.deinit();
        }

        // Clean up plugin system
        self.plugin_manager.deinit();
        self.plugin_registry.deinit();

        // Clean up script manager
        self.script_manager.deinit();

        // Clean up loadable builtins
        self.loadable_builtins.deinit();

        // Clean up function manager
        self.function_manager.deinit();
        self.keymaps.deinit(self.allocator);
        self.zstyles.deinit(self.allocator);
        var autoload_iter = self.autoloads.keyIterator();
        while (autoload_iter.next()) |key| self.allocator.free(key.*);
        self.autoloads.deinit();

        // A function definition left half-collected at exit still owns the lines
        // read so far. Nothing released them, so `den -c 'f() ;'` -- which puts
        // the shell into multiline mode waiting for a body that never comes --
        // reported a leak on the way out. Found by a fuzz case.
        for (self.multiline_buffer[0..self.multiline_count]) |maybe_line| {
            if (maybe_line) |line| self.allocator.free(line);
        }
        self.reapProcessSubsFrom(0, true);
        self.process_subs.deinit(self.allocator);
        for (self.user_widgets.items) |w| {
            self.allocator.free(w.name);
            self.allocator.free(w.func);
        }
        self.user_widgets.deinit(self.allocator);

        // Clean up the directory recorded for the chpwd hooks
        dir_hooks.reset(self);

        // Clean up signal handlers
        var sig_iter = self.signal_handlers.iterator();
        while (sig_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.signal_handlers.deinit();

        // Clean up command cache
        var cache_iter = self.command_cache.iterator();
        while (cache_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.command_cache.deinit();

        // Clean up named directories
        var named_iter = self.named_dirs.iterator();
        while (named_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.named_dirs.deinit();

        // Clean up arrays
        var arrays_iter = self.arrays.iterator();
        while (arrays_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.arrays.deinit();

        // Clean up associative arrays
        var assoc_iter = self.assoc_arrays.iterator();
        while (assoc_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            var inner_iter = entry.value_ptr.iterator();
            while (inner_iter.next()) |inner_entry| {
                self.allocator.free(inner_entry.key_ptr.*);
                self.allocator.free(inner_entry.value_ptr.*);
            }
            entry.value_ptr.deinit();
        }
        self.assoc_arrays.deinit();

        // Clean up variable attributes
        var attr_iter = self.var_attributes.iterator();
        while (attr_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.var_attributes.deinit();

        // Clean up completion registry
        self.completion_registry.deinit();

        // Clean up job manager (kills and frees all background jobs)
        self.job_manager.deinit();

        // Clean up history (only clean up entries that were actually used)
        // Drop completion's borrow of the buffer before the entries are freed.
        shell_mod.clearHistorySource();
        History.deinit(self.allocator, self.history[0..self.history_max], self.history_file_path);
        if (self.structured_history) |*sh| {
            sh.deinit();
        }

        // Clean up directory stack
        for (self.dir_stack) |maybe_dir| {
            if (maybe_dir) |dir| {
                self.allocator.free(dir);
            }
        }

        self.freePositionalArguments();

        // Clean up environment variables (keys and values were allocated)
        var env_iter = self.environment.iterator();
        while (env_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.environment.deinit();

        // Clean up aliases (keys and values were allocated)
        var alias_iter = self.aliases.iterator();
        while (alias_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.aliases.deinit();

        // Clean up global aliases (keys and values were allocated)
        var global_iter = self.global_aliases.iterator();
        while (global_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.global_aliases.deinit();

        // Clean up suffix aliases (keys and values were allocated)
        var suffix_iter = self.suffix_aliases.iterator();
        while (suffix_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.suffix_aliases.deinit();

        // Clean up thread pool
        self.thread_pool.deinit();

        // Release config source path and parsed config arena last, after every
        // subsystem that may borrow slices from `self.config` has been torn down.
        self.config_source.deinit(self.allocator);
        if (self.config_arena) |arena| {
            arena.deinit();
            self.allocator.destroy(arena);
            self.config_arena = null;
        }
    }

    /// Initialize AutoSuggest plugin
    pub fn initAutoSuggest(self: *Shell) void {
        if (self.auto_suggest == null) {
            self.auto_suggest = AutoSuggestPlugin.init(
                self.allocator,
                &self.history,
                &self.history_count,
                &self.environment,
            );
        }
    }

    /// Initialize Highlight plugin
    pub fn initHighlighter(self: *Shell) void {
        if (self.highlighter == null) {
            self.highlighter = HighlightPlugin.init(self.allocator);
        }
    }

    /// Initialize ScriptSuggester plugin
    pub fn initScriptSuggester(self: *Shell) void {
        if (self.script_suggester == null) {
            self.script_suggester = ScriptSuggesterPlugin.init(self.allocator);
        }
    }

    /// Get command suggestions using AutoSuggest plugin
    pub fn getCommandSuggestions(self: *Shell, input: []const u8) ![][]const u8 {
        self.initAutoSuggest();
        if (self.auto_suggest) |*plugin| {
            return try plugin.getSuggestions(input);
        }
        return try self.allocator.alloc([]const u8, 0);
    }

    /// Highlight command using Highlight plugin
    pub fn highlightCommand(self: *Shell, input: []const u8) ![]HighlightPlugin.HighlightToken {
        self.initHighlighter();
        if (self.highlighter) |*plugin| {
            return try plugin.highlight(input);
        }
        return try self.allocator.alloc(HighlightPlugin.HighlightToken, 0);
    }

    /// Get script suggestions using ScriptSuggester plugin
    pub fn getScriptSuggestions(self: *Shell, input: []const u8) ![][]const u8 {
        self.initScriptSuggester();
        if (self.script_suggester) |*plugin| {
            return try plugin.getSuggestions(input, &self.environment);
        }
        return try self.allocator.alloc([]const u8, 0);
    }

    pub fn run(self: *Shell) !void {
        self.running = true;
        const shell_integration = self.is_interactive and
            std.mem.eql(u8, getenv("DEN_SHELL_INTEGRATION") orelse "", "1") and
            !std.mem.eql(u8, getenv("TERM") orelse "", "dumb") and
            ansi.isTerminal();

        // Onboarding banner is opt-in (DEN_BANNER=1). A daily-driver login shell
        // shouldn't greet you on every new terminal, and printing it
        // unconditionally also pollutes the output of `... | den`.
        if (std.c.getenv("DEN_BANNER") != null) {
            try IO.print("Den shell initialized!\n", .{});
            try IO.print("Type 'exit' to quit or Ctrl+D to exit.\n\n", .{});
        }

        while (self.running) {
            // Check for config hot-reload
            self.checkConfigHotReload();

            // Check for signals
            if (signals.checkSignal()) |sig| {
                switch (sig) {
                    .interrupt => {
                        // SIGINT (Ctrl+C) - just print newline and continue
                        try IO.print("\n", .{});
                        continue;
                    },
                    .terminate => {
                        // SIGTERM - graceful shutdown
                        try IO.print("\nReceived termination signal, shutting down...\n", .{});
                        self.running = false;
                        break;
                    },
                    .winch => {
                        // SIGWINCH - window resize
                        // The terminal will automatically adjust
                    },
                    .none => {},
                }
            }

            // Check for window size changes
            if (signals.checkWindowSizeChanged()) {
                // Window was resized, terminal will auto-adjust
            }

            // Check for completed background jobs
            try self.job_manager.checkCompleted();

            // Directory and pre-prompt hooks, before the prompt is built: an
            // environment switcher changes PATH and prints its own line, and
            // both belong to the prompt the user is about to see, not the one
            // after it. Interactive only, since a script has no prompt to hook.
            if (self.is_interactive) {
                dir_hooks.runDirectoryHooks(self);
                dir_hooks.runPrecmdHooks(self);
            }

            // Read line from stdin
            const line = blk: {
                if (self.is_interactive) {
                    // Initialize line editor on first use
                    if (self.line_editor == null) {
                        const prompt_str = try self.getPromptString();
                        var editor = LineEditor.init(self.allocator, prompt_str);
                        editor.shell_integration = shell_integration;
                        editor.terminal_prompt_anchor = shell_integration and
                            std.mem.eql(u8, getenv("DEN_TERMINAL_PROMPT_ANCHOR") orelse "", "1");
                        editor.syntax_highlighting = self.config.line_editor.syntax_highlighting;
                        editor.autosuggestions = self.config.line_editor.autosuggestions;
                        editor.suggestion_min_chars = @max(1, self.config.line_editor.suggestion_min_chars);
                        // `keybindings.mode` was parsed and validated but never
                        // applied, so vi mode was unreachable in production.
                        switch (self.config.keybindings.mode) {
                            .emacs => editor.setEditingMode(.emacs),
                            .vi => editor.setEditingMode(.vi),
                        }
                        editor.keymaps = &self.keymaps;
                        editor.user_widget_fn = userWidgetCallback;
                        editor.setHistory(&self.history, &self.history_count);
                        // Same buffer the inline suggestion reads, so Tab and
                        // ghost text agree on what "recently used" means.
                        shell_mod.setHistorySource(&self.history, &self.history_count);
                        editor.setCompletionFn(shell_mod.tabCompletionFn);
                        editor.setPromptRefreshFn(refreshPromptCallback);
                        editor.user_data = @ptrCast(self);
                        // Set transient prompt if enabled in config
                        if (self.config.prompt.transient) {
                            if (self.prompt_renderer) |*renderer| {
                                const transient_str = renderer.renderTransient(&self.prompt_context) catch null;
                                if (transient_str) |ts| {
                                    editor.setTransientPrompt(ts);
                                }
                            }
                        }
                        self.line_editor = editor;
                        // Don't free prompt_str here - LineEditor needs it!
                    } else {
                        // Update prompt for next line
                        const old_prompt = self.line_editor.?.prompt;
                        const prompt_str = try self.getPromptString();
                        self.line_editor.?.prompt = prompt_str;
                        // Free the old prompt to avoid memory leak
                        self.allocator.free(old_prompt);

                        // Update transient prompt if enabled
                        if (self.config.prompt.transient) {
                            // Free old transient prompt if it was allocated
                            if (self.line_editor.?.transient_prompt) |old_transient| {
                                self.allocator.free(old_transient);
                                self.line_editor.?.transient_prompt = null;
                            }
                            if (self.prompt_renderer) |*renderer| {
                                const transient_str = renderer.renderTransient(&self.prompt_context) catch null;
                                if (transient_str) |ts| {
                                    self.line_editor.?.setTransientPrompt(ts);
                                }
                            }
                        }
                    }

                    // Use line editor for interactive input
                    break :blk self.line_editor.?.readLine() catch |err| {
                        self.line_editor.?.markCommandEnd(null);
                        if (err == error.Interrupted) {
                            try IO.print("\n", .{});
                            continue;
                        }
                        return err;
                    };
                } else {
                    // Non-interactive: render simple prompt and use basic readLine
                    try self.renderPrompt();
                    const first = (try IO.readLine(self.allocator)) orelse break :blk null;
                    // A command that goes on over several lines (an open loop,
                    // `if`, `case`, group, quote, here-document or a trailing
                    // `&&`/`|`) is read whole before it runs, as when typed.
                    var joined: std.ArrayList(u8) = .fromOwnedSlice(first);
                    errdefer joined.deinit(self.allocator);
                    while (compound_parser.completeness(self.allocator, joined.items) == .incomplete) {
                        const more = (try IO.readLine(self.allocator)) orelse break;
                        defer self.allocator.free(more);
                        try joined.append(self.allocator, '\n');
                        try joined.appendSlice(self.allocator, more);
                    }
                    break :blk try joined.toOwnedSlice(self.allocator);
                }
            };

            if (line == null) {
                if (self.line_editor) |*editor| editor.markCommandEnd(null);
                // EOF (Ctrl+D) - graceful shutdown
                if (std.c.getenv("DEN_BANNER") != null) try IO.print("\nGoodbye from Den!\n", .{});
                self.running = false;
                break; // Exit loop and let deinit() handle cleanup
            }

            defer self.allocator.free(line.?);

            // Whether to keep this line out of history has to be decided before
            // the line is trimmed: a leading space is the standard way to run
            // something with a secret in it without recording it, and
            // history.ignore_space defaults to on.
            const keep_private = self.config.history.ignore_space and History.isPrivate(line.?);

            const trimmed = std.mem.trim(u8, line.?, &std.ascii.whitespace);

            if (trimmed.len == 0) {
                if (self.line_editor) |*editor| editor.markCommandEnd(null);
                continue;
            }

            // Handle multiline input (function definitions)
            if (self.multiline_mode != .none) {
                // Continue collecting lines for multiline construct
                try self.handleMultilineContinuation(trimmed);
                if (self.line_editor) |*editor| editor.markCommandEnd(null);
                continue;
            }

            // Check if this line starts a function definition
            if (try self.checkFunctionDefinitionStart(trimmed)) {
                if (self.line_editor) |*editor| editor.markCommandEnd(null);
                // handleMultilineStart was called and either:
                // - Function was defined (single-line) and we continue
                // - We're now in multiline mode and will continue on next iteration
                continue;
            }

            // Expand history references (!, !!, !N, !-N, !string, ^old^new).
            // Pasted text is literal input and is left alone: a `!` in a
            // pasted command is part of the command, not a history reference.
            const was_pasted = if (self.line_editor) |*editor| self.is_interactive and editor.pasted else false;
            const history_source: []const ?[]const u8 = if (was_pasted) &.{} else &self.history;
            const maybe_expanded = self.history_expander.expand(trimmed, history_source, if (was_pasted) 0 else self.history_count) catch |err| {
                IO.eprint("History expansion error: {}\n", .{err}) catch {};
                // On error, continue with original command
                if (!keep_private) try self.addToHistory(trimmed);
                try self.executePromptCommand(trimmed);
                continue;
            };
            defer self.allocator.free(maybe_expanded.text);

            // Use expanded command
            const command = maybe_expanded.text;

            // If expanded, show the expanded command
            if (maybe_expanded.expanded) {
                try IO.print("{s}\n", .{command});
            }

            // Add to history (the expanded command)
            if (!keep_private) try self.addToHistory(command);

            // Handle exit command
            if (std.mem.eql(u8, command, "exit")) {
                if (self.line_editor) |*editor| {
                    editor.markCommandStart();
                    editor.markCommandEnd(0);
                }
                if (std.c.getenv("DEN_BANNER") != null) try IO.print("Goodbye from Den!\n", .{});
                self.running = false;
                break; // Exit loop and let deinit() handle cleanup
            }

            // `preexec` fires after the line is read and before it runs, which
            // is where a command timer starts and a terminal title is set. It
            // goes after history expansion so the hook sees what will actually
            // run, and interactive only: a script has no typed line to report.
            if (self.is_interactive) dir_hooks.runPreexecHooks(self, command);

            // Execute command
            try self.executePromptCommand(command);

            // Clear any pending SIGINT from child process termination
            _ = signals.checkSignal();

            // Only reset terminal after external commands (not builtins like cd)
            // External commands may leave the terminal in a bad state
            if (self.is_interactive) {
                const first_word = blk: {
                    var iter = std.mem.tokenizeAny(u8, command, " \t");
                    break :blk iter.next() orelse command;
                };
                // Check if it was an external command (not a builtin). Input
                // typed (or pasted) while it ran is kept for the next prompt,
                // as every shell does; it is not flushed.
                if (!executor_mod.Executor.isBuiltinName(first_word) and !self.aliases.contains(first_word)) {
                    resetTerminalAfterChild();
                }
            }
        }

        // Fire EXIT trap before leaving
        self.executeExitTrap();
    }

    fn executePromptCommand(self: *Shell, command: []const u8) !void {
        if (self.line_editor) |*editor| editor.markCommandStart();
        self.executeCommand(command) catch |err| {
            if (self.line_editor) |*editor| editor.markCommandEnd(1);
            return err;
        };
        if (self.line_editor) |*editor| editor.markCommandEnd(self.last_exit_code);
    }

    /// Replace the shell's owned $0 and positional parameters.
    pub fn setPositionalArguments(self: *Shell, name: []const u8, args: []const []const u8) !void {
        const default_name = std.mem.eql(u8, name, "den");
        const new_name: []const u8 = if (default_name) "den" else try self.allocator.dupe(u8, name);
        errdefer if (!default_name) self.allocator.free(new_name);

        var parameters: @TypeOf(self.positional_params) = @splat(null);
        const count = @min(args.len, parameters.len);
        errdefer for (parameters) |parameter| {
            if (parameter) |value| self.allocator.free(value);
        };
        for (args[0..count], 0..) |arg, index| {
            parameters[index] = try self.allocator.dupe(u8, arg);
        }

        self.freePositionalArguments();
        self.shell_name = new_name;
        self.positional_params = parameters;
        self.positional_params_count = count;
    }

    fn freePositionalArguments(self: *Shell) void {
        for (self.positional_params) |parameter| {
            if (parameter) |value| self.allocator.free(value);
        }
        if (!std.mem.eql(u8, self.shell_name, "den")) self.allocator.free(self.shell_name);
    }

    /// Run a script file with positional parameters (using ScriptManager)
    pub fn runScript(self: *Shell, script_path: []const u8, _: []const u8, args: []const []const u8) !void {
        // Use ScriptManager for enhanced script execution with caching
        const result = try self.script_manager.executeScript(self, script_path, args);

        // Report execution result
        if (result.error_message) |err_msg| {
            try IO.eprint("Script execution failed: {s}\n", .{err_msg});
            self.allocator.free(err_msg);
        }

        self.last_exit_code = result.exit_code;
    }

    /// Check if a line starts a function definition and handle it
    /// Returns true if the line was handled as a function definition
    fn checkFunctionDefinitionStart(self: *Shell, trimmed: []const u8) !bool {
        return try shell_mod.checkFunctionDefinitionStart(self, trimmed);
    }

    fn handleMultilineContinuation(self: *Shell, trimmed: []const u8) !void {
        try shell_mod.handleMultilineContinuation(self, trimmed);
    }

    fn finishFunctionDefinition(self: *Shell) !void {
        try shell_mod.finishFunctionDefinition(self);
    }

    fn resetMultilineState(self: *Shell) void {
        shell_mod.resetMultilineState(self);
    }

    fn renderPrompt(self: *Shell) !void {
        try shell_mod.renderPrompt(self);
    }

    fn getPromptString(self: *Shell) ![]const u8 {
        return try shell_mod.getPromptString(self);
    }

    fn updatePromptContext(self: *Shell) !void {
        try shell_mod.updatePromptContext(self);
    }

    pub fn executeCommand(self: *Shell, input: []const u8) !void {
        if (self.line_editor) |*editor| editor.reportWorkingDirectory(false);

        // Preprocess heredocs: convert <<DELIM\ncontent\nDELIM to herestring
        if (std.mem.indexOf(u8, input, "<<") != null and std.mem.indexOfScalar(u8, input, '\n') != null) {
            if (self.preprocessHeredoc(input)) |rewritten| {
                defer self.allocator.free(rewritten);
                return self.executeCommand(rewritten);
            }
        }

        // Lists, and-or lists and pipelines that contain compound commands
        // (`cd x && for ...; done`, `for ...; done | sort`, `if ...; fi > f`),
        // and every list separated by `;` or newlines. Plain commands fall
        // through to the paths below.
        if (try compound_exec.tryExecute(self, input)) return;

        // `!` used to be handled here, by stripping it and negating whatever the
        // rest of the line returned. That negated the entire and-or list, so
        // `! false && echo reached` inverted `false && echo reached` as a whole
        // -- the echo never ran, where every other shell runs it, because `!`
        // applies to one pipeline and `&&` joins pipelines. The executor handles
        // it per command now, which is also what makes it work in the middle of
        // a chain.

        // Check for function definition (name() { ... } or function name { ... })
        const fn_trimmed = std.mem.trim(u8, input, &std.ascii.whitespace);
        if (try self.checkFunctionDefinitionStart(fn_trimmed)) {
            self.last_exit_code = 0;
            return;
        }

        // Check for arithmetic command: (( expression ))
        if (fn_trimmed.len > 4 and std.mem.startsWith(u8, fn_trimmed, "((") and std.mem.endsWith(u8, fn_trimmed, "))")) {
            const expr = std.mem.trim(u8, fn_trimmed[2 .. fn_trimmed.len - 2], &std.ascii.whitespace);
            if (expr.len > 0) {
                // Handle post-increment: (( x++ ))
                if (std.mem.endsWith(u8, expr, "++")) {
                    const var_name = std.mem.trim(u8, expr[0 .. expr.len - 2], &std.ascii.whitespace);
                    if (isValidVarName(var_name)) {
                        const current = shell_mod.getVariableValue(self, var_name) orelse "0";
                        const num = std.fmt.parseInt(i64, current, 10) catch 0;
                        var buf: [32]u8 = undefined;
                        const new_val = std.fmt.bufPrint(&buf, "{d}", .{num + 1}) catch "0";
                        shell_mod.setArithVariable(self, var_name, new_val);
                        self.last_exit_code = if (num != 0) @as(i32, 0) else @as(i32, 1);
                        return;
                    }
                }
                // Handle post-decrement: (( x-- ))
                else if (std.mem.endsWith(u8, expr, "--")) {
                    const var_name = std.mem.trim(u8, expr[0 .. expr.len - 2], &std.ascii.whitespace);
                    if (isValidVarName(var_name)) {
                        const current = shell_mod.getVariableValue(self, var_name) orelse "0";
                        const num = std.fmt.parseInt(i64, current, 10) catch 0;
                        var buf: [32]u8 = undefined;
                        const new_val = std.fmt.bufPrint(&buf, "{d}", .{num - 1}) catch "0";
                        shell_mod.setArithVariable(self, var_name, new_val);
                        self.last_exit_code = if (num != 0) @as(i32, 0) else @as(i32, 1);
                        return;
                    }
                }
                // Handle pre-increment: (( ++x ))
                if (std.mem.startsWith(u8, expr, "++")) {
                    const var_name = std.mem.trim(u8, expr[2..], &std.ascii.whitespace);
                    if (isValidVarName(var_name)) {
                        const current = shell_mod.getVariableValue(self, var_name) orelse "0";
                        const num = std.fmt.parseInt(i64, current, 10) catch 0;
                        const new_num = num + 1;
                        var buf: [32]u8 = undefined;
                        const new_val = std.fmt.bufPrint(&buf, "{d}", .{new_num}) catch "0";
                        shell_mod.setArithVariable(self, var_name, new_val);
                        self.last_exit_code = if (new_num != 0) @as(i32, 0) else @as(i32, 1);
                        return;
                    }
                }
                // Handle pre-decrement: (( --x ))
                else if (std.mem.startsWith(u8, expr, "--")) {
                    const var_name = std.mem.trim(u8, expr[2..], &std.ascii.whitespace);
                    if (isValidVarName(var_name)) {
                        const current = shell_mod.getVariableValue(self, var_name) orelse "0";
                        const num = std.fmt.parseInt(i64, current, 10) catch 0;
                        const new_num = num - 1;
                        var buf: [32]u8 = undefined;
                        const new_val = std.fmt.bufPrint(&buf, "{d}", .{new_num}) catch "0";
                        shell_mod.setArithVariable(self, var_name, new_val);
                        self.last_exit_code = if (new_num != 0) @as(i32, 0) else @as(i32, 1);
                        return;
                    }
                }
                // Handle compound assignment operators: (( x += expr )), (( x -= expr )), etc.
                // "**=" must precede "*=" so the longer power-assign operator matches
                // first — otherwise indexOf("*=") would split on the second '*'.
                const compound_ops = [_][]const u8{ "**=", "+=", "-=", "*=", "/=", "%=", "<<=", ">>=", "&=", "|=", "^=" };
                var handled_compound = false;
                inline for (compound_ops) |cop| {
                    if (!handled_compound) {
                        if (std.mem.indexOf(u8, expr, cop)) |op_idx| {
                            const var_name_c = std.mem.trim(u8, expr[0..op_idx], &std.ascii.whitespace);
                            const value_expr_c = std.mem.trim(u8, expr[op_idx + cop.len ..], &std.ascii.whitespace);
                            if (var_name_c.len > 0 and value_expr_c.len > 0) {
                                // Get current value
                                const current = shell_mod.getVariableValue(self, var_name_c) orelse "0";
                                const cur_val = std.fmt.parseInt(i64, current, 10) catch 0;
                                // Evaluate right side
                                var arith_c = @import("utils/arithmetic.zig").Arithmetic.initWithVariables(self.allocator, &self.environment);
                                arith_c.arrays = &self.arrays;
                                const rhs = arith_c.eval(value_expr_c) catch 0;
                                // Apply operator
                                const new_val_i: i64 = if (std.mem.eql(u8, cop, "**="))
                                    (std.math.powi(i64, cur_val, rhs) catch 0)
                                else if (std.mem.eql(u8, cop, "+="))
                                    cur_val +| rhs
                                else if (std.mem.eql(u8, cop, "-="))
                                    cur_val -| rhs
                                else if (std.mem.eql(u8, cop, "*="))
                                    cur_val *| rhs
                                else if (std.mem.eql(u8, cop, "/="))
                                    if (rhs != 0) @divTrunc(cur_val, rhs) else 0
                                else if (std.mem.eql(u8, cop, "%="))
                                    if (rhs != 0) @rem(cur_val, rhs) else 0
                                else if (std.mem.eql(u8, cop, "&="))
                                    cur_val & rhs
                                else if (std.mem.eql(u8, cop, "|="))
                                    cur_val | rhs
                                else if (std.mem.eql(u8, cop, "^="))
                                    cur_val ^ rhs
                                else if (std.mem.eql(u8, cop, "<<="))
                                    std.math.shl(i64, cur_val, @as(u6, @intCast(@min(@max(rhs, 0), 63))))
                                else if (std.mem.eql(u8, cop, ">>="))
                                    std.math.shr(i64, cur_val, @as(u6, @intCast(@min(@max(rhs, 0), 63))))
                                else
                                    cur_val;
                                var buf_c: [32]u8 = undefined;
                                const val_str_c = std.fmt.bufPrint(&buf_c, "{d}", .{new_val_i}) catch "0";
                                shell_mod.setArithVariable(self, var_name_c, val_str_c);
                                self.last_exit_code = 0;
                                handled_compound = true;
                            }
                        }
                    }
                }
                if (handled_compound) return;

                // Handle assignment: (( x = expr ))
                if (std.mem.indexOf(u8, expr, "=")) |eq_idx| {
                    // Make sure it's not == or != or <= or >=
                    const is_comparison = (eq_idx > 0 and (expr[eq_idx - 1] == '!' or expr[eq_idx - 1] == '<' or expr[eq_idx - 1] == '>' or expr[eq_idx - 1] == '+' or expr[eq_idx - 1] == '-' or expr[eq_idx - 1] == '*' or expr[eq_idx - 1] == '/' or expr[eq_idx - 1] == '%' or expr[eq_idx - 1] == '&' or expr[eq_idx - 1] == '|' or expr[eq_idx - 1] == '^')) or
                        (eq_idx + 1 < expr.len and expr[eq_idx + 1] == '=');
                    if (!is_comparison) {
                        const var_name = std.mem.trim(u8, expr[0..eq_idx], &std.ascii.whitespace);
                        const value_expr = std.mem.trim(u8, expr[eq_idx + 1 ..], &std.ascii.whitespace);
                        // Evaluate the right side
                        var arith = @import("utils/arithmetic.zig").Arithmetic.initWithVariables(self.allocator, &self.environment);
                        arith.arrays = &self.arrays;
                        const result = arith.eval(value_expr) catch 0;
                        var buf: [32]u8 = undefined;
                        const val_str = std.fmt.bufPrint(&buf, "{d}", .{result}) catch "0";
                        shell_mod.setArithVariable(self, var_name, val_str);
                        self.last_exit_code = 0;
                        return;
                    }
                }
                // Non-assignment: evaluate and set exit code based on result
                var arith = @import("utils/arithmetic.zig").Arithmetic.initWithVariables(self.allocator, &self.environment);
                arith.arrays = &self.arrays;
                const result = arith.eval(expr) catch 0;
                self.last_exit_code = if (result != 0) @as(i32, 0) else @as(i32, 1);
                return;
            }
        }

        // Handle (( expr )) followed by && or || by evaluating and reconstructing
        if (fn_trimmed.len > 4 and std.mem.startsWith(u8, fn_trimmed, "((")) {
            // Find matching ))
            var depth: usize = 0;
            var close_pos: ?usize = null;
            var ci: usize = 0;
            while (ci < fn_trimmed.len) : (ci += 1) {
                if (ci + 1 < fn_trimmed.len and fn_trimmed[ci] == '(' and fn_trimmed[ci + 1] == '(') {
                    depth += 1;
                    ci += 1;
                } else if (ci + 1 < fn_trimmed.len and fn_trimmed[ci] == ')' and fn_trimmed[ci + 1] == ')') {
                    depth -= 1;
                    if (depth == 0) {
                        close_pos = ci + 2;
                        break;
                    }
                    ci += 1;
                }
            }
            if (close_pos) |cp| {
                const rest = std.mem.trim(u8, fn_trimmed[cp..], &std.ascii.whitespace);
                if (rest.len > 0 and (std.mem.startsWith(u8, rest, "&&") or std.mem.startsWith(u8, rest, "||") or rest[0] == ';')) {
                    // Execute (( expr )) first to set exit code
                    const arith_part = fn_trimmed[0..cp];
                    self.executeCommand(arith_part) catch {};
                    // Reconstruct: replace (( expr )) with true/false, pass rest through normal flow
                    const replacement: []const u8 = if (self.last_exit_code == 0) "true" else "false";
                    const new_cmd = try std.fmt.allocPrint(self.allocator, "{s} {s}", .{ replacement, rest });
                    defer self.allocator.free(new_cmd);
                    self.executeCommand(new_cmd) catch {};
                    return;
                }
            }
        }

        // Check for local name=(values...) - handle before tokenizer since ( would be treated as subshell
        if (std.mem.startsWith(u8, fn_trimmed, "local ")) {
            if (std.mem.indexOf(u8, fn_trimmed, "=(") != null) {
                if (std.mem.lastIndexOfScalar(u8, fn_trimmed, ')') != null) {
                    // Skip "local " and any flags
                    var lpos: usize = 6;
                    while (lpos < fn_trimmed.len and fn_trimmed[lpos] == ' ') lpos += 1;
                    while (lpos < fn_trimmed.len and fn_trimmed[lpos] == '-') {
                        lpos += 1;
                        while (lpos < fn_trimmed.len and fn_trimmed[lpos] != ' ') lpos += 1;
                        while (lpos < fn_trimmed.len and fn_trimmed[lpos] == ' ') lpos += 1;
                    }
                    const assignment = fn_trimmed[lpos..];
                    try shell_mod.executeArrayAssignment(self, assignment);
                    return;
                }
            }
        }

        // Check for declare/typeset with inline array: declare -a name=(values...)
        // Must be handled before tokenizer since ( would be treated as subshell
        if (std.mem.startsWith(u8, fn_trimmed, "declare ") or std.mem.startsWith(u8, fn_trimmed, "typeset ")) {
            if (std.mem.indexOf(u8, fn_trimmed, "=(") != null) {
                if (std.mem.lastIndexOfScalar(u8, fn_trimmed, ')') != null) {
                    // Parse flags
                    const cmd_len: usize = if (std.mem.startsWith(u8, fn_trimmed, "declare ")) 8 else 8;
                    var fpos: usize = cmd_len;
                    var has_a_flag = false;
                    var has_big_a_flag = false;
                    // Skip flags (words starting with -)
                    while (fpos < fn_trimmed.len) {
                        while (fpos < fn_trimmed.len and fn_trimmed[fpos] == ' ') fpos += 1;
                        if (fpos >= fn_trimmed.len or fn_trimmed[fpos] != '-') break;
                        fpos += 1; // skip -
                        while (fpos < fn_trimmed.len and fn_trimmed[fpos] != ' ') {
                            if (fn_trimmed[fpos] == 'a') has_a_flag = true;
                            if (fn_trimmed[fpos] == 'A') has_big_a_flag = true;
                            fpos += 1;
                        }
                    }
                    while (fpos < fn_trimmed.len and fn_trimmed[fpos] == ' ') fpos += 1;

                    if (has_a_flag) {
                        // Extract name=(values...) and execute as array assignment
                        const assignment = fn_trimmed[fpos..];
                        try shell_mod.executeArrayAssignment(self, assignment);
                        // Set indexed_array attribute
                        if (std.mem.indexOfScalar(u8, assignment, '=')) |eq| {
                            const vname = assignment[0..eq];
                            const var_builtins = @import("shell/variable_builtins.zig");
                            try var_builtins.setVarAttributes(self, vname, types.VarAttributes{ .indexed_array = true }, false);
                        }
                        return;
                    }
                    if (has_big_a_flag) {
                        // Handle declare -A name=([key1]=val1 [key2]=val2 ...)
                        const assignment = fn_trimmed[fpos..];
                        try shell_mod.executeAssocArrayAssignment(self, assignment);
                        if (std.mem.indexOfScalar(u8, assignment, '=')) |eq| {
                            const vname = assignment[0..eq];
                            const var_builtins = @import("shell/variable_builtins.zig");
                            try var_builtins.setVarAttributes(self, vname, types.VarAttributes{ .assoc_array = true }, false);
                        }
                        return;
                    }
                }
            }
        }

        // Check for array assignment first: name=(...)
        if (shell_mod.isArrayAssignment(input)) {
            try shell_mod.executeArrayAssignment(self, input);
            return;
        }

        // Check for associative array element assignment: name[key]=value (for declared -A arrays)
        if (shell_mod.isAssocArrayElementAssignment(self, input)) {
            try shell_mod.executeAssocArrayElementAssignment(self, input);
            return;
        }

        // Check for array element assignment: name[index]=value
        if (shell_mod.isArrayElementAssignment(input)) {
            try shell_mod.executeArrayElementAssignment(self, input);
            return;
        }

        // Check for simple variable assignment: VAR=value or VAR+=value (no spaces before =)
        // This handles both regular assignments and nameref assignments
        const trimmed_input = std.mem.trim(u8, input, &std.ascii.whitespace);
        if (std.mem.indexOf(u8, trimmed_input, "=")) |eq_pos| {
            // Check for += append operator
            const is_append = eq_pos > 0 and trimmed_input[eq_pos - 1] == '+';
            const var_end = if (is_append) eq_pos - 1 else eq_pos;
            // Check if this is a simple assignment (no spaces before =, valid var name)
            const potential_var = trimmed_input[0..var_end];
            // Verify it's a valid variable name (no spaces, starts with letter or underscore)
            if (potential_var.len > 0 and
                std.mem.indexOfScalar(u8, potential_var, ' ') == null and
                (std.ascii.isAlphabetic(potential_var[0]) or potential_var[0] == '_'))
            {
                var is_valid_var = true;
                for (potential_var) |c| {
                    if (!std.ascii.isAlphanumeric(c) and c != '_') {
                        is_valid_var = false;
                        break;
                    }
                }
                // Also verify there's no additional command after the assignment
                // e.g., "VAR=value cmd" should not be handled here
                if (is_valid_var and eq_pos + 1 <= trimmed_input.len) {
                    const rest = trimmed_input[eq_pos + 1 ..];
                    // Does a space follow the value, meaning there is a command
                    // after the assignment? `wordEnd` owns these rules -- this
                    // used to be a second copy of them that knew about $(...) and
                    // ${...} but not backticks, so `x=`echo hi`` split at the
                    // space and ran `hi`` as a command while `x=$(echo hi)` was
                    // fine.
                    const found_space_outside_quotes = shell_mod.wordEnd(rest, 0) < rest.len;
                    if (found_space_outside_quotes) {
                        // Check if ALL quote-aware tokens are assignments (a=1 b=2 c=3)
                        // Use quote-aware scanning so that e.g. y="$x world" is one token
                        var all_assignments = true;
                        var qa_check_pos: usize = 0;
                        while (qa_check_pos < trimmed_input.len) {
                            // Skip whitespace
                            while (qa_check_pos < trimmed_input.len and trimmed_input[qa_check_pos] == ' ') qa_check_pos += 1;
                            if (qa_check_pos >= trimmed_input.len) break;
                            // Find end of this token (respecting quotes)
                            const qa_tok_start = qa_check_pos;
                            qa_check_pos = shell_mod.wordEnd(trimmed_input, qa_tok_start);
                            const qa_tok = trimmed_input[qa_tok_start..qa_check_pos];
                            // Check if this token is a valid assignment (name=...)
                            var qa_found_eq = false;
                            var qa_valid_name = true;
                            for (qa_tok, 0..) |tc, ti| {
                                if (tc == '=') {
                                    qa_found_eq = ti > 0;
                                    break;
                                }
                                if (!std.ascii.isAlphanumeric(tc) and tc != '_') {
                                    qa_valid_name = false;
                                    break;
                                }
                            }
                            if (!qa_found_eq or !qa_valid_name) {
                                all_assignments = false;
                                break;
                            }
                        }
                        if (all_assignments) {
                            // Execute each assignment left-to-right using quote-aware tokenization.
                            // Using executeCommand for each handles variable expansion ($) properly.
                            var qa_exec_pos: usize = 0;
                            while (qa_exec_pos < trimmed_input.len) {
                                while (qa_exec_pos < trimmed_input.len and trimmed_input[qa_exec_pos] == ' ') qa_exec_pos += 1;
                                if (qa_exec_pos >= trimmed_input.len) break;
                                const qa_etok_start = qa_exec_pos;
                                var qa_esq = false;
                                var qa_edq = false;
                                while (qa_exec_pos < trimmed_input.len) : (qa_exec_pos += 1) {
                                    const ec = trimmed_input[qa_exec_pos];
                                    if (ec == '\'' and !qa_edq) {
                                        qa_esq = !qa_esq;
                                    } else if (ec == '"' and !qa_esq) {
                                        qa_edq = !qa_edq;
                                    } else if (ec == ' ' and !qa_esq and !qa_edq) {
                                        break;
                                    }
                                }
                                const qa_etok = trimmed_input[qa_etok_start..qa_exec_pos];
                                self.executeCommand(qa_etok) catch |err| {
                                    if (err == error.Exit) return err;
                                };
                            }
                            self.last_exit_code = 0;
                            return;
                        }
                        // Check for per-command temporary variable assignment: VAR=val cmd args
                        // The first token(s) are assignments but there's a non-assignment command after
                        if (!all_assignments) {
                            // Collect leading assignments and find the command
                            var prefix_assignments: [32]struct { name: []const u8, value: []const u8 } = undefined;
                            var prefix_count: usize = 0;
                            var cmd_start_offset: usize = 0;
                            // Set when the token after the leading assignment(s) is a
                            // control operator (&&, ||, |, &). That means the assignment
                            // is a standalone command in a chain/pipeline (e.g.
                            // `V=x && cmd`), not a prefix to a temporary-assignment
                            // command — so we defer the whole input to the normal
                            // parser/executor instead of treating the operator as a command.
                            var chain_after_assignment = false;

                            // Walk through quote-aware tokens to find assignments vs command
                            var scan_pos: usize = 0;
                            while (scan_pos < trimmed_input.len) {
                                // Skip leading whitespace
                                while (scan_pos < trimmed_input.len and trimmed_input[scan_pos] == ' ') scan_pos += 1;
                                if (scan_pos >= trimmed_input.len) break;

                                // Find end of this token (respecting quotes)
                                const tok_start = scan_pos;
                                scan_pos = shell_mod.wordEnd(trimmed_input, tok_start);
                                const tok = trimmed_input[tok_start..scan_pos];

                                // Check if this token is an assignment
                                var is_assignment = false;
                                if (std.mem.indexOfScalar(u8, tok, '=')) |teq| {
                                    if (teq > 0) {
                                        const tname = tok[0..teq];
                                        var tvalid = tname[0] == '_' or std.ascii.isAlphabetic(tname[0]);
                                        if (tvalid) {
                                            for (tname[1..]) |tc| {
                                                if (!std.ascii.isAlphanumeric(tc) and tc != '_') {
                                                    tvalid = false;
                                                    break;
                                                }
                                            }
                                        }
                                        if (tvalid and prefix_count < prefix_assignments.len) {
                                            is_assignment = true;
                                            const tval_raw = tok[teq + 1 ..];
                                            // Strip surrounding quotes from value
                                            const tval = if (tval_raw.len >= 2 and
                                                ((tval_raw[0] == '"' and tval_raw[tval_raw.len - 1] == '"') or
                                                    (tval_raw[0] == '\'' and tval_raw[tval_raw.len - 1] == '\'')))
                                                tval_raw[1 .. tval_raw.len - 1]
                                            else
                                                tval_raw;
                                            prefix_assignments[prefix_count] = .{ .name = tname, .value = tval };
                                            prefix_count += 1;
                                        }
                                    }
                                }
                                if (!is_assignment) {
                                    // A control operator as the "command" means this is
                                    // `assignment <op> ...` — let the real parser handle
                                    // the chain (it runs the bare assignment as its own
                                    // command segment, then applies the operator).
                                    if (tok.len > 0 and (tok[0] == '&' or tok[0] == '|')) {
                                        chain_after_assignment = true;
                                    }
                                    cmd_start_offset = tok_start;
                                    break;
                                }
                            }

                            if (!chain_after_assignment and prefix_count > 0 and cmd_start_offset > 0) {
                                const cmd_rest = trimmed_input[cmd_start_offset..];

                                // Save old values (must dupe since setArithVariable frees them)
                                var saved_values: [32]?[]const u8 = undefined;
                                for (prefix_assignments[0..prefix_count], 0..) |a, ai| {
                                    if (shell_mod.getVariableValue(self, a.name)) |val| {
                                        saved_values[ai] = self.allocator.dupe(u8, val) catch null;
                                    } else {
                                        saved_values[ai] = null;
                                    }
                                }
                                defer {
                                    for (0..prefix_count) |di| {
                                        if (saved_values[di]) |sv| self.allocator.free(@constCast(sv));
                                    }
                                }

                                // Set temporary values (in both shell env and C env)
                                for (prefix_assignments[0..prefix_count]) |a| {
                                    shell_mod.setArithVariable(self, a.name, a.value);
                                    if (comptime @import("builtin").os.tag != .windows) {
                                        if (a.name.len < 512 and a.value.len < 4096) {
                                            var nbuf: [512]u8 = undefined;
                                            var vbuf: [4096]u8 = undefined;
                                            @memcpy(nbuf[0..a.name.len], a.name);
                                            nbuf[a.name.len] = 0;
                                            @memcpy(vbuf[0..a.value.len], a.value);
                                            vbuf[a.value.len] = 0;
                                            const c_env = @import("executor/mod.zig").libc_env;
                                            _ = c_env.setenv(nbuf[0..a.name.len :0], vbuf[0..a.value.len :0], 1);
                                        }
                                    }
                                }

                                // Execute the command
                                self.executeCommand(cmd_rest) catch |err| {
                                    // Restore old values before propagating error
                                    for (prefix_assignments[0..prefix_count], 0..) |a, ai| {
                                        if (saved_values[ai]) |old_val| {
                                            shell_mod.setArithVariable(self, a.name, old_val);
                                        } else {
                                            // Variable didn't exist before - remove it
                                            if (self.environment.fetchRemove(a.name)) |old| {
                                                self.allocator.free(old.key);
                                                self.allocator.free(old.value);
                                            }
                                        }
                                        if (comptime @import("builtin").os.tag != .windows) {
                                            if (a.name.len < 512) {
                                                var nbuf2: [512]u8 = undefined;
                                                @memcpy(nbuf2[0..a.name.len], a.name);
                                                nbuf2[a.name.len] = 0;
                                                const c_env2 = @import("executor/mod.zig").libc_env;
                                                if (saved_values[ai]) |old_val| {
                                                    if (old_val.len < 4096) {
                                                        var vbuf2: [4096]u8 = undefined;
                                                        @memcpy(vbuf2[0..old_val.len], old_val);
                                                        vbuf2[old_val.len] = 0;
                                                        _ = c_env2.setenv(nbuf2[0..a.name.len :0], vbuf2[0..old_val.len :0], 1);
                                                    }
                                                } else {
                                                    _ = c_env2.unsetenv(nbuf2[0..a.name.len :0]);
                                                }
                                            }
                                        }
                                    }
                                    if (err == error.Exit) return err;
                                    return;
                                };

                                // Restore old values
                                for (prefix_assignments[0..prefix_count], 0..) |a, ai| {
                                    if (saved_values[ai]) |old_val| {
                                        shell_mod.setArithVariable(self, a.name, old_val);
                                    } else {
                                        if (self.environment.fetchRemove(a.name)) |old| {
                                            self.allocator.free(old.key);
                                            self.allocator.free(old.value);
                                        }
                                    }
                                    if (comptime @import("builtin").os.tag != .windows) {
                                        if (a.name.len < 512) {
                                            var nbuf3: [512]u8 = undefined;
                                            @memcpy(nbuf3[0..a.name.len], a.name);
                                            nbuf3[a.name.len] = 0;
                                            const c_env3 = @import("executor/mod.zig").libc_env;
                                            if (saved_values[ai]) |old_val| {
                                                if (old_val.len < 4096) {
                                                    var vbuf3: [4096]u8 = undefined;
                                                    @memcpy(vbuf3[0..old_val.len], old_val);
                                                    vbuf3[old_val.len] = 0;
                                                    _ = c_env3.setenv(nbuf3[0..a.name.len :0], vbuf3[0..old_val.len :0], 1);
                                                }
                                            } else {
                                                _ = c_env3.unsetenv(nbuf3[0..a.name.len :0]);
                                            }
                                        }
                                    }
                                }
                                return;
                            }
                        }
                    }
                    if (!found_space_outside_quotes) {
                        const raw_value = trimmed_input[eq_pos + 1 ..];

                        // Fast-path: `name=$((EXPR))` arithmetic assignment, the hot
                        // loop-counter idiom. Only when EXPR is "simple" — no command
                        // substitution `$(`, parameter expansion `${`, backtick, or
                        // array subscript `[` — so direct evaluation is provably
                        // equivalent to the full $((...)) expansion (which only differs
                        // for those pre-expanded forms). Plain `=` only (not `+=`).
                        if (!is_append and raw_value.len > 4 and
                            std.mem.startsWith(u8, raw_value, "$((") and
                            std.mem.endsWith(u8, raw_value, "))"))
                        {
                            const inner = raw_value[3 .. raw_value.len - 2];
                            var simple = true;
                            for (inner, 0..) |ch, ii| {
                                if (ch == '`' or ch == '[' or ch == '{') {
                                    simple = false;
                                    break;
                                }
                                // A `$` must introduce a bare variable name ($name),
                                // not $(, ${, or $<digit> (positional) — those need
                                // the full expander's pre-passes.
                                if (ch == '$') {
                                    if (ii + 1 >= inner.len or
                                        !(std.ascii.isAlphabetic(inner[ii + 1]) or inner[ii + 1] == '_'))
                                    {
                                        simple = false;
                                        break;
                                    }
                                }
                            }
                            if (simple) {
                                if (self.option_restricted and
                                    (std.mem.eql(u8, potential_var, "PATH") or
                                        std.mem.eql(u8, potential_var, "SHELL") or
                                        std.mem.eql(u8, potential_var, "ENV") or
                                        std.mem.eql(u8, potential_var, "BASH_ENV")))
                                {
                                    try IO.eprint("den: {s}: restricted: cannot modify in restricted mode\n", .{potential_var});
                                    self.last_exit_code = 1;
                                    return;
                                }
                                if (self.var_attributes.get(potential_var)) |attrs| {
                                    if (attrs.readonly) {
                                        try IO.eprint("den: {s}: readonly variable\n", .{potential_var});
                                        self.last_exit_code = 1;
                                        return;
                                    }
                                    if (attrs.immutable) {
                                        try IO.eprint("den: {s}: immutable variable (declared with let)\n", .{potential_var});
                                        self.last_exit_code = 1;
                                        return;
                                    }
                                }
                                const arith_mod = @import("utils/arithmetic.zig");
                                var arith = arith_mod.Arithmetic.initWithVariables(self.allocator, &self.environment);
                                if (self.function_manager.currentFrame()) |frame| arith.local_vars = &frame.local_vars;
                                arith.arrays = &self.arrays;
                                const result = arith.eval(inner) catch 0;
                                var abuf: [32]u8 = undefined;
                                const result_str = std.fmt.bufPrint(&abuf, "{d}", .{result}) catch "0";
                                shell_mod.setArithVariable(self, potential_var, result_str);
                                self.last_exit_code = 0;
                                return;
                            }
                        }

                        // If value contains expansion characters ($, `), let the full
                        // pipeline handle it so command substitution works correctly.
                        // But not if the entire value is single-quoted — single quotes
                        // prevent all expansion, so $ and ` are literal.
                        var needs_full_pipeline = false;
                        const entirely_single_quoted = raw_value.len >= 2 and
                            raw_value[0] == '\'' and raw_value[raw_value.len - 1] == '\'';
                        if (!entirely_single_quoted) {
                            for (raw_value) |ch| {
                                if (ch == '$' or ch == '`') {
                                    needs_full_pipeline = true;
                                    break;
                                }
                            }
                        }
                        if (!needs_full_pipeline) {
                            // Restricted mode: block modifications to PATH, SHELL, ENV, BASH_ENV
                            if (self.option_restricted) {
                                if (std.mem.eql(u8, potential_var, "PATH") or
                                    std.mem.eql(u8, potential_var, "SHELL") or
                                    std.mem.eql(u8, potential_var, "ENV") or
                                    std.mem.eql(u8, potential_var, "BASH_ENV"))
                                {
                                    try IO.eprint("den: {s}: restricted: cannot modify in restricted mode\n", .{potential_var});
                                    self.last_exit_code = 1;
                                    return;
                                }
                            }
                            // Check if readonly or immutable before assignment
                            if (self.var_attributes.get(potential_var)) |attrs| {
                                if (attrs.readonly) {
                                    try IO.eprint("den: {s}: readonly variable\n", .{potential_var});
                                    self.last_exit_code = 1;
                                    return;
                                }
                                if (attrs.immutable) {
                                    try IO.eprint("den: {s}: immutable variable (declared with let)\n", .{potential_var});
                                    self.last_exit_code = 1;
                                    return;
                                }
                            }
                            // Simple literal assignment - strip surrounding quotes
                            const was_double_quoted = raw_value.len >= 2 and
                                raw_value[0] == '"' and raw_value[raw_value.len - 1] == '"';
                            const was_single_quoted = raw_value.len >= 2 and
                                raw_value[0] == '\'' and raw_value[raw_value.len - 1] == '\'';
                            const was_quoted = was_double_quoted or was_single_quoted;
                            const stripped = if (was_quoted)
                                raw_value[1 .. raw_value.len - 1]
                            else
                                raw_value;
                            // In double quotes, process backslash escape sequences:
                            // \\ -> \, \" -> ", \$ -> $, \` -> `, \newline -> (removed)
                            // Other \X sequences preserve the backslash literally.
                            var dq_escaped_owned: ?[]u8 = null;
                            defer if (dq_escaped_owned) |buf| self.allocator.free(buf);
                            const stripped_final = if (was_double_quoted and std.mem.indexOfScalar(u8, stripped, '\\') != null) blk: {
                                var out = try std.ArrayListUnmanaged(u8).initCapacity(self.allocator, stripped.len);
                                errdefer out.deinit(self.allocator);
                                var si: usize = 0;
                                while (si < stripped.len) : (si += 1) {
                                    if (stripped[si] == '\\' and si + 1 < stripped.len) {
                                        const nc = stripped[si + 1];
                                        if (nc == '\\' or nc == '"' or nc == '$' or nc == '`') {
                                            try out.append(self.allocator, nc);
                                            si += 1; // skip the next char (consumed)
                                        } else if (nc == '\n') {
                                            si += 1; // skip both backslash and newline
                                        } else {
                                            // Preserve the backslash literally
                                            try out.append(self.allocator, '\\');
                                            try out.append(self.allocator, nc);
                                            si += 1;
                                        }
                                    } else {
                                        try out.append(self.allocator, stripped[si]);
                                    }
                                }
                                dq_escaped_owned = try out.toOwnedSlice(self.allocator);
                                break :blk dq_escaped_owned.?;
                            } else stripped;
                            // Tilde expansion for unquoted values (bash: x=~ sets x to home dir)
                            var tilde_owned: ?[]u8 = null;
                            defer if (tilde_owned) |buf| self.allocator.free(buf);
                            const value_to_use = if (!was_quoted and stripped_final.len > 0 and stripped_final[0] == '~') blk: {
                                const home = self.environment.get("HOME") orelse break :blk stripped_final;
                                // ~ alone or ~/path
                                if (stripped_final.len == 1) {
                                    break :blk home;
                                } else if (stripped_final[1] == '/') {
                                    tilde_owned = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ home, stripped_final[1..] });
                                    break :blk tilde_owned.?;
                                } else {
                                    break :blk stripped_final;
                                }
                            } else stripped_final;
                            // Check if variable has integer attribute
                            const has_integer_attr = if (self.var_attributes.get(potential_var)) |attrs| attrs.integer else false;

                            if (has_integer_attr) {
                                // Integer attribute: evaluate as arithmetic
                                const arith_mod = @import("utils/arithmetic.zig");
                                var arith = arith_mod.Arithmetic.initWithVariables(self.allocator, &self.environment);
                                if (is_append) {
                                    const existing = shell_mod.getVariableValue(self, potential_var) orelse "0";
                                    const existing_num = std.fmt.parseInt(i64, existing, 10) catch 0;
                                    const add_num = arith.eval(value_to_use) catch 0;
                                    const result = existing_num + add_num;
                                    var buf: [32]u8 = undefined;
                                    const result_str = std.fmt.bufPrint(&buf, "{d}", .{result}) catch "0";
                                    shell_mod.setArithVariable(self, potential_var, result_str);
                                } else {
                                    const result = arith.eval(value_to_use) catch 0;
                                    var buf: [32]u8 = undefined;
                                    const result_str = std.fmt.bufPrint(&buf, "{d}", .{result}) catch "0";
                                    shell_mod.setArithVariable(self, potential_var, result_str);
                                }
                            } else if (is_append) {
                                // += append: get existing value and concatenate
                                const existing = shell_mod.getVariableValue(self, potential_var) orelse "";
                                const combined = self.allocator.alloc(u8, existing.len + value_to_use.len) catch {
                                    shell_mod.setArithVariable(self, potential_var, value_to_use);
                                    self.last_exit_code = 0;
                                    return;
                                };
                                defer self.allocator.free(combined);
                                @memcpy(combined[0..existing.len], existing);
                                @memcpy(combined[existing.len..], value_to_use);
                                shell_mod.setArithVariable(self, potential_var, combined);
                            } else {
                                shell_mod.setArithVariable(self, potential_var, value_to_use);
                            }
                            self.last_exit_code = 0;
                            return;
                        }
                        // Fall through to full pipeline for expansion
                    }
                }
            }
        }

        // Check for select loop: select VAR in ITEM1 ITEM2; do ... done
        if (std.mem.startsWith(u8, trimmed_input, "select ")) {
            try shell_mod.executeSelectLoop(self, input);
            return;
        }

        // Check for let/mut variable bindings: let x = value (immutable), mut y = value (mutable)
        if (std.mem.startsWith(u8, trimmed_input, "let ") or std.mem.startsWith(u8, trimmed_input, "mut ")) {
            self.executeLetMut(trimmed_input) catch |err| {
                if (err == error.Exit) return err;
                try IO.eprint("den: variable binding error: {}\n", .{err});
                self.last_exit_code = 1;
            };
            return;
        }

        // Check for try/catch error handling: try { ... } catch err { ... }
        if (std.mem.startsWith(u8, trimmed_input, "try ") or std.mem.eql(u8, trimmed_input, "try")) {
            self.executeTryCatch(trimmed_input) catch |err| {
                if (err == error.Exit) return err;
                try IO.eprint("den: try/catch error: {}\n", .{err});
                self.last_exit_code = 1;
            };
            return;
        }

        // Check for match expressions: match $value { pattern => body, ... }
        if (std.mem.startsWith(u8, trimmed_input, "match ")) {
            self.executeMatch(trimmed_input) catch |err| {
                if (err == error.Exit) return err;
                try IO.eprint("den: match error: {}\n", .{err});
                self.last_exit_code = 1;
            };
            return;
        }

        // Execute pre_command hooks
        const cmd_copy = try self.allocator.dupe(u8, input);
        defer self.allocator.free(cmd_copy);
        var cmd_ptr = cmd_copy;
        var pre_context = HookContext{
            .hook_type = .pre_command,
            .data = @ptrCast(@alignCast(&cmd_ptr)),
            .user_data = null,
            .allocator = self.allocator,
        };
        self.plugin_registry.executeHooks(.pre_command, &pre_context) catch {};

        // Fast path for simple commands (no pipes, redirects, operators, or expansions)
        // This avoids the full tokenizer/parser for common cases like "ls", "echo hello", etc.
        if (self.tryFastPath(trimmed_input)) |exit_code| {
            self.last_exit_code = exit_code;
            // A simple command refreshes PIPESTATUS to a one-element array == $?.
            const ps = [_]i32{exit_code};
            self.setPipeStatus(&ps);
            // Fire ERR trap on non-zero exit codes
            if (exit_code != 0) {
                shell_mod.executeErrTrap(self);
            }
            // Execute post_command hooks
            var post_context = HookContext{
                .hook_type = .post_command,
                .data = @ptrCast(@alignCast(&cmd_ptr)),
                .user_data = null,
                .allocator = self.allocator,
            };
            self.plugin_registry.executeHooks(.post_command, &post_context) catch {};
            return;
        }

        // Tokenize
        var tokenizer = parser_mod.Tokenizer.init(self.allocator, input);
        const tokens = tokenizer.tokenize() catch |err| {
            const diag = diagnostic.errWithSource(
                "tokenization failed",
                input,
                1,
                1,
            );
            _ = diag;
            try IO.eprint("den: parse error: {}\n", .{err});
            self.last_exit_code = 1;
            return;
        };
        defer tokenizer.deinitTokens(tokens);

        if (tokens.len == 0) return;

        // Parse
        var parser = parser_mod.Parser.init(self.allocator, tokens);
        var chain = parser.parse() catch |err| {
            // Use diagnostic system for rich error display
            var diag = diagnostic.Diagnostic{
                .severity = .@"error",
                .message = formatParseError(err),
                .source_line = input,
                .line = 1,
                .column = 1,
            };
            // Add typo correction hints
            if (err == error.UnexpectedToken or err == error.InvalidSyntax) {
                diag.help = "check for missing quotes, brackets, or semicolons";
            }
            diag.emit();
            self.last_exit_code = 2;
            return;
        };
        defer chain.deinit(self.allocator);

        // Whether the chain runs in the background (last operator is &).
        // Background chains are forked and executed by an executor with no
        // shell reference, so they cannot expand lazily and must be expanded
        // up-front here.
        const is_background = chain.operators.len > 0 and
            chain.operators[chain.operators.len - 1] == .background;

        // Track any process substitutions `<(...)` / `>(...)` created while
        // expanding/executing this command so their FDs and children are
        // cleaned up as soon as the command finishes.
        const proc_sub_mark = self.process_subs.items.len;
        defer self.reapProcessSubsFrom(proc_sub_mark, is_background);

        // Expand variables/braces/globs.
        //
        // For a foreground chain with more than one segment, expansion is
        // DEFERRED to execution time — the executor expands each command right
        // before it runs (see Executor.ensureExpanded). This makes a variable
        // set in an earlier segment visible to a later one, e.g.
        // `export FOO=bar && echo $FOO`. Single commands and background chains
        // are expanded up-front since they have no "earlier segment" to observe
        // (or no shell reference at execution time).
        const defer_expansion = !is_background and chain.commands.len > 1;
        if (!defer_expansion) {
            self.expandCommandChain(&chain) catch |err| {
                if (err == error.UnboundVariable or err == error.ParameterNullOrNotSet) {
                    // ${var:?} / set -u failures: the command fails with a
                    // non-zero status and does not run with the bad value.
                    self.last_exit_code = 1;
                    if (self.option_errexit) return error.Exit;
                    return;
                }
                return err;
            };
        }

        // Expand aliases in command names
        try self.expandAliases(&chain);

        // Check for function calls (single command, no operators)
        if (chain.commands.len == 1 and chain.operators.len == 0) {
            const cmd = &chain.commands[0];

            // Check if this is a function call
            if (self.function_manager.hasFunction(cmd.name)) {
                // If function call has redirections, save/restore fds around execution
                var saved_fds = redirection.SavedFds{};
                if (cmd.redirections.len > 0) {
                    saved_fds = redirection.SavedFds.save();
                    const expansion_context: ?redirection.ExpansionContext = .{
                        .option_nounset = self.option_nounset,
                        .option_noclobber = self.option_noclobber,
                        .var_attributes = &self.var_attributes,
                        .arrays = &self.arrays,
                        .assoc_arrays = &self.assoc_arrays,
                    };
                    redirection.applyRedirections(
                        self.allocator,
                        cmd.redirections,
                        &self.environment,
                        expansion_context,
                    ) catch {
                        saved_fds.restore();
                        self.last_exit_code = 1;
                        return;
                    };
                }
                const exit_code = self.function_manager.executeFunction(self, cmd.name, cmd.args) catch |err| {
                    saved_fds.restore();
                    try IO.eprint("den: function error: {}\n", .{err});
                    self.last_exit_code = 1;
                    // Execute post_command hooks
                    var post_context = HookContext{
                        .hook_type = .post_command,
                        .data = @ptrCast(@alignCast(&cmd_ptr)),
                        .user_data = null,
                        .allocator = self.allocator,
                    };
                    self.plugin_registry.executeHooks(.post_command, &post_context) catch {};
                    return;
                };
                saved_fds.restore();
                self.last_exit_code = exit_code;
                // A function call refreshes PIPESTATUS to a one-element array == $?.
                const ps = [_]i32{exit_code};
                self.setPipeStatus(&ps);
                // Execute post_command hooks
                var post_context = HookContext{
                    .hook_type = .post_command,
                    .data = @ptrCast(@alignCast(&cmd_ptr)),
                    .user_data = null,
                    .allocator = self.allocator,
                };
                self.plugin_registry.executeHooks(.post_command, &post_context) catch {};
                return;
            }
        }

        // Check for shell-context builtins (jobs, history, etc.)
        if (chain.commands.len == 1 and chain.operators.len == 0) {
            const cmd = &chain.commands[0];
            if (cmd.redirections.len == 0) {
                if (try shell_mod.dispatchBuiltin(self, cmd) == .handled) {
                    // A simple builtin refreshes PIPESTATUS to a one-element array == $?.
                    const ps = [_]i32{self.last_exit_code};
                    self.setPipeStatus(&ps);
                    if (self.last_exit_code != 0) {
                        shell_mod.executeErrTrap(self);
                    }
                    return;
                }
            } else if (shell_mod.isShellBuiltin(cmd.name)) {
                // Restricted mode: block output redirections for shell builtins
                if (self.option_restricted) {
                    for (cmd.redirections) |redir| {
                        switch (redir.kind) {
                            .output_truncate, .output_append, .output_clobber => {
                                IO.eprint("den: output redirection restricted\n", .{}) catch {};
                                self.last_exit_code = 1;
                                return;
                            },
                            .fd_duplicate => {
                                if (redir.fd == 1 or redir.fd == 2) {
                                    IO.eprint("den: output redirection restricted\n", .{}) catch {};
                                    self.last_exit_code = 1;
                                    return;
                                }
                            },
                            else => {},
                        }
                    }
                }
                // Shell-level builtins go through the same redirection code
                // as every other command.
                //
                // This used to be a second, hand-rolled implementation, and it
                // was wrong in the way a parallel implementation usually is: it
                // ignored `redir.fd` and always dup2'd onto stdout, so
                // `setopt bad 2>/dev/null` sent *stdout* to the file and left
                // the diagnostic on the terminal. It also knew only four of the
                // eight redirection kinds -- no `2>&1`, no heredoc, no fd close
                // -- and its stderr save slot was never used, so stderr could
                // not have been restored even if it had been redirected.
                //
                // Windows is still skipped here, as it was: fd-level
                // redirection is not available there.
                if (comptime builtin.os.tag != .windows) {
                    const expansion_context: redirection.ExpansionContext = .{
                        .option_nounset = self.option_nounset,
                        .option_noclobber = self.option_noclobber,
                        .var_attributes = &self.var_attributes,
                        .arrays = &self.arrays,
                        .assoc_arrays = &self.assoc_arrays,
                    };

                    var saved = redirection.SavedFds.save();
                    redirection.applyRedirections(
                        self.allocator,
                        cmd.redirections,
                        &self.environment,
                        expansion_context,
                    ) catch {
                        saved.restore();
                        self.last_exit_code = 1;
                        return;
                    };

                    const result = shell_mod.dispatchBuiltin(self, cmd) catch .not_builtin;
                    saved.restore();

                    if (result == .handled) {
                        // A simple builtin refreshes PIPESTATUS to a one-element array == $?.
                        const ps = [_]i32{self.last_exit_code};
                        self.setPipeStatus(&ps);
                        if (self.last_exit_code != 0) {
                            shell_mod.executeErrTrap(self);
                        }
                        return;
                    }
                } // end !windows
            }
        }

        // Background jobs (last operator is &) — is_background computed above.
        if (is_background) {
            // Execute in background
            try shell_mod.executeInBackground(self, &chain, input);
            self.last_exit_code = 0;
        } else {
            // Execute normally
            var executor = executor_mod.Executor.initWithShell(self.allocator, &self.environment, self);
            const exit_code = executor.executeChain(&chain) catch |err| {
                // BrokenPipe is expected when a downstream pipe consumer closes early.
                // UnboundVariable (set -u, from deferred per-segment expansion) has
                // already been reported by the expander.
                if (err != error.BrokenPipe and err != error.UnboundVariable)
                    try IO.eprint("den: execution error: {}\n", .{err});
                self.last_exit_code = 1;
                // Execute post_command hooks even on error
                var post_context = HookContext{
                    .hook_type = .post_command,
                    .data = @ptrCast(@alignCast(&cmd_ptr)),
                    .user_data = null,
                    .allocator = self.allocator,
                };
                self.plugin_registry.executeHooks(.post_command, &post_context) catch {};
                return;
            };

            self.last_exit_code = exit_code;
            // Note: ERR trap is already executed inside executor.executeChain
        }

        // Execute post_command hooks
        var post_context = HookContext{
            .hook_type = .post_command,
            .data = @ptrCast(@alignCast(&cmd_ptr)),
            .user_data = null,
            .allocator = self.allocator,
        };
        self.plugin_registry.executeHooks(.post_command, &post_context) catch {};
    }

    /// Set the PIPESTATUS array to the given per-stage exit codes.
    ///
    /// Pipelines pass one element per stage; simple (non-pipeline) commands
    /// pass a single element equal to $?, matching bash where PIPESTATUS is
    /// refreshed after every command. Frees the previous PIPESTATUS array
    /// first, and on any allocation failure leaves PIPESTATUS unset rather
    /// than leaking partial allocations.
    pub fn setPipeStatus(self: *Shell, statuses: []const i32) void {
        // Free old PIPESTATUS array if it exists.
        if (self.arrays.fetchRemove("PIPESTATUS")) |kv| {
            kv.value.deinit(self.allocator);
            self.allocator.free(kv.key);
        }
        if (statuses.len == 0) return;

        const arr = self.allocator.alloc([]const u8, statuses.len) catch return;
        var filled: usize = 0;
        for (statuses, 0..) |st, i| {
            var num_buf: [12]u8 = undefined;
            const s = std.fmt.bufPrint(&num_buf, "{d}", .{st}) catch "0";
            arr[i] = self.allocator.dupe(u8, s) catch break;
            filled += 1;
        }
        if (filled != statuses.len) {
            // Partial failure — free what we allocated, then the slice itself.
            for (arr[0..filled]) |item| self.allocator.free(item);
            self.allocator.free(arr);
            return;
        }

        const key = self.allocator.dupe(u8, "PIPESTATUS") catch {
            for (arr) |item| self.allocator.free(item);
            self.allocator.free(arr);
            return;
        };
        const ia = types.IndexedArray.fromOwnedDense(self.allocator, arr) catch {
            self.allocator.free(key);
            for (arr) |item| self.allocator.free(item);
            self.allocator.free(arr);
            return;
        };
        self.arrays.put(key, ia) catch {
            self.allocator.free(key);
            ia.deinit(self.allocator);
        };
    }

    /// Try fast path for simple commands.
    /// Returns exit code if handled, null to fall back to full parser.
    fn tryFastPath(self: *Shell, input: []const u8) ?i32 {
        return shell_mod.tryFastPath(self, input);
    }

    pub fn executeErrTrap(self: *Shell) void {
        shell_mod.executeErrTrap(self);
    }

    pub fn executeExitTrap(self: *Shell) void {
        shell_mod.executeExitTrap(self);
    }

    /// Expand an unquoted heredoc body using POSIX heredoc rules:
    /// parameter expansion (`$...`), arithmetic (`$((...))`), command substitution
    /// (`$(...)`, `` `...` ``), and backslash escapes only before `$`, `` ` ``, `\`,
    /// or `\n`. Quotes (`"`, `'`), `<(`, `>(`, and `~` are preserved literally and
    /// the body is never re-parsed as shell source.
    fn expandHeredocBody(self: *Shell, body: []const u8) ![]u8 {
        if (std.mem.indexOfAny(u8, body, "$`\\") == null) {
            return self.allocator.dupe(u8, body);
        }

        var storage: shell_mod.command_expansion.ExpanderStorage = .{};
        var expander = shell_mod.command_expansion.makeExpander(self, &storage);
        expander.skip_tilde = true;

        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.allocator);

        var i: usize = 0;
        while (i < body.len) {
            const c = body[i];
            if (c == '\\' and i + 1 < body.len) {
                const next = body[i + 1];
                if (next == '$' or next == '`' or next == '\\') {
                    try out.append(self.allocator, next);
                    i += 2;
                    continue;
                } else if (next == '\n') {
                    i += 2;
                    continue;
                }
                try out.append(self.allocator, c);
                i += 1;
            } else if (c == '$') {
                // Delegate this single `$` expansion unit to `expander`.
                // Find the end of the `$...` expression so quotes/spaces elsewhere
                // in the heredoc never interfere and no 16 KB buffer limit applies
                // to the surrounding literal text.
                const unit_end = findDollarUnitEnd(body, i);
                if (unit_end == i + 1) {
                    try out.append(self.allocator, '$');
                    i += 1;
                } else {
                    const expanded = try expander.expand(body[i..unit_end]);
                    defer self.allocator.free(expanded);
                    try out.appendSlice(self.allocator, expanded);
                    i = unit_end;
                }
            } else if (c == '`') {
                // Find matching unescaped closing backtick.
                var j = i + 1;
                while (j < body.len) : (j += 1) {
                    if (body[j] == '\\' and j + 1 < body.len) {
                        j += 1;
                        continue;
                    }
                    if (body[j] == '`') break;
                }
                if (j < body.len) {
                    const expanded = try expander.expand(body[i .. j + 1]);
                    defer self.allocator.free(expanded);
                    try out.appendSlice(self.allocator, expanded);
                    i = j + 1;
                } else {
                    try out.append(self.allocator, '`');
                    i += 1;
                }
            } else {
                try out.append(self.allocator, c);
                i += 1;
            }
        }
        return out.toOwnedSlice(self.allocator);
    }

    fn findDollarUnitEnd(s: []const u8, start: usize) usize {
        if (start + 1 >= s.len) return start + 1;
        const next = s[start + 1];
        if (next == '{') {
            var depth: usize = 1;
            var j = start + 2;
            var in_sq = false;
            var in_dq = false;
            while (j < s.len and depth > 0) : (j += 1) {
                const ch = s[j];
                if (in_sq) {
                    if (ch == '\'') in_sq = false;
                } else if (in_dq) {
                    if (ch == '\\' and j + 1 < s.len) {
                        j += 1;
                    } else if (ch == '"') {
                        in_dq = false;
                    }
                } else {
                    if (ch == '\\' and j + 1 < s.len) {
                        j += 1;
                    } else if (ch == '\'') {
                        in_sq = true;
                    } else if (ch == '"') {
                        in_dq = true;
                    } else if (ch == '{') {
                        depth += 1;
                    } else if (ch == '}') {
                        depth -= 1;
                    }
                }
            }
            return j;
        }
        if (next == '(') {
            const is_arith = start + 2 < s.len and s[start + 2] == '(';
            var depth: usize = if (is_arith) 2 else 1;
            var j = start + (if (is_arith) @as(usize, 3) else @as(usize, 2));
            var in_sq = false;
            var in_dq = false;
            while (j < s.len and depth > 0) : (j += 1) {
                const ch = s[j];
                if (in_sq) {
                    if (ch == '\'') in_sq = false;
                } else if (in_dq) {
                    if (ch == '\\' and j + 1 < s.len) {
                        j += 1;
                    } else if (ch == '"') {
                        in_dq = false;
                    }
                } else {
                    if (ch == '\\' and j + 1 < s.len) {
                        j += 1;
                    } else if (ch == '\'') {
                        in_sq = true;
                    } else if (ch == '"') {
                        in_dq = true;
                    } else if (ch == '(') {
                        depth += 1;
                    } else if (ch == ')') {
                        depth -= 1;
                    }
                }
            }
            return j;
        }
        // Special single-char parameters: $?, $$, $!, $#, $@, $*, $-, $0..$9
        if (next == '?' or next == '$' or next == '!' or next == '#' or
            next == '@' or next == '*' or next == '-' or std.ascii.isDigit(next))
        {
            return start + 2;
        }
        // Standard identifier: [A-Za-z_][A-Za-z0-9_]*
        if (std.ascii.isAlphabetic(next) or next == '_') {
            var j = start + 2;
            while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '_')) : (j += 1) {}
            return j;
        }
        return start + 1;
    }

    /// Preprocess and execute heredocs directly via an unlinked content FD so
    /// heredoc bodies are never rewritten into shell syntax (no injection) and
    /// large bodies never deadlock on OS pipe buffers.
    /// Returns an empty owned slice when handled, or null if `input` does not
    /// contain a top-level heredoc.
    pub fn preprocessHeredoc(self: *Shell, input: []const u8) ?[]const u8 {
        const first_nl = std.mem.indexOfScalar(u8, input, '\n') orelse return null;
        const opener = input[0..first_nl];

        // Scan opener line with quote & arithmetic awareness for unquoted `<<` (not `<<<`).
        var in_sq = false;
        var in_dq = false;
        var arith_depth: usize = 0;
        var heredoc_pos: ?usize = null;
        var idx: usize = 0;
        while (idx < opener.len) : (idx += 1) {
            const c = opener[idx];
            if (in_sq) {
                if (c == '\'') in_sq = false;
                continue;
            }
            if (in_dq) {
                if (c == '\\' and idx + 1 < opener.len) {
                    idx += 1;
                } else if (c == '"') {
                    in_dq = false;
                }
                continue;
            }
            if (c == '\\' and idx + 1 < opener.len) {
                idx += 1;
                continue;
            }
            if (c == '#') {
                // Unquoted comment starts only at word boundary
                if (idx == 0 or opener[idx - 1] == ' ' or opener[idx - 1] == '\t' or opener[idx - 1] == ';') break;
            }
            if (c == '\'') {
                in_sq = true;
                continue;
            }
            if (c == '"') {
                in_dq = true;
                continue;
            }
            if (c == '(' and idx + 1 < opener.len and opener[idx + 1] == '(') {
                arith_depth += 1;
                idx += 1;
                continue;
            }
            if (c == ')' and arith_depth > 0 and idx + 1 < opener.len and opener[idx + 1] == ')') {
                arith_depth -= 1;
                idx += 1;
                continue;
            }
            if (arith_depth == 0 and c == '<' and idx + 1 < opener.len and opener[idx + 1] == '<') {
                if (idx + 2 < opener.len and opener[idx + 2] == '<') {
                    idx += 2; // Skip <<< herestring
                    continue;
                }
                heredoc_pos = idx;
                break;
            }
        }

        const hd_pos = heredoc_pos orelse return null;

        // Check for optional numeric FD directly preceding `<<` (e.g. `3<<EOF`)
        var redir_start = hd_pos;
        var target_fd: std.posix.fd_t = std.posix.STDIN_FILENO;
        if (hd_pos > 0 and std.ascii.isDigit(opener[hd_pos - 1])) {
            var dstart = hd_pos;
            while (dstart > 0 and std.ascii.isDigit(opener[dstart - 1])) : (dstart -= 1) {}
            if (dstart == 0 or opener[dstart - 1] == ' ' or opener[dstart - 1] == '\t' or opener[dstart - 1] == ';' or opener[dstart - 1] == '|' or opener[dstart - 1] == '&') {
                if (std.fmt.parseInt(u32, opener[dstart..hd_pos], 10)) |fd_num| {
                    if (fd_num <= 255) {
                        target_fd = @intCast(fd_num);
                        redir_start = dstart;
                    }
                } else |_| {}
            }
        }

        // Check for <<- (strip tabs variant)
        var after_op = hd_pos + 2;
        var strip_tabs = false;
        if (after_op < opener.len and opener[after_op] == '-') {
            strip_tabs = true;
            after_op += 1;
        }

        // Skip whitespace after << / <<-
        while (after_op < opener.len and (opener[after_op] == ' ' or opener[after_op] == '\t')) {
            after_op += 1;
        }
        if (after_op >= opener.len) return null;

        // Parse delimiter with full POSIX quoting ('EOF', "EOF", \EOF, or mixed)
        var delim_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer delim_buf.deinit(self.allocator);
        var quoted = false;
        while (after_op < opener.len) {
            const ch = opener[after_op];
            if (ch == ' ' or ch == '\t' or ch == ';' or ch == '|' or ch == '&' or ch == '>' or ch == '<' or ch == ')') break;
            if (ch == '\'') {
                quoted = true;
                after_op += 1;
                while (after_op < opener.len and opener[after_op] != '\'') : (after_op += 1) {
                    delim_buf.append(self.allocator, opener[after_op]) catch return null;
                }
                if (after_op < opener.len) after_op += 1;
            } else if (ch == '"') {
                quoted = true;
                after_op += 1;
                while (after_op < opener.len and opener[after_op] != '"') : (after_op += 1) {
                    if (opener[after_op] == '\\' and after_op + 1 < opener.len) {
                        after_op += 1;
                    }
                    delim_buf.append(self.allocator, opener[after_op]) catch return null;
                }
                if (after_op < opener.len) after_op += 1;
            } else if (ch == '\\' and after_op + 1 < opener.len) {
                quoted = true;
                after_op += 1;
                delim_buf.append(self.allocator, opener[after_op]) catch return null;
                after_op += 1;
            } else {
                delim_buf.append(self.allocator, ch) catch return null;
                after_op += 1;
            }
        }
        const delimiter = delim_buf.items;
        if (delimiter.len == 0) return null;

        const content_start = first_nl + 1;

        // Find the closing delimiter line
        var line_start = content_start;
        var content_end = content_start;
        var found_delim = false;
        var after_delim_pos: usize = input.len;

        while (line_start < input.len) {
            const line_end = std.mem.indexOfScalarPos(u8, input, line_start, '\n') orelse input.len;
            var line = input[line_start..line_end];

            if (strip_tabs) {
                while (line.len > 0 and line[0] == '\t') {
                    line = line[1..];
                }
            }

            const trimmed_line = std.mem.trimEnd(u8, line, "\r");
            if (std.mem.eql(u8, trimmed_line, delimiter)) {
                content_end = line_start;
                found_delim = true;
                after_delim_pos = if (line_end < input.len) line_end + 1 else input.len;
                break;
            }
            line_start = if (line_end < input.len) line_end + 1 else input.len;
        }
        if (!found_delim) return null;

        // Raw body preserves original newlines (empty heredoc => 0 bytes; non-empty ends with '\n')
        const raw_body = input[content_start..content_end];

        // Dynamically strip leading tabs per line for <<- (no 8 KB cap)
        var stripped_owned: ?[]u8 = null;
        defer if (stripped_owned) |b| self.allocator.free(b);
        const body_after_tabs: []const u8 = if (strip_tabs and raw_body.len > 0) blk: {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(self.allocator);
            var pos: usize = 0;
            while (pos < raw_body.len) {
                const nl = std.mem.indexOfScalarPos(u8, raw_body, pos, '\n') orelse raw_body.len;
                var ls = pos;
                while (ls < nl and raw_body[ls] == '\t') : (ls += 1) {}
                out.appendSlice(self.allocator, raw_body[ls..nl]) catch return null;
                if (nl < raw_body.len) {
                    out.append(self.allocator, '\n') catch return null;
                    pos = nl + 1;
                } else {
                    break;
                }
            }
            stripped_owned = out.toOwnedSlice(self.allocator) catch return null;
            break :blk stripped_owned.?;
        } else raw_body;

        // Expand body in-memory when delimiter was unquoted; never rewrite to shell syntax
        var expanded_owned: ?[]u8 = null;
        defer if (expanded_owned) |b| self.allocator.free(b);
        const final_body: []const u8 = if (quoted)
            body_after_tabs
        else blk: {
            expanded_owned = self.expandHeredocBody(body_after_tabs) catch return null;
            break :blk expanded_owned.?;
        };

        // Reconstruct opener command preserving anything after <<DELIM (e.g. `| grep x`, `> out`)
        const before_redir = std.mem.trimEnd(u8, opener[0..redir_start], " \t");
        const after_delim_on_line = std.mem.trimStart(u8, opener[after_op..], " \t");
        const cmd_line = if (after_delim_on_line.len > 0)
            std.fmt.allocPrint(self.allocator, "{s} {s}", .{ before_redir, after_delim_on_line }) catch return null
        else
            self.allocator.dupe(u8, before_redir) catch return null;
        defer self.allocator.free(cmd_line);

        if (comptime builtin.os.tag == .windows) {
            return null;
        }

        // Write heredoc body to an unlinked temp file (immune to pipe-buffer deadlocks)
        const content_fd = redirection.createUnlinkedContentFd(final_body) catch return null;

        // Save target_fd above the user FD range (>= 10, CLOEXEC) so user redirections can't collide
        const saved_fd = std.c.fcntl(target_fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 10));
        if (content_fd != target_fd) {
            if (std.c.dup2(content_fd, target_fd) < 0) {
                _ = std.c.close(content_fd);
                if (saved_fd >= 0) _ = std.c.close(saved_fd);
                return null;
            }
            _ = std.c.close(content_fd);
        }

        // Execute the command line with target_fd bound to the heredoc content
        self.executeCommand(cmd_line) catch {};

        // Restore original target_fd
        if (saved_fd >= 0) {
            _ = std.c.dup2(saved_fd, target_fd);
            _ = std.c.close(saved_fd);
        } else {
            _ = std.c.close(target_fd);
        }

        // Execute any trailing commands after the delimiter line
        const trailing = std.mem.trim(u8, input[after_delim_pos..], &std.ascii.whitespace);
        if (trailing.len > 0) {
            self.executeCommand(trailing) catch {};
        }

        // Return empty string to signal we handled it (caller will free and return)
        return self.allocator.dupe(u8, "") catch null;
    }

    /// Execute a let or mut variable binding.
    /// Syntax: let x = value (immutable) or mut y = value (mutable)
    fn executeLetMut(self: *Shell, input: []const u8) !void {
        const is_let = std.mem.startsWith(u8, input, "let ");
        const rest = if (is_let) input[4..] else input[4..]; // "let " or "mut " both 4 chars
        const trimmed = std.mem.trim(u8, rest, &std.ascii.whitespace);

        // Parse: name = value
        // Find the = sign (with or without spaces)
        var name_end: usize = 0;
        for (trimmed, 0..) |c, idx| {
            if (c == '=' or c == ' ') {
                name_end = idx;
                break;
            }
            if (!std.ascii.isAlphanumeric(c) and c != '_') {
                try IO.eprint("den: invalid variable name in {s} binding\n", .{if (is_let) "let" else "mut"});
                self.last_exit_code = 1;
                return;
            }
        } else {
            name_end = trimmed.len;
        }

        const var_name = trimmed[0..name_end];
        if (var_name.len == 0) {
            try IO.eprint("den: {s}: missing variable name\n", .{if (is_let) "let" else "mut"});
            self.last_exit_code = 1;
            return;
        }

        // Check if variable already exists and is immutable (can't rebind let vars)
        if (is_let) {
            if (self.var_attributes.get(var_name)) |attrs| {
                if (attrs.immutable) {
                    try IO.eprint("den: {s}: immutable variable (declared with let)\n", .{var_name});
                    self.last_exit_code = 1;
                    return;
                }
            }
        }

        // Find the value after = (skip optional spaces around =)
        var value_start = name_end;
        // Skip spaces
        while (value_start < trimmed.len and trimmed[value_start] == ' ') value_start += 1;
        // Skip =
        if (value_start < trimmed.len and trimmed[value_start] == '=') {
            value_start += 1;
        } else {
            // No value means empty string
            const empty_val = try self.allocator.dupe(u8, "");
            const gop = try self.environment.getOrPut(var_name);
            if (gop.found_existing) {
                self.allocator.free(gop.value_ptr.*);
            } else {
                gop.key_ptr.* = try self.allocator.dupe(u8, var_name);
            }
            gop.value_ptr.* = empty_val;

            // Set immutable attribute for let bindings
            if (is_let) {
                const var_builtins = @import("shell/variable_builtins.zig");
                try var_builtins.setVarAttributes(self, var_name, types.VarAttributes{ .immutable = true }, false);
            }

            self.last_exit_code = 0;
            return;
        }
        // Skip spaces after =
        while (value_start < trimmed.len and trimmed[value_start] == ' ') value_start += 1;

        const raw_value = if (value_start < trimmed.len) trimmed[value_start..] else "";

        // Check if value needs expansion (contains $, `)
        var needs_expansion = false;
        for (raw_value) |c| {
            if (c == '$' or c == '`') {
                needs_expansion = true;
                break;
            }
        }

        if (needs_expansion) {
            // Use Expansion to resolve variables/command substitutions
            var expander = Expansion.init(self.allocator, &self.environment, self.last_exit_code);
            expander.arrays = &self.arrays;
            expander.assoc_arrays = &self.assoc_arrays;
            const expanded = expander.expand(raw_value) catch raw_value;
            const val = if (expanded.ptr != raw_value.ptr) expanded else try self.allocator.dupe(u8, raw_value);

            const gop = try self.environment.getOrPut(var_name);
            if (gop.found_existing) {
                self.allocator.free(gop.value_ptr.*);
            } else {
                gop.key_ptr.* = try self.allocator.dupe(u8, var_name);
            }
            gop.value_ptr.* = val;
        } else {
            // Simple literal value - strip surrounding quotes
            const stripped = if (raw_value.len >= 2 and
                ((raw_value[0] == '"' and raw_value[raw_value.len - 1] == '"') or
                    (raw_value[0] == '\'' and raw_value[raw_value.len - 1] == '\'')))
                raw_value[1 .. raw_value.len - 1]
            else
                raw_value;

            // Evaluate as arithmetic expression (let/mut support arithmetic like bash's let)
            const loops = @import("shell/loops.zig");
            const arith_result = loops.evaluateArithmeticExpression(self, stripped);
            // Use arithmetic result if the expression contained operators, otherwise use literal
            const val = if (std.fmt.parseInt(i64, stripped, 10) == error.InvalidCharacter)
                try std.fmt.allocPrint(self.allocator, "{d}", .{arith_result})
            else
                try self.allocator.dupe(u8, stripped);

            const gop = try self.environment.getOrPut(var_name);
            if (gop.found_existing) {
                self.allocator.free(gop.value_ptr.*);
            } else {
                gop.key_ptr.* = try self.allocator.dupe(u8, var_name);
            }
            gop.value_ptr.* = val;
        }

        // Set immutable attribute for let bindings
        if (is_let) {
            const var_builtins = @import("shell/variable_builtins.zig");
            try var_builtins.setVarAttributes(self, var_name, types.VarAttributes{ .immutable = true }, false);
        }

        self.last_exit_code = 0;
    }

    /// Execute a try/catch block.
    /// Syntax: try { commands } catch [varname] { commands }
    /// Or one-liner: try command1; command2 catch err { handle }
    fn executeTryCatch(self: *Shell, input: []const u8) !void {
        const trimmed = std.mem.trim(u8, input, &std.ascii.whitespace);

        // Find the try body and catch clause
        // Syntax: try { body } catch [var] { handler }
        // Or: try command; catch [var] { handler }
        var try_body: []const u8 = "";
        var catch_var: []const u8 = "err";
        var catch_body: []const u8 = "";

        // Simple brace-based parsing
        if (std.mem.startsWith(u8, trimmed, "try {") or std.mem.startsWith(u8, trimmed, "try{")) {
            // Find matching }
            const body_start = if (trimmed[3] == '{') @as(usize, 4) else @as(usize, 5);
            var depth: usize = 1;
            var pos: usize = body_start;
            while (pos < trimmed.len) : (pos += 1) {
                if (trimmed[pos] == '{') depth += 1;
                if (trimmed[pos] == '}') {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            if (depth != 0) {
                try IO.eprint("den: try: missing closing }}\n", .{});
                self.last_exit_code = 1;
                return;
            }
            try_body = std.mem.trim(u8, trimmed[body_start..pos], &std.ascii.whitespace);
            pos += 1; // skip }

            // Look for catch
            const after_try = std.mem.trim(u8, trimmed[pos..], &std.ascii.whitespace);
            if (std.mem.startsWith(u8, after_try, "catch")) {
                const catch_rest = std.mem.trim(u8, after_try[5..], &std.ascii.whitespace);
                // Check for catch variable name
                if (catch_rest.len > 0 and catch_rest[0] != '{') {
                    // Has a variable name
                    var var_end: usize = 0;
                    while (var_end < catch_rest.len and catch_rest[var_end] != ' ' and catch_rest[var_end] != '{') var_end += 1;
                    catch_var = catch_rest[0..var_end];
                    const rest_after_var = std.mem.trim(u8, catch_rest[var_end..], &std.ascii.whitespace);
                    if (rest_after_var.len > 0 and rest_after_var[0] == '{') {
                        // Find matching } for catch body
                        depth = 1;
                        pos = 1;
                        while (pos < rest_after_var.len) : (pos += 1) {
                            if (rest_after_var[pos] == '{') depth += 1;
                            if (rest_after_var[pos] == '}') {
                                depth -= 1;
                                if (depth == 0) break;
                            }
                        }
                        catch_body = std.mem.trim(u8, rest_after_var[1..pos], &std.ascii.whitespace);
                    }
                } else if (catch_rest.len > 0 and catch_rest[0] == '{') {
                    // No variable name, directly { body }
                    depth = 1;
                    pos = 1;
                    while (pos < catch_rest.len) : (pos += 1) {
                        if (catch_rest[pos] == '{') depth += 1;
                        if (catch_rest[pos] == '}') {
                            depth -= 1;
                            if (depth == 0) break;
                        }
                    }
                    catch_body = std.mem.trim(u8, catch_rest[1..pos], &std.ascii.whitespace);
                }
            }
        } else if (std.mem.startsWith(u8, trimmed, "try ")) {
            // Simple form: try command; catch { handler } or try command
            const rest = trimmed[4..];
            // Find " catch " boundary
            if (std.mem.indexOf(u8, rest, " catch ")) |catch_pos| {
                try_body = std.mem.trim(u8, rest[0..catch_pos], &std.ascii.whitespace);
                const catch_rest = std.mem.trim(u8, rest[catch_pos + 7 ..], &std.ascii.whitespace);
                if (catch_rest.len > 0 and catch_rest[0] == '{') {
                    var depth: usize = 1;
                    var pos: usize = 1;
                    while (pos < catch_rest.len) : (pos += 1) {
                        if (catch_rest[pos] == '{') depth += 1;
                        if (catch_rest[pos] == '}') {
                            depth -= 1;
                            if (depth == 0) break;
                        }
                    }
                    catch_body = std.mem.trim(u8, catch_rest[1..pos], &std.ascii.whitespace);
                } else {
                    // Check for variable name before {
                    var var_end: usize = 0;
                    while (var_end < catch_rest.len and catch_rest[var_end] != ' ' and catch_rest[var_end] != '{') var_end += 1;
                    if (var_end > 0 and var_end < catch_rest.len) {
                        catch_var = catch_rest[0..var_end];
                        const rest2 = std.mem.trim(u8, catch_rest[var_end..], &std.ascii.whitespace);
                        if (rest2.len > 0 and rest2[0] == '{') {
                            var depth: usize = 1;
                            var pos: usize = 1;
                            while (pos < rest2.len) : (pos += 1) {
                                if (rest2[pos] == '{') depth += 1;
                                if (rest2[pos] == '}') {
                                    depth -= 1;
                                    if (depth == 0) break;
                                }
                            }
                            catch_body = std.mem.trim(u8, rest2[1..pos], &std.ascii.whitespace);
                        } else {
                            catch_body = rest2;
                        }
                    } else {
                        catch_body = catch_rest;
                    }
                }
            } else {
                // No catch clause - just execute with error suppression
                try_body = std.mem.trim(u8, rest, &std.ascii.whitespace);
            }
        }

        if (try_body.len == 0) {
            try IO.eprint("den: try: missing command body\n", .{});
            self.last_exit_code = 1;
            return;
        }

        // Split try body into lines for ControlFlowExecutor
        var try_lines_buf: [64][]const u8 = undefined;
        var try_line_count: usize = 0;
        var try_iter = std.mem.splitScalar(u8, try_body, ';');
        while (try_iter.next()) |cmd| {
            const cmd_trimmed = std.mem.trim(u8, cmd, &std.ascii.whitespace);
            if (cmd_trimmed.len == 0) continue;
            if (try_line_count < try_lines_buf.len) {
                try_lines_buf[try_line_count] = cmd_trimmed;
                try_line_count += 1;
            }
        }

        // Execute try body via ControlFlowExecutor
        var cf_executor = ControlFlowExecutor.init(self);
        const try_result = cf_executor.executeBody(try_lines_buf[0..try_line_count]);
        self.last_exit_code = try_result;
        const try_failed = try_result != 0;

        if (try_failed and catch_body.len > 0) {
            // Set the error variable
            const err_msg = try std.fmt.allocPrint(self.allocator, "command failed with exit code {d}", .{self.last_exit_code});
            const err_gop = try self.environment.getOrPut(catch_var);
            if (err_gop.found_existing) {
                self.allocator.free(err_gop.value_ptr.*);
            } else {
                err_gop.key_ptr.* = try self.allocator.dupe(u8, catch_var);
            }
            err_gop.value_ptr.* = err_msg;

            // Also set DEN_ERROR
            const den_err_gop = try self.environment.getOrPut("DEN_ERROR");
            if (den_err_gop.found_existing) {
                self.allocator.free(den_err_gop.value_ptr.*);
            } else {
                den_err_gop.key_ptr.* = try self.allocator.dupe(u8, "DEN_ERROR");
            }
            den_err_gop.value_ptr.* = try self.allocator.dupe(u8, err_msg);

            // Execute catch body via ControlFlowExecutor
            var catch_lines_buf: [64][]const u8 = undefined;
            var catch_line_count: usize = 0;
            var catch_iter = std.mem.splitScalar(u8, catch_body, ';');
            while (catch_iter.next()) |cmd| {
                const cmd_trimmed = std.mem.trim(u8, cmd, &std.ascii.whitespace);
                if (cmd_trimmed.len == 0) continue;
                if (catch_line_count < catch_lines_buf.len) {
                    catch_lines_buf[catch_line_count] = cmd_trimmed;
                    catch_line_count += 1;
                }
            }
            self.last_exit_code = cf_executor.executeBody(catch_lines_buf[0..catch_line_count]);
        } else if (!try_failed) {
            self.last_exit_code = 0;
        }
    }

    /// Execute a match expression.
    /// Syntax: match <value> { <pattern> => <body>, <pattern> => <body>, _ => <default> }
    fn executeMatch(self: *Shell, input: []const u8) !void {
        const trimmed = std.mem.trim(u8, input, &std.ascii.whitespace);

        // Parse: match <value> { arms... }
        if (!std.mem.startsWith(u8, trimmed, "match ")) {
            try IO.eprint("den: invalid match syntax\n", .{});
            self.last_exit_code = 1;
            return;
        }

        const after_match = trimmed[6..];
        // Find the opening {
        const brace_pos = std.mem.indexOfScalar(u8, after_match, '{') orelse {
            try IO.eprint("den: match: missing opening brace\n", .{});
            self.last_exit_code = 1;
            return;
        };

        // The match value is everything before {
        const match_value = std.mem.trim(u8, after_match[0..brace_pos], &std.ascii.whitespace);

        // Expand the match value (handle $var, $(cmd), etc.)
        var expander = Expansion.init(self.allocator, &self.environment, self.last_exit_code);
        expander.arrays = &self.arrays;
        expander.assoc_arrays = &self.assoc_arrays;
        const expanded_value = expander.expand(match_value) catch match_value;
        defer if (expanded_value.ptr != match_value.ptr) self.allocator.free(expanded_value);

        // Strip quotes from expanded value
        const value_stripped = if (expanded_value.len >= 2 and
            ((expanded_value[0] == '"' and expanded_value[expanded_value.len - 1] == '"') or
                (expanded_value[0] == '\'' and expanded_value[expanded_value.len - 1] == '\'')))
            expanded_value[1 .. expanded_value.len - 1]
        else
            expanded_value;

        // Find the matching closing }
        const body_start = brace_pos + 1;
        var depth: usize = 1;
        var body_end: usize = body_start;
        while (body_end < after_match.len) : (body_end += 1) {
            if (after_match[body_end] == '{') depth += 1;
            if (after_match[body_end] == '}') {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        if (depth != 0) {
            try IO.eprint("den: match: missing closing }}\n", .{});
            self.last_exit_code = 1;
            return;
        }

        const arms_str = std.mem.trim(u8, after_match[body_start..body_end], &std.ascii.whitespace);
        if (arms_str.len == 0) {
            self.last_exit_code = 0;
            return;
        }

        // Parse match arms: pattern => body, pattern => body, ...
        // Split on commas that are not inside braces/quotes
        var matched = false;
        var arm_start: usize = 0;
        var arm_depth: usize = 0;
        var in_sq = false;
        var in_dq = false;
        var ai: usize = 0;
        while (ai <= arms_str.len) : (ai += 1) {
            const at_end = ai == arms_str.len;
            const c = if (at_end) @as(u8, 0) else arms_str[ai];

            if (!at_end) {
                if (c == '\'' and !in_dq) {
                    in_sq = !in_sq;
                    continue;
                }
                if (c == '"' and !in_sq) {
                    in_dq = !in_dq;
                    continue;
                }
                if (in_sq or in_dq) continue;
                if (c == '{') {
                    arm_depth += 1;
                    continue;
                }
                if (c == '}') {
                    if (arm_depth > 0) arm_depth -= 1;
                    continue;
                }
                if (c != ',' or arm_depth > 0) continue;
            }

            // We have an arm (either at comma or end)
            const arm = std.mem.trim(u8, arms_str[arm_start..ai], &std.ascii.whitespace);
            arm_start = ai + 1;

            if (arm.len == 0) continue;
            if (matched) continue; // Already matched, skip remaining arms

            // Parse arm: pattern => body
            const arrow_pos = std.mem.indexOf(u8, arm, "=>") orelse continue;
            const pattern = std.mem.trim(u8, arm[0..arrow_pos], &std.ascii.whitespace);
            const body = std.mem.trim(u8, arm[arrow_pos + 2 ..], &std.ascii.whitespace);

            // Strip braces from body if present
            const actual_body = if (body.len >= 2 and body[0] == '{' and body[body.len - 1] == '}')
                std.mem.trim(u8, body[1 .. body.len - 1], &std.ascii.whitespace)
            else
                body;

            // Check if pattern matches
            if (std.mem.eql(u8, pattern, "_")) {
                // Wildcard - always matches
                matched = true;
            } else if (std.mem.indexOf(u8, pattern, "..")) |range_sep| {
                // Range pattern: 1..10 or 1..<10
                const exclusive = range_sep + 2 < pattern.len and pattern[range_sep + 2] == '<';
                const range_end_start = if (exclusive) range_sep + 3 else range_sep + 2;
                const range_start_str = std.mem.trim(u8, pattern[0..range_sep], &std.ascii.whitespace);
                const range_end_str = std.mem.trim(u8, pattern[range_end_start..], &std.ascii.whitespace);
                const val_num = std.fmt.parseInt(i64, value_stripped, 10) catch continue;
                const range_start = std.fmt.parseInt(i64, range_start_str, 10) catch continue;
                const range_end = std.fmt.parseInt(i64, range_end_str, 10) catch continue;
                if (exclusive) {
                    matched = val_num >= range_start and val_num < range_end;
                } else {
                    matched = val_num >= range_start and val_num <= range_end;
                }
            } else if (pattern.len > 0 and (pattern[0] == '$' or pattern[0] == '"' or pattern[0] == '\'')) {
                // Variable or quoted string pattern - expand and compare
                const expanded_pat = expander.expand(pattern) catch pattern;
                defer if (expanded_pat.ptr != pattern.ptr) self.allocator.free(expanded_pat);
                const pat_stripped = if (expanded_pat.len >= 2 and
                    ((expanded_pat[0] == '"' and expanded_pat[expanded_pat.len - 1] == '"') or
                        (expanded_pat[0] == '\'' and expanded_pat[expanded_pat.len - 1] == '\'')))
                    expanded_pat[1 .. expanded_pat.len - 1]
                else
                    expanded_pat;
                matched = std.mem.eql(u8, value_stripped, pat_stripped);
            } else if (std.mem.indexOfAny(u8, pattern, "*?[") != null) {
                // Glob pattern
                matched = ControlFlowExecutor.globMatch(value_stripped, pattern);
            } else {
                // Literal comparison (strip quotes)
                const pat_unquoted = if (pattern.len >= 2 and
                    ((pattern[0] == '"' and pattern[pattern.len - 1] == '"') or
                        (pattern[0] == '\'' and pattern[pattern.len - 1] == '\'')))
                    pattern[1 .. pattern.len - 1]
                else
                    pattern;
                matched = std.mem.eql(u8, value_stripped, pat_unquoted);
            }

            if (matched and actual_body.len > 0) {
                // Execute the body via ControlFlowExecutor
                var match_body_buf: [64][]const u8 = undefined;
                var match_body_count: usize = 0;
                var body_iter = std.mem.splitScalar(u8, actual_body, ';');
                while (body_iter.next()) |cmd| {
                    const cmd_trimmed = std.mem.trim(u8, cmd, &std.ascii.whitespace);
                    if (cmd_trimmed.len == 0) continue;
                    if (match_body_count < match_body_buf.len) {
                        match_body_buf[match_body_count] = cmd_trimmed;
                        match_body_count += 1;
                    }
                }
                var cf_exec = ControlFlowExecutor.init(self);
                self.last_exit_code = cf_exec.executeBody(match_body_buf[0..match_body_count]);
            }
        }

        if (!matched) {
            self.last_exit_code = 0;
        }
    }

    pub fn expandCommandChain(self: *Shell, chain: *types.CommandChain) !void {
        try shell_mod.expandCommandChain(self, chain);
    }

    /// Expand variables/braces/globs in a single command (idempotent).
    /// Used by the executor to defer expansion to execution time so each
    /// segment of a chain sees the environment mutated by prior segments.
    pub fn expandCommand(self: *Shell, cmd: *types.ParsedCommand) !void {
        try shell_mod.expandCommand(self, cmd);
    }

    /// Add command to history (respects config.history.max_entries)
    fn addToHistory(self: *Shell, command: []const u8) !void {
        try History.add(
            self.allocator,
            self.history[0..self.history_max],
            &self.history_count,
            self.history_file_path,
            command,
        );
    }

    /// Load history from file (respects config.history.max_entries)
    fn loadHistory(self: *Shell) !void {
        try History.load(
            self.allocator,
            self.history[0..self.history_max],
            &self.history_count,
            self.history_file_path,
        );
    }

    /// Source one `~/.<name>` startup file, if it exists.
    ///
    /// Delegates to the `source` builtin rather than reading the file here.
    /// This used to execute the rc line by line, which meant every multi-line
    /// construct silently misbehaved at startup: a function definition ran its
    /// body immediately and left the shell with no function, and `if`, `for`,
    /// `while`, and `case` fared no better. The builtin already splits
    /// quote-aware and hands multi-line blocks to the control-flow parser, and
    /// there is no reason for the rc to be parsed by different rules than the
    /// file the user sources by hand.
    pub fn sourceDotFile(self: *Shell, name: []const u8) void {
        const home = std.c.getenv("HOME") orelse return;
        const home_str = std.mem.span(@as([*:0]const u8, @ptrCast(home)));

        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const rc_path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ home_str, name }) catch return;

        // Silently return when there is no such file: an absent one is the
        // default, not an error.
        std.Io.Dir.cwd().access(std.Options.debug_io, rc_path, .{}) catch return;

        // A single quote in the path would break out of the quoting below. No
        // real HOME contains one, and mis-executing the file is worse than
        // skipping it.
        if (std.mem.indexOfScalar(u8, rc_path, '\'') != null) return;

        var cmd_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
        const command = std.fmt.bufPrint(&cmd_buf, "source '{s}'", .{rc_path}) catch return;
        self.executeCommand(command) catch return;
    }

    /// Run the startup files for how this shell was invoked, in zsh's order.
    ///
    /// `~/.denenv` runs for every shell, which is the whole point of it: `$PATH`
    /// and environment variables set only in `~/.denrc` are invisible to
    /// `den -c`, to scripts, and to every tool that calls `$SHELL -c` -- which
    /// is why zsh puts them in `.zshenv` rather than `.zshrc`.
    ///
    /// Unlike zsh there is no second login file (`.zlogin`, which runs *after*
    /// the rc). One login file is enough to say "do this when I log in", and the
    /// two-file split is zsh history rather than something a user wants.
    pub fn sourceStartupFiles(self: *Shell, mode: StartupMode) void {
        self.sourceDotFile(".denenv");
        if (mode.login) self.sourceDotFile(".denprofile");
        if (mode.interactive) self.sourceDotFile(".denrc");
    }

    /// Kept so `sourceRcFile()` still means what it did: the interactive file.
    pub fn sourceRcFile(self: *Shell) !void {
        self.sourceDotFile(".denrc");
    }

    /// Load aliases from configuration
    /// Act on the `zstyle` settings den can act on.
    ///
    /// Almost every style configures zsh's own completion system, which den does
    /// not have, so they are stored and queryable but change nothing. Only one
    /// maps exactly onto something den has, and it is applied whenever a style is
    /// set so a `.denrc` line takes effect without a restart.
    ///
    /// Deliberately not mapped: `verbose` and `use-cache`, because the settings
    /// they would set are read by nothing; and `list-max`, because in zsh it is
    /// the point at which listing asks first, not a cap on what is offered, and
    /// treating it as a cap would invent a behaviour rather than honour one.
    pub fn applyZstyles(self: *Shell) void {
        const ctx = ":completion:::::";

        // zsh has no "case insensitive" style; the idiom is a matcher-list with a
        // case-folding spec, so look for one rather than inventing a style name.
        if (self.zstyles.get(ctx, "matcher-list")) |specs| {
            for (specs) |spec| {
                if (std.mem.indexOf(u8, spec, "{a-z}={A-Z}") != null or
                    std.mem.indexOf(u8, spec, "{a-zA-Z}={A-Za-z}") != null or
                    std.mem.indexOf(u8, spec, "{A-Z}={a-z}") != null)
                {
                    self.config.completion.case_sensitive = false;
                    shell_mod.setCompletionConfig(self.config.completion);
                    return;
                }
            }
        }
    }

    /// Define an `autoload`ed name from `$fpath`, on its first call.
    ///
    /// Lives here rather than in the executor so both the plain and the
    /// pipeline command paths can reach the same rule.
    pub fn resolveAutoload(self: *Shell, name: []const u8) autoload_builtin.Outcome {
        return autoload_builtin.resolve(self, name);
    }

    /// A widget made from a shell function by `zle -N`.
    pub const UserWidget = struct {
        name: []u8,
        func: []u8,
    };

    pub const ProcessSub = struct {
        fd: if (builtin.os.tag == .windows) void else std.posix.fd_t,
        pid: if (builtin.os.tag == .windows) void else std.posix.pid_t,
    };

    pub fn registerProcessSub(self: *Shell, ps: ProcessSub) !void {
        try self.process_subs.append(self.allocator, ps);
    }

    pub fn reapProcessSubsFrom(self: *Shell, mark: usize, nonblocking: bool) void {
        if (mark >= self.process_subs.items.len) return;
        if (comptime builtin.os.tag != .windows) {
            const flags: c_int = if (nonblocking) std.c.W.NOHANG else 0;
            for (self.process_subs.items[mark..]) |ps| {
                _ = std.c.close(ps.fd);
                var status: c_int = 0;
                while (true) {
                    const waited = std.c.waitpid(ps.pid, &status, flags);
                    if (waited < 0 and std.c._errno().* == @intFromEnum(std.posix.E.INTR)) continue;
                    break;
                }
            }
        }
        self.process_subs.shrinkRetainingCapacity(mark);
    }

    /// Index of the user widget called `name`, if there is one.
    pub fn findUserWidget(self: *Shell, name: []const u8) ?u16 {
        for (self.user_widgets.items, 0..) |w, i| {
            if (w.name.len > 0 and std.mem.eql(u8, w.name, name)) return @intCast(i);
        }
        return null;
    }

    /// Define a user widget, or point an existing one at a different function.
    pub fn addUserWidget(self: *Shell, name: []const u8, func: []const u8) !u16 {
        if (self.findUserWidget(name)) |i| {
            const slot = &self.user_widgets.items[i];
            self.allocator.free(slot.func);
            slot.func = try self.allocator.dupe(u8, func);
            return i;
        }
        if (self.user_widgets.items.len >= std.math.maxInt(u16)) return error.TooManyWidgets;
        try self.user_widgets.append(self.allocator, .{
            .name = try self.allocator.dupe(u8, name),
            .func = try self.allocator.dupe(u8, func),
        });
        return @intCast(self.user_widgets.items.len - 1);
    }

    /// Undefine a user widget. The slot stays, since a key may still be bound to
    /// its index; an empty name marks it gone.
    pub fn removeUserWidget(self: *Shell, name: []const u8) bool {
        const i = self.findUserWidget(name) orelse return false;
        const slot = &self.user_widgets.items[i];
        self.allocator.free(slot.name);
        slot.name = self.allocator.dupe(u8, "") catch return false;
        return true;
    }

    /// Run a user widget's function with the line exposed to it.
    ///
    /// The function sees `$BUFFER` and `$CURSOR`, and `$LBUFFER`/`$RBUFFER` as
    /// the halves either side of the cursor. Whichever of those it changes is
    /// what comes back: the halves win if they moved, since a widget that sets
    /// LBUFFER means the cursor to follow it.
    pub fn runUserWidget(self: *Shell, editor: *LineEditor, index: u16) !void {
        if (index >= self.user_widgets.items.len) return;
        if (self.in_user_widget) return; // no widget inside a widget
        const widget = self.user_widgets.items[index];
        if (widget.name.len == 0) return; // undefined by `zle -D`

        const line = editor.lineContents();
        const at = @min(editor.cursor, line.len);

        var cursor_text: [24]u8 = undefined;
        const cursor_str = std.fmt.bufPrint(&cursor_text, "{d}", .{at}) catch "0";
        try self.setVariableValue("BUFFER", line);
        try self.setVariableValue("CURSOR", cursor_str);
        try self.setVariableValue("LBUFFER", line[0..at]);
        try self.setVariableValue("RBUFFER", line[at..]);

        const before_buffer = try self.allocator.dupe(u8, line);
        defer self.allocator.free(before_buffer);
        const before_left = try self.allocator.dupe(u8, line[0..at]);
        defer self.allocator.free(before_left);

        self.in_user_widget = true;
        try editor.pauseForWidget();
        const status = self.function_manager.executeFunction(self, widget.func, &.{}) catch |err| blk: {
            if (err == error.FunctionNotFound) {
                try IO.eprint("den: zle: {s}: no such function\n", .{widget.func});
            } else {
                try IO.eprint("den: zle: {s}: {s}\n", .{ widget.name, @errorName(err) });
            }
            break :blk @as(i32, 1);
        };
        _ = status;
        self.in_user_widget = false;

        // Take back whatever the function left.
        const new_left = self.getVariableValue("LBUFFER") orelse "";
        const new_right = self.getVariableValue("RBUFFER") orelse "";
        const new_buffer = self.getVariableValue("BUFFER") orelse "";

        if (!std.mem.eql(u8, new_left, before_left) or
            !std.mem.eql(u8, new_buffer, before_buffer))
        {
            if (!std.mem.eql(u8, new_left, before_left)) {
                // The halves moved, so they define both line and cursor.
                const joined = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ new_left, new_right });
                defer self.allocator.free(joined);
                editor.setLineContents(joined, new_left.len);
            } else {
                var cursor_at = new_buffer.len;
                if (self.getVariableValue("CURSOR")) |c| {
                    cursor_at = std.fmt.parseInt(usize, std.mem.trim(u8, c, " \t"), 10) catch new_buffer.len;
                }
                editor.setLineContents(new_buffer, cursor_at);
            }
        } else if (self.getVariableValue("CURSOR")) |c| {
            const moved = std.fmt.parseInt(usize, std.mem.trim(u8, c, " \t"), 10) catch at;
            editor.cursor = @min(moved, editor.length);
        }

        try editor.resumeAfterWidget();
    }

    /// Whether `name` is a shell-level builtin -- one implemented on the Shell
    /// rather than in the executor.
    ///
    /// The executor needs this to recognise such a name as a builtin at all.
    /// Asking the Shell rather than keeping a second copy of the list is what
    /// stops the two drifting: setopt, unsetopt, ai, wasm, shopt, enable,
    /// complete, compgen, mapfile, readarray, readonly and caller were all
    /// absent from the executor's own copy, so each failed with "command not
    /// found" anywhere the executor ran the command.
    pub fn isShellBuiltinName(name: []const u8) bool {
        return shell_mod.isShellBuiltin(name);
    }

    /// Run a shell-level builtin (bindkey, setopt, ...) on behalf of the
    /// executor, or return null if `cmd` is not one.
    ///
    /// The explicit error set is load-bearing. The executor calls this, and a
    /// shell builtin such as `eval` calls back into the executor, so inferring
    /// the error set here would close a dependency loop.
    pub fn dispatchShellBuiltin(self: *Shell, cmd: *types.ParsedCommand) anyerror!?i32 {
        if (!shell_mod.isShellBuiltin(cmd.name)) return null;
        if (try shell_mod.dispatchBuiltin(self, cmd) != .handled) return null;
        return self.last_exit_code;
    }

    /// Apply `config.keybindings` to the keymaps.
    ///
    /// Mirrors loadAliasesFromConfig: called once from init and again on hot
    /// reload. A bad entry warns and is skipped, because a typo in one binding
    /// must not cost the user their shell. Strings are duplicated since
    /// `self.config` is replaced wholesale on reload.
    pub fn loadKeybindingsFromConfig(self: *Shell) !void {
        self.keymaps.current = switch (self.config.keybindings.mode) {
            .emacs => .emacs,
            .vi => .viins,
        };

        const entries = self.config.keybindings.custom orelse return;
        for (entries) |entry| {
            const seq = bindkey_spec.parseKeySpec(entry.key) catch |err| {
                try IO.eprint("den: config: keybindings.custom: {s}: {s}\n", .{
                    entry.key,
                    bindkey_spec.errorMessage(err),
                });
                continue;
            };
            const id = self.keymaps.resolve(entry.keymap) orelse {
                try IO.eprint("den: config: keybindings.custom: no such keymap: {s}\n", .{entry.keymap});
                continue;
            };

            if (entry.string) {
                const body = bindkey_spec.parseString(self.allocator, entry.action) catch {
                    try IO.eprint("den: config: keybindings.custom: bad string: {s}\n", .{entry.action});
                    continue;
                };
                const index = self.keymaps.addString(self.allocator, body) catch {
                    self.allocator.free(body);
                    continue;
                };
                try self.keymaps.get(id).bind(self.allocator, seq.slice(), .push_input, index);
                continue;
            }

            const widget = keymap.resolveWidget(entry.action);
            if (widget == .unknown or widget == .user_widget or widget == .push_input) {
                try IO.eprint("den: config: keybindings.custom: no such widget: {s}\n", .{entry.action});
                continue;
            }
            try self.keymaps.get(id).bind(self.allocator, seq.slice(), widget, 0);
        }
    }

    pub fn loadAliasesFromConfig(self: *Shell) !void {
        // Check if aliases are enabled in config
        if (!self.config.aliases.enabled) return;

        // Load custom aliases from config (freeing any overwritten entry first)
        if (self.config.aliases.custom) |custom_aliases| {
            for (custom_aliases) |alias_entry| {
                const name_copy = try self.allocator.dupe(u8, alias_entry.name);
                errdefer self.allocator.free(name_copy);
                const cmd_copy = try self.allocator.dupe(u8, alias_entry.command);
                errdefer self.allocator.free(cmd_copy);
                if (self.aliases.fetchRemove(alias_entry.name)) |old| {
                    self.allocator.free(old.key);
                    self.allocator.free(old.value);
                }
                try self.aliases.put(name_copy, cmd_copy);
            }
        }

        // Load suffix aliases from config (zsh-style: extension -> command)
        if (self.config.aliases.suffix) |suffix_aliases| {
            for (suffix_aliases) |suffix_entry| {
                const ext_copy = try self.allocator.dupe(u8, suffix_entry.extension);
                errdefer self.allocator.free(ext_copy);
                const cmd_copy = try self.allocator.dupe(u8, suffix_entry.command);
                errdefer self.allocator.free(cmd_copy);
                if (self.suffix_aliases.fetchRemove(suffix_entry.extension)) |old| {
                    self.allocator.free(old.key);
                    self.allocator.free(old.value);
                }
                try self.suffix_aliases.put(ext_copy, cmd_copy);
            }
        }
    }

    /// Check if config file has changed and reload if needed (hot-reload)
    pub fn checkConfigHotReload(self: *Shell) void {
        // Only check if hot-reload is enabled in config
        if (!self.config.hot_reload) return;

        // Only check if we have a config file to watch
        if (self.config_source.source_type == .default) return;
        const watch_path = self.config_source.path orelse return;

        // Get current mtime
        const current_mtime = getConfigMtime(watch_path);
        if (current_mtime == 0) return; // File doesn't exist or error

        // Check if file has changed
        if (current_mtime != self.config_last_mtime) {
            // Reload from the exact watched path (works for both ~/.config/den.jsonc and --config)
            const reload_arg: ?[]const u8 = if (self.config_source.source_type == .custom_path) watch_path else null;
            const result = config_loader.loadConfigWithPathAndSource(self.allocator, reload_arg) catch return;

            // Free previous source path & parsed arena before adopting the new ones
            self.config_source.deinit(self.allocator);
            if (self.config_arena) |old_arena| {
                old_arena.deinit();
                self.allocator.destroy(old_arena);
            }

            // Update config
            self.config = result.config;
            self.config_source = result.source;
            self.config_arena = result.arena;
            self.config_last_mtime = current_mtime;

            // Reload aliases
            self.loadAliasesFromConfig() catch {};

            // Re-apply config keybindings. This is additive: bindings made
            // interactively or from ~/.denrc survive, so a binding removed from
            // the config file stays until `bindkey -r` or a restart -- the same
            // way aliases already behave.
            self.loadKeybindingsFromConfig() catch {};

            // Notify user (only in interactive mode)
            if (self.is_interactive) {
                IO.print("\n[Config reloaded]\n", .{}) catch {};
            }
        }
    }

    /// Tidy the history file on exit.
    ///
    /// Commands are appended as they run, so there is nothing to flush here —
    /// this only compacts the file once it has grown well past what the shell
    /// keeps in memory, and it compacts from the file's own contents so a
    /// long-lived shell can't roll back what other shells appended.
    fn saveHistory(self: *Shell) !void {
        if (!History.needsCompaction(self.history_file_path, self.history_max)) return;
        try History.compactFile(self.allocator, self.history_file_path, self.history_max);
    }

    /// Append a single command to history file (incremental append)
    fn appendToHistoryFile(self: *Shell, command: []const u8) !void {
        try History.appendToFile(self.history_file_path, command);
    }

    /// Expand aliases in command chain with circular reference detection
    pub fn expandAliases(self: *Shell, chain: *types.CommandChain) !void {
        try shell_mod.expandAliases(self, chain);
    }

    /// Resolve nameref: follow nameref chain to get the actual variable name
    /// Returns the final variable name after following any nameref references
    /// Max depth of 10 to prevent infinite loops
    pub fn resolveNameref(self: *Shell, name: []const u8) []const u8 {
        return shell_mod.resolveNameref(self, name);
    }

    pub fn getVariableValue(self: *Shell, name: []const u8) ?[]const u8 {
        return shell_mod.getVariableValue(self, name);
    }

    pub fn setVariableValue(self: *Shell, name: []const u8, value: []const u8) !void {
        try shell_mod.setVariableValue(self, name, value);
    }

    /// Builtin: trap - handle signals and special events
    fn builtinTrap(self: *Shell, cmd: *types.ParsedCommand) !void {
        if (cmd.args.len == 0) {
            try IO.print("den: trap: full signal handling not yet implemented\n", .{});
            self.last_exit_code = 0;
            return;
        }

        // Stub - full implementation would register signal handlers
        try IO.print("den: trap: registering handler for signals (stub)\n", .{});
        self.last_exit_code = 0;
    }
};

/// Tab completion function for line editor
/// Callback to refresh the prompt (e.g., when Cmd+K clears screen)
/// Uses the shell's full prompt renderer for consistent display
fn userWidgetCallback(editor: *LineEditor, index: u16) anyerror!void {
    const shell_ptr: *Shell = @ptrCast(@alignCast(editor.user_data orelse return));
    try shell_ptr.runUserWidget(editor, index);
}

fn refreshPromptCallback(editor: *LineEditor) !void {
    const shell_ptr: *Shell = @ptrCast(@alignCast(editor.user_data orelse return));

    // Use the shell's full prompt renderer
    const new_prompt = try shell_ptr.getPromptString();

    // Free the old prompt and set the new one
    editor.allocator.free(editor.prompt);
    editor.prompt = new_prompt;
}

test "shell initialization" {
    const allocator = std.testing.allocator;
    var sh = try Shell.init(allocator);
    defer sh.deinit();

    try std.testing.expect(!sh.running);
}

test "scalar `path` assignment is an ordinary variable and never clobbers PATH" {
    // Regression guard. zsh ties the array parameter `$path` to `$PATH` via a
    // built-in `typeset -T PATH path`, so a bare `path=/foo` silently nukes PATH
    // and breaks every external command lookup. den intentionally has NO such
    // tie: a scalar `path` is just an ordinary variable. (PATH-clobbering seen
    // through tooling that shells out via /bin/zsh comes from zsh, not den.)
    const allocator = std.testing.allocator;
    var sh = try Shell.initNoConfig(allocator);
    defer sh.deinit();

    const before = try allocator.dupe(u8, sh.environment.get("PATH") orelse "");
    defer allocator.free(before);

    try sh.executeCommand("path=/qqq");

    // PATH is untouched; `path` is its own variable.
    try std.testing.expectEqualStrings(before, sh.environment.get("PATH") orelse "");
    try std.testing.expectEqualStrings("/qqq", sh.environment.get("path") orelse "");
}
