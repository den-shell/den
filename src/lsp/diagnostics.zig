const std = @import("std");

/// LSP Position (0-based line and character)
pub const Position = struct {
    line: u32,
    character: u32,
};

/// LSP Range
pub const Range = struct {
    start: Position,
    end: Position,
};

/// Diagnostic severity levels defined by the LSP specification
pub const DiagnosticSeverity = enum(u8) {
    @"error" = 1,
    warning = 2,
    information = 3,
    hint = 4,

    pub fn toInt(self: DiagnosticSeverity) u8 {
        return @backingInt(self);
    }
};

/// A single diagnostic message (error, warning, etc.)
pub const Diagnostic = struct {
    range: Range,
    severity: DiagnosticSeverity,
    message: []const u8,
    source: []const u8,
    /// True when `message` was allocated on the heap and must be freed
    owned: bool = false,
};

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Analyse `document_text` and return an array of diagnostics.
///
/// The caller owns the returned slice.  For each `Diagnostic` whose `owned`
/// field is `true`, the caller must also free `message` through `allocator`.
pub fn getDiagnostics(
    document_text: []const u8,
    allocator: std.mem.Allocator,
) ![]Diagnostic {
    var results: std.ArrayList(Diagnostic) = .empty;
    errdefer {
        for (results.items) |d| {
            if (d.owned) allocator.free(d.message);
        }
        results.deinit(allocator);
    }

    try checkUnmatchedQuotes(document_text, allocator, &results);
    try checkUnmatchedBrackets(document_text, allocator, &results);
    try checkUnclosedBlocks(document_text, allocator, &results);
    try checkUnknownEscapes(document_text, allocator, &results);

    return try results.toOwnedSlice(allocator);
}

/// Free a diagnostics list previously returned by `getDiagnostics`.
pub fn freeDiagnostics(items: []Diagnostic, allocator: std.mem.Allocator) void {
    for (items) |d| {
        if (d.owned) allocator.free(d.message);
    }
    allocator.free(items);
}

// ---------------------------------------------------------------------------
// Unmatched quotes
// ---------------------------------------------------------------------------

fn isCommentStart(text: []const u8, idx: usize) bool {
    if (idx == 0) return true;
    return switch (text[idx - 1]) {
        ' ', '\t', '\n', '\r', ';', '|', '&', '(', '{' => true,
        else => false,
    };
}

fn utf16Step(text: []const u8, idx: usize) struct { bytes: usize, units: u32 } {
    const b = text[idx];
    if (b < 0x80) return .{ .bytes = 1, .units = 1 };
    const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return .{ .bytes = 1, .units = 1 };
    if (idx + seq_len > text.len) return .{ .bytes = 1, .units = 1 };
    const cp = std.unicode.utf8Decode(text[idx .. idx + seq_len]) catch return .{ .bytes = 1, .units = 1 };
    return .{ .bytes = seq_len, .units = if (cp >= 0x10000) 2 else 1 };
}

fn utf8ToUtf16Col(line: []const u8, byte_offset: usize) u32 {
    const limit = @min(byte_offset, line.len);
    var i: usize = 0;
    var col: u32 = 0;
    while (i < limit) {
        const s = utf16Step(line, i);
        col += s.units;
        i += @min(s.bytes, limit - i);
    }
    return col;
}

