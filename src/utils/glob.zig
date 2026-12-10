const std = @import("std");
const builtin = @import("builtin");
const zsh = @import("../compat/zsh.zig");

/// Platform-specific path separator
const path_sep = if (builtin.os.tag == .windows) '\\' else '/';
const path_sep_str = if (builtin.os.tag == .windows) "\\" else "/";

/// LRU cache for glob expansion results
pub const GlobCache = struct {
    const CacheEntry = struct {
        results: [][]const u8,
        age: u64,
    };

    allocator: std.mem.Allocator,
    entries: std.StringHashMap(CacheEntry),
    max_entries: u32,
    access_counter: u64,

    pub fn init(allocator: std.mem.Allocator, max_entries: u32) GlobCache {
        return .{
            .allocator = allocator,
            .entries = std.StringHashMap(CacheEntry).init(allocator),
            .max_entries = max_entries,
            .access_counter = 0,
        };
    }

    pub fn deinit(self: *GlobCache) void {
        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            for (entry.value_ptr.results) |result| {
                self.allocator.free(result);
            }
            self.allocator.free(entry.value_ptr.results);
            self.allocator.free(entry.key_ptr.*);
        }
        self.entries.deinit();
    }

    pub fn get(self: *GlobCache, key: []const u8) ?[][]const u8 {
        if (self.entries.getPtr(key)) |entry| {
            // Update access time
            self.access_counter += 1;
            entry.age = self.access_counter;
            return entry.results;
        }
        return null;
    }

    pub fn put(self: *GlobCache, key: []const u8, results: [][]const u8) !void {
        // Check if we need to evict
        if (self.entries.count() >= self.max_entries) {
            self.evictOldest();
        }

        // Remove existing entry if present
        if (self.entries.fetchRemove(key)) |old| {
            for (old.value.results) |result| {
                self.allocator.free(result);
            }
            self.allocator.free(old.value.results);
            self.allocator.free(old.key);
        }

        // Duplicate key and results
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);

        const results_copy = try self.allocator.alloc([]const u8, results.len);
        errdefer self.allocator.free(results_copy);

        var copied: usize = 0;
        errdefer for (results_copy[0..copied]) |r| self.allocator.free(r);

        for (results, 0..) |result, i| {
            results_copy[i] = try self.allocator.dupe(u8, result);
            copied = i + 1;
        }

        self.access_counter += 1;
        try self.entries.put(key_copy, .{
            .results = results_copy,
            .age = self.access_counter,
        });
    }

    fn evictOldest(self: *GlobCache) void {
        var oldest_key: ?[]const u8 = null;
        var oldest_age: u64 = std.math.maxInt(u64);

        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.age < oldest_age) {
                oldest_age = entry.value_ptr.age;
                oldest_key = entry.key_ptr.*;
            }
        }

        if (oldest_key) |key| {
            if (self.entries.fetchRemove(key)) |removed| {
                for (removed.value.results) |result| {
                    self.allocator.free(result);
                }
                self.allocator.free(removed.value.results);
                self.allocator.free(removed.key);
            }
        }
    }

    pub fn clear(self: *GlobCache) void {
        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            for (entry.value_ptr.results) |result| {
                self.allocator.free(result);
            }
            self.allocator.free(entry.value_ptr.results);
            self.allocator.free(entry.key_ptr.*);
        }
        self.entries.clearRetainingCapacity();
    }

    pub fn count(self: *GlobCache) usize {
        return self.entries.count();
    }
};

