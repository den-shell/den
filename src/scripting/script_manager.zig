const std = @import("std");
const Shell = @import("../shell.zig").Shell;
const compound = @import("../parser/compound.zig");
const FunctionParser = @import("functions.zig").FunctionParser;
const IO = @import("../utils/io.zig").IO;
const function_definition = @import("../shell/function_definition.zig");

/// Cached script entry
const CachedScript = struct {
    path: []const u8,
    content: []const u8,
    mtime_ns: i128, // File modification time (nanoseconds); i128 matches stat.mtime
    line_count: usize,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *CachedScript) void {
        self.allocator.free(self.path);
        self.allocator.free(self.content);
    }
};

/// Script execution result
pub const ScriptResult = struct {
    exit_code: i32,
    line_executed: usize,
    error_message: ?[]const u8,
};

/// Extract the heredoc delimiter from a line containing <<
/// Returns the delimiter string (stripped of quotes), or null if not found
fn extractHeredocDelimiter(line: []const u8) ?[]const u8 {
    const idx = std.mem.indexOf(u8, line, "<<") orelse return null;
    var pos = idx + 2;
    // Skip <<< (that's a herestring, not heredoc)
    if (pos < line.len and line[pos] == '<') return null;
    // Skip <<- (strip tabs variant)
    if (pos < line.len and line[pos] == '-') pos += 1;
    // Skip whitespace
    while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
    if (pos >= line.len) return null;
    // Handle quoted delimiters: 'EOF', "EOF", \EOF
    const start_char = line[pos];
    if (start_char == '\'' or start_char == '"') {
        pos += 1;
        const start = pos;
        while (pos < line.len and line[pos] != start_char) : (pos += 1) {}
        if (pos > start) return line[start..pos];
        return null;
    }
    if (start_char == '\\') pos += 1;
    const start = pos;
    while (pos < line.len and line[pos] != ' ' and line[pos] != '\t' and line[pos] != '\n' and line[pos] != ';') : (pos += 1) {}
    if (pos > start) return line[start..pos];
    return null;
}

