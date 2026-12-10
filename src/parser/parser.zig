const std = @import("std");
const tokenizer_mod = @import("tokenizer.zig");
const types = @import("../types/mod.zig");

const Tokenizer = tokenizer_mod.Tokenizer;
const Token = tokenizer_mod.Token;
const TokenType = tokenizer_mod.TokenType;

pub const Parser = struct {
    allocator: std.mem.Allocator,
    tokens: []Token,
    pos: usize,

    pub fn init(allocator: std.mem.Allocator, tokens: []Token) Parser {
        return .{
            .allocator = allocator,
            .tokens = tokens,
            .pos = 0,
        };
    }

    /// Whether a token can serve as a file-target for a redirection.
    /// A plain word is the common case; a process substitution `<(...)`/`>(...)`
    /// is also valid (`cat < <(echo hi)`), where the construct's raw value is
    /// later expanded to a `/dev/fd/N` path by the expander.
    fn isRedirTarget(token_type: TokenType) bool {
        return switch (token_type) {
            .word, .process_sub_in, .process_sub_out => true,
            else => false,
        };
    }

    /// Parse an optional leading FD number from a redirection token such as
    /// `"3>"`, `"3>>"`, `"3<"` (returning `default_fd` when no digits precede the op).
    fn parseLeadingFd(token_value: []const u8, default_fd: u32) !u32 {
        var digit_end: usize = 0;
        while (digit_end < token_value.len and std.ascii.isDigit(token_value[digit_end])) : (digit_end += 1) {}
        if (digit_end == 0) return default_fd;
        return std.fmt.parseInt(u32, token_value[0..digit_end], 10) catch error.InvalidFileDescriptor;
    }

    pub fn parse(self: *Parser) !types.CommandChain {
        var commands_list: std.ArrayList(types.ParsedCommand) = .empty;
        errdefer {
            for (commands_list.items) |*cmd| cmd.deinit(self.allocator);
            commands_list.deinit(self.allocator);
        }

        var operators_list: std.ArrayList(types.Operator) = .empty;
        errdefer operators_list.deinit(self.allocator);

        // Parse first command
        var first_cmd = try self.parseCommand();
        errdefer first_cmd.deinit(self.allocator);
        try commands_list.append(self.allocator, first_cmd);

        // Parse chains with operators
        while (self.pos < self.tokens.len) {
            const token = self.tokens[self.pos];

            const op: types.Operator = switch (token.type) {
                .pipe => .pipe,
                .and_op => .and_op,
                .or_op => .or_op,
                .semicolon => .semicolon,
                .background => .background,
                else => break,
            };

            self.pos += 1; // Consume operator
            try operators_list.append(self.allocator, op);

            // Background operator (and trailing semicolon) can be at end of input;
            // if another command follows (`cmd1 & cmd2`), keep parsing it.
            if (op == .background) {
                if (self.pos >= self.tokens.len) break;
                if (self.tokens[self.pos].type == .rparen) break;
            }

            if (self.pos >= self.tokens.len) {
                return error.UnexpectedEndOfInput;
            }

            var next_cmd = try self.parseCommand();
            errdefer next_cmd.deinit(self.allocator);
            try commands_list.append(self.allocator, next_cmd);
        }

        // A stray paren left unconsumed means the line did not parse.
        if (self.pos < self.tokens.len) {
            switch (self.tokens[self.pos].type) {
                .lparen, .rparen => return error.UnexpectedToken,
                else => {},
            }
        }

        const commands = try commands_list.toOwnedSlice(self.allocator);
        errdefer {
            for (commands) |*cmd| cmd.deinit(self.allocator);
            self.allocator.free(commands);
        }
        const operators = try operators_list.toOwnedSlice(self.allocator);

        return types.CommandChain{
            .commands = commands,
            .operators = operators,
        };
    }

    fn parseCommand(self: *Parser) !types.ParsedCommand {
        var args_list: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (args_list.items) |arg| self.allocator.free(arg);
            args_list.deinit(self.allocator);
        }

        var quoted_list: std.ArrayList(bool) = .empty;
        errdefer quoted_list.deinit(self.allocator);

        var redir_list: std.ArrayList(types.Redirection) = .empty;
        errdefer {
            for (redir_list.items) |r| self.allocator.free(r.target);
            redir_list.deinit(self.allocator);
        }

        var command_name: ?[]const u8 = null;
        errdefer if (command_name) |n| self.allocator.free(n);

        while (self.pos < self.tokens.len) {
            const token = self.tokens[self.pos];

            switch (token.type) {
                .word, .process_sub_in, .process_sub_out, .kw_if, .kw_then, .kw_else, .kw_elif, .kw_fi, .kw_for, .kw_while, .kw_do, .kw_done, .kw_case, .kw_esac, .kw_in, .kw_function, .kw_let, .kw_mut, .kw_try, .kw_catch, .kw_match => {
                    const value = try self.allocator.dupe(u8, token.value);
                    errdefer self.allocator.free(value);
                    if (command_name == null) {
                        command_name = value;
                    } else {
                        try args_list.append(self.allocator, value);
                        try quoted_list.append(self.allocator, token.was_quoted);
                    }
                    self.pos += 1;
                },
                .redirect_out => {
                    const fd = try parseLeadingFd(token.value, 1);
                    self.pos += 1;
                    if (self.pos >= self.tokens.len or !isRedirTarget(self.tokens[self.pos].type)) {
                        return error.RedirectionMissingTarget;
                    }
                    const target = try self.allocator.dupe(u8, self.tokens[self.pos].value);
                    errdefer self.allocator.free(target);
                    try redir_list.append(self.allocator, .{
                        .kind = .output_truncate,
                        .fd = fd,
                        .target = target,
                    });
                    self.pos += 1;
                },
                .redirect_clobber => {
                    const fd = try parseLeadingFd(token.value, 1);
                    self.pos += 1;
                    if (self.pos >= self.tokens.len or !isRedirTarget(self.tokens[self.pos].type)) {
                        return error.RedirectionMissingTarget;
                    }
                    const target = try self.allocator.dupe(u8, self.tokens[self.pos].value);
                    errdefer self.allocator.free(target);
                    try redir_list.append(self.allocator, .{
                        .kind = .output_clobber,
                        .fd = fd,
                        .target = target,
                    });
                    self.pos += 1;
                },
                .redirect_append => {
                    const fd = try parseLeadingFd(token.value, 1);
                    self.pos += 1;
                    if (self.pos >= self.tokens.len or !isRedirTarget(self.tokens[self.pos].type)) {
                        return error.RedirectionMissingTarget;
                    }
                    const target = try self.allocator.dupe(u8, self.tokens[self.pos].value);
                    errdefer self.allocator.free(target);
                    try redir_list.append(self.allocator, .{
                        .kind = .output_append,
                        .fd = fd,
                        .target = target,
                    });
                    self.pos += 1;
                },
                .redirect_in => {
                    const fd = try parseLeadingFd(token.value, 0);
                    self.pos += 1;
                    if (self.pos >= self.tokens.len or !isRedirTarget(self.tokens[self.pos].type)) {
                        return error.RedirectionMissingTarget;
                    }
                    const target = try self.allocator.dupe(u8, self.tokens[self.pos].value);
                    errdefer self.allocator.free(target);
                    try redir_list.append(self.allocator, .{
                        .kind = .input,
                        .fd = fd,
                        .target = target,
                    });
                    self.pos += 1;
                },
                .redirect_inout => {
                    const fd = try parseLeadingFd(token.value, 0);
                    self.pos += 1;
                    if (self.pos >= self.tokens.len or !isRedirTarget(self.tokens[self.pos].type)) {
                        return error.RedirectionMissingTarget;
                    }
                    const target = try self.allocator.dupe(u8, self.tokens[self.pos].value);
                    errdefer self.allocator.free(target);
                    try redir_list.append(self.allocator, .{
                        .kind = .input_output,
                        .fd = fd,
                        .target = target,
                    });
                    self.pos += 1;
                },
                .redirect_err => {
                    self.pos += 1;
                    if (self.pos >= self.tokens.len or !isRedirTarget(self.tokens[self.pos].type)) {
                        return error.RedirectionMissingTarget;
                    }
                    const target = try self.allocator.dupe(u8, self.tokens[self.pos].value);
                    errdefer self.allocator.free(target);
                    try redir_list.append(self.allocator, .{
                        .kind = .output_truncate,
                        .fd = 2,
                        .target = target,
                    });
                    self.pos += 1;
                },
                .redirect_err_append => {
                    self.pos += 1;
                    if (self.pos >= self.tokens.len or !isRedirTarget(self.tokens[self.pos].type)) {
                        return error.RedirectionMissingTarget;
                    }
                    const target = try self.allocator.dupe(u8, self.tokens[self.pos].value);
                    errdefer self.allocator.free(target);
                    try redir_list.append(self.allocator, .{
                        .kind = .output_append,
                        .fd = 2,
                        .target = target,
                    });
                    self.pos += 1;
                },
                .heredoc => {
                    self.pos += 1;
                    if (self.pos >= self.tokens.len or self.tokens[self.pos].type != .word) {
                        return error.RedirectionMissingTarget;
                    }
                    const delimiter = try self.allocator.dupe(u8, self.tokens[self.pos].value);
                    errdefer self.allocator.free(delimiter);
                    try redir_list.append(self.allocator, .{
                        .kind = .heredoc,
                        .fd = 0,
                        .target = delimiter,
                    });
                    self.pos += 1;
                },
                .herestring => {
                    self.pos += 1;
                    if (self.pos >= self.tokens.len or self.tokens[self.pos].type != .word) {
                        return error.RedirectionMissingTarget;
                    }
                    const content = try self.allocator.dupe(u8, self.tokens[self.pos].value);
                    errdefer self.allocator.free(content);
                    try redir_list.append(self.allocator, .{
                        .kind = .herestring,
                        .fd = 0,
                        .target = content,
                    });
                    self.pos += 1;
                },
                .redirect_both => {
                    self.pos += 1;
                    if (self.pos >= self.tokens.len or !isRedirTarget(self.tokens[self.pos].type)) {
                        return error.RedirectionMissingTarget;
                    }
                    const target = try self.allocator.dupe(u8, self.tokens[self.pos].value);
                    errdefer self.allocator.free(target);
                    const dup_target = try self.allocator.dupe(u8, "1");
                    errdefer self.allocator.free(dup_target);
                    try redir_list.append(self.allocator, .{
                        .kind = .output_truncate,
                        .fd = 1,
                        .target = target,
                    });
                    try redir_list.append(self.allocator, .{
                        .kind = .fd_duplicate,
                        .fd = 2,
                        .target = dup_target,
                    });
                    self.pos += 1;
                },
                .redirect_both_append => {
                    self.pos += 1;
                    if (self.pos >= self.tokens.len or !isRedirTarget(self.tokens[self.pos].type)) {
                        return error.RedirectionMissingTarget;
                    }
                    const target = try self.allocator.dupe(u8, self.tokens[self.pos].value);
                    errdefer self.allocator.free(target);
                    const dup_target = try self.allocator.dupe(u8, "1");
                    errdefer self.allocator.free(dup_target);
                    try redir_list.append(self.allocator, .{
                        .kind = .output_append,
                        .fd = 1,
                        .target = target,
                    });
                    try redir_list.append(self.allocator, .{
                        .kind = .fd_duplicate,
                        .fd = 2,
                        .target = dup_target,
                    });
                    self.pos += 1;
                },
                .redirect_fd_dup => {
                    const token_value = self.tokens[self.pos].value;

                    var op_pos: usize = 0;
                    while (op_pos + 1 < token_value.len) : (op_pos += 1) {
                        if ((token_value[op_pos] == '>' or token_value[op_pos] == '<') and
                            token_value[op_pos + 1] == '&')
                        {
                            break;
                        }
                    }
                    if (op_pos + 1 >= token_value.len) return error.InvalidFileDescriptor;

                    const source_fd_str = token_value[0..op_pos];
                    const source_fd = if (source_fd_str.len == 0)
                        (if (token_value[op_pos] == '>') @as(u32, 1) else @as(u32, 0))
                    else
                        std.fmt.parseInt(u32, source_fd_str, 10) catch {
                            return error.InvalidFileDescriptor;
                        };

                    const target_fd_str = token_value[op_pos + 2 ..];

                    if (std.mem.eql(u8, target_fd_str, "-")) {
                        const dash = try self.allocator.dupe(u8, "-");
                        errdefer self.allocator.free(dash);
                        try redir_list.append(self.allocator, .{
                            .kind = .fd_close,
                            .fd = source_fd,
                            .target = dash,
                        });
                    } else {
                        const target_fd_int = std.fmt.parseInt(i32, target_fd_str, 10) catch {
                            return error.InvalidFileDescriptor;
                        };
                        const fd_str = try std.fmt.allocPrint(self.allocator, "{d}", .{target_fd_int});
                        errdefer self.allocator.free(fd_str);
                        try redir_list.append(self.allocator, .{
                            .kind = .fd_duplicate,
                            .fd = source_fd,
                            .target = fd_str,
                        });
                    }
                    self.pos += 1;
                },
                else => break,
            }
        }

        if (command_name == null) {
            if (redir_list.items.len > 0) {
                command_name = try self.allocator.dupe(u8, "");
            } else {
                return error.EmptyCommand;
            }
        }

        const args = try args_list.toOwnedSlice(self.allocator);
        errdefer {
            for (args) |arg| self.allocator.free(arg);
            self.allocator.free(args);
        }
        const quoted_args = try quoted_list.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(quoted_args);
        const redirections = try redir_list.toOwnedSlice(self.allocator);

        return types.ParsedCommand{
            .name = command_name.?,
            .args = args,
            .redirections = redirections,
            .type = .external,
            .quoted_args = quoted_args,
        };
    }
};