/// Glob pattern matching and expansion
pub const Glob = struct {
    allocator: std.mem.Allocator,
    cache: ?*GlobCache,
    /// Honor zsh glob qualifiers like `*(.)`, `*(/)`, `*(x)` (set from config).
    qualifiers_enabled: bool = false,
    /// When false (default, like bash without `dotglob`), wildcards do not match
    /// files whose name begins with `.` unless the pattern itself starts with `.`.
    match_hidden: bool = false,

    pub fn init(allocator: std.mem.Allocator) Glob {
        return .{ .allocator = allocator, .cache = null };
    }

    pub fn initWithCache(allocator: std.mem.Allocator, cache: *GlobCache) Glob {
        return .{ .allocator = allocator, .cache = cache };
    }

    /// Expand glob pattern into list of matching files
    /// Returns allocated array of file paths
    pub fn expand(self: *Glob, pattern: []const u8, cwd: []const u8) ![][]const u8 {
        // zsh glob qualifiers: split a trailing `(...)` group, expand the bare
        // pattern, then filter the matches by file type / permission.
        if (self.qualifiers_enabled) {
            const sp = zsh.splitQualifier(pattern);
            if (sp.qualifier) |qual| {
                const matches = try self.expand(sp.pattern, cwd);
                const io = std.Options.debug_io;
                var dir = std.Io.Dir.cwd().openDir(io, cwd, .{}) catch return matches;
                defer dir.close(io);
                const filtered = try zsh.filterByQualifier(self.allocator, io, dir, matches, qual);
                // Free the dropped entries and the outer slice of `matches`.
                outer: for (matches) |m| {
                    for (filtered) |f| {
                        if (f.ptr == m.ptr) continue :outer;
                    }
                    self.allocator.free(m);
                }
                self.allocator.free(matches);
                return filtered;
            }
        }

        // Check if pattern contains glob characters
        if (!self.hasGlobChars(pattern)) {
            // No glob characters - return pattern as-is
            const result = try self.allocator.alloc([]const u8, 1);
            errdefer self.allocator.free(result);
            result[0] = try self.allocator.dupe(u8, pattern);
            return result;
        }

        // Build cache key from pattern + cwd. If the combined length exceeds
        // the stack buffer, skip caching entirely rather than silently collide
        // on a pattern-only key (which would cause different cwds to share
        // bogus cached results).
        var cache_key_buf: [1024]u8 = undefined;
        const cache_key_opt: ?[]const u8 = blk: {
            const needed = cwd.len + 1 + pattern.len;
            if (needed > cache_key_buf.len) break :blk null;
            break :blk std.fmt.bufPrint(&cache_key_buf, "{s}:{s}", .{ cwd, pattern }) catch null;
        };

        // Check cache first (only when a valid cache key was produced)
        if (self.cache) |cache| {
            if (cache_key_opt) |cache_key| {
                if (cache.get(cache_key)) |cached_results| {
                    // Return a copy of cached results
                    const result = try self.allocator.alloc([]const u8, cached_results.len);
                    for (cached_results, 0..) |r, i| {
                        result[i] = try self.allocator.dupe(u8, r);
                    }
                    return result;
                }
            }
        }

        // If a directory component (any segment before the final one) contains
        // glob characters, the pattern can't be globbed by opening a single
        // literal directory. Walk the path segment by segment instead.
        if (self.needsMultiSegment(pattern)) {
            const result = try self.expandMultiSegment(pattern, cwd);
            // Store in cache only when we computed a valid key.
            if (self.cache) |cache| {
                if (cache_key_opt) |cache_key| {
                    cache.put(cache_key, result) catch {};
                }
            }
            return result;
        }

        // Dynamic match list (no silent 256-match truncation)
        var matches_list: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (matches_list.items) |m| self.allocator.free(m);
            matches_list.deinit(self.allocator);
        }

        // Open directory. Distinguish the directory we *open* (needs a real path,
        // falling back to cwd) from the prefix we *prepend* to each match: bash
        // keeps results relative to the pattern, so a bare `*.txt` yields plain
        // names while `sub/*.txt` and `./*.txt` keep their directory part.
        const pattern_dir = std.fs.path.dirname(pattern);
        const dir_path = pattern_dir orelse cwd;
        const base_pattern = std.fs.path.basename(pattern);

        // Parse extended glob features
        const parsed = self.parseExtendedGlob(base_pattern);

        var dir = std.Io.Dir.cwd().openDir(std.Options.debug_io, dir_path, .{ .iterate = true }) catch |err| {
            // Can't open directory - return pattern as-is
            if (err == error.FileNotFound or err == error.AccessDenied) {
                const result = try self.allocator.alloc([]const u8, 1);
                errdefer self.allocator.free(result);
                result[0] = try self.allocator.dupe(u8, pattern);
                return result;
            }
            return err;
        };
        defer dir.close(std.Options.debug_io);

        // A leading dot in a filename is only matched when the pattern starts
        // with a literal dot (POSIX "hidden file" rule), unless match_hidden.
        const pattern_starts_with_dot = parsed.base.len > 0 and parsed.base[0] == '.';

        // Iterate directory and match pattern
        var iter = dir.iterate();
        while (try iter.next(std.Options.debug_io)) |entry| {
            // Skip hidden files unless the pattern explicitly targets them.
            if (!self.match_hidden and entry.name.len > 0 and entry.name[0] == '.' and !pattern_starts_with_dot) {
                continue;
            }

            // Match base pattern
            if (!self.matchPattern(parsed.base, entry.name)) {
                continue;
            }

            // Check exclusion pattern
            if (parsed.exclusion) |exclusion| {
                if (self.matchPattern(exclusion, entry.name)) {
                    continue; // Excluded
                }
            }

            // Check file type qualifier
            if (parsed.qualifier) |qualifier| {
                if (!self.matchesQualifier(dir, entry.name, qualifier)) {
                    continue;
                }
            }

            // Prepend only the pattern's own directory part (if any), so matches
            // stay relative like bash; a directory-less pattern yields bare names.
            const full_path = if (pattern_dir) |pd|
                try joinAlloc(self.allocator, pd, entry.name)
            else
                try self.allocator.dupe(u8, entry.name);
            errdefer self.allocator.free(full_path);

            try matches_list.append(self.allocator, full_path);
        }

        // If no matches, return pattern as-is (bash behavior)
        if (matches_list.items.len == 0) {
            matches_list.deinit(self.allocator);
            const result = try self.allocator.alloc([]const u8, 1);
            errdefer self.allocator.free(result);
            result[0] = try self.allocator.dupe(u8, pattern);
            return result;
        }

        // Sort matches alphabetically (O(N log N))
        const result = try matches_list.toOwnedSlice(self.allocator);
        self.sortMatches(result);

        // Store in cache only when we computed a valid key (no silent collisions)
        if (self.cache) |cache| {
            if (cache_key_opt) |cache_key| {
                cache.put(cache_key, result) catch {};
            }
        }

        return result;
    }

    /// True when a path segment *before* the final one contains glob
    /// characters, e.g. `*/*.txt` or `a/*/b`. Such patterns cannot be expanded
    /// by opening one literal directory; they require recursive descent.
    fn needsMultiSegment(self: *Glob, pattern: []const u8) bool {
        const last_slash = std.mem.lastIndexOfScalar(u8, pattern, path_sep) orelse return false;
        return self.hasGlobChars(pattern[0..last_slash]);
    }

    /// Join `a` and `b` with a single path separator into a heap-allocated slice
    /// (avoiding per-frame stack buffers during recursive globbing).
    fn joinAlloc(allocator: std.mem.Allocator, a: []const u8, b: []const u8) ![]u8 {
        if (a.len == 0) return allocator.dupe(u8, b);
        if (a[a.len - 1] == path_sep) return std.fmt.allocPrint(allocator, "{s}{s}", .{ a, b });
        return std.fmt.allocPrint(allocator, "{s}" ++ path_sep_str ++ "{s}", .{ a, b });
    }

    /// Expand a pattern whose directory components may themselves contain glob
    /// characters. Splits on the path separator and walks segment by segment,
    /// expanding glob segments against the accumulated matched directories.
    fn expandMultiSegment(self: *Glob, pattern: []const u8, cwd: []const u8) ![][]const u8 {
        var results = std.ArrayList([]const u8).empty;
        defer results.deinit(self.allocator);
        errdefer for (results.items) |r| self.allocator.free(r);

        // Split into non-empty segments. Empty segments come from a leading,
        // trailing, or doubled separator and carry no matching information.
        var seg_buf: [128][]const u8 = undefined;
        var seg_count: usize = 0;
        var it = std.mem.splitScalar(u8, pattern, path_sep);
        while (it.next()) |s| {
            if (s.len == 0) continue;
            if (seg_count >= seg_buf.len) break;
            seg_buf[seg_count] = s;
            seg_count += 1;
        }

        // Absolute patterns walk from the filesystem root and keep their leading
        // separator in the emitted prefix; relative patterns stay relative.
        const is_abs = pattern.len > 0 and pattern[0] == path_sep;
        const init_real = if (is_abs) path_sep_str else cwd;
        const init_prefix = if (is_abs) path_sep_str else "";

        try self.globRecurse(init_real, init_prefix, seg_buf[0..seg_count], &results, 0);

        // No matches: leave the pattern untouched (bash behavior).
        if (results.items.len == 0) {
            const result = try self.allocator.alloc([]const u8, 1);
            errdefer self.allocator.free(result);
            result[0] = try self.allocator.dupe(u8, pattern);
            return result;
        }

        const result = try results.toOwnedSlice(self.allocator);
        self.sortMatches(result);
        return result;
    }

    const MAX_GLOB_DEPTH: usize = 64;

    /// Recursive worker for multi-segment globbing.
    fn globRecurse(
        self: *Glob,
        real_dir: []const u8,
        prefix: []const u8,
        segments: []const []const u8,
        results: *std.ArrayList([]const u8),
        depth: usize,
    ) !void {
        if (segments.len == 0 or depth >= MAX_GLOB_DEPTH) return;
        const seg = segments[0];
        const rest = segments[1..];
        const is_last = rest.len == 0;

        // Literal segment: extend the path without scanning a directory.
        if (!self.hasGlobChars(seg)) {
            const new_real = try joinAlloc(self.allocator, real_dir, seg);
            defer self.allocator.free(new_real);
            const new_prefix = try joinAlloc(self.allocator, prefix, seg);
            errdefer self.allocator.free(new_prefix);
            if (is_last) {
                _ = std.Io.Dir.cwd().statFile(std.Options.debug_io, new_real, .{}) catch {
                    self.allocator.free(new_prefix);
                    return;
                };
                try results.append(self.allocator, new_prefix);
            } else {
                defer self.allocator.free(new_prefix);
                try self.globRecurse(new_real, new_prefix, rest, results, depth + 1);
            }
            return;
        }

        // Glob segment: iterate the directory and match each entry.
        const parsed = self.parseExtendedGlob(seg);
        var dir = std.Io.Dir.cwd().openDir(std.Options.debug_io, real_dir, .{ .iterate = true }) catch return;
        defer dir.close(std.Options.debug_io);

        const pattern_starts_with_dot = parsed.base.len > 0 and parsed.base[0] == '.';

        var iter = dir.iterate();
        while (try iter.next(std.Options.debug_io)) |entry| {
            // Skip hidden entries unless this segment explicitly targets them.
            if (!self.match_hidden and entry.name.len > 0 and entry.name[0] == '.' and !pattern_starts_with_dot) {
                continue;
            }
            if (!self.matchPattern(parsed.base, entry.name)) continue;
            if (parsed.exclusion) |exclusion| {
                if (self.matchPattern(exclusion, entry.name)) continue;
            }
            if (parsed.qualifier) |qualifier| {
                if (!self.matchesQualifier(dir, entry.name, qualifier)) continue;
            }

            const new_prefix = try joinAlloc(self.allocator, prefix, entry.name);
            errdefer self.allocator.free(new_prefix);

            if (is_last) {
                try results.append(self.allocator, new_prefix);
            } else {
                defer self.allocator.free(new_prefix);
                const new_real = try joinAlloc(self.allocator, real_dir, entry.name);
                defer self.allocator.free(new_real);
                try self.globRecurse(new_real, new_prefix, rest, results, depth + 1);
            }
        }
    }

    /// Check if string contains glob characters
    pub fn hasGlobChars(self: *Glob, pattern: []const u8) bool {
        _ = self;
        var i: usize = 0;
        while (i < pattern.len) : (i += 1) {
            if (pattern[i] == '\\' and i + 1 < pattern.len) {
                i += 1; // Skip escaped character
                continue;
            }
            if (pattern[i] == '*' or pattern[i] == '?' or pattern[i] == '[' or pattern[i] == '~' or pattern[i] == '(' or pattern[i] == '|') {
                return true;
            }
        }
        return false;
    }

    /// Parse extended glob pattern into base pattern, exclusions, and qualifiers
    /// Returns: .{ base_pattern, exclusion_pattern, file_qualifier }
    fn parseExtendedGlob(self: *Glob, pattern: []const u8) struct {
        base: []const u8,
        exclusion: ?[]const u8,
        qualifier: ?u8,
    } {
        _ = self;

        // Check for exclusion pattern: *.txt~*.log
        if (std.mem.indexOfScalar(u8, pattern, '~')) |tilde_pos| {
            const base = pattern[0..tilde_pos];
            const exclusion = pattern[tilde_pos + 1 ..];

            // Check for qualifier after exclusion
            if (std.mem.lastIndexOfScalar(u8, exclusion, '(')) |qual_pos| {
                if (qual_pos + 2 < exclusion.len and exclusion[qual_pos + 2] == ')') {
                    // Check if it's a qualifier (single char, no |)
                    const inside = exclusion[qual_pos + 1 .. qual_pos + 2];
                    if (inside[0] == '.' or inside[0] == '@' or inside[0] == '/' or inside[0] == '*') {
                        return .{
                            .base = base,
                            .exclusion = exclusion[0..qual_pos],
                            .qualifier = exclusion[qual_pos + 1],
                        };
                    }
                }
            }

            return .{
                .base = base,
                .exclusion = exclusion,
                .qualifier = null,
            };
        }

        // Check for qualifier: *.txt(.)
        // Qualifier is at the END and contains a single special char
        if (std.mem.lastIndexOfScalar(u8, pattern, '(')) |qual_pos| {
            if (qual_pos + 2 < pattern.len and pattern[qual_pos + 2] == ')' and qual_pos + 3 == pattern.len) {
                // Check if it's a qualifier (single char, no |)
                const inside = pattern[qual_pos + 1];
                if (inside == '.' or inside == '@' or inside == '/' or inside == '*') {
                    return .{
                        .base = pattern[0..qual_pos],
                        .exclusion = null,
                        .qualifier = inside,
                    };
                }
            }
        }

        return .{
            .base = pattern,
            .exclusion = null,
            .qualifier = null,
        };
    }

    /// Check if file matches the qualifier
    /// . = regular file, @ = symlink, / = directory, * = executable
    fn matchesQualifier(self: *Glob, dir: std.Io.Dir, name: []const u8, qualifier: u8) bool {
        _ = self;

        const stat = dir.statFile(std.Options.debug_io, name, .{}) catch return false;

        return switch (qualifier) {
            '.' => stat.kind == .file,
            '@' => stat.kind == .sym_link,
            '/' => stat.kind == .directory,
            '*' => blk: {
                // Check if executable (Unix permissions)
                if (stat.kind != .file) break :blk false;
                // On Unix, check execute bits
                break :blk if (builtin.os.tag == .windows) true else (stat.permissions.toMode() & 0o111) != 0;
            },
            else => true, // Unknown qualifier - match everything
        };
    }

    /// Match a single filename against a glob pattern
    /// Supports: * (any chars), ? (single char), [abc] (char class), [[:alpha:]],
    /// (a|b) (alternation), and extglob: ?(pat), *(pat), +(pat), @(pat), !(pat)
    fn matchPattern(self: *Glob, pattern: []const u8, name: []const u8) bool {
        _ = self;
        return matchGlob(pattern, name);
    }

    const MAX_EXTGLOB_STEPS: usize = 50_000;

    /// Canonical glob matcher shared across glob expansion, parameter expansion,
    /// and `case` matching. Uses an O(|P|*|S|) iterative matcher when no extglob
    /// or `(a|b)` alternation is present (immune to ReDoS), and a progress-guarded
    /// variable-length matcher with a step budget when extglob/alternation is used.
    pub fn matchGlob(pattern: []const u8, name: []const u8) bool {
        if (std.mem.indexOfScalar(u8, pattern, '(') == null) {
            return matchGlobLinear(pattern, name);
        }
        var steps: usize = 0;
        return matchPatternExtended(pattern, name, 0, 0, &steps);
    }

    /// Linear-time O(|P| * |S|) iterative glob matcher for *, ?, [...], [[:class:]], \x.
    fn matchGlobLinear(pattern: []const u8, name: []const u8) bool {
        var p: usize = 0;
        var n: usize = 0;
        var star_p: ?usize = null;
        var star_n: usize = 0;

        while (n < name.len) {
            if (p < pattern.len and pattern[p] == '*') {
                while (p < pattern.len and pattern[p] == '*') : (p += 1) {}
                star_p = p;
                star_n = n;
                continue;
            }
            if (p < pattern.len and pattern[p] == '?') {
                p += 1;
                n += 1;
                continue;
            }
            if (p < pattern.len and pattern[p] == '\\' and p + 1 < pattern.len) {
                if (name[n] == pattern[p + 1]) {
                    p += 2;
                    n += 1;
                    continue;
                }
            } else if (p < pattern.len and pattern[p] == '[') {
                if (findClassEnd(pattern, p + 1)) |end| {
                    var class_start = p + 1;
                    var negated = false;
                    if (class_start < end and (pattern[class_start] == '!' or pattern[class_start] == '^')) {
                        negated = true;
                        class_start += 1;
                    }
                    var matched = matchCharInClass(pattern[class_start..end], name[n]);
                    if (negated) matched = !matched;
                    if (matched) {
                        p = end + 1;
                        n += 1;
                        continue;
                    }
                } else if (name[n] == '[') {
                    p += 1;
                    n += 1;
                    continue;
                }
            } else if (p < pattern.len and pattern[p] == name[n]) {
                p += 1;
                n += 1;
                continue;
            }

            if (star_p) |sp| {
                star_n += 1;
                n = star_n;
                p = sp;
            } else {
                return false;
            }
        }

        while (p < pattern.len and pattern[p] == '*') : (p += 1) {}
        return p == pattern.len;
    }

    /// Extended pattern matching with extglob & alternation support, guarded by
    /// a step budget and strict progress on `*()` / `+()`.
    fn matchPatternExtended(pattern: []const u8, name: []const u8, p_idx: usize, n_idx: usize, steps: *usize) bool {
        if (steps.* >= MAX_EXTGLOB_STEPS) return false;
        steps.* += 1;

        // End of pattern
        if (p_idx >= pattern.len) {
            return n_idx >= name.len;
        }

        const p_char = pattern[p_idx];

        // Check for extglob patterns: ?(pattern), *(pattern), +(pattern), @(pattern), !(pattern)
        if (p_idx + 1 < pattern.len and pattern[p_idx + 1] == '(' and
            (p_char == '?' or p_char == '*' or p_char == '+' or p_char == '@' or p_char == '!'))
        {
            return matchExtglob(pattern, name, p_idx, n_idx, steps);
        }

        // Check for alternation pattern: (a|b)
        if (p_char == '(') {
            if (findClosingParen(pattern, p_idx)) |close_pos| {
                const alternatives = pattern[p_idx + 1 .. close_pos];
                const suffix = if (close_pos + 1 < pattern.len) pattern[close_pos + 1 ..] else "";
                var alts: [32][]const u8 = undefined;
                const alt_count = splitTopLevelAlts(alternatives, &alts);
                var end_idx: usize = n_idx;
                while (end_idx <= name.len) : (end_idx += 1) {
                    if (anyAltMatches(alts[0..alt_count], name[n_idx..end_idx], steps)) {
                        if (matchPatternExtended(suffix, name, 0, end_idx, steps)) return true;
                    }
                }
                return false;
            }
        }

        // End of name but not pattern
        if (n_idx >= name.len) {
            if (p_char == '*') return matchPatternExtended(pattern, name, p_idx + 1, n_idx, steps);
            return false;
        }

        switch (p_char) {
            '*' => {
                // Collapse consecutive '*'
                var next_p = p_idx + 1;
                while (next_p < pattern.len and pattern[next_p] == '*') : (next_p += 1) {}
                if (next_p >= pattern.len) return true;
                var try_n = n_idx;
                while (try_n <= name.len) : (try_n += 1) {
                    if (matchPatternExtended(pattern, name, next_p, try_n, steps)) return true;
                }
                return false;
            },
            '?' => return matchPatternExtended(pattern, name, p_idx + 1, n_idx + 1, steps),
            '\\' => {
                if (p_idx + 1 < pattern.len) {
                    if (name[n_idx] != pattern[p_idx + 1]) return false;
                    return matchPatternExtended(pattern, name, p_idx + 2, n_idx + 1, steps);
                }
                if (name[n_idx] != '\\') return false;
                return matchPatternExtended(pattern, name, p_idx + 1, n_idx + 1, steps);
            },
            '[' => return matchCharClass(pattern, name, p_idx, n_idx, steps),
            else => {
                if (p_char != name[n_idx]) return false;
                return matchPatternExtended(pattern, name, p_idx + 1, n_idx + 1, steps);
            },
        }
    }

    fn splitTopLevelAlts(alternatives: []const u8, out: *[32][]const u8) usize {
        var count: usize = 0;
        var depth: usize = 0;
        var start: usize = 0;
        for (alternatives, 0..) |c, i| {
            if (c == '(') {
                depth += 1;
            } else if (c == ')') {
                if (depth > 0) depth -= 1;
            } else if (c == '|' and depth == 0) {
                if (count < out.len) {
                    out[count] = alternatives[start..i];
                    count += 1;
                }
                start = i + 1;
            }
        }
        if (count < out.len) {
            out[count] = alternatives[start..];
            count += 1;
        }
        return count;
    }

    fn anyAltMatches(alts: []const []const u8, slice: []const u8, steps: *usize) bool {
        for (alts) |alt| {
            if (matchPatternExtended(alt, slice, 0, 0, steps)) return true;
        }
        return false;
    }

    /// Match extended glob patterns: ?(pat), *(pat), +(pat), @(pat), !(pat)
    fn matchExtglob(pattern: []const u8, name: []const u8, p_idx: usize, n_idx: usize, steps: *usize) bool {
        const op = pattern[p_idx];
        const open_paren = p_idx + 1;

        const close_pos = findClosingParen(pattern, open_paren) orelse return false;
        const alternatives = pattern[open_paren + 1 .. close_pos];
        const suffix = if (close_pos + 1 < pattern.len) pattern[close_pos + 1 ..] else "";

        var alts: [32][]const u8 = undefined;
        const alt_count = splitTopLevelAlts(alternatives, &alts);
        const alt_slice = alts[0..alt_count];

        switch (op) {
            '?' => {
                // Zero occurrences
                if (matchPatternExtended(suffix, name, 0, n_idx, steps)) return true;
                // Exactly one occurrence of any variable-length alternative
                var end_idx: usize = n_idx;
                while (end_idx <= name.len) : (end_idx += 1) {
                    if (anyAltMatches(alt_slice, name[n_idx..end_idx], steps)) {
                        if (matchPatternExtended(suffix, name, 0, end_idx, steps)) return true;
                    }
                }
                return false;
            },
            '*' => return matchExtglobStar(alt_slice, suffix, name, n_idx, steps),
            '+' => {
                // One or more occurrences: try matching one (allowing empty once if alt matches empty)
                var end_idx: usize = n_idx;
                while (end_idx <= name.len) : (end_idx += 1) {
                    if (anyAltMatches(alt_slice, name[n_idx..end_idx], steps)) {
                        if (end_idx == n_idx) {
                            if (matchPatternExtended(suffix, name, 0, n_idx, steps)) return true;
                        } else {
                            if (matchExtglobStar(alt_slice, suffix, name, end_idx, steps)) return true;
                        }
                    }
                }
                return false;
            },
            '@' => {
                // Exactly one occurrence of any variable-length alternative
                var end_idx: usize = n_idx;
                while (end_idx <= name.len) : (end_idx += 1) {
                    if (anyAltMatches(alt_slice, name[n_idx..end_idx], steps)) {
                        if (matchPatternExtended(suffix, name, 0, end_idx, steps)) return true;
                    }
                }
                return false;
            },
            '!' => {
                // Anything NOT matching any alternative, followed by suffix
                var end_idx: usize = n_idx;
                while (end_idx <= name.len) : (end_idx += 1) {
                    if (!anyAltMatches(alt_slice, name[n_idx..end_idx], steps)) {
                        if (matchPatternExtended(suffix, name, 0, end_idx, steps)) return true;
                    }
                }
                return false;
            },
            else => return false,
        }
    }

    /// Match zero or more occurrences for *(pattern), requiring strict forward
    /// progress (`end_idx > n_idx`) before recursing so `*()` / `*(|foo)` never
    /// recurse infinitely.
    fn matchExtglobStar(alts: []const []const u8, suffix: []const u8, name: []const u8, n_idx: usize, steps: *usize) bool {
        if (steps.* >= MAX_EXTGLOB_STEPS) return false;
        steps.* += 1;

        if (matchPatternExtended(suffix, name, 0, n_idx, steps)) return true;

        var end_idx: usize = n_idx + 1;
        while (end_idx <= name.len) : (end_idx += 1) {
            if (anyAltMatches(alts, name[n_idx..end_idx], steps)) {
                if (matchExtglobStar(alts, suffix, name, end_idx, steps)) return true;
            }
        }
        return false;
    }

    /// Find closing paren, handling nested parens
    fn findClosingParen(pattern: []const u8, open_pos: usize) ?usize {
        var depth: u32 = 1;
        var i = open_pos + 1;
        while (i < pattern.len) : (i += 1) {
            if (pattern[i] == '(') {
                depth += 1;
            } else if (pattern[i] == ')') {
                depth -= 1;
                if (depth == 0) return i;
            }
        }
        return null;
    }

    /// Find the closing `]` of a bracket expression starting at `start` (the index
    /// right after `[`), skipping over POSIX `[:...:]` inner brackets and allowing
    /// a leading `]` (after optional `!`/`^`) as a literal member.
    fn findClassEnd(pattern: []const u8, start: usize) ?usize {
        var end = start;
        if (end < pattern.len and (pattern[end] == '!' or pattern[end] == '^')) {
            end += 1;
        }
        if (end < pattern.len and pattern[end] == ']') {
            end += 1;
        }
        while (end < pattern.len) : (end += 1) {
            if (pattern[end] == '[' and end + 1 < pattern.len and pattern[end + 1] == ':') {
                if (std.mem.indexOfPos(u8, pattern, end + 2, ":]")) |close_posix| {
                    end = close_posix + 1;
                    continue;
                }
            }
            if (pattern[end] == ']') return end;
        }
        return null;
    }

    /// Match character class [abc] or [a-z] or [[:alpha:]]
    fn matchCharClass(pattern: []const u8, name: []const u8, p_idx: usize, n_idx: usize, steps: *usize) bool {
        if (n_idx >= name.len) return false;

        const end = findClassEnd(pattern, p_idx + 1) orelse {
            // No closing bracket - treat [ as literal
            if (name[n_idx] == '[') {
                return matchPatternExtended(pattern, name, p_idx + 1, n_idx + 1, steps);
            }
            return false;
        };

        var class_start = p_idx + 1;
        var negated = false;
        if (class_start < end and (pattern[class_start] == '!' or pattern[class_start] == '^')) {
            negated = true;
            class_start += 1;
        }

        const char_class = pattern[class_start..end];
        const n_char = name[n_idx];

        var matched = matchCharInClass(char_class, n_char);
        if (negated) matched = !matched;
        if (!matched) return false;

        return matchPatternExtended(pattern, name, end + 1, n_idx + 1, steps);
    }

    /// Check if a character matches a character class definition (with outer `[]` stripped)
    fn matchCharInClass(char_class: []const u8, c: u8) bool {
        var i: usize = 0;
        while (i < char_class.len) {
            // Check for POSIX character class `[:alpha:]` inside `[[:alpha:]]`
            if (i + 1 < char_class.len and char_class[i] == '[' and char_class[i + 1] == ':') {
                if (std.mem.indexOf(u8, char_class[i + 2 ..], ":]")) |end_offset| {
                    const class_name = char_class[i + 2 .. i + 2 + end_offset];
                    if (matchPosixClass(class_name, c)) return true;
                    i += end_offset + 4; // Skip past `[:name:]`
                    continue;
                }
            }

            // Check for range a-z
            if (i + 2 < char_class.len and char_class[i + 1] == '-') {
                const start = char_class[i];
                const end_char = char_class[i + 2];
                if (c >= start and c <= end_char) return true;
                i += 3;
                continue;
            }

            // Single character
            if (char_class[i] == c) return true;
            i += 1;
        }
        return false;
    }

    /// Match POSIX character classes
    fn matchPosixClass(class_name: []const u8, c: u8) bool {
        if (std.mem.eql(u8, class_name, "alpha")) {
            return std.ascii.isAlphabetic(c);
        } else if (std.mem.eql(u8, class_name, "digit")) {
            return std.ascii.isDigit(c);
        } else if (std.mem.eql(u8, class_name, "alnum")) {
            return std.ascii.isAlphanumeric(c);
        } else if (std.mem.eql(u8, class_name, "space")) {
            return std.ascii.isWhitespace(c);
        } else if (std.mem.eql(u8, class_name, "upper")) {
            return std.ascii.isUpper(c);
        } else if (std.mem.eql(u8, class_name, "lower")) {
            return std.ascii.isLower(c);
        } else if (std.mem.eql(u8, class_name, "punct")) {
            return (c >= '!' and c <= '/') or (c >= ':' and c <= '@') or
                (c >= '[' and c <= '`') or (c >= '{' and c <= '~');
        } else if (std.mem.eql(u8, class_name, "xdigit")) {
            return std.ascii.isHex(c);
        } else if (std.mem.eql(u8, class_name, "blank")) {
            return c == ' ' or c == '\t';
        } else if (std.mem.eql(u8, class_name, "cntrl")) {
            return std.ascii.isControl(c);
        } else if (std.mem.eql(u8, class_name, "graph")) {
            return c > 0x20 and c < 0x7f;
        } else if (std.mem.eql(u8, class_name, "print")) {
            return c >= 0x20 and c < 0x7f;
        }
        return false;
    }

    fn lessThanSlice(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    /// Sort matches alphabetically in O(N log N)
    fn sortMatches(self: *Glob, matches: [][]const u8) void {
        _ = self;
        if (matches.len <= 1) return;
        std.mem.sort([]const u8, matches, {}, lessThanSlice);
    }
};

