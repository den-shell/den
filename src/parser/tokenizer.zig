const std = @import("std");

// ============================================================================
// Compile-time operator lookup table for fast tokenization
// ============================================================================

const OperatorEntry = struct {
    chars: [2]u8,
    token_type: TokenType,
    value: []const u8,
};

/// Whether the word scanned so far is the `name=` or `name+=` that introduces an
/// array assignment, so that a `(` immediately after it begins a value rather
/// than a subshell.
///
/// Without this the scanner ended the word at `a=` and `(` became an `lparen`,
/// which made `a=(x) && echo done` parse as a subshell and swallow the rest of
/// the chain. A standalone `a=(x)` happened to work only because the shell
/// recognised the whole line before the parser ever saw it.
pub fn isArrayAssignPrefix(word: []const u8) bool {
    if (word.len < 2) return false;
    if (word[word.len - 1] != '=') return false;
    const name = if (word.len >= 3 and word[word.len - 2] == '+')
        word[0 .. word.len - 2]
    else
        word[0 .. word.len - 1];
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// Two-character operators lookup table (sorted by first char for binary search)
const two_char_operators = [_]OperatorEntry{
    .{ .chars = .{ '&', '>' }, .token_type = .redirect_both, .value = "&>" },
    .{ .chars = .{ '&', '&' }, .token_type = .and_op, .value = "&&" },
    .{ .chars = .{ '2', '>' }, .token_type = .redirect_err, .value = "2>" },
    .{ .chars = .{ '<', '<' }, .token_type = .heredoc, .value = "<<" },
    .{ .chars = .{ '<', '>' }, .token_type = .redirect_inout, .value = "<>" },
    .{ .chars = .{ '>', '>' }, .token_type = .redirect_append, .value = ">>" },
    .{ .chars = .{ '|', '|' }, .token_type = .or_op, .value = "||" },
};

/// Fast lookup for two-character operators using direct comparison
fn lookupTwoCharOperator(c1: u8, c2: u8) ?OperatorEntry {
    // Use a switch on first character for fast dispatch
    return switch (c1) {
        '&' => if (c2 == '>') two_char_operators[0] else if (c2 == '&') two_char_operators[1] else null,
        '2' => if (c2 == '>') two_char_operators[2] else null,
        '<' => if (c2 == '<') two_char_operators[3] else if (c2 == '>') two_char_operators[4] else null,
        '>' => if (c2 == '>') two_char_operators[5] else null,
        '|' => if (c2 == '|') two_char_operators[6] else null,
        else => null,
    };
}

/// Token types for shell parsing
pub const TokenType = enum {
    word, // Regular word/command
    pipe, // |
    and_op, // &&
    or_op, // ||
    semicolon, // ;
    background, // &
    redirect_out, // >
    redirect_append, // >>
    redirect_clobber, // >|
    redirect_in, // <
    redirect_inout, // <>
    redirect_err, // 2>
    redirect_err_append, // 2>>
    redirect_both, // &>
    redirect_both_append, // &>>
    redirect_fd_dup, // N>&M or N<&M for FD duplication
    heredoc, // <<
    herestring, // <<<
    process_sub_in, // <( for process substitution input
    process_sub_out, // >( for process substitution output
    lparen, // (
    rparen, // )
    newline,
    eof,
    // Control flow keywords
    kw_if,
    kw_then,
    kw_else,
    kw_elif,
    kw_fi,
    kw_for,
    kw_while,
    kw_do,
    kw_done,
    kw_case,
    kw_esac,
    kw_in,
    kw_function,
    // Den extended keywords
    kw_let,
    kw_mut,
    kw_try,
    kw_catch,
    kw_match,
};

pub const Token = struct {
    type: TokenType,
    value: []const u8,
    line: usize,
    column: usize,
    was_quoted: bool = false,
};

pub const Tokenizer = struct {
    input: []const u8,
    pos: usize,
    line: usize,
    column: usize,
    allocator: std.mem.Allocator,
    in_double_bracket: bool,

    pub fn init(allocator: std.mem.Allocator, input: []const u8) Tokenizer {
        return .{
            .input = input,
            .pos = 0,
            .line = 1,
            .column = 1,
            .allocator = allocator,
            .in_double_bracket = false,
        };
    }

    /// Free all allocated token values (words and process substitutions)
    pub fn deinitTokens(self: *Tokenizer, tokens: []const Token) void {
        for (tokens) |token| {
            switch (token.type) {
                // These token types have dynamically allocated values.
                // `parseWord` heap-allocates the value for plain words AND for
                // every keyword it recognizes, so keyword tokens must be freed
                // here too (they only ever originate from `parseWord`).
                .word, .process_sub_in, .process_sub_out, .kw_if, .kw_then, .kw_else, .kw_elif, .kw_fi, .kw_for, .kw_while, .kw_do, .kw_done, .kw_case, .kw_esac, .kw_in, .kw_function, .kw_let, .kw_mut, .kw_try, .kw_catch, .kw_match => {
                    if (token.value.len > 0) {
                        self.allocator.free(token.value);
                    }
                },
                // All other types use static strings or slices from input
                else => {},
            }
        }
        self.allocator.free(tokens);
    }

    pub fn nextToken(self: *Tokenizer) !?Token {
        // Iteratively skip whitespace and `#` comments (avoiding recursive
        // stack overflow on inputs with thousands of comment lines).
        while (true) {
            while (self.pos < self.input.len and std.ascii.isWhitespace(self.input[self.pos])) {
                if (self.input[self.pos] == '\n') {
                    self.line += 1;
                    self.column = 1;
                } else {
                    self.column += 1;
                }
                self.pos += 1;
            }

            if (self.pos < self.input.len and self.input[self.pos] == '#') {
                while (self.pos < self.input.len and self.input[self.pos] != '\n') {
                    self.pos += 1;
                    self.column += 1;
                }
                if (self.pos < self.input.len and self.input[self.pos] == '\n') {
                    self.pos += 1;
                    self.line += 1;
                    self.column = 1;
                }
                continue;
            }
            break;
        }

        if (self.pos >= self.input.len) {
            return Token{
                .type = .eof,
                .value = "",
                .line = self.line,
                .column = self.column,
            };
        }

        const start_line = self.line;
        const start_col = self.column;

        const char = self.input[self.pos];

        // Check for numbered FD redirections (N>&M, N<&M, N>, N>>, N>|, N<, N<>) - not inside [[ ]]
        if (!self.in_double_bracket and std.ascii.isDigit(char)) {
            var lookahead = self.pos + 1;
            while (lookahead < self.input.len and std.ascii.isDigit(self.input[lookahead])) {
                lookahead += 1;
            }
            // N>&M or N<&M
            if (lookahead + 1 < self.input.len) {
                const op = self.input[lookahead .. lookahead + 2];
                if (std.mem.eql(u8, op, ">&") or std.mem.eql(u8, op, "<&")) {
                    const target_start = lookahead + 2;
                    var target_end = target_start;
                    if (target_start < self.input.len) {
                        if (self.input[target_start] == '-') {
                            target_end = target_start + 1;
                        } else {
                            while (target_end < self.input.len and std.ascii.isDigit(self.input[target_end])) {
                                target_end += 1;
                            }
                        }
                    }
                    if (target_end > target_start) {
                        const token_value = self.input[self.pos..target_end];
                        const len = target_end - self.pos;
                        self.pos = target_end;
                        self.column += len;
                        return Token{
                            .type = .redirect_fd_dup,
                            .value = token_value,
                            .line = start_line,
                            .column = start_col,
                        };
                    }
                }
            }
            // Numbered redirections: N>>, N>|, N<>, N>, N< (skipping 2>/2>> which use dedicated tokens)
            if (lookahead < self.input.len and (self.input[lookahead] == '>' or self.input[lookahead] == '<')) {
                const fd_slice = self.input[self.pos..lookahead];
                const is_fd2 = std.mem.eql(u8, fd_slice, "2");
                if (self.input[lookahead] == '>') {
                    if (lookahead + 1 < self.input.len and self.input[lookahead + 1] == '>') {
                        const end_pos = lookahead + 2;
                        const tok_val = self.input[self.pos..end_pos];
                        self.column += end_pos - self.pos;
                        self.pos = end_pos;
                        return Token{
                            .type = if (is_fd2) .redirect_err_append else .redirect_append,
                            .value = tok_val,
                            .line = start_line,
                            .column = start_col,
                        };
                    } else if (lookahead + 1 < self.input.len and self.input[lookahead + 1] == '|') {
                        const end_pos = lookahead + 2;
                        const tok_val = self.input[self.pos..end_pos];
                        self.column += end_pos - self.pos;
                        self.pos = end_pos;
                        return Token{
                            .type = .redirect_clobber,
                            .value = tok_val,
                            .line = start_line,
                            .column = start_col,
                        };
                    } else {
                        const end_pos = lookahead + 1;
                        const tok_val = self.input[self.pos..end_pos];
                        self.column += end_pos - self.pos;
                        self.pos = end_pos;
                        return Token{
                            .type = if (is_fd2) .redirect_err else .redirect_out,
                            .value = tok_val,
                            .line = start_line,
                            .column = start_col,
                        };
                    }
                } else {
                    // '<' — make sure it's not N<< or N<<< (keep those falling through to heredoc)
                    if (lookahead + 1 < self.input.len and self.input[lookahead + 1] == '>') {
                        const end_pos = lookahead + 2;
                        const tok_val = self.input[self.pos..end_pos];
                        self.column += end_pos - self.pos;
                        self.pos = end_pos;
                        return Token{
                            .type = .redirect_inout,
                            .value = tok_val,
                            .line = start_line,
                            .column = start_col,
                        };
                    } else if (lookahead + 1 >= self.input.len or self.input[lookahead + 1] != '<') {
                        const end_pos = lookahead + 1;
                        const tok_val = self.input[self.pos..end_pos];
                        self.column += end_pos - self.pos;
                        self.pos = end_pos;
                        return Token{
                            .type = .redirect_in,
                            .value = tok_val,
                            .line = start_line,
                            .column = start_col,
                        };
                    }
                }
            }
        }

        // Check for operators (multi-character first) using optimized lookup
        if (self.pos + 1 < self.input.len) {
            const c1 = self.input[self.pos];
            const c2 = self.input[self.pos + 1];

            // Fast path: use lookup table for two-char operators
            // Inside [[ ]], skip redirect-like operators (< and > based)
            if (lookupTwoCharOperator(c1, c2)) |op| blk: {
                if (self.in_double_bracket) {
                    // Inside [[ ]], only allow || and && as word tokens (not shell operators)
                    // Also skip redirects
                    if (c1 == '<' or c1 == '>' or (c1 == '2' and c2 == '>')) {
                        break :blk;
                    }
                    if ((c1 == '&' and c2 == '&') or (c1 == '|' and c2 == '|')) {
                        self.pos += 2;
                        self.column += 2;
                        const duped = self.allocator.dupe(u8, op.value) catch break :blk;
                        return Token{
                            .type = .word,
                            .value = duped,
                            .line = start_line,
                            .column = start_col,
                        };
                    }
                }
                // Special case for heredoc/herestring (<<< vs <<- vs <<)
                if (op.token_type == .heredoc) {
                    self.pos += 2;
                    self.column += 2;
                    if (self.pos < self.input.len and self.input[self.pos] == '<') {
                        self.pos += 1;
                        self.column += 1;
                        return Token{
                            .type = .herestring,
                            .value = "<<<",
                            .line = start_line,
                            .column = start_col,
                        };
                    }
                    if (self.pos < self.input.len and self.input[self.pos] == '-') {
                        self.pos += 1;
                        self.column += 1;
                        return Token{
                            .type = .heredoc,
                            .value = "<<-",
                            .line = start_line,
                            .column = start_col,
                        };
                    }
                    return Token{
                        .type = .heredoc,
                        .value = "<<",
                        .line = start_line,
                        .column = start_col,
                    };
                }
                // Special case for 2>> (append stderr). Without this the
                // two-char match consumed `2>` and left a stray `>`, which the
                // parser then read as a redirection with no target.
                if (op.token_type == .redirect_err) {
                    self.pos += 2;
                    self.column += 2;
                    if (self.pos < self.input.len and self.input[self.pos] == '>') {
                        self.pos += 1;
                        self.column += 1;
                        return Token{
                            .type = .redirect_err_append,
                            .value = "2>>",
                            .line = start_line,
                            .column = start_col,
                        };
                    }
                    return Token{
                        .type = .redirect_err,
                        .value = "2>",
                        .line = start_line,
                        .column = start_col,
                    };
                }
                // Special case for &>> (append both stdout+stderr)
                if (op.token_type == .redirect_both) {
                    self.pos += 2;
                    self.column += 2;
                    if (self.pos < self.input.len and self.input[self.pos] == '>') {
                        self.pos += 1;
                        self.column += 1;
                        return Token{
                            .type = .redirect_both_append,
                            .value = "&>>",
                            .line = start_line,
                            .column = start_col,
                        };
                    }
                    return Token{
                        .type = .redirect_both,
                        .value = "&>",
                        .line = start_line,
                        .column = start_col,
                    };
                }
                // All other two-char operators
                self.pos += 2;
                self.column += 2;
                return Token{
                    .type = op.token_type,
                    .value = op.value,
                    .line = start_line,
                    .column = start_col,
                };
            }
        }

        // Single-character operators
        switch (char) {
            '|' => {
                self.pos += 1;
                self.column += 1;
                return Token{
                    .type = .pipe,
                    .value = "|",
                    .line = start_line,
                    .column = start_col,
                };
            },
            ';' => {
                self.pos += 1;
                self.column += 1;
                return Token{
                    .type = .semicolon,
                    .value = ";",
                    .line = start_line,
                    .column = start_col,
                };
            },
            '&' => {
                self.pos += 1;
                self.column += 1;
                return Token{
                    .type = .background,
                    .value = "&",
                    .line = start_line,
                    .column = start_col,
                };
            },
            '>' => {
                // Inside [[ ]], treat > as a word (string comparison operator)
                if (self.in_double_bracket) {
                    self.pos += 1;
                    self.column += 1;
                    const duped = try self.allocator.dupe(u8, ">");
                    return Token{
                        .type = .word,
                        .value = duped,
                        .line = start_line,
                        .column = start_col,
                    };
                }
                // Check for >( process substitution
                if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '(') {
                    // Process substitution >( - read the whole construct
                    return try self.readProcessSubstitution(false, start_line, start_col);
                }
                // Check for >| (force clobber)
                if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '|') {
                    self.pos += 2;
                    self.column += 2;
                    return Token{
                        .type = .redirect_clobber,
                        .value = ">|",
                        .line = start_line,
                        .column = start_col,
                    };
                }
                // Check for >&N (FD duplication, shorthand for 1>&N)
                if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '&') {
                    var target_end = self.pos + 2;
                    if (target_end < self.input.len and self.input[target_end] == '-') {
                        target_end += 1;
                    } else {
                        while (target_end < self.input.len and std.ascii.isDigit(self.input[target_end])) {
                            target_end += 1;
                        }
                    }
                    if (target_end > self.pos + 2) {
                        const token_value = self.input[self.pos..target_end];
                        const len = target_end - self.pos;
                        self.pos = target_end;
                        self.column += len;
                        return Token{
                            .type = .redirect_fd_dup,
                            .value = token_value,
                            .line = start_line,
                            .column = start_col,
                        };
                    }
                }
                self.pos += 1;
                self.column += 1;
                return Token{
                    .type = .redirect_out,
                    .value = ">",
                    .line = start_line,
                    .column = start_col,
                };
            },
            '<' => {
                // Inside [[ ]], treat < as a word (string comparison operator)
                if (self.in_double_bracket) {
                    self.pos += 1;
                    self.column += 1;
                    const duped = try self.allocator.dupe(u8, "<");
                    return Token{
                        .type = .word,
                        .value = duped,
                        .line = start_line,
                        .column = start_col,
                    };
                }
                // Check for <( process substitution
                if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '(') {
                    // Process substitution <( - read the whole construct
                    return try self.readProcessSubstitution(true, start_line, start_col);
                }
                // Check for <&N (FD duplication, shorthand for 0<&N)
                if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '&') {
                    var target_end = self.pos + 2;
                    if (target_end < self.input.len and self.input[target_end] == '-') {
                        target_end += 1;
                    } else {
                        while (target_end < self.input.len and std.ascii.isDigit(self.input[target_end])) {
                            target_end += 1;
                        }
                    }
                    if (target_end > self.pos + 2) {
                        const token_value = self.input[self.pos..target_end];
                        const len = target_end - self.pos;
                        self.pos = target_end;
                        self.column += len;
                        return Token{
                            .type = .redirect_fd_dup,
                            .value = token_value,
                            .line = start_line,
                            .column = start_col,
                        };
                    }
                }
                self.pos += 1;
                self.column += 1;
                return Token{
                    .type = .redirect_in,
                    .value = "<",
                    .line = start_line,
                    .column = start_col,
                };
            },
            '(' => {
                if (self.in_double_bracket) {
                    self.pos += 1;
                    self.column += 1;
                    const duped = try self.allocator.dupe(u8, "(");
                    return Token{
                        .type = .word,
                        .value = duped,
                        .line = start_line,
                        .column = start_col,
                    };
                }
                self.pos += 1;
                self.column += 1;
                return Token{
                    .type = .lparen,
                    .value = "(",
                    .line = start_line,
                    .column = start_col,
                };
            },
            ')' => {
                if (self.in_double_bracket) {
                    self.pos += 1;
                    self.column += 1;
                    const duped = try self.allocator.dupe(u8, ")");
                    return Token{
                        .type = .word,
                        .value = duped,
                        .line = start_line,
                        .column = start_col,
                    };
                }
                self.pos += 1;
                self.column += 1;
                return Token{
                    .type = .rparen,
                    .value = ")",
                    .line = start_line,
                    .column = start_col,
                };
            },
            '\n' => {
                self.pos += 1;
                self.line += 1;
                self.column = 1;
                return Token{
                    .type = .newline,
                    .value = "\n",
                    .line = start_line,
                    .column = start_col,
                };
            },
            else => {
                // Parse a word (may include quotes)
                return try self.parseWord(start_line, start_col);
            },
        }
    }

    fn getKeywordType(self: *Tokenizer, word: []const u8) TokenType {
        _ = self;
        if (std.mem.eql(u8, word, "if")) return .kw_if;
        if (std.mem.eql(u8, word, "then")) return .kw_then;
        if (std.mem.eql(u8, word, "else")) return .kw_else;
        if (std.mem.eql(u8, word, "elif")) return .kw_elif;
        if (std.mem.eql(u8, word, "fi")) return .kw_fi;
        if (std.mem.eql(u8, word, "for")) return .kw_for;
        if (std.mem.eql(u8, word, "while")) return .kw_while;
        if (std.mem.eql(u8, word, "do")) return .kw_do;
        if (std.mem.eql(u8, word, "done")) return .kw_done;
        if (std.mem.eql(u8, word, "case")) return .kw_case;
        if (std.mem.eql(u8, word, "esac")) return .kw_esac;
        if (std.mem.eql(u8, word, "in")) return .kw_in;
        if (std.mem.eql(u8, word, "function")) return .kw_function;
        // Den extended keywords
        if (std.mem.eql(u8, word, "let")) return .kw_let;
        if (std.mem.eql(u8, word, "mut")) return .kw_mut;
        if (std.mem.eql(u8, word, "try")) return .kw_try;
        if (std.mem.eql(u8, word, "catch")) return .kw_catch;
        if (std.mem.eql(u8, word, "match")) return .kw_match;
        return .word;
    }

    const MAX_WORD_BYTES: usize = 16 * 1024 * 1024;

    fn parseWord(self: *Tokenizer, start_line: usize, start_col: usize) !Token {
        var in_single_quote = false;
        var in_double_quote = false;
        var in_ansi_quote = false; // $'...' ANSI-C quoting
        var in_interp_quote = false; // $"..." string interpolation
        var subst_depth: u32 = 0; // Track $(...) / $((...)) nesting depth
        var subst_in_sq = false; // Single-quote state inside $(...)
        var subst_in_dq = false; // Double-quote state inside $(...)
        var brace_depth: u32 = 0; // Track ${...} parameter expansion depth
        var in_backtick = false; // Track `...` command substitution
        var ever_quoted = false; // Track if any quoting was used in this word

        var word_buf: std.ArrayList(u8) = .empty;
        errdefer word_buf.deinit(self.allocator);

        while (self.pos < self.input.len) {
            if (word_buf.items.len >= MAX_WORD_BYTES) return error.WordTooLong;
            const char = self.input[self.pos];

            // Handle backslash escapes (not in regular single quotes, but yes in ANSI quotes)
            if (char == '\\' and (!in_single_quote or in_ansi_quote)) {
                // Inside command substitution ($() or backticks), preserve backslash
                // AND the escaped character together so `\"` or `\)` does not toggle
                // inner quotes or close `subst_depth` prematurely.
                if (subst_depth > 0 or in_backtick) {
                    if (subst_depth > 0 and subst_in_sq) {
                        try word_buf.append(self.allocator, '\\');
                        self.pos += 1;
                        self.column += 1;
                        continue;
                    }
                    try word_buf.append(self.allocator, '\\');
                    self.pos += 1;
                    self.column += 1;
                    if (self.pos < self.input.len) {
                        try word_buf.append(self.allocator, self.input[self.pos]);
                        self.pos += 1;
                        self.column += 1;
                    }
                    continue;
                }
                if (self.pos + 1 < self.input.len) {
                    const next_char = self.input[self.pos + 1];
                    if (in_ansi_quote) {
                        if (next_char == 'x' and self.pos + 3 < self.input.len) {
                            const h1 = self.input[self.pos + 2];
                            const h2 = self.input[self.pos + 3];
                            if (std.ascii.isHex(h1) and std.ascii.isHex(h2)) {
                                const hex_str = self.input[self.pos + 2 .. self.pos + 4];
                                const byte = std.fmt.parseInt(u8, hex_str, 16) catch 0;
                                self.pos += 4;
                                self.column += 4;
                                try word_buf.append(self.allocator, byte);
                                continue;
                            }
                        }
                        if (next_char >= '0' and next_char <= '7') {
                            var oct_end = self.pos + 1;
                            while (oct_end < self.input.len and oct_end < self.pos + 4 and
                                self.input[oct_end] >= '0' and self.input[oct_end] <= '7')
                            {
                                oct_end += 1;
                            }
                            const oct_str = self.input[self.pos + 1 .. oct_end];
                            const val = std.fmt.parseInt(u16, oct_str, 8) catch 0;
                            const advance = oct_end - self.pos;
                            self.pos = oct_end;
                            self.column += advance;
                            try word_buf.append(self.allocator, @truncate(val));
                            continue;
                        }
                        if (next_char == 'u' and self.pos + 5 < self.input.len) {
                            var hex_end = self.pos + 2;
                            while (hex_end < self.input.len and hex_end < self.pos + 6 and
                                std.ascii.isHex(self.input[hex_end]))
                            {
                                hex_end += 1;
                            }
                            if (hex_end > self.pos + 2) {
                                const hex_str = self.input[self.pos + 2 .. hex_end];
                                const codepoint = std.fmt.parseInt(u21, hex_str, 16) catch 0;
                                const advance = hex_end - self.pos;
                                self.pos = hex_end;
                                self.column += advance;
                                var utf8_buf: [4]u8 = undefined;
                                const utf8_len = std.unicode.utf8Encode(codepoint, &utf8_buf) catch blk: {
                                    utf8_buf[0] = 0xEF;
                                    utf8_buf[1] = 0xBF;
                                    utf8_buf[2] = 0xBD;
                                    break :blk 3;
                                };
                                try word_buf.appendSlice(self.allocator, utf8_buf[0..utf8_len]);
                                continue;
                            }
                        }
                        if (next_char == 'c' and self.pos + 2 < self.input.len) {
                            const ctrl_src = self.input[self.pos + 2];
                            const byte: u8 = std.ascii.toUpper(ctrl_src) ^ 0x40;
                            self.pos += 3;
                            self.column += 3;
                            try word_buf.append(self.allocator, byte);
                            continue;
                        }
                        self.pos += 2;
                        self.column += 2;
                        const result = self.processAnsiEscape(next_char);
                        try word_buf.append(self.allocator, result);
                    } else if (in_double_quote) {
                        if (next_char == '$' or next_char == '`') {
                            self.pos += 2;
                            self.column += 2;
                            try word_buf.append(self.allocator, '\\');
                            try word_buf.append(self.allocator, next_char);
                        } else if (next_char == '"' or next_char == '\\' or next_char == '\n') {
                            self.pos += 2;
                            self.column += 2;
                            if (next_char != '\n') {
                                try word_buf.append(self.allocator, next_char);
                            }
                        } else {
                            try word_buf.append(self.allocator, '\\');
                            self.pos += 1;
                            self.column += 1;
                        }
                    } else {
                        self.pos += 2;
                        self.column += 2;
                        if (next_char == '$' or next_char == '`') {
                            try word_buf.append(self.allocator, '\\');
                            try word_buf.append(self.allocator, next_char);
                        } else {
                            try word_buf.append(self.allocator, next_char);
                        }
                    }
                } else {
                    self.pos += 1;
                    self.column += 1;
                }
                continue;
            }

            // Check for $' ANSI-C quoting start
            if (char == '$' and !in_single_quote and !in_double_quote and !in_ansi_quote and !in_interp_quote and subst_depth == 0 and !in_backtick) {
                if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '\'') {
                    in_ansi_quote = true;
                    ever_quoted = true;
                    self.pos += 2; // Skip $'
                    self.column += 2;
                    continue;
                }
                if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '"') {
                    in_interp_quote = true;
                    in_double_quote = true;
                    ever_quoted = true;
                    try word_buf.appendSlice(self.allocator, "$\"");
                    self.pos += 2; // Skip $"
                    self.column += 2;
                    continue;
                }
            }

            // Handle quotes inside $(...) separately from outer quote state so
            // `"$(echo ')')"` doesn't terminate subst_depth on the quoted `)`.
            if (subst_depth > 0) {
                if (char == '\'' and !subst_in_dq) {
                    subst_in_sq = !subst_in_sq;
                    try word_buf.append(self.allocator, char);
                    self.pos += 1;
                    self.column += 1;
                    continue;
                }
                if (char == '"' and !subst_in_sq) {
                    subst_in_dq = !subst_in_dq;
                    try word_buf.append(self.allocator, char);
                    self.pos += 1;
                    self.column += 1;
                    continue;
                }
            }

            // Handle outer quotes
            if (char == '\'' and !in_double_quote and subst_depth == 0) {
                if (in_ansi_quote) {
                    in_ansi_quote = false;
                } else {
                    if (!in_single_quote and !in_backtick) ever_quoted = true;
                    in_single_quote = !in_single_quote;
                }
                if (in_backtick) {
                    try word_buf.append(self.allocator, char);
                }
                self.pos += 1;
                self.column += 1;
                continue;
            }

            if (char == '"' and !in_single_quote and !in_ansi_quote and subst_depth == 0) {
                if (in_interp_quote and in_double_quote) {
                    in_double_quote = false;
                    in_interp_quote = false;
                    try word_buf.append(self.allocator, '"');
                    self.pos += 1;
                    self.column += 1;
                    continue;
                }
                if (in_backtick) {
                    try word_buf.append(self.allocator, char);
                    self.pos += 1;
                    self.column += 1;
                    continue;
                }
                if (!in_double_quote) ever_quoted = true;
                in_double_quote = !in_double_quote;
                self.pos += 1;
                self.column += 1;
                continue;
            }

            // Track $(), ${}, and backticks even inside double quotes
            if (!in_single_quote and !in_ansi_quote) {
                if (char == '`' and (subst_depth == 0 or !subst_in_sq)) {
                    in_backtick = !in_backtick;
                    try word_buf.append(self.allocator, char);
                    self.pos += 1;
                    self.column += 1;
                    continue;
                }
                if (char == '{' and (subst_depth == 0 or (!subst_in_sq and !subst_in_dq))) {
                    if (word_buf.items.len > 0 and word_buf.items[word_buf.items.len - 1] == '$') {
                        brace_depth += 1;
                    } else if (brace_depth > 0) {
                        brace_depth += 1;
                    }
                } else if (char == '}' and brace_depth > 0 and (subst_depth == 0 or (!subst_in_sq and !subst_in_dq))) {
                    brace_depth -= 1;
                } else if (char == '(' and !(subst_depth > 0 and (subst_in_sq or subst_in_dq))) {
                    if (word_buf.items.len > 0 and word_buf.items[word_buf.items.len - 1] == '$') {
                        subst_depth += 1;
                    } else if (subst_depth > 0) {
                        subst_depth += 1;
                    } else if (!in_double_quote and !in_backtick and brace_depth == 0) {
                        if (isArrayAssignPrefix(word_buf.items)) {
                            var depth: usize = 0;
                            var quote: u8 = 0;
                            while (self.pos < self.input.len) {
                                const c = self.input[self.pos];
                                if (quote != 0) {
                                    if (c == quote) quote = 0;
                                } else if (c == '\'' or c == '"') {
                                    quote = c;
                                } else if (c == '(') {
                                    depth += 1;
                                } else if (c == ')') {
                                    depth -= 1;
                                }
                                try word_buf.append(self.allocator, c);
                                self.pos += 1;
                                self.column += 1;
                                if (quote == 0 and c == ')' and depth == 0) break;
                            }
                            continue;
                        }
                        break;
                    }
                } else if (char == ')' and !(subst_depth > 0 and (subst_in_sq or subst_in_dq))) {
                    if (subst_depth > 0) {
                        subst_depth -= 1;
                        if (subst_depth == 0) {
                            subst_in_sq = false;
                            subst_in_dq = false;
                        }
                    } else if (!in_double_quote and !in_backtick and brace_depth == 0) {
                        break;
                    }
                } else if (!in_double_quote and subst_depth == 0 and brace_depth == 0 and !in_backtick) {
                    if (std.ascii.isWhitespace(char) or
                        char == '|' or char == ';' or char == '&' or
                        char == '>' or char == '<')
                    {
                        break;
                    }
                }
            }

            if (in_single_quote and subst_depth == 0 and brace_depth == 0 and !in_backtick and (char == '$' or char == '`')) {
                try word_buf.append(self.allocator, '\\');
                try word_buf.append(self.allocator, char);
            } else if ((in_single_quote or in_double_quote) and subst_depth == 0 and brace_depth == 0 and !in_backtick and (char == '*' or char == '?' or char == '[' or char == '{')) {
                if ((char == '?' or char == '*') and word_buf.items.len > 0 and word_buf.items[word_buf.items.len - 1] == '$') {
                    try word_buf.append(self.allocator, char);
                } else {
                    try word_buf.append(self.allocator, '\\');
                    try word_buf.append(self.allocator, char);
                }
            } else {
                try word_buf.append(self.allocator, char);
            }

            self.pos += 1;
            self.column += 1;
        }

        const word = try word_buf.toOwnedSlice(self.allocator);

        const token_type = if (ever_quoted)
            TokenType.word
        else
            self.getKeywordType(word);

        return Token{
            .type = token_type,
            .value = word,
            .line = start_line,
            .column = start_col,
            .was_quoted = ever_quoted,
        };
    }

    /// Process ANSI-C escape sequences for $'...' quoting
    fn processAnsiEscape(self: *Tokenizer, char: u8) u8 {
        _ = self;
        return switch (char) {
            'a' => 0x07, // Alert (bell)
            'b' => 0x08, // Backspace
            'e', 'E' => 0x1B, // Escape
            'f' => 0x0C, // Form feed
            'n' => 0x0A, // Newline
            'r' => 0x0D, // Carriage return
            't' => 0x09, // Horizontal tab
            'v' => 0x0B, // Vertical tab
            '\\' => '\\', // Backslash
            '\'' => '\'', // Single quote
            '"' => '"', // Double quote
            '?' => '?', // Question mark
            '0' => 0x00, // Null (simplified - full octal would need more parsing)
            else => char, // Unknown escape - return as is
        };
    }

    /// Read a process substitution <(...) or >(...)
    /// Returns the entire construct including the delimiters as the token value
    fn readProcessSubstitution(self: *Tokenizer, is_input: bool, start_line: usize, start_col: usize) !Token {
        const start_pos = self.pos;

        // Skip the < or > and the (
        self.pos += 2;
        self.column += 2;

        // Track nesting level of parentheses
        var depth: u32 = 1;
        var in_single_quote = false;
        var in_double_quote = false;

        while (self.pos < self.input.len and depth > 0) {
            const c = self.input[self.pos];

            if (in_single_quote) {
                if (c == '\'') {
                    in_single_quote = false;
                }
            } else if (in_double_quote) {
                if (c == '\\' and self.pos + 1 < self.input.len) {
                    // Skip escaped character inside double quotes entirely
                    // This correctly handles \\" (escaped backslash before quote)
                    if (c == '\n') {
                        self.line += 1;
                        self.column = 1;
                    } else {
                        self.column += 1;
                    }
                    self.pos += 1;
                    // The escaped char will be handled by the newline/column
                    // tracking below, then we continue
                } else if (c == '"') {
                    in_double_quote = false;
                }
            } else {
                if (c == '\\' and self.pos + 1 < self.input.len) {
                    self.column += 1;
                    self.pos += 1;
                    const esc = self.input[self.pos];
                    if (esc == '\n') {
                        self.line += 1;
                        self.column = 1;
                    } else {
                        self.column += 1;
                    }
                    self.pos += 1;
                    continue;
                }
                switch (c) {
                    '\'' => in_single_quote = true,
                    '"' => in_double_quote = true,
                    '(' => depth += 1,
                    ')' => depth -= 1,
                    else => {},
                }
            }

            if (c == '\n') {
                self.line += 1;
                self.column = 1;
            } else {
                self.column += 1;
            }

            if (depth > 0) {
                self.pos += 1;
            }
        }

        if (depth == 0) {
            // Include the closing paren
            self.pos += 1;
            self.column += 1;
        }

        // Get the full token value including delimiters
        const value = self.input[start_pos..self.pos];
        const duped_value = try self.allocator.dupe(u8, value);

        return Token{
            .type = if (is_input) .process_sub_in else .process_sub_out,
            .value = duped_value,
            .line = start_line,
            .column = start_col,
        };
    }

    pub fn tokenize(self: *Tokenizer) ![]Token {
        var tokens_list: std.ArrayList(Token) = .empty;
        errdefer {
            for (tokens_list.items) |token| {
                switch (token.type) {
                    .word, .process_sub_in, .process_sub_out, .kw_if, .kw_then, .kw_else, .kw_elif, .kw_fi, .kw_for, .kw_while, .kw_do, .kw_done, .kw_case, .kw_esac, .kw_in, .kw_function, .kw_let, .kw_mut, .kw_try, .kw_catch, .kw_match => {
                        self.allocator.free(token.value);
                    },
                    else => {},
                }
            }
            tokens_list.deinit(self.allocator);
        }

        while (try self.nextToken()) |token| {
            if (token.type == .eof) break;
            if (token.type == .newline) continue;

            if (token.type == .word) {
                if (std.mem.eql(u8, token.value, "[[")) {
                    self.in_double_bracket = true;
                } else if (std.mem.eql(u8, token.value, "]]")) {
                    self.in_double_bracket = false;
                }
            }

            try tokens_list.append(self.allocator, token);
        }

        return try tokens_list.toOwnedSlice(self.allocator);
    }
};

