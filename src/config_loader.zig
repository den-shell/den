const std = @import("std");
const builtin = @import("builtin");
const types = @import("types/mod.zig");
const IO = @import("utils/io.zig").IO;
const DenConfig = types.DenConfig;
const bindkey_spec = @import("compat/bindkey.zig");

/// Keymap names `keybindings.custom[].keymap` accepts, matching `bindkey -M`.
fn isKnownKeymapName(name: []const u8) bool {
    const known = [_][]const u8{ "main", "emacs", "viins", "vicmd", "vireplace", "isearch" };
    for (known) |k| {
        if (std.mem.eql(u8, name, k)) return true;
    }
    return false;
}

/// Cross-platform file read helper
fn readFileChunk(file: std.Io.File, buf: []u8) !usize {
    if (builtin.os.tag == .windows) {
        var bytes_read: u32 = 0;
        const success = @import("windows_compat").ReadFile(file.handle, buf.ptr, @intCast(buf.len), &bytes_read, null);
        if (success == 0) return error.ReadFailed;
        return bytes_read;
    } else {
        return std.posix.read(file.handle, buf);
    }
}

fn getenv(key: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(key) orelse return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(value)));
}

/// Configuration source information
pub const ConfigSource = struct {
    path: ?[]const u8,
    source_type: SourceType,
    owned_path: bool = false,

    pub const SourceType = enum {
        default,
        den_jsonc,
        package_jsonc,
        custom_path,
    };

    pub fn deinit(self: *ConfigSource, allocator: std.mem.Allocator) void {
        if (self.owned_path) {
            if (self.path) |p| allocator.free(p);
        }
        self.path = null;
        self.owned_path = false;
    }
};

/// Result of loading config with source tracking and arena ownership
pub const ConfigLoadResult = struct {
    config: DenConfig,
    source: ConfigSource,
    arena: ?*std.heap.ArenaAllocator = null,

    pub fn deinit(self: *ConfigLoadResult, allocator: std.mem.Allocator) void {
        self.source.deinit(allocator);
        if (self.arena) |arena| {
            arena.deinit();
            allocator.destroy(arena);
            self.arena = null;
        }
    }
};

/// Load Den shell configuration from user config locations (returns defaults if none found).
/// Note: callers that need deterministic cleanup across reloads should use
/// `loadConfigWithPathAndSource` and call `result.deinit(allocator)`.
pub fn loadConfig(allocator: std.mem.Allocator) !DenConfig {
    return loadConfigWithPath(allocator, null);
}

/// Load configuration and return source information
pub fn loadConfigWithSource(allocator: std.mem.Allocator) !ConfigLoadResult {
    return loadConfigWithPathAndSource(allocator, null);
}

/// Load Den shell configuration from a custom path
/// If custom_path is provided, it takes priority over default search paths
pub fn loadConfigWithPath(allocator: std.mem.Allocator, custom_path: ?[]const u8) !DenConfig {
    const result = try loadConfigWithPathAndSourceInternal(allocator, std.heap.page_allocator, custom_path);
    var src = result.source;
    src.deinit(allocator);
    return result.config;
}

/// Load configuration with source tracking and owned arena.
///
/// SECURITY: Never auto-loads project-local `./den.jsonc` or `./package.jsonc`
/// from the current working directory. Starting Den inside an untrusted repo
/// must not override aliases, PATH/environment, keybindings, or AI endpoints.
/// Explicit `--config <path>` loads any user-specified file directly.
pub fn loadConfigWithPathAndSource(allocator: std.mem.Allocator, custom_path: ?[]const u8) !ConfigLoadResult {
    return loadConfigWithPathAndSourceInternal(allocator, allocator, custom_path);
}