test "glob extglob infinite recursion guard, variable-length alts, POSIX classes, and ReDoS" {
    // Previously caused infinite recursion / stack overflow
    try std.testing.expect(!Glob.matchGlob("*()a", "b"));
    try std.testing.expect(Glob.matchGlob("*()a", "a"));
    try std.testing.expect(!Glob.matchGlob("*(|foo)a", "bar"));
    try std.testing.expect(Glob.matchGlob("*(|foo)a", "foofooa"));

    // Variable-length extglob alternatives
    try std.testing.expect(Glob.matchGlob("@(*.txt|*.md)", "readme.md"));
    try std.testing.expect(Glob.matchGlob("@(*.txt|*.md)", "notes.txt"));
    try std.testing.expect(!Glob.matchGlob("@(*.txt|*.md)", "code.zig"));
    try std.testing.expect(Glob.matchGlob("!(*.tmp)", "hello.txt"));
    try std.testing.expect(!Glob.matchGlob("!(*.tmp)", "hello.tmp"));

    // POSIX character classes
    try std.testing.expect(Glob.matchGlob("[[:alpha:]][[:digit:]]", "a7"));
    try std.testing.expect(!Glob.matchGlob("[[:alpha:]][[:digit:]]", "7a"));

    // Immune to exponential backtracking on repeated wildcards
    const evil: [40]u8 = @splat('a');
    try std.testing.expect(!Glob.matchGlob("*a*a*a*a*a*a*a*a*a*a*b", &evil));
}