/// Script Manager - handles script loading, caching, and execution
pub const ScriptManager = struct {
    allocator: std.mem.Allocator,
    cache: std.StringHashMap(CachedScript),
    cache_enabled: bool,
    max_cache_size: usize,
    cache_ttl_ns: i128, // Cache time-to-live in nanoseconds

    const DEFAULT_CACHE_SIZE = 32;
    const DEFAULT_TTL_SECONDS = 300; // 5 minutes

    pub fn init(allocator: std.mem.Allocator) ScriptManager {
        return .{
            .allocator = allocator,
            .cache = std.StringHashMap(CachedScript).init(allocator),
            .cache_enabled = true,
            .max_cache_size = DEFAULT_CACHE_SIZE,
            .cache_ttl_ns = DEFAULT_TTL_SECONDS * std.time.ns_per_s,
        };
    }

    pub fn deinit(self: *ScriptManager) void {
        // Free all cached scripts and their keys
        var iter = self.cache.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            var cached = entry.value_ptr;
            cached.deinit();
        }
        self.cache.deinit();
    }

    /// Load a script from file (with caching). Always returns an allocator-owned
    /// slice so callers can safely free it and cache evictions/reloads during
    /// script execution cannot invalidate the returned buffer.
    pub fn loadScript(self: *ScriptManager, path: []const u8) ![]u8 {
        // Check cache first if enabled
        if (self.cache_enabled) {
            if (try self.getFromCache(path)) |cached_content| {
                return try self.allocator.dupe(u8, cached_content);
            }
        }

        // Load from file
        const content = try self.loadScriptFromFile(path);
        errdefer self.allocator.free(content);

        // Populate cache with its own copy while returning `content` to caller
        if (self.cache_enabled) {
            self.addToCache(path, content) catch {};
        }

        return content;
    }

    /// Load script directly from file (bypassing cache)
    pub fn loadScriptFromFile(self: *ScriptManager, path: []const u8) ![]u8 {
        const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, path, .{}) catch |err| {
            IO.eprint("den: error loading script '{s}': {}\n", .{ path, err }) catch {};
            return error.ScriptLoadFailed;
        };
        defer file.close(std.Options.debug_io);

        const max_size: usize = 10 * 1024 * 1024;
        const file_size = (file.stat(std.Options.debug_io) catch |err| {
            IO.eprint("den: error reading script '{s}': {}\n", .{ path, err }) catch {};
            return error.ScriptReadFailed;
        }).size;
        const read_size: usize = @min(file_size, max_size);
        const buffer = self.allocator.alloc(u8, read_size) catch |err| {
            IO.eprint("den: error allocating for script '{s}': {}\n", .{ path, err }) catch {};
            return error.ScriptReadFailed;
        };
        errdefer self.allocator.free(buffer);
        var total_read: usize = 0;
        while (total_read < read_size) {
            const n = file.readStreaming(std.Options.debug_io, &.{buffer[total_read..]}) catch |err| {
                IO.eprint("den: error reading script '{s}': {}\n", .{ path, err }) catch {};
                return error.ScriptReadFailed;
            };
            if (n == 0) break;
            total_read += n;
        }
        if (total_read < read_size) {
            const exact = try self.allocator.dupe(u8, buffer[0..total_read]);
            self.allocator.free(buffer);
            return exact;
        }

        return buffer;
    }

    /// Reload a script (invalidate cache and reload)
    pub fn reloadScript(self: *ScriptManager, path: []const u8) ![]u8 {
        // Remove from cache if present (freeing both key and value)
        if (self.cache.fetchRemove(path)) |entry| {
            var cached = entry.value;
            cached.deinit();
            self.allocator.free(entry.key);
        }

        // Load fresh copy
        return try self.loadScript(path);
    }

    /// Get script from cache if valid
    fn getFromCache(self: *ScriptManager, path: []const u8) !?[]const u8 {
        const cached = self.cache.get(path) orelse return null;

        // Check if cache entry is still valid
        const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, path, .{}) catch return null;
        defer file.close(std.Options.debug_io);

        const stat = file.stat(std.Options.debug_io) catch return null;
        const mtime = stat.mtime;

        // Check if file has been modified
        if (mtime.nanoseconds != cached.mtime_ns) {
            // File modified, invalidate cache
            return null;
        }

        // Cache hit - return content
        return cached.content;
    }

    /// Add script to cache (properly replacing and freeing any existing entry)
    fn addToCache(self: *ScriptManager, path: []const u8, content: []const u8) !void {
        // Get file modification time
        const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, path, .{}) catch return;
        defer file.close(std.Options.debug_io);
        const stat = file.stat(std.Options.debug_io) catch return;
        const mtime = stat.mtime;

        // Count lines
        var line_count: usize = 0;
        for (content) |c| {
            if (c == '\n') line_count += 1;
        }

        // Allocate new entry fields before mutating cache
        const cached_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(cached_path);
        const cached_content = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(cached_content);

        const cached = CachedScript{
            .path = cached_path,
            .content = cached_content,
            .mtime_ns = mtime.nanoseconds,
            .line_count = line_count,
            .allocator = self.allocator,
        };

        // If an entry already exists for `path`, replace its value in-place.
        if (self.cache.getPtr(path)) |existing| {
            existing.deinit();
            existing.* = cached;
            return;
        }

        // Enforce cache size limit before inserting a new key
        if (self.cache.count() >= self.max_cache_size) {
            try self.evictOldest();
        }

        const path_key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_key);
        try self.cache.put(path_key, cached);
    }

    /// Evict oldest cache entry
    fn evictOldest(self: *ScriptManager) !void {
        var oldest_key: ?[]const u8 = null;
        var oldest_time: i128 = std.math.maxInt(i128);

        var iter = self.cache.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.mtime_ns < oldest_time) {
                oldest_time = entry.value_ptr.mtime_ns;
                oldest_key = entry.key_ptr.*;
            }
        }

        if (oldest_key) |key| {
            if (self.cache.fetchRemove(key)) |entry| {
                var cached = entry.value;
                cached.deinit();
                self.allocator.free(entry.key);
            }
        }
    }

    /// Clear all cached scripts
    pub fn clearCache(self: *ScriptManager) void {
        var iter = self.cache.iterator();
        while (iter.next()) |entry| {
            var cached = entry.value_ptr;
            cached.deinit();
            self.allocator.free(entry.key_ptr.*);
        }
        self.cache.clearRetainingCapacity();
    }

    /// Get cache statistics
    pub fn getCacheStats(self: *ScriptManager) struct {
        count: usize,
        max_size: usize,
        enabled: bool,
    } {
        return .{
            .count = self.cache.count(),
            .max_size = self.max_cache_size,
            .enabled = self.cache_enabled,
        };
    }

    /// Validate script syntax using the full POSIX compound parser.
    pub fn validateContent(self: *ScriptManager, path: []const u8, content: []const u8) bool {
        switch (compound.completeness(self.allocator, content)) {
            .complete => return true,
            .incomplete => {
                IO.eprint("den: validation error: incomplete construct or unterminated quote/heredoc in '{s}'\n", .{path}) catch {};
                return false;
            },
            .syntax_error => {
                IO.eprint("den: validation error: syntax error in '{s}'\n", .{path}) catch {};
                return false;
            },
        }
    }

    /// Validate script syntax by loading and checking the file.
    pub fn validateScript(self: *ScriptManager, path: []const u8) !bool {
        const content = try self.loadScript(path);
        defer self.allocator.free(content);
        return self.validateContent(path, content);
    }

    /// Execute script with enhanced error handling
    pub fn executeScript(self: *ScriptManager, shell: *Shell, path: []const u8, args: []const []const u8) anyerror!ScriptResult {
        // Load script (always owned by caller, safe against cache eviction)
        const content = try self.loadScript(path);
        defer self.allocator.free(content);

        // Validate before execution
        if (!self.validateContent(path, content)) {
            return ScriptResult{
                .exit_code = 1,
                .line_executed = 0,
                .error_message = try self.allocator.dupe(u8, "Script validation failed"),
            };
        }

        try shell.setPositionalArguments(path, args);

        // Convert lines to array for control flow processing using a heap
        // ArrayList (avoiding 160 KB stack buffers and leaks on error).
        var lines_list: std.ArrayList([]const u8) = .empty;
        defer {
            for (lines_list.items) |line| {
                self.allocator.free(line);
            }
            lines_list.deinit(self.allocator);
        }
        {
            var line_start: usize = 0;
            var in_sq = false;
            var in_dq = false;
            var in_comment = false;
            var escaped = false;
            var ci: usize = 0;
            while (ci < content.len) : (ci += 1) {
                const ch = content[ci];
                if (in_comment) {
                    if (ch == '\n') {
                        in_comment = false;
                        const duped = try self.allocator.dupe(u8, content[line_start..ci]);
                        errdefer self.allocator.free(duped);
                        try lines_list.append(self.allocator, duped);
                        line_start = ci + 1;
                    }
                    continue;
                }
                if (escaped) {
                    escaped = false;
                    continue;
                }
                if (ch == '\\' and !in_sq) {
                    escaped = true;
                    continue;
                }
                if (!in_sq and !in_dq and ch == '#' and (ci == line_start or content[ci - 1] == ' ' or content[ci - 1] == '\t' or content[ci - 1] == ';')) {
                    in_comment = true;
                    continue;
                }
                if (ch == '\'' and !in_dq) {
                    in_sq = !in_sq;
                } else if (ch == '"' and !in_sq) {
                    in_dq = !in_dq;
                } else if (ch == '\n' and !in_sq and !in_dq) {
                    const duped = try self.allocator.dupe(u8, content[line_start..ci]);
                    errdefer self.allocator.free(duped);
                    try lines_list.append(self.allocator, duped);
                    line_start = ci + 1;
                }
            }
            // Trailing segment after the last newline (or the whole content if
            // it had no unquoted newline).
            if (line_start < content.len) {
                const duped = try self.allocator.dupe(u8, content[line_start..content.len]);
                errdefer self.allocator.free(duped);
                try lines_list.append(self.allocator, duped);
            }
        }
        const lines = lines_list.items;

        // Execute with control flow support
        var line_num: usize = 0;
        var func_parser = FunctionParser.init(self.allocator);

        while (line_num < lines.len) : (line_num += 1) {
            shell.current_line = line_num + 1;
            const trimmed = std.mem.trim(u8, lines[line_num], &std.ascii.whitespace);

            // Skip empty lines and comments
            if (trimmed.len == 0 or trimmed[0] == '#') continue;

            // Check for function definition
            // function name { ... } or name() { ... }
            const is_function_keyword = std.mem.startsWith(u8, trimmed, "function ");

            // For name() syntax, check if line contains () followed by { (either same line or next)
            // The parens have to belong to this line rather than sit inside an
            // argument: `eval "hi() { echo hi; }"` was read as defining a
            // function called `eval "hi`, so eval never ran.
            var is_paren_syntax = false;
            if (function_definition.isFunctionDefinitionStart(trimmed)) {
                // Has (), now check for { on same line or next line
                if (std.mem.indexOf(u8, trimmed, "{") != null) {
                    is_paren_syntax = true;
                } else if (line_num + 1 < lines.len) {
                    const next_trimmed = std.mem.trim(u8, lines[line_num + 1], &std.ascii.whitespace);
                    if (std.mem.startsWith(u8, next_trimmed, "{")) {
                        is_paren_syntax = true;
                    }
                }
            }

            if (is_function_keyword or is_paren_syntax) {
                const result = func_parser.parseFunction(lines, line_num) catch {
                    shell.last_exit_code = 1;
                    shell.executeErrTrap();
                    break;
                };
                defer {
                    shell.allocator.free(result.name);
                    for (result.body) |line| shell.allocator.free(line);
                    shell.allocator.free(result.body);
                }
                // Define the function
                shell.function_manager.defineFunction(result.name, result.body, false) catch {
                    shell.last_exit_code = 1;
                    shell.executeErrTrap();
                    break;
                };
                line_num = result.end;
                // A command sharing the line with the definition, as in
                // `g() { echo hi; }; g`, which was being discarded.
                if (result.rest.len > 0) {
                    _ = shell.executeCommand(result.rest) catch {};
                    if (shell.exit_requested) break;
                }
                continue;
            }

            // Everything else runs one complete command at a time: a line that
            // opens a loop, `if`, `case`, group or here-document, or that ends
            // in `&&` or `|`, is joined with the lines that complete it. The
            // shell then runs the whole command, compound parts included,
            // wherever they sit in a list or pipeline.
            // Note: executeCommand already handles ERR trap execution
            const collected = try compound.collectCommand(self.allocator, lines, line_num);
            defer if (collected.owned) self.allocator.free(collected.text);
            line_num = collected.end;
            _ = shell.executeCommand(collected.text) catch {};
            if (shell.exit_requested) break;

            // Check if we should exit due to errexit
            if (shell.option_errexit and shell.last_exit_code != 0) {
                shell.current_line = 0;
                return ScriptResult{
                    .exit_code = shell.last_exit_code,
                    .line_executed = line_num,
                    .error_message = null,
                };
            }
        }

        shell.current_line = 0;

        return ScriptResult{
            .exit_code = shell.last_exit_code,
            .line_executed = line_num,
            .error_message = null,
        };
    }
};