fn loadConfigWithPathAndSourceInternal(
    allocator: std.mem.Allocator,
    arena_backing: std.mem.Allocator,
    custom_path: ?[]const u8,
) !ConfigLoadResult {
    if (custom_path) |path| {
        const loaded = try loadFromFile(allocator, arena_backing, path);
        errdefer {
            loaded.arena.deinit();
            arena_backing.destroy(loaded.arena);
        }
        const path_copy = try allocator.dupe(u8, path);
        return .{
            .config = loaded.config,
            .source = .{ .path = path_copy, .source_type = .custom_path, .owned_path = true },
            .arena = loaded.arena,
        };
    }

    // Trusted user config search order:
    // 1. $XDG_CONFIG_HOME/den/den.jsonc
    // 2. $XDG_CONFIG_HOME/den.jsonc
    // 3. ~/.config/den/den.jsonc
    // 4. ~/.config/den.jsonc
    // 5. ~/package.jsonc (with "den" key)
    if (getenv("XDG_CONFIG_HOME")) |xdg| {
        if (xdg.len > 0) {
            const xdg_suffixes = [_][]const u8{ "/den/den.jsonc", "/den.jsonc" };
            for (xdg_suffixes) |suffix| {
                const candidate = std.fmt.allocPrint(allocator, "{s}{s}", .{ xdg, suffix }) catch null;
                if (candidate) |path| {
                    if (tryLoadFromPath(DenConfig, allocator, arena_backing, path)) |loaded| {
                        return .{
                            .config = loaded.config,
                            .source = .{ .path = path, .source_type = .den_jsonc, .owned_path = true },
                            .arena = loaded.arena,
                        };
                    }
                    allocator.free(path);
                }
            }
        }
    }

    if (getenv("HOME")) |home| {
        const home_suffixes = [_][]const u8{ "/.config/den/den.jsonc", "/.config/den.jsonc" };
        for (home_suffixes) |suffix| {
            const candidate = std.fmt.allocPrint(allocator, "{s}{s}", .{ home, suffix }) catch null;
            if (candidate) |path| {
                if (tryLoadFromPath(DenConfig, allocator, arena_backing, path)) |loaded| {
                    return .{
                        .config = loaded.config,
                        .source = .{ .path = path, .source_type = .den_jsonc, .owned_path = true },
                        .arena = loaded.arena,
                    };
                }
                allocator.free(path);
            }
        }

        // Try ~/package.jsonc with "den" key
        const home_package_path = std.fmt.allocPrint(allocator, "{s}/package.jsonc", .{home}) catch null;
        if (home_package_path) |path| {
            if (tryLoadDenFromPackageJson(allocator, arena_backing, path)) |loaded| {
                return .{
                    .config = loaded.config,
                    .source = .{ .path = path, .source_type = .package_jsonc, .owned_path = true },
                    .arena = loaded.arena,
                };
            }
            allocator.free(path);
        }
    }

    // Return defaults
    return .{
        .config = DenConfig{},
        .source = .{ .path = null, .source_type = .default },
        .arena = null,
    };
}

fn LoadedConfig(comptime T: type) type {
    return struct {
        config: T,
        arena: *std.heap.ArenaAllocator,
    };
}

/// Load config from a specific file path, returning both the parsed config and
/// the owning arena so callers can reclaim all strings on hot-reload or exit.
fn loadFromFile(allocator: std.mem.Allocator, arena_backing: std.mem.Allocator, path: []const u8) !LoadedConfig(DenConfig) {
    const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, path, .{}) catch |err| {
        IO.eprint("den: failed to open config file '{s}': {any}\n", .{ path, err }) catch {};
        return error.ConfigFileNotFound;
    };
    defer file.close(std.Options.debug_io);

    // Read file content
    var content = std.ArrayList(u8).empty;
    defer content.deinit(allocator);

    var buf: [4096]u8 = undefined;
    while (true) {
        const n = readFileChunk(file, &buf) catch break;
        if (n == 0) break;
        try content.appendSlice(allocator, buf[0..n]);
    }

    const json = try removeJsoncComments(allocator, content.items);
    defer allocator.free(json);

    const arena = try arena_backing.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(arena_backing);
    errdefer {
        arena.deinit();
        arena_backing.destroy(arena);
    }

    const parsed = std.json.parseFromSliceLeaky(DenConfig, arena.allocator(), json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| {
        IO.eprint("den: failed to parse config file '{s}': {any}\n", .{ path, err }) catch {};
        return error.ConfigParseError;
    };

    return .{ .config = parsed, .arena = arena };
}

/// Try to load config from a path, return null on failure.
fn tryLoadFromPath(comptime T: type, allocator: std.mem.Allocator, arena_backing: std.mem.Allocator, path: []const u8) ?LoadedConfig(T) {
    const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, path, .{}) catch return null;
    defer file.close(std.Options.debug_io);

    var content = std.ArrayList(u8).empty;
    defer content.deinit(allocator);

    var buf: [4096]u8 = undefined;
    while (true) {
        const n = readFileChunk(file, &buf) catch break;
        if (n == 0) break;
        content.appendSlice(allocator, buf[0..n]) catch return null;
    }

    const json = removeJsoncComments(allocator, content.items) catch return null;
    defer allocator.free(json);

    const arena = arena_backing.create(std.heap.ArenaAllocator) catch return null;
    arena.* = std.heap.ArenaAllocator.init(arena_backing);
    errdefer {
        arena.deinit();
        arena_backing.destroy(arena);
    }

    const parsed = std.json.parseFromSliceLeaky(T, arena.allocator(), json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch {
        arena.deinit();
        arena_backing.destroy(arena);
        return null;
    };

    return .{ .config = parsed, .arena = arena };
}

/// Package.jsonc structure with optional "den" key
const PackageJsonWithDen = struct {
    den: ?DenConfig = null,
};