test "glob pattern matching" {
    const allocator = std.testing.allocator;
    var glob = Glob.init(allocator);

    try std.testing.expect(glob.matchPattern("*.txt", "file.txt"));
    try std.testing.expect(glob.matchPattern("*.txt", "test.txt"));
    try std.testing.expect(!glob.matchPattern("*.txt", "file.rs"));

    try std.testing.expect(glob.matchPattern("test?.txt", "test1.txt"));
    try std.testing.expect(glob.matchPattern("test?.txt", "testa.txt"));
    try std.testing.expect(!glob.matchPattern("test?.txt", "test12.txt"));

    try std.testing.expect(glob.matchPattern("file[123].txt", "file1.txt"));
    try std.testing.expect(glob.matchPattern("file[123].txt", "file2.txt"));
    try std.testing.expect(!glob.matchPattern("file[123].txt", "file4.txt"));
}

test "glob has glob chars" {
    const allocator = std.testing.allocator;
    var glob = Glob.init(allocator);

    try std.testing.expect(glob.hasGlobChars("*.txt"));
    try std.testing.expect(glob.hasGlobChars("test?.rs"));
    try std.testing.expect(glob.hasGlobChars("file[123].txt"));
    try std.testing.expect(!glob.hasGlobChars("regular.txt"));
}