test "tokenizer basic" {
    const allocator = std.testing.allocator;

    var tokenizer = Tokenizer.init(allocator, "echo hello");
    const tokens = try tokenizer.tokenize();
    defer tokenizer.deinitTokens(tokens);

    try std.testing.expectEqual(@as(usize, 2), tokens.len);
    try std.testing.expectEqual(TokenType.word, tokens[0].type);
    try std.testing.expectEqualStrings("echo", tokens[0].value);
    try std.testing.expectEqual(TokenType.word, tokens[1].type);
    try std.testing.expectEqualStrings("hello", tokens[1].value);
}

test "tokenizer pipe" {
    const allocator = std.testing.allocator;

    var tokenizer = Tokenizer.init(allocator, "ls | grep foo");
    const tokens = try tokenizer.tokenize();
    defer tokenizer.deinitTokens(tokens);

    try std.testing.expectEqual(@as(usize, 4), tokens.len);
    try std.testing.expectEqual(TokenType.word, tokens[0].type);
    try std.testing.expectEqual(TokenType.pipe, tokens[1].type);
    try std.testing.expectEqual(TokenType.word, tokens[2].type);
    try std.testing.expectEqual(TokenType.word, tokens[3].type);
}

test "tokenizer operators" {
    const allocator = std.testing.allocator;

    var tokenizer = Tokenizer.init(allocator, "cmd1 && cmd2 || cmd3");
    const tokens = try tokenizer.tokenize();
    defer tokenizer.deinitTokens(tokens);

    try std.testing.expectEqual(@as(usize, 5), tokens.len);
    try std.testing.expectEqual(TokenType.and_op, tokens[1].type);
    try std.testing.expectEqual(TokenType.or_op, tokens[3].type);
}