/// Try to load Den config from package.jsonc "den" key.
fn tryLoadDenFromPackageJson(allocator: std.mem.Allocator, arena_backing: std.mem.Allocator, path: []const u8) ?LoadedConfig(DenConfig) {
    const loaded = tryLoadFromPath(PackageJsonWithDen, allocator, arena_backing, path) orelse return null;
    if (loaded.config.den) |den_cfg| {
        return .{ .config = den_cfg, .arena = loaded.arena };
    }
    loaded.arena.deinit();
    arena_backing.destroy(loaded.arena);
    return null;
}

/// Remove JSONC comments (// and /* */) and trailing commas in two clean passes
/// so trailing commas followed by comments (`true, // note\n}`) and
/// unterminated block comments are handled accurately.
fn removeJsoncComments(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    // Pass 1: strip // and /* */ comments while preserving string literals.
    var no_comments = std.ArrayList(u8).empty;
    defer no_comments.deinit(allocator);

    var i: usize = 0;
    var in_string = false;
    var escape_next = false;

    while (i < input.len) {
        const c = input[i];

        if (escape_next) {
            try no_comments.append(allocator, c);
            escape_next = false;
            i += 1;
            continue;
        }

        if (c == '\\' and in_string) {
            try no_comments.append(allocator, c);
            escape_next = true;
            i += 1;
            continue;
        }

        if (c == '"') {
            in_string = !in_string;
            try no_comments.append(allocator, c);
            i += 1;
            continue;
        }

        if (in_string) {
            try no_comments.append(allocator, c);
            i += 1;
            continue;
        }

        if (c == '/' and i + 1 < input.len and input[i + 1] == '/') {
            while (i < input.len and input[i] != '\n') : (i += 1) {}
            continue;
        }

        if (c == '/' and i + 1 < input.len and input[i + 1] == '*') {
            i += 2;
            var closed = false;
            while (i + 1 < input.len) {
                if (input[i] == '*' and input[i + 1] == '/') {
                    i += 2;
                    closed = true;
                    break;
                }
                i += 1;
            }
            // Unterminated block comment consumes through EOF cleanly.
            if (!closed) i = input.len;
            continue;
        }

        try no_comments.append(allocator, c);
        i += 1;
    }

    // Pass 2: strip trailing commas before '}' or ']' outside strings.
    const clean = no_comments.items;
    var output = std.ArrayList(u8).empty;
    errdefer output.deinit(allocator);

    i = 0;
    in_string = false;
    escape_next = false;

    while (i < clean.len) : (i += 1) {
        const c = clean[i];
        if (escape_next) {
            try output.append(allocator, c);
            escape_next = false;
            continue;
        }
        if (c == '\\' and in_string) {
            try output.append(allocator, c);
            escape_next = true;
            continue;
        }
        if (c == '"') {
            in_string = !in_string;
            try output.append(allocator, c);
            continue;
        }
        if (!in_string and c == ',') {
            var j = i + 1;
            while (j < clean.len and (clean[j] == ' ' or clean[j] == '\t' or clean[j] == '\n' or clean[j] == '\r')) : (j += 1) {}
            if (j < clean.len and (clean[j] == '}' or clean[j] == ']')) {
                continue;
            }
        }
        try output.append(allocator, c);
    }

    return try output.toOwnedSlice(allocator);
}

/// Try to load config, return null on error (no error output)
pub fn tryLoadConfig(allocator: std.mem.Allocator) ?DenConfig {
    return loadConfig(allocator) catch null;
}

/// Try to load config from custom path, return null on error (no error output)
pub fn tryLoadConfigWithPath(allocator: std.mem.Allocator, custom_path: ?[]const u8) ?DenConfig {
    return loadConfigWithPath(allocator, custom_path) catch null;
}

/// Configuration validation error
pub const ConfigError = struct {
    field: []const u8,
    message: []const u8,
    severity: Severity,

    pub const Severity = enum {
        warning,
        err,
    };
};

/// ANSI color codes for terminal output
const TermColors = struct {
    const reset = "\x1b[0m";
    const bold = "\x1b[1m";
    const red = "\x1b[31m";
    const yellow = "\x1b[33m";
    const cyan = "\x1b[36m";
    const dim = "\x1b[2m";
};