// ============================================================================
// Tests
// ============================================================================

test "ScriptManager init and deinit" {
    var mgr = ScriptManager.init(std.testing.allocator);
    defer mgr.deinit();

    try std.testing.expect(mgr.cache_enabled);
    try std.testing.expectEqual(ScriptManager.DEFAULT_CACHE_SIZE, mgr.max_cache_size);
}

test "ScriptManager cache stats" {
    var mgr = ScriptManager.init(std.testing.allocator);
    defer mgr.deinit();

    const stats = mgr.getCacheStats();
    try std.testing.expectEqual(@as(usize, 0), stats.count);
    try std.testing.expect(stats.enabled);
}

test "CachedScript uses i128 for mtime" {
    // Ensures the i96 → i128 change is in effect. @hasField/@FieldType are
    // version-agnostic; the raw @typeInfo().fields shape changed across zig releases.
    try std.testing.expect(@hasField(CachedScript, "mtime_ns"));
    try std.testing.expectEqual(i128, @FieldType(CachedScript, "mtime_ns"));
}

test "extractHeredocDelimiter basic" {
    // EOF marker
    const d1 = extractHeredocDelimiter("cat << EOF");
    try std.testing.expect(d1 != null);
    try std.testing.expectEqualStrings("EOF", d1.?);

    // Quoted delimiter
    const d2 = extractHeredocDelimiter("cat << 'END'");
    try std.testing.expect(d2 != null);
    try std.testing.expectEqualStrings("END", d2.?);

    // Double-quoted
    const d3 = extractHeredocDelimiter("cat << \"FOO\"");
    try std.testing.expect(d3 != null);
    try std.testing.expectEqualStrings("FOO", d3.?);

    // <<- variant (tab strip)
    const d4 = extractHeredocDelimiter("cat <<- TAB_EOF");
    try std.testing.expect(d4 != null);
    try std.testing.expectEqualStrings("TAB_EOF", d4.?);
}

test "extractHeredocDelimiter rejects herestring" {
    // <<< is a herestring, not a heredoc
    try std.testing.expect(extractHeredocDelimiter("cat <<< text") == null);
}

test "extractHeredocDelimiter handles no delimiter" {
    try std.testing.expect(extractHeredocDelimiter("cat hello") == null);
    try std.testing.expect(extractHeredocDelimiter("cat <<") == null);
}