test "extglob ?(pattern) - zero or one" {
    const allocator = std.testing.allocator;
    var glob = Glob.init(allocator);

    // ?(foo) matches "" or "foo"
    try std.testing.expect(glob.matchPattern("?(foo)bar", "bar"));
    try std.testing.expect(glob.matchPattern("?(foo)bar", "foobar"));
    try std.testing.expect(!glob.matchPattern("?(foo)bar", "foofoobar"));

    // With alternatives
    try std.testing.expect(glob.matchPattern("?(foo|bar)baz", "baz"));
    try std.testing.expect(glob.matchPattern("?(foo|bar)baz", "foobaz"));
    try std.testing.expect(glob.matchPattern("?(foo|bar)baz", "barbaz"));
}

test "extglob *(pattern) - zero or more" {
    const allocator = std.testing.allocator;
    var glob = Glob.init(allocator);

    // *(foo) matches "", "foo", "foofoo", etc.
    try std.testing.expect(glob.matchPattern("*(foo)bar", "bar"));
    try std.testing.expect(glob.matchPattern("*(foo)bar", "foobar"));
    try std.testing.expect(glob.matchPattern("*(foo)bar", "foofoobar"));
    try std.testing.expect(glob.matchPattern("*(foo)bar", "foofoofoobar"));
}

