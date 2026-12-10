const std = @import("std");

/// Linear-time (Thompson NFA) regex matching utilities for shell pattern matching.
///
/// Immune to catastrophic backtracking (ReDoS): worst-case time is O(|pattern| * |string|).
///
/// Supports:
/// - `.` - Match any character
/// - `[abc]`, `[a-z]`, `[^abc]`, `[[:alpha:]]` - Character classes (with quantifiers!)
/// - `*`, `+`, `?` - Quantifiers on literals, `.`, escaped chars, and `[...]` classes
/// - `\x` - Escaped characters
/// - `^`, `$` - Start/end anchors (in `matchesRegex`)

const MAX_ATOMS: usize = 256;

const Quantifier = enum { one, star, plus, optional };

const AtomKind = union(enum) {
    any,
    literal: u8,
    class: struct {
        spec: []const u8,
        negate: bool,
    },
    anchor_start,
    anchor_end,
};

const Atom = struct {
    kind: AtomKind,
    quant: Quantifier = .one,
};

fn findClassEnd(pattern: []const u8, start: usize) ?usize {
    var i = start;
    if (i < pattern.len and (pattern[i] == '^' or pattern[i] == '!')) i += 1;
    if (i < pattern.len and pattern[i] == ']') i += 1;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '[' and i + 1 < pattern.len and pattern[i + 1] == ':') {
            if (std.mem.indexOfPos(u8, pattern, i + 2, ":]")) |close_posix| {
                i = close_posix + 1;
                continue;
            }
        }
        if (pattern[i] == ']') return i;
    }
    return null;
}

fn matchPosixClass(name: []const u8, c: u8) bool {
    if (std.mem.eql(u8, name, "alpha")) return std.ascii.isAlphabetic(c);
    if (std.mem.eql(u8, name, "digit")) return std.ascii.isDigit(c);
    if (std.mem.eql(u8, name, "alnum")) return std.ascii.isAlphanumeric(c);
    if (std.mem.eql(u8, name, "space")) return std.ascii.isWhitespace(c);
    if (std.mem.eql(u8, name, "upper")) return std.ascii.isUpper(c);
    if (std.mem.eql(u8, name, "lower")) return std.ascii.isLower(c);
    if (std.mem.eql(u8, name, "xdigit")) return std.ascii.isHex(c);
    if (std.mem.eql(u8, name, "blank")) return c == ' ' or c == '\t';
    if (std.mem.eql(u8, name, "cntrl")) return std.ascii.isControl(c);
    if (std.mem.eql(u8, name, "graph")) return c > 0x20 and c < 0x7f;
    if (std.mem.eql(u8, name, "print")) return c >= 0x20 and c < 0x7f;
    if (std.mem.eql(u8, name, "punct")) {
        return (c >= '!' and c <= '/') or (c >= ':' and c <= '@') or
            (c >= '[' and c <= '`') or (c >= '{' and c <= '~');
    }
    return false;
}

fn matchCharClass(spec: []const u8, negate: bool, ch: u8) bool {
    var matched = false;
    var i: usize = 0;
    while (i < spec.len) {
        if (spec[i] == '[' and i + 1 < spec.len and spec[i + 1] == ':') {
            if (std.mem.indexOfPos(u8, spec, i + 2, ":]")) |end_pos| {
                if (matchPosixClass(spec[i + 2 .. end_pos], ch)) {
                    matched = true;
                    break;
                }
                i = end_pos + 2;
                continue;
            }
        }
        if (i + 2 < spec.len and spec[i + 1] == '-') {
            if (ch >= spec[i] and ch <= spec[i + 2]) {
                matched = true;
                break;
            }
            i += 3;
        } else {
            if (ch == spec[i]) {
                matched = true;
                break;
            }
            i += 1;
        }
    }
    return if (negate) !matched else matched;
}

fn atomMatchesChar(atom: Atom, ch: u8) bool {
    return switch (atom.kind) {
        .any => true,
        .literal => |lit| ch == lit,
        .class => |cls| matchCharClass(cls.spec, cls.negate, ch),
        .anchor_start, .anchor_end => false,
    };
}