fn checkUnmatchedQuotes(
    text: []const u8,
    allocator: std.mem.Allocator,
    results: *std.ArrayList(Diagnostic),
) !void {
    var line: u32 = 0;
    var col: u32 = 0;
    var in_single_quote = false;
    var in_double_quote = false;
    var single_quote_start = Position{ .line = 0, .character = 0 };
    var double_quote_start = Position{ .line = 0, .character = 0 };
    var i: usize = 0;

    while (i < text.len) {
        const c = text[i];

        if (c == '\n') {
            line += 1;
            col = 0;
            i += 1;
            continue;
        }

        // Skip shell comments outside quotes (e.g. `# don't warn here`)
        if (c == '#' and !in_single_quote and !in_double_quote and isCommentStart(text, i)) {
            while (i < text.len and text[i] != '\n') : (i += 1) {}
            continue;
        }

        // Skip escaped characters outside single quotes (both unquoted and double-quoted)
        if (c == '\\' and !in_single_quote and i + 1 < text.len) {
            if (text[i + 1] == '\n') {
                line += 1;
                col = 0;
                i += 2;
            } else {
                const next_step = utf16Step(text, i + 1);
                col += 1 + next_step.units;
                i += 1 + next_step.bytes;
            }
            continue;
        }

        if (c == '\'' and !in_double_quote) {
            if (in_single_quote) {
                in_single_quote = false;
            } else {
                in_single_quote = true;
                single_quote_start = .{ .line = line, .character = col };
            }
            col += 1;
            i += 1;
            continue;
        } else if (c == '"' and !in_single_quote) {
            if (in_double_quote) {
                in_double_quote = false;
            } else {
                in_double_quote = true;
                double_quote_start = .{ .line = line, .character = col };
            }
            col += 1;
            i += 1;
            continue;
        }

        const step = utf16Step(text, i);
        col += step.units;
        i += step.bytes;
    }

    if (in_single_quote) {
        try results.append(allocator, .{
            .range = .{
                .start = single_quote_start,
                .end = .{ .line = line, .character = col },
            },
            .severity = .@"error",
            .message = "Unmatched single quote",
            .source = "den",
        });
    }

    if (in_double_quote) {
        try results.append(allocator, .{
            .range = .{
                .start = double_quote_start,
                .end = .{ .line = line, .character = col },
            },
            .severity = .@"error",
            .message = "Unmatched double quote",
            .source = "den",
        });
    }
}

// ---------------------------------------------------------------------------
// Unmatched brackets / braces / parens
// ---------------------------------------------------------------------------

const BracketKind = enum { paren, bracket, brace };
const BracketEntry = struct {
    kind: BracketKind,
    pos: Position,
};

fn checkUnmatchedBrackets(
    text: []const u8,
    allocator: std.mem.Allocator,
    results: *std.ArrayList(Diagnostic),
) !void {
    var stack: std.ArrayList(BracketEntry) = .empty;
    defer stack.deinit(allocator);

    var line: u32 = 0;
    var col: u32 = 0;
    var in_single_quote = false;
    var in_double_quote = false;
    var i: usize = 0;

    while (i < text.len) {
        const c = text[i];

        if (c == '\n') {
            line += 1;
            col = 0;
            i += 1;
            continue;
        }

        // Skip shell comments outside quotes
        if (c == '#' and !in_single_quote and !in_double_quote and isCommentStart(text, i)) {
            while (i < text.len and text[i] != '\n') : (i += 1) {}
            continue;
        }

        // Respect backslash escapes outside single quotes
        if (c == '\\' and !in_single_quote and i + 1 < text.len) {
            if (text[i + 1] == '\n') {
                line += 1;
                col = 0;
                i += 2;
            } else {
                const next_step = utf16Step(text, i + 1);
                col += 1 + next_step.units;
                i += 1 + next_step.bytes;
            }
            continue;
        }

        // Track quote state to avoid false positives inside strings
        if (c == '\'' and !in_double_quote) {
            in_single_quote = !in_single_quote;
            col += 1;
            i += 1;
            continue;
        }
        if (c == '"' and !in_single_quote) {
            in_double_quote = !in_double_quote;
            col += 1;
            i += 1;
            continue;
        }

        if (!in_single_quote and !in_double_quote) {
            const pos = Position{ .line = line, .character = col };
            switch (c) {
                '(' => try stack.append(allocator, .{ .kind = .paren, .pos = pos }),
                '[' => try stack.append(allocator, .{ .kind = .bracket, .pos = pos }),
                '{' => try stack.append(allocator, .{ .kind = .brace, .pos = pos }),
                ')' => {
                    if (popMatching(&stack, .paren) == null) {
                        try results.append(allocator, .{
                            .range = .{ .start = pos, .end = .{ .line = line, .character = col + 1 } },
                            .severity = .@"error",
                            .message = "Unmatched closing parenthesis ')'",
                            .source = "den",
                        });
                    }
                },
                ']' => {
                    if (popMatching(&stack, .bracket) == null) {
                        try results.append(allocator, .{
                            .range = .{ .start = pos, .end = .{ .line = line, .character = col + 1 } },
                            .severity = .@"error",
                            .message = "Unmatched closing bracket ']'",
                            .source = "den",
                        });
                    }
                },
                '}' => {
                    if (popMatching(&stack, .brace) == null) {
                        try results.append(allocator, .{
                            .range = .{ .start = pos, .end = .{ .line = line, .character = col + 1 } },
                            .severity = .@"error",
                            .message = "Unmatched closing brace '}'",
                            .source = "den",
                        });
                    }
                },
                else => {},
            }
        }

        const step = utf16Step(text, i);
        col += step.units;
        i += step.bytes;
    }

    // Any remaining openers on the stack are unmatched
    for (stack.items) |entry| {
        const label: []const u8 = switch (entry.kind) {
            .paren => "Unmatched opening parenthesis '('",
            .bracket => "Unmatched opening bracket '['",
            .brace => "Unmatched opening brace '{'",
        };
        try results.append(allocator, .{
            .range = .{
                .start = entry.pos,
                .end = .{ .line = entry.pos.line, .character = entry.pos.character + 1 },
            },
            .severity = .@"error",
            .message = label,
            .source = "den",
        });
    }
}