test "extglob +(pattern) - one or more" {
    const allocator = std.testing.allocator;
    var glob = Glob.init(allocator);

    // +(foo) matches "foo", "foofoo", etc. but not ""
    try std.testing.expect(!glob.matchPattern("+(foo)bar", "bar"));
    try std.testing.expect(glob.matchPattern("+(foo)bar", "foobar"));
    try std.testing.expect(glob.matchPattern("+(foo)bar", "foofoobar"));
}

test "extglob @(pattern) - exactly one" {
    const allocator = std.testing.allocator;
    var glob = Glob.init(allocator);

    // @(foo|bar) matches exactly "foo" or "bar"
    try std.testing.expect(glob.matchPattern("@(foo|bar).txt", "foo.txt"));
    try std.testing.expect(glob.matchPattern("@(foo|bar).txt", "bar.txt"));
    try std.testing.expect(!glob.matchPattern("@(foo|bar).txt", "baz.txt"));
    try std.testing.expect(!glob.matchPattern("@(foo|bar).txt", "foobar.txt"));
}

test "extglob !(pattern) - negation" {
    const allocator = std.testing.allocator;
    var glob = Glob.init(allocator);

    // !(foo) matches anything except "foo"
    try std.testing.expect(glob.matchPattern("!(foo).txt", "bar.txt"));
    try std.testing.expect(glob.matchPattern("!(foo).txt", "baz.txt"));
    try std.testing.expect(!glob.matchPattern("!(foo).txt", "foo.txt"));
}