/// Validation result with errors and warnings
pub const ValidationResult = struct {
    valid: bool,
    errors: []ConfigError,
    warnings: []ConfigError,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ValidationResult) void {
        self.allocator.free(self.errors);
        self.allocator.free(self.warnings);
    }

    /// Format validation result without colors (for plain output)
    pub fn format(self: *const ValidationResult, writer: anytype) !void {
        for (self.errors) |err| {
            try writer.print("den: config: error: {s}: {s}\n", .{ err.field, err.message });
        }
        for (self.warnings) |warn| {
            try writer.print("den: config: warning: {s}: {s}\n", .{ warn.field, warn.message });
        }
    }

    /// Format validation result with ANSI colors
    pub fn formatColored(self: *const ValidationResult, writer: anytype) !void {
        for (self.errors) |err| {
            try writer.print("{s}den: config:{s} {s}{s}error:{s} {s}{s}{s}: {s}\n", .{
                TermColors.cyan,
                TermColors.reset,
                TermColors.bold,
                TermColors.red,
                TermColors.reset,
                TermColors.bold,
                err.field,
                TermColors.reset,
                err.message,
            });
        }
        for (self.warnings) |warn| {
            try writer.print("{s}den: config:{s} {s}{s}warning:{s} {s}{s}{s}: {s}\n", .{
                TermColors.cyan,
                TermColors.reset,
                TermColors.bold,
                TermColors.yellow,
                TermColors.reset,
                TermColors.dim,
                warn.field,
                TermColors.reset,
                warn.message,
            });
        }
    }

    /// Print to stderr with color auto-detection
    pub fn printToStderr(self: *const ValidationResult) void {
        const stderr_file = if (builtin.os.tag == .windows)
            std.Io.File{ .handle = @import("windows_compat").GetStdHandle(@import("windows_compat").STD_ERROR_HANDLE) orelse return, .flags = .{ .nonblocking = false } }
        else
            std.Io.File{ .handle = std.posix.STDERR_FILENO, .flags = .{ .nonblocking = false } };
        // Check if stderr is a TTY for color support
        const use_color = stderr_file.isTty(std.Options.debug_io) catch false;
        const stderr = stderr_file.writer(std.Options.debug_io);
        if (use_color) {
            self.formatColored(stderr) catch {};
        } else {
            self.format(stderr) catch {};
        }
    }

    /// Returns true if there are any issues (errors or warnings)
    pub fn hasIssues(self: *const ValidationResult) bool {
        return self.errors.len > 0 or self.warnings.len > 0;
    }
};