fn popMatching(stack: *std.ArrayList(BracketEntry), kind: BracketKind) ?BracketEntry {
    if (stack.items.len == 0) return null;
    const top = stack.items[stack.items.len - 1];
    if (top.kind == kind) {
        _ = stack.pop();
        return top;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Unclosed control-flow blocks (if/for/while without fi/done)
// ---------------------------------------------------------------------------

fn checkUnclosedBlocks(
    text: []const u8,
    allocator: std.mem.Allocator,
    results: *std.ArrayList(Diagnostic),
) !void {
    const BlockKind = enum { if_block, for_block, while_block, case_block };
    const BlockEntry = struct {
        kind: BlockKind,
        pos: Position,
    };

    var stack: std.ArrayList(BlockEntry) = .empty;
    defer stack.deinit(allocator);

    var line: u32 = 0;
    var line_start: usize = 0;

    // Iterate line by line
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        const at_end = i == text.len;
        const is_newline = !at_end and text[i] == '\n';

        if (is_newline or at_end) {
            const line_text = text[line_start..i];
            const trimmed = std.mem.trimStart(u8, line_text, " \t");
            // Skip full-line comments
            if (trimmed.len > 0 and trimmed[0] != '#') {
                const first_word = firstWord(trimmed);
                const col: u32 = utf8ToUtf16Col(line_text, pointerDiff(trimmed, line_text));

                if (std.mem.eql(u8, first_word, "if")) {
                    // Only count as block opener if not a single-line `if ... fi`
                    if (!lineContainsKeyword(trimmed, "fi")) {
                        try stack.append(allocator, .{ .kind = .if_block, .pos = .{ .line = line, .character = col } });
                    }
                } else if (std.mem.eql(u8, first_word, "for")) {
                    if (!lineContainsKeyword(trimmed, "done")) {
                        try stack.append(allocator, .{ .kind = .for_block, .pos = .{ .line = line, .character = col } });
                    }
                } else if (std.mem.eql(u8, first_word, "while") or std.mem.eql(u8, first_word, "until")) {
                    if (!lineContainsKeyword(trimmed, "done")) {
                        try stack.append(allocator, .{ .kind = .while_block, .pos = .{ .line = line, .character = col } });
                    }
                } else if (std.mem.eql(u8, first_word, "case")) {
                    if (!lineContainsKeyword(trimmed, "esac")) {
                        try stack.append(allocator, .{ .kind = .case_block, .pos = .{ .line = line, .character = col } });
                    }
                } else if (std.mem.eql(u8, first_word, "fi")) {
                    _ = popBlockMatching(&stack, .if_block);
                } else if (std.mem.eql(u8, first_word, "done")) {
                    // `done` closes the most recent for or while
                    if (popBlockMatching(&stack, .while_block) == null) {
                        _ = popBlockMatching(&stack, .for_block);
                    }
                } else if (std.mem.eql(u8, first_word, "esac")) {
                    _ = popBlockMatching(&stack, .case_block);
                }
            }

            line += 1;
            line_start = i + 1;
        }
    }

    // Anything remaining is an unclosed block
    for (stack.items) |entry| {
        const msg: []const u8 = switch (entry.kind) {
            .if_block => "Unclosed 'if' block (missing 'fi')",
            .for_block => "Unclosed 'for' loop (missing 'done')",
            .while_block => "Unclosed 'while' loop (missing 'done')",
            .case_block => "Unclosed 'case' statement (missing 'esac')",
        };
        try results.append(allocator, .{
            .range = .{
                .start = entry.pos,
                .end = .{ .line = entry.pos.line, .character = entry.pos.character + 2 },
            },
            .severity = .@"error",
            .message = msg,
            .source = "den",
        });
    }
}

fn popBlockMatching(stack: anytype, kind: anytype) ?@TypeOf(stack.items[0]) {
    if (stack.items.len == 0) return null;
    // Search from top for the matching kind
    var idx: usize = stack.items.len;
    while (idx > 0) {
        idx -= 1;
        if (stack.items[idx].kind == kind) {
            // Remove this entry (shift remaining)
            const entry = stack.items[idx];
            std.mem.copyForwards(
                @TypeOf(stack.items[0]),
                stack.items[idx..],
                stack.items[idx + 1 ..],
            );
            stack.items.len -= 1;
            return entry;
        }
    }
    return null;
}

fn firstWord(text: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, text, " \t");
    for (trimmed, 0..) |c, idx| {
        if (c == ' ' or c == '\t' or c == ';' or c == '\n' or c == '(' or c == '{') {
            return trimmed[0..idx];
        }
    }
    return trimmed;
}