fn parseAtoms(pattern: []const u8, out: *[MAX_ATOMS]Atom, allow_anchors: bool) ?usize {
    var count: usize = 0;
    var p: usize = 0;

    while (p < pattern.len) {
        if (count >= MAX_ATOMS) return null;
        const c = pattern[p];
        var atom: Atom = undefined;

        if (allow_anchors and c == '^' and p == 0) {
            out[count] = .{ .kind = .anchor_start };
            count += 1;
            p += 1;
            continue;
        } else if (allow_anchors and c == '$' and p + 1 == pattern.len) {
            out[count] = .{ .kind = .anchor_end };
            count += 1;
            p += 1;
            continue;
        } else if (c == '.') {
            atom = .{ .kind = .any };
            p += 1;
        } else if (c == '[') {
            const close = findClassEnd(pattern, p + 1) orelse return null;
            const inner = pattern[p + 1 .. close];
            const negate = inner.len > 0 and inner[0] == '^';
            atom = .{ .kind = .{ .class = .{
                .spec = if (negate) inner[1..] else inner,
                .negate = negate,
            } } };
            p = close + 1;
        } else if (c == '\\' and p + 1 < pattern.len) {
            atom = .{ .kind = .{ .literal = pattern[p + 1] } };
            p += 2;
        } else {
            atom = .{ .kind = .{ .literal = c } };
            p += 1;
        }

        if (p < pattern.len) {
            switch (pattern[p]) {
                '*' => {
                    atom.quant = .star;
                    p += 1;
                },
                '+' => {
                    atom.quant = .plus;
                    p += 1;
                },
                '?' => {
                    atom.quant = .optional;
                    p += 1;
                },
                else => {},
            }
        }

        out[count] = atom;
        count += 1;
    }

    return count;
}

/// Epsilon-closure over NFA states [0..n_atoms]:
/// State `i` means "about to match atom `i`"; state `n_atoms` is the accept state.
fn epsilonClosure(atoms: []const Atom, states: *[MAX_ATOMS + 1]bool, str_pos: usize, str_len: usize) void {
    var i: usize = 0;
    while (i < atoms.len) : (i += 1) {
        if (!states[i]) continue;
        switch (atoms[i].kind) {
            .anchor_start => {
                if (str_pos == 0) states[i + 1] = true;
            },
            .anchor_end => {
                if (str_pos == str_len) states[i + 1] = true;
            },
            else => {
                if (atoms[i].quant == .star or atoms[i].quant == .optional) {
                    states[i + 1] = true;
                }
            },
        }
    }
}

/// Match a regex pattern at a specific position in a string in O(|pattern| * |string|) time.
pub fn matchRegexAt(string: []const u8, pattern: []const u8, pos: usize, anchored_end: bool) bool {
    return matchRegexAtInternal(string, pattern, pos, anchored_end, false);
}

fn matchRegexAtInternal(string: []const u8, pattern: []const u8, pos: usize, anchored_end: bool, allow_anchors: bool) bool {
    if (pos > string.len) return false;

    var atoms_buf: [MAX_ATOMS]Atom = undefined;
    const n_atoms = parseAtoms(pattern, &atoms_buf, allow_anchors) orelse return false;
    const atoms = atoms_buf[0..n_atoms];

    var current: [MAX_ATOMS + 1]bool = @splat(false);
    var next: [MAX_ATOMS + 1]bool = @splat(false);

    current[0] = true;
    epsilonClosure(atoms, &current, pos, string.len);

    if (!anchored_end and current[n_atoms]) return true;

    var s = pos;
    while (s < string.len) : (s += 1) {
        const ch = string[s];
        @memset(next[0 .. n_atoms + 1], false);

        var any_active = false;
        for (0..n_atoms) |i| {
            if (!current[i]) continue;
            const atom = atoms[i];
            if (!atomMatchesChar(atom, ch)) continue;

            switch (atom.quant) {
                .one, .optional => {
                    next[i + 1] = true;
                    any_active = true;
                },
                .star, .plus => {
                    next[i] = true; // repeat atom
                    next[i + 1] = true; // advance past atom
                    any_active = true;
                },
            }
        }

        if (!any_active) return false;
        epsilonClosure(atoms, &next, s + 1, string.len);
        @memcpy(current[0 .. n_atoms + 1], next[0 .. n_atoms + 1]);

        if (!anchored_end and current[n_atoms]) return true;
    }

    return current[n_atoms];
}