test "character class with ranges" {
    const allocator = std.testing.allocator;
    var glob = Glob.init(allocator);

    try std.testing.expect(glob.matchPattern("file[a-z].txt", "filea.txt"));
    try std.testing.expect(glob.matchPattern("file[a-z].txt", "filez.txt"));
    try std.testing.expect(!glob.matchPattern("file[a-z].txt", "file1.txt"));

    try std.testing.expect(glob.matchPattern("file[0-9].txt", "file5.txt"));
    try std.testing.expect(!glob.matchPattern("file[0-9].txt", "filea.txt"));
}

test "character class negation" {
    const allocator = std.testing.allocator;
    var glob = Glob.init(allocator);

    try std.testing.expect(glob.matchPattern("file[!0-9].txt", "filea.txt"));
    try std.testing.expect(!glob.matchPattern("file[!0-9].txt", "file1.txt"));

    try std.testing.expect(glob.matchPattern("file[^abc].txt", "filed.txt"));
    try std.testing.expect(!glob.matchPattern("file[^abc].txt", "filea.txt"));
}

test "character class with ] as first char (POSIX)" {
    const allocator = std.testing.allocator;
    var glob = Glob.init(allocator);

    // POSIX: ] as first character in class is literal
    // []abc] should match ], a, b, or c
    try std.testing.expect(glob.matchPattern("[]abc]", "]"));
    try std.testing.expect(glob.matchPattern("[]abc]", "a"));
    try std.testing.expect(glob.matchPattern("[]abc]", "b"));
    try std.testing.expect(!glob.matchPattern("[]abc]", "d"));

    // [!]] should match anything except ]
    try std.testing.expect(!glob.matchPattern("[!]]", "]"));
    try std.testing.expect(glob.matchPattern("[!]]", "a"));
}