/// Check whether `keyword` appears as a whole unquoted shell word (outside
/// comments and quotes) on `line`, so substrings like `"file.txt"` never match `"fi"`.
fn lineContainsKeyword(line: []const u8, keyword: []const u8) bool {
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == '\\' and !in_single and i + 1 < line.len) {
            i += 2;
            continue;
        }
        if (c == '#' and !in_single and !in_double and isCommentStart(line, i)) break;
        if (c == '\'' and !in_double) {
            in_single = !in_single;
            i += 1;
            continue;
        }
        if (c == '"' and !in_single) {
            in_double = !in_double;
            i += 1;
            continue;
        }
        if (!in_single and !in_double and !isShellTokenDelim(c)) {
            const start = i;
            while (i < line.len and !isShellTokenDelim(line[i]) and line[i] != '\'' and line[i] != '"') : (i += 1) {}
            if (std.mem.eql(u8, line[start..i], keyword)) return true;
            continue;
        }
        i += 1;
    }
    return false;
}

fn isShellTokenDelim(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\r', '\n', ';', '|', '&', '(', ')', '{', '}' => true,
        else => false,
    };
}

fn pointerDiff(inner: []const u8, outer: []const u8) usize {
    return @intFromPtr(inner.ptr) -| @intFromPtr(outer.ptr);
}

// ---------------------------------------------------------------------------
// Unknown escape sequences inside double-quoted strings
// ---------------------------------------------------------------------------