test "tokenizer ANSI-C \\u escape with invalid codepoint emits U+FFFD" {
    const allocator = std.testing.allocator;

    // 0xD800 is a surrogate half — not a valid Unicode scalar value.
    // Previously `catch 1` would emit 1 byte of uninitialized memory; now we
    // emit the U+FFFD replacement character (0xEF 0xBF 0xBD).
    var tokenizer = Tokenizer.init(allocator, "echo $'\\uD800'");
    const tokens = try tokenizer.tokenize();
    defer tokenizer.deinitTokens(tokens);

    // Should tokenize successfully (no crash), with the ANSI-C word containing
    // the replacement character bytes.
    try std.testing.expect(tokens.len >= 2);

    // Find the ANSI-C token (after 'echo')
    var found_replacement = false;
    for (tokens) |tok| {
        if (tok.value.len >= 3) {
            // Search for the U+FFFD byte sequence
            if (std.mem.indexOf(u8, tok.value, "\xEF\xBF\xBD") != null) {
                found_replacement = true;
                break;
            }
        }
    }
    try std.testing.expect(found_replacement);
}

test "tokenizer ANSI-C valid \\u escape" {
    const allocator = std.testing.allocator;

    // U+0041 = 'A'
    var tokenizer = Tokenizer.init(allocator, "echo $'\\u0041'");
    const tokens = try tokenizer.tokenize();
    defer tokenizer.deinitTokens(tokens);

    try std.testing.expect(tokens.len >= 2);
    // The ANSI-C word should contain 'A'
    var found_A = false;
    for (tokens) |tok| {
        if (std.mem.indexOfScalar(u8, tok.value, 'A') != null) {
            found_A = true;
            break;
        }
    }
    try std.testing.expect(found_A);
}