/// Validate configuration and return detailed error messages
pub fn validateConfig(allocator: std.mem.Allocator, config: DenConfig) !ValidationResult {
    var errors = std.ArrayList(ConfigError).empty;
    errdefer errors.deinit(allocator);

    var warnings = std.ArrayList(ConfigError).empty;
    errdefer warnings.deinit(allocator);

    // ========================================
    // History validation
    // ========================================
    if (config.history.max_entries < 100) {
        try warnings.append(allocator, ConfigError{
            .field = "history.max_entries",
            .message = "Very small history size (<100) may limit usability",
            .severity = .warning,
        });
    }
    if (config.history.max_entries > 1000000) {
        try warnings.append(allocator, ConfigError{
            .field = "history.max_entries",
            .message = "Very large history size (>1M) may cause performance issues",
            .severity = .warning,
        });
    }

    // Validate history file path
    if (config.history.file.len == 0) {
        try errors.append(allocator, ConfigError{
            .field = "history.file",
            .message = "History file path cannot be empty",
            .severity = .err,
        });
    }

    // ========================================
    // Completion validation
    // ========================================
    if (config.completion.max_suggestions == 0) {
        try errors.append(allocator, ConfigError{
            .field = "completion.max_suggestions",
            .message = "Must be at least 1",
            .severity = .err,
        });
    }
    if (config.completion.max_suggestions > 100) {
        try warnings.append(allocator, ConfigError{
            .field = "completion.max_suggestions",
            .message = "Very large value (>100) may cause display issues",
            .severity = .warning,
        });
    }

    // Validate completion cache settings
    if (config.completion.cache.enabled and config.completion.cache.max_entries == 0) {
        try errors.append(allocator, ConfigError{
            .field = "completion.cache.max_entries",
            .message = "Cache is enabled but max_entries is 0",
            .severity = .err,
        });
    }

    // Validate cache TTL
    if (config.completion.cache.enabled and config.completion.cache.ttl == 0) {
        try warnings.append(allocator, ConfigError{
            .field = "completion.cache.ttl",
            .message = "Cache TTL is 0, cache entries will expire immediately",
            .severity = .warning,
        });
    }

    // ========================================
    // Theme validation - all colors
    // ========================================
    if (!isValidColor(config.theme.colors.primary)) {
        try warnings.append(allocator, ConfigError{
            .field = "theme.colors.primary",
            .message = "Invalid color format (expected #RRGGBB or named color)",
            .severity = .warning,
        });
    }
    if (!isValidColor(config.theme.colors.secondary)) {
        try warnings.append(allocator, ConfigError{
            .field = "theme.colors.secondary",
            .message = "Invalid color format (expected #RRGGBB or named color)",
            .severity = .warning,
        });
    }
    if (!isValidColor(config.theme.colors.success)) {
        try warnings.append(allocator, ConfigError{
            .field = "theme.colors.success",
            .message = "Invalid color format (expected #RRGGBB or named color)",
            .severity = .warning,
        });
    }
    if (!isValidColor(config.theme.colors.warning)) {
        try warnings.append(allocator, ConfigError{
            .field = "theme.colors.warning",
            .message = "Invalid color format (expected #RRGGBB or named color)",
            .severity = .warning,
        });
    }
    if (!isValidColor(config.theme.colors.err)) {
        try warnings.append(allocator, ConfigError{
            .field = "theme.colors.error",
            .message = "Invalid color format (expected #RRGGBB or named color)",
            .severity = .warning,
        });
    }
    if (!isValidColor(config.theme.colors.info)) {
        try warnings.append(allocator, ConfigError{
            .field = "theme.colors.info",
            .message = "Invalid color format (expected #RRGGBB or named color)",
            .severity = .warning,
        });
    }

    // Validate theme name
    if (config.theme.name.len == 0) {
        try warnings.append(allocator, ConfigError{
            .field = "theme.name",
            .message = "Theme name is empty, using default",
            .severity = .warning,
        });
    }

    // Validate prompt symbols
    if (config.theme.symbols.prompt.len == 0) {
        try warnings.append(allocator, ConfigError{
            .field = "theme.symbols.prompt",
            .message = "Prompt symbol is empty, may cause display issues",
            .severity = .warning,
        });
    }

    // ========================================
    // Prompt validation
    // ========================================
    if (config.prompt.format.len == 0) {
        try errors.append(allocator, ConfigError{
            .field = "prompt.format",
            .message = "Prompt format cannot be empty",
            .severity = .err,
        });
    }

    // Validate right_prompt if set
    if (config.prompt.right_prompt) |right| {
        if (right.len == 0) {
            try warnings.append(allocator, ConfigError{
                .field = "prompt.right_prompt",
                .message = "Right prompt is set but empty",
                .severity = .warning,
            });
        }
    }

    // ========================================
    // Expansion cache limits validation
    // ========================================
    if (config.expansion.cache_limits.glob > 10000) {
        try warnings.append(allocator, ConfigError{
            .field = "expansion.cache_limits.glob",
            .message = "Very large glob cache (>10000) may use excessive memory",
            .severity = .warning,
        });
    }
    if (config.expansion.cache_limits.variable > 10000) {
        try warnings.append(allocator, ConfigError{
            .field = "expansion.cache_limits.variable",
            .message = "Very large variable cache (>10000) may use excessive memory",
            .severity = .warning,
        });
    }
    if (config.expansion.cache_limits.exec > 10000) {
        try warnings.append(allocator, ConfigError{
            .field = "expansion.cache_limits.exec",
            .message = "Very large exec cache (>10000) may use excessive memory",
            .severity = .warning,
        });
    }

    // ========================================
    // Aliases validation
    // ========================================
    if (config.aliases.custom) |custom_aliases| {
        for (custom_aliases, 0..) |alias, i| {
            // Validate alias name
            if (alias.name.len == 0) {
                try errors.append(allocator, ConfigError{
                    .field = if (i < 10) blk: {
                        const fields = [_][]const u8{
                            "aliases.custom[0].name",
                            "aliases.custom[1].name",
                            "aliases.custom[2].name",
                            "aliases.custom[3].name",
                            "aliases.custom[4].name",
                            "aliases.custom[5].name",
                            "aliases.custom[6].name",
                            "aliases.custom[7].name",
                            "aliases.custom[8].name",
                            "aliases.custom[9].name",
                        };
                        break :blk fields[i];
                    } else "aliases.custom[N].name",
                    .message = "Alias name cannot be empty",
                    .severity = .err,
                });
            }
            // Validate alias command
            if (alias.command.len == 0) {
                try errors.append(allocator, ConfigError{
                    .field = if (i < 10) blk: {
                        const fields = [_][]const u8{
                            "aliases.custom[0].command",
                            "aliases.custom[1].command",
                            "aliases.custom[2].command",
                            "aliases.custom[3].command",
                            "aliases.custom[4].command",
                            "aliases.custom[5].command",
                            "aliases.custom[6].command",
                            "aliases.custom[7].command",
                            "aliases.custom[8].command",
                            "aliases.custom[9].command",
                        };
                        break :blk fields[i];
                    } else "aliases.custom[N].command",
                    .message = "Alias command cannot be empty",
                    .severity = .err,
                });
            }
            // Warn about potentially dangerous alias names
            const dangerous_names = [_][]const u8{ "cd", "exit", "source", ".", "exec", "eval" };
            for (dangerous_names) |dangerous| {
                if (std.mem.eql(u8, alias.name, dangerous)) {
                    try warnings.append(allocator, ConfigError{
                        .field = if (i < 10) blk: {
                            const fields = [_][]const u8{
                                "aliases.custom[0].name",
                                "aliases.custom[1].name",
                                "aliases.custom[2].name",
                                "aliases.custom[3].name",
                                "aliases.custom[4].name",
                                "aliases.custom[5].name",
                                "aliases.custom[6].name",
                                "aliases.custom[7].name",
                                "aliases.custom[8].name",
                                "aliases.custom[9].name",
                            };
                            break :blk fields[i];
                        } else "aliases.custom[N].name",
                        .message = "Aliasing shell builtins may cause unexpected behavior",
                        .severity = .warning,
                    });
                    break;
                }
            }
        }
    }

    // Validate suffix aliases
    if (config.aliases.suffix) |suffix_aliases| {
        for (suffix_aliases, 0..) |alias, i| {
            if (alias.extension.len == 0) {
                try errors.append(allocator, ConfigError{
                    .field = if (i < 10) blk: {
                        const fields = [_][]const u8{
                            "aliases.suffix[0].extension",
                            "aliases.suffix[1].extension",
                            "aliases.suffix[2].extension",
                            "aliases.suffix[3].extension",
                            "aliases.suffix[4].extension",
                            "aliases.suffix[5].extension",
                            "aliases.suffix[6].extension",
                            "aliases.suffix[7].extension",
                            "aliases.suffix[8].extension",
                            "aliases.suffix[9].extension",
                        };
                        break :blk fields[i];
                    } else "aliases.suffix[N].extension",
                    .message = "Suffix alias extension cannot be empty",
                    .severity = .err,
                });
            }
            if (alias.command.len == 0) {
                try errors.append(allocator, ConfigError{
                    .field = if (i < 10) blk: {
                        const fields = [_][]const u8{
                            "aliases.suffix[0].command",
                            "aliases.suffix[1].command",
                            "aliases.suffix[2].command",
                            "aliases.suffix[3].command",
                            "aliases.suffix[4].command",
                            "aliases.suffix[5].command",
                            "aliases.suffix[6].command",
                            "aliases.suffix[7].command",
                            "aliases.suffix[8].command",
                            "aliases.suffix[9].command",
                        };
                        break :blk fields[i];
                    } else "aliases.suffix[N].command",
                    .message = "Suffix alias command cannot be empty",
                    .severity = .err,
                });
            }
        }
    }

    // ========================================
    // Keybindings validation
    // ========================================
    if (config.keybindings.custom) |custom_bindings| {
        for (custom_bindings, 0..) |binding, i| {
            if (binding.key.len == 0) {
                try errors.append(allocator, ConfigError{
                    .field = if (i < 10) blk: {
                        const fields = [_][]const u8{
                            "keybindings.custom[0].key",
                            "keybindings.custom[1].key",
                            "keybindings.custom[2].key",
                            "keybindings.custom[3].key",
                            "keybindings.custom[4].key",
                            "keybindings.custom[5].key",
                            "keybindings.custom[6].key",
                            "keybindings.custom[7].key",
                            "keybindings.custom[8].key",
                            "keybindings.custom[9].key",
                        };
                        break :blk fields[i];
                    } else "keybindings.custom[N].key",
                    .message = "Keybinding key cannot be empty",
                    .severity = .err,
                });
            }
            // Catch a malformed key spec or keymap name here, so `den config
            // check` reports it before the shell ever starts.
            if (binding.key.len > 0) {
                if (bindkey_spec.parseKeySpec(binding.key)) |_| {} else |err| {
                    try errors.append(allocator, ConfigError{
                        .field = "keybindings.custom[N].key",
                        .message = bindkey_spec.errorMessage(err),
                        .severity = .err,
                    });
                }
            }
            if (!isKnownKeymapName(binding.keymap)) {
                try errors.append(allocator, ConfigError{
                    .field = "keybindings.custom[N].keymap",
                    .message = "Keybinding keymap must be one of main, emacs, viins, vicmd, vireplace, isearch",
                    .severity = .err,
                });
            }
            if (binding.action.len == 0) {
                try errors.append(allocator, ConfigError{
                    .field = if (i < 10) blk: {
                        const fields = [_][]const u8{
                            "keybindings.custom[0].action",
                            "keybindings.custom[1].action",
                            "keybindings.custom[2].action",
                            "keybindings.custom[3].action",
                            "keybindings.custom[4].action",
                            "keybindings.custom[5].action",
                            "keybindings.custom[6].action",
                            "keybindings.custom[7].action",
                            "keybindings.custom[8].action",
                            "keybindings.custom[9].action",
                        };
                        break :blk fields[i];
                    } else "keybindings.custom[N].action",
                    .message = "Keybinding action cannot be empty",
                    .severity = .err,
                });
            }
        }
    }

    // ========================================
    // Environment validation
    // ========================================
    if (config.environment.variables) |env_vars| {
        for (env_vars, 0..) |entry, i| {
            if (entry.name.len == 0) {
                try errors.append(allocator, ConfigError{
                    .field = if (i < 10) blk: {
                        const fields = [_][]const u8{
                            "environment.variables[0].name",
                            "environment.variables[1].name",
                            "environment.variables[2].name",
                            "environment.variables[3].name",
                            "environment.variables[4].name",
                            "environment.variables[5].name",
                            "environment.variables[6].name",
                            "environment.variables[7].name",
                            "environment.variables[8].name",
                            "environment.variables[9].name",
                        };
                        break :blk fields[i];
                    } else "environment.variables[N].name",
                    .message = "Environment variable name cannot be empty",
                    .severity = .err,
                });
            }
            // Warn about overriding important env vars
            const important_vars = [_][]const u8{ "PATH", "HOME", "USER", "SHELL" };
            for (important_vars) |important| {
                if (std.mem.eql(u8, entry.name, important)) {
                    try warnings.append(allocator, ConfigError{
                        .field = if (i < 10) blk: {
                            const fields = [_][]const u8{
                                "environment.variables[0].name",
                                "environment.variables[1].name",
                                "environment.variables[2].name",
                                "environment.variables[3].name",
                                "environment.variables[4].name",
                                "environment.variables[5].name",
                                "environment.variables[6].name",
                                "environment.variables[7].name",
                                "environment.variables[8].name",
                                "environment.variables[9].name",
                            };
                            break :blk fields[i];
                        } else "environment.variables[N].name",
                        .message = "Overriding system environment variable may cause issues",
                        .severity = .warning,
                    });
                    break;
                }
            }
        }
    }

    // ========================================
    // Pantry validation
    // ========================================
    if (config.pantry.binary) |bin_path| {
        if (bin_path.len == 0) {
            try errors.append(allocator, ConfigError{
                .field = "pantry.binary",
                .message = "Pantry binary path cannot be empty (use null for automatic lookup)",
                .severity = .err,
            });
        }
    }

    return ValidationResult{
        .valid = errors.items.len == 0,
        .errors = try errors.toOwnedSlice(allocator),
        .warnings = try warnings.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Check if a color value is valid
fn isValidColor(color: []const u8) bool {
    if (color.len == 0) return false;

    // Check hex color format: #RGB, #RRGGBB, or #RRGGBBAA
    if (color[0] == '#') {
        const hex_part = color[1..];
        if (hex_part.len != 3 and hex_part.len != 6 and hex_part.len != 8) return false;
        for (hex_part) |c| {
            if (!std.ascii.isHex(c)) return false;
        }
        return true;
    }

    // Check named colors
    const named_colors = [_][]const u8{
        "black", "red",  "green",  "yellow", "blue",   "magenta", "cyan",   "white",
        "gray",  "grey", "orange", "pink",   "purple", "brown",   "silver", "gold",
    };
    for (named_colors) |name| {
        if (std.mem.eql(u8, color, name)) return true;
    }

    return false;
}

/// Load and validate config, returning both config and validation result
pub fn loadAndValidateConfig(allocator: std.mem.Allocator) !struct { config: DenConfig, validation: ValidationResult } {
    const config = try loadConfig(allocator);
    const validation = try validateConfig(allocator, config);
    return .{ .config = config, .validation = validation };
}

/// Load and validate config from custom path
pub fn loadAndValidateConfigWithPath(allocator: std.mem.Allocator, custom_path: ?[]const u8) !struct { config: DenConfig, validation: ValidationResult } {
    const config = try loadConfigWithPath(allocator, custom_path);
    const validation = try validateConfig(allocator, config);
    return .{ .config = config, .validation = validation };
}

test "loadConfig returns defaults when no file found" {
    const allocator = std.testing.allocator;
    const config = try loadConfig(allocator);
    try std.testing.expect(!config.verbose);
}

test "validateConfig - valid default config" {
    const allocator = std.testing.allocator;
    const config = DenConfig{};
    var result = try validateConfig(allocator, config);
    defer result.deinit();
    try std.testing.expect(result.valid);
    try std.testing.expectEqual(@as(usize, 0), result.errors.len);
}

test "validateConfig - invalid completion max_suggestions" {
    const allocator = std.testing.allocator;
    var config = DenConfig{};
    config.completion.max_suggestions = 0;
    var result = try validateConfig(allocator, config);
    defer result.deinit();
    try std.testing.expect(!result.valid);
    try std.testing.expectEqual(@as(usize, 1), result.errors.len);
}

test "isValidColor - hex colors" {
    try std.testing.expect(isValidColor("#FFF"));
    try std.testing.expect(isValidColor("#FFFFFF"));
    try std.testing.expect(isValidColor("#00D9FF"));
    try std.testing.expect(isValidColor("#FFFFFFFF"));
    try std.testing.expect(!isValidColor("#GGG"));
    try std.testing.expect(!isValidColor("#"));
    try std.testing.expect(!isValidColor(""));
}

test "isValidColor - named colors" {
    try std.testing.expect(isValidColor("red"));
    try std.testing.expect(isValidColor("blue"));
    try std.testing.expect(isValidColor("green"));
    try std.testing.expect(!isValidColor("notacolor"));
}

test "validateConfig - empty prompt format fails" {
    const allocator = std.testing.allocator;
    var config = DenConfig{};
    config.prompt.format = "";
    var result = try validateConfig(allocator, config);
    defer result.deinit();
    try std.testing.expect(!result.valid);
    // Should have error for empty prompt
    var found_prompt_error = false;
    for (result.errors) |err| {
        if (std.mem.eql(u8, err.field, "prompt.format")) {
            found_prompt_error = true;
            break;
        }
    }
    try std.testing.expect(found_prompt_error);
}

test "validateConfig - empty history file fails" {
    const allocator = std.testing.allocator;
    var config = DenConfig{};
    config.history.file = "";
    var result = try validateConfig(allocator, config);
    defer result.deinit();
    try std.testing.expect(!result.valid);
    var found_history_error = false;
    for (result.errors) |err| {
        if (std.mem.eql(u8, err.field, "history.file")) {
            found_history_error = true;
            break;
        }
    }
    try std.testing.expect(found_history_error);
}

test "validateConfig - warnings don't prevent valid config" {
    const allocator = std.testing.allocator;
    var config = DenConfig{};
    // Set a very small history size (should warn but not error)
    config.history.max_entries = 50;
    var result = try validateConfig(allocator, config);
    defer result.deinit();
    // Should still be valid (warnings don't affect validity)
    try std.testing.expect(result.valid);
    // But should have a warning
    try std.testing.expect(result.warnings.len > 0);
}

test "validateConfig - cache enabled with zero entries fails" {
    const allocator = std.testing.allocator;
    var config = DenConfig{};
    config.completion.cache.enabled = true;
    config.completion.cache.max_entries = 0;
    var result = try validateConfig(allocator, config);
    defer result.deinit();
    try std.testing.expect(!result.valid);
}

test "validateConfig - invalid theme color warns" {
    const allocator = std.testing.allocator;
    var config = DenConfig{};
    config.theme.colors.primary = "notacolor";
    var result = try validateConfig(allocator, config);
    defer result.deinit();
    // Invalid colors are warnings, not errors
    try std.testing.expect(result.valid);
    try std.testing.expect(result.warnings.len > 0);
}

test "ValidationResult - hasIssues" {
    const allocator = std.testing.allocator;
    const config = DenConfig{};
    var result = try validateConfig(allocator, config);
    defer result.deinit();
    // Default config should have no issues
    try std.testing.expect(!result.hasIssues());
}

test "ValidationResult - format output" {
    const allocator = std.testing.allocator;
    var config = DenConfig{};
    config.completion.max_suggestions = 0;
    var result = try validateConfig(allocator, config);
    defer result.deinit();

    // Test plain format - just verify it doesn't crash
    // (actual output testing would require a writer)
    try std.testing.expect(!result.valid);
    try std.testing.expect(result.errors.len > 0);
}

test "loadFromFile returns FileNotFound for missing file" {
    const allocator = std.testing.allocator;
    const result = loadFromFile(allocator, allocator, "__nonexistent_config_file_xyz123__.jsonc");
    try std.testing.expectError(error.ConfigFileNotFound, result);
}

test "removeJsoncComments strips trailing comma before comment and handles unterminated block comment" {
    const allocator = std.testing.allocator;
    const input =
        \\{
        \\  "verbose": true, // trailing comma followed by comment
        \\}
    ;
    const cleaned = try removeJsoncComments(allocator, input);
    defer allocator.free(cleaned);
    const parsed = try std.json.parseFromSlice(struct { verbose: bool }, allocator, cleaned, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.verbose);

    const unterminated = "{\"verbose\": true} /* never closed";
    const cleaned2 = try removeJsoncComments(allocator, unterminated);
    defer allocator.free(cleaned2);
    try std.testing.expectEqualStrings("{\"verbose\": true} ", cleaned2);
}

test "ConfigSource default source" {
    const source = ConfigSource{
        .path = null,
        .source_type = .default,
    };
    try std.testing.expectEqual(ConfigSource.SourceType.default, source.source_type);
    try std.testing.expect(source.path == null);
}

test "ConfigSource enum variants" {
    try std.testing.expectEqual(@as(u32, 0), @backingInt(ConfigSource.SourceType.default));
}

test "DenConfig default values are reasonable" {
    const config = DenConfig{};
    // History should have positive max entries
    try std.testing.expect(config.history.max_entries > 0);
    // Completion should have positive max suggestions
    try std.testing.expect(config.completion.max_suggestions > 0);
}

test "validateConfig - empty pantry.binary fails" {
    const allocator = std.testing.allocator;
    var config = DenConfig{};
    config.pantry.enabled = true;
    config.pantry.binary = "";
    var result = try validateConfig(allocator, config);
    defer result.deinit();
    try std.testing.expect(!result.valid);
    var found_pantry_error = false;
    for (result.errors) |err| {
        if (std.mem.eql(u8, err.field, "pantry.binary")) {
            found_pantry_error = true;
            break;
        }
    }
    try std.testing.expect(found_pantry_error);
}