fn checkUnknownEscapes(
    text: []const u8,
    allocator: std.mem.Allocator,
    results: *std.ArrayList(Diagnostic),
) !void {
    const valid_escapes = "\\\"$`abfnrtv0!";

    var line: u32 = 0;
    var col: u32 = 0;
    var in_double_quote = false;
    var in_single_quote = false;
    var i: usize = 0;

    while (i < text.len) {
        const c = text[i];

        if (c == '\n') {
            line += 1;
            col = 0;
            i += 1;
            continue;
        }

        if (c == '#' and !in_single_quote and !in_double_quote and isCommentStart(text, i)) {
            while (i < text.len and text[i] != '\n') : (i += 1) {}
            continue;
        }

        if (c == '\\' and !in_single_quote and !in_double_quote and i + 1 < text.len) {
            if (text[i + 1] == '\n') {
                line += 1;
                col = 0;
                i += 2;
            } else {
                const ns = utf16Step(text, i + 1);
                col += 1 + ns.units;
                i += 1 + ns.bytes;
            }
            continue;
        }

        if (c == '\'' and !in_double_quote) {
            in_single_quote = !in_single_quote;
            col += 1;
            i += 1;
            continue;
        }

        if (c == '"' and !in_single_quote) {
            in_double_quote = !in_double_quote;
            col += 1;
            i += 1;
            continue;
        }

        if (c == '\\' and in_double_quote and i + 1 < text.len) {
            const next = text[i + 1];
            if (next == '\n') {
                line += 1;
                col = 0;
                i += 2;
                continue;
            }
            if (std.mem.indexOfScalar(u8, valid_escapes, next) == null) {
                const msg = try std.fmt.allocPrint(allocator, "Unknown escape sequence '\\{c}'", .{next});
                try results.append(allocator, .{
                    .range = .{
                        .start = .{ .line = line, .character = col },
                        .end = .{ .line = line, .character = col + 2 },
                    },
                    .severity = .warning,
                    .message = msg,
                    .source = "den",
                    .owned = true,
                });
            }
            const ns = utf16Step(text, i + 1);
            i += 1 + ns.bytes;
            col += 1 + ns.units;
            continue;
        }

        const step = utf16Step(text, i);
        col += step.units;
        i += step.bytes;
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "detect unmatched single quote" {
    const diags = try getDiagnostics("echo 'hello", std.testing.allocator);
    defer freeDiagnostics(diags, std.testing.allocator);
    try std.testing.expect(diags.len >= 1);
    try std.testing.expectEqualStrings("Unmatched single quote", diags[0].message);
}

test "detect unmatched double quote" {
    const diags = try getDiagnostics("echo \"hello", std.testing.allocator);
    defer freeDiagnostics(diags, std.testing.allocator);
    try std.testing.expect(diags.len >= 1);
    try std.testing.expectEqualStrings("Unmatched double quote", diags[0].message);
}

test "detect unmatched paren" {
    const diags = try getDiagnostics("echo (hello", std.testing.allocator);
    defer freeDiagnostics(diags, std.testing.allocator);
    try std.testing.expect(diags.len >= 1);
    try std.testing.expectEqualStrings("Unmatched opening parenthesis '('", diags[0].message);
}

test "detect unclosed if block" {
    const diags = try getDiagnostics("if true\nthen\n  echo hello\n", std.testing.allocator);
    defer freeDiagnostics(diags, std.testing.allocator);
    try std.testing.expect(diags.len >= 1);
    var found = false;
    for (diags) |d| {
        if (std.mem.eql(u8, d.message, "Unclosed 'if' block (missing 'fi')")) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

test "no diagnostics for well-formed input" {
    const diags = try getDiagnostics("echo 'hello' \"world\"", std.testing.allocator);
    defer freeDiagnostics(diags, std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "detect unknown escape sequence" {
    const diags = try getDiagnostics("echo \"hello \\q world\"", std.testing.allocator);
    defer freeDiagnostics(diags, std.testing.allocator);
    try std.testing.expect(diags.len >= 1);
    try std.testing.expect(std.mem.startsWith(u8, diags[0].message, "Unknown escape sequence"));
}