test "parser basic command" {
    const allocator = std.testing.allocator;

    var t = Tokenizer.init(allocator, "echo hello world");
    const tokens = try t.tokenize();
    defer t.deinitTokens(tokens);

    var p = Parser.init(allocator, tokens);
    var chain = try p.parse();
    defer chain.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), chain.commands.len);
    try std.testing.expectEqualStrings("echo", chain.commands[0].name);
    try std.testing.expectEqual(@as(usize, 2), chain.commands[0].args.len);
    try std.testing.expectEqualStrings("hello", chain.commands[0].args[0]);
}

test "parser pipeline" {
    const allocator = std.testing.allocator;

    var t = Tokenizer.init(allocator, "ls | grep foo");
    const tokens = try t.tokenize();
    defer t.deinitTokens(tokens);

    var p = Parser.init(allocator, tokens);
    var chain = try p.parse();
    defer chain.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), chain.commands.len);
    try std.testing.expectEqual(@as(usize, 1), chain.operators.len);
    try std.testing.expectEqual(types.Operator.pipe, chain.operators[0]);
}

test "parser fd redirect with 2>&1" {
    const allocator = std.testing.allocator;

    var t = Tokenizer.init(allocator, "cmd 2>&1");
    const tokens = try t.tokenize();
    defer t.deinitTokens(tokens);

    var p = Parser.init(allocator, tokens);
    var chain = try p.parse();
    defer chain.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), chain.commands.len);
    try std.testing.expectEqual(@as(usize, 1), chain.commands[0].redirections.len);
    try std.testing.expectEqual(@as(u32, 2), chain.commands[0].redirections[0].fd);
}

test "parser fd redirect default source >&" {
    const allocator = std.testing.allocator;

    var t = Tokenizer.init(allocator, "cmd >&2");
    const tokens = try t.tokenize();
    defer t.deinitTokens(tokens);

    var p = Parser.init(allocator, tokens);
    var chain = try p.parse();
    defer chain.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), chain.commands.len);
    try std.testing.expectEqual(@as(usize, 1), chain.commands[0].redirections.len);
    // Default source for >& is fd 1 (stdout)
    try std.testing.expectEqual(@as(u32, 1), chain.commands[0].redirections[0].fd);
}