test "glob edge cases" {
    const allocator = std.testing.allocator;
    var glob = Glob.init(allocator);

    // Empty pattern matches empty string
    try std.testing.expect(glob.matchPattern("", ""));
    try std.testing.expect(!glob.matchPattern("", "a"));

    // * matches empty string
    try std.testing.expect(glob.matchPattern("*", ""));
    try std.testing.expect(glob.matchPattern("*", "anything"));

    // ? must match exactly one character
    try std.testing.expect(!glob.matchPattern("?", ""));
    try std.testing.expect(glob.matchPattern("?", "x"));
    try std.testing.expect(!glob.matchPattern("?", "xy"));

    // Multiple wildcards
    try std.testing.expect(glob.matchPattern("*.*", "file.txt"));
    try std.testing.expect(glob.matchPattern("*.*", ".hidden"));
    try std.testing.expect(!glob.matchPattern("*.*", "nodot"));

    // Pattern with only wildcards
    try std.testing.expect(glob.matchPattern("???", "abc"));
    try std.testing.expect(!glob.matchPattern("???", "ab"));
    try std.testing.expect(!glob.matchPattern("???", "abcd"));
}

test "POSIX character classes" {
    // Test the matchPosixClass function directly
    try std.testing.expect(Glob.matchPosixClass("alpha", 'a'));
    try std.testing.expect(Glob.matchPosixClass("alpha", 'Z'));
    try std.testing.expect(!Glob.matchPosixClass("alpha", '5'));

    try std.testing.expect(Glob.matchPosixClass("digit", '0'));
    try std.testing.expect(Glob.matchPosixClass("digit", '9'));
    try std.testing.expect(!Glob.matchPosixClass("digit", 'a'));

    try std.testing.expect(Glob.matchPosixClass("alnum", 'a'));
    try std.testing.expect(Glob.matchPosixClass("alnum", '5'));

    try std.testing.expect(Glob.matchPosixClass("upper", 'A'));
    try std.testing.expect(!Glob.matchPosixClass("upper", 'a'));

    try std.testing.expect(Glob.matchPosixClass("lower", 'a'));
    try std.testing.expect(!Glob.matchPosixClass("lower", 'A'));

    try std.testing.expect(Glob.matchPosixClass("space", ' '));
    try std.testing.expect(Glob.matchPosixClass("space", '\t'));

    try std.testing.expect(Glob.matchPosixClass("xdigit", 'a'));
    try std.testing.expect(Glob.matchPosixClass("xdigit", 'F'));
    try std.testing.expect(Glob.matchPosixClass("xdigit", '5'));
    try std.testing.expect(!Glob.matchPosixClass("xdigit", 'g'));
}

test "Glob hasGlobChars detects wildcards" {
    var glob = Glob.init(std.testing.allocator);
    try std.testing.expect(glob.hasGlobChars("*.zig"));
    try std.testing.expect(glob.hasGlobChars("file?"));
    try std.testing.expect(glob.hasGlobChars("[abc]"));
    try std.testing.expect(!glob.hasGlobChars("plain.txt"));
    try std.testing.expect(!glob.hasGlobChars(""));
}