/// Match a pattern against a string from the beginning to the end.
pub fn matchRegex(string: []const u8, pattern: []const u8) bool {
    return matchRegexAt(string, pattern, 0, true);
}

/// Find the first match of a pattern in a string (including empty-string matches).
pub fn findRegex(string: []const u8, pattern: []const u8) ?usize {
    var pos: usize = 0;
    while (pos <= string.len) : (pos += 1) {
        if (matchRegexAt(string, pattern, pos, false)) {
            return pos;
        }
    }
    return null;
}

/// Unanchored regex search supporting `^` and `$` anchors (used by history
/// search and `[[ =~ ]]`).
pub fn matchesRegex(string: []const u8, pattern: []const u8) bool {
    const anchored_start = pattern.len > 0 and pattern[0] == '^';
    if (anchored_start) {
        return matchRegexAtInternal(string, pattern, 0, false, true);
    }
    var pos: usize = 0;
    while (pos <= string.len) : (pos += 1) {
        if (matchRegexAtInternal(string, pattern, pos, false, true)) {
            return true;
        }
    }
    return false;
}

// ========================================
// Tests
// ========================================

test "matchRegex literal match" {
    try std.testing.expect(matchRegex("hello", "hello"));
    try std.testing.expect(!matchRegex("hello", "world"));
    try std.testing.expect(!matchRegex("hello", "helloworld"));
}

test "matchRegex dot wildcard" {
    try std.testing.expect(matchRegex("hello", "h.llo"));
    try std.testing.expect(matchRegex("hello", "....."));
    try std.testing.expect(!matchRegex("hello", "......"));
}

test "matchRegex character class and quantifiers" {
    try std.testing.expect(matchRegex("hello", "h[aeiou]llo"));
    try std.testing.expect(!matchRegex("hxllo", "h[aeiou]llo"));
    try std.testing.expect(matchRegex("h5llo", "h[0-9]llo"));
    try std.testing.expect(matchRegex("12345", "[0-9]+"));
    try std.testing.expect(!matchRegex("", "[0-9]+"));
    try std.testing.expect(matchRegex("", "[0-9]*"));
    try std.testing.expect(matchRegex("abc", "[[:alpha:]]+"));
    try std.testing.expect(!matchRegex("123", "[[:alpha:]]+"));
}

test "matchRegex quantifiers and empty-string findRegex" {
    try std.testing.expect(matchRegex("aaa", "a+"));
    try std.testing.expect(!matchRegex("", "a+"));
    try std.testing.expect(matchRegex("", "a*"));
    try std.testing.expect(matchRegex("aaa", "a*"));
    try std.testing.expectEqual(@as(?usize, 0), findRegex("", "a*"));
}

test "findRegex and matchesRegex anchors" {
    try std.testing.expectEqual(@as(?usize, 0), findRegex("hello", "hel"));
    try std.testing.expectEqual(@as(?usize, 2), findRegex("hello", "llo"));
    try std.testing.expect(findRegex("hello", "xyz") == null);
    try std.testing.expect(matchesRegex("hello world", "^hello"));
    try std.testing.expect(!matchesRegex("say hello", "^hello"));
    try std.testing.expect(matchesRegex("hello world", "world$"));
    try std.testing.expect(!matchesRegex("world hello", "world$"));
    try std.testing.expect(matchesRegex("abc123", "^[a-z]+[0-9]+$"));
}

test "matchRegex is immune to catastrophic backtracking (ReDoS)" {
    const input: [40]u8 = @splat('a');
    try std.testing.expect(!matchRegex(&input, "a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b"));
}
