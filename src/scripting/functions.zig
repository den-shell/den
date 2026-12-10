const std = @import("std");
const Shell = @import("../shell.zig").Shell;
const compound = @import("../parser/compound.zig");

/// Typed parameter for custom commands (Phase 5.2)
pub const TypedParam = struct {
    name: []const u8,
    type_hint: ?[]const u8 = null, // "string", "int", "float", "bool", "list", "record", "any"
    default_value: ?[]const u8 = null,
    is_flag: bool = false, // --flag(-f) style parameter
    short_flag: ?u8 = null, // Short flag character (e.g. 'f' for -f)
    is_rest: bool = false, // ...rest parameter (collects remaining args)
    is_optional: bool = false, // ? suffix makes param optional
};

/// Function definition
pub const Function = struct {
    name: []const u8,
    body: [][]const u8, // Lines of the function body
    is_exported: bool,
    allocator: std.mem.Allocator,
    /// Typed parameters from `def name [param: type]` syntax (Phase 5.2)
    typed_params: ?[]TypedParam = null,
    /// Return type annotation from `-> type` syntax
    return_type: ?[]const u8 = null,

    pub fn deinit(self: *Function) void {
        self.allocator.free(self.name);
        for (self.body) |line| {
            self.allocator.free(line);
        }
        self.allocator.free(self.body);
        if (self.typed_params) |params| {
            for (params) |p| {
                self.allocator.free(p.name);
                if (p.type_hint) |t| self.allocator.free(t);
                if (p.default_value) |d| self.allocator.free(d);
            }
            self.allocator.free(params);
        }
        if (self.return_type) |rt| self.allocator.free(rt);
    }
};

/// Function call frame (for call stack)
pub const CallFrame = struct {
    function_name: []const u8,
    positional_params: [64]?[]const u8,
    positional_params_count: usize,
    local_vars: std.StringHashMap([]const u8),
    return_requested: bool,
    return_code: i32,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, function_name: []const u8) CallFrame {
        return .{
            .function_name = function_name,
            .positional_params = @splat(null),
            .positional_params_count = 0,
            .local_vars = std.StringHashMap([]const u8).init(allocator),
            .return_requested = false,
            .return_code = 0,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *CallFrame) void {
        // Free positional parameters
        for (self.positional_params) |param_opt| {
            if (param_opt) |param| {
                self.allocator.free(param);
            }
        }

        // Free local variables
        var iter = self.local_vars.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.local_vars.deinit();
    }
};

/// Function manager - handles function storage and execution
pub const FunctionManager = struct {
    pub const max_call_depth: usize = 64;

    allocator: std.mem.Allocator,
    functions: std.StringHashMap(Function),
    call_stack: std.ArrayListUnmanaged(CallFrame), // Lazily allocated, capped at max_call_depth
    call_stack_depth: usize,

    pub fn init(allocator: std.mem.Allocator) FunctionManager {
        return .{
            .allocator = allocator,
            .functions = std.StringHashMap(Function).init(allocator),
            .call_stack = .empty,
            .call_stack_depth = 0,
        };
    }

    pub fn deinit(self: *FunctionManager) void {
        // Free all functions and their keys
        var iter = self.functions.iterator();
        while (iter.next()) |entry| {
            const key = entry.key_ptr.*;
            var func = entry.value_ptr;
            func.deinit();
            self.allocator.free(key);
        }
        self.functions.deinit();

        // Clean up any remaining call frames
        for (self.call_stack.items) |*frame| {
            frame.deinit();
        }
        self.call_stack.deinit(self.allocator);
        self.call_stack_depth = 0;
    }

    /// Define a new function
    pub fn defineFunction(self: *FunctionManager, name: []const u8, body: [][]const u8, is_exported: bool) !void {
        // Create new function. Allocate the pieces separately so we can clean
        // up on failure between allocations.
        const func_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(func_name);
        const func_body = try self.copyBody(body);
        errdefer {
            for (func_body) |line| self.allocator.free(line);
            self.allocator.free(func_body);
        }

        const func = Function{
            .name = func_name,
            .body = func_body,
            .is_exported = is_exported,
            .allocator = self.allocator,
        };

        // Store function, freeing old one if it exists
        const gop = try self.functions.getOrPut(name);
        if (gop.found_existing) {
            // Free old function (including its name and body)
            gop.value_ptr.deinit();
            // Key already exists in map, no need to dupe
        } else {
            // New entry, need to own the key
            gop.key_ptr.* = try self.allocator.dupe(u8, name);
        }
        gop.value_ptr.* = func;
    }

    /// Get a function by name
    pub fn getFunction(self: *FunctionManager, name: []const u8) ?*Function {
        return self.functions.getPtr(name);
    }

    /// Check if a function exists
    pub fn hasFunction(self: *FunctionManager, name: []const u8) bool {
        return self.functions.contains(name);
    }

    /// Remove a function
    pub fn removeFunction(self: *FunctionManager, name: []const u8) void {
        if (self.functions.fetchRemove(name)) |entry| {
            var func = entry.value;
            func.deinit();
            self.allocator.free(entry.key);
        }
    }

    /// Push a new call frame onto the stack
    pub fn pushFrame(self: *FunctionManager, function_name: []const u8, args: []const []const u8) !void {
        if (self.call_stack.items.len >= max_call_depth) {
            return error.CallStackOverflow;
        }

        var frame = CallFrame.init(self.allocator, function_name);
        errdefer frame.deinit();

        // Set positional parameters. If the caller passes more args than
        // positional_params can hold, return an error rather than silently
        // truncating — the function would otherwise see a partial argv.
        if (args.len > frame.positional_params.len) {
            return error.TooManyArguments;
        }
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            frame.positional_params[i] = try self.allocator.dupe(u8, args[i]);
            frame.positional_params_count = i + 1;
        }

        try self.call_stack.append(self.allocator, frame);
        self.call_stack_depth = self.call_stack.items.len;
    }

    /// Pop the current call frame
    pub fn popFrame(self: *FunctionManager) void {
        if (self.call_stack.items.len == 0) return;

        var frame = self.call_stack.pop().?;
        frame.deinit();
        self.call_stack_depth = self.call_stack.items.len;
    }

    /// Get the current call frame
    pub fn currentFrame(self: *FunctionManager) ?*CallFrame {
        if (self.call_stack.items.len == 0) return null;
        return &self.call_stack.items[self.call_stack.items.len - 1];
    }

    /// Execute a function
    pub fn executeFunction(self: *FunctionManager, shell: *Shell, name: []const u8, args: []const []const u8) error{ FunctionNotFound, CallStackOverflow, OutOfMemory, TooManyArguments }!i32 {
        const func = self.getFunction(name) orelse return error.FunctionNotFound;

        // Snapshot the function body before invoking any commands: the body may
        // define additional functions (rehashing `self.functions`) or run
        // `unset -f <name>`, which would invalidate a borrowed `func` pointer.
        const body_snapshot = try self.copyBody(func.body);
        defer {
            for (body_snapshot) |line| self.allocator.free(line);
            self.allocator.free(body_snapshot);
        }

        // Push call frame
        try self.pushFrame(name, args);
        defer self.popFrame();

        // Bind FUNCNAME inside the function's own local frame instead of
        // mutating `shell.environment` with a static literal key (which caused
        // `.rodata` invalid-free on `unset FUNCNAME` / `Shell.deinit` and
        // double-free on mutation).
        self.setLocal("FUNCNAME", name) catch {};

        var exit_code: i32 = 0;

        // Execute the body one complete command at a time. A line that opens
        // a loop, `if`, `case` or group, or ends in `&&` or `|`, is joined with
        // the lines that complete it; the shell runs compound commands
        // wherever they appear in the command.
        var line_num: usize = 0;
        while (line_num < body_snapshot.len) {
            const trimmed = std.mem.trim(u8, body_snapshot[line_num], &std.ascii.whitespace);
            if (trimmed.len == 0 or trimmed[0] == '#') {
                line_num += 1;
                continue;
            }

            const collected = try compound.collectCommand(self.allocator, body_snapshot, line_num);
            defer if (collected.owned) self.allocator.free(collected.text);
            line_num = collected.end + 1;

            shell.executeCommand(collected.text) catch {};
            exit_code = shell.last_exit_code;

            // Check for return
            if (self.currentFrame()) |frame| {
                if (frame.return_requested) {
                    return frame.return_code;
                }
            }
            if (shell.exit_requested) return exit_code;

            // Check errexit
            if (shell.option_errexit and exit_code != 0) {
                return exit_code;
            }
        }

        return exit_code;
    }

    /// Set a local variable in the current function
    pub fn setLocal(self: *FunctionManager, name: []const u8, value: []const u8) !void {
        const frame = self.currentFrame() orelse return error.NotInFunction;

        const duped_val = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(duped_val);

        if (frame.local_vars.getPtr(name)) |existing_val| {
            self.allocator.free(existing_val.*);
            existing_val.* = duped_val;
            return;
        }

        const duped_key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(duped_key);
        try frame.local_vars.put(duped_key, duped_val);
    }

    /// Get a local variable from the current function
    pub fn getLocal(self: *FunctionManager, name: []const u8) ?[]const u8 {
        const frame = self.currentFrame() orelse return null;
        return frame.local_vars.get(name);
    }

    /// Get a positional parameter from the current function
    pub fn getPositionalParam(self: *FunctionManager, index: usize) ?[]const u8 {
        const frame = self.currentFrame() orelse return null;
        if (index >= frame.positional_params_count) return null;
        return frame.positional_params[index];
    }

    /// Request a return from the current function
    pub fn requestReturn(self: *FunctionManager, code: i32) !void {
        const frame = self.currentFrame() orelse return error.NotInFunction;
        frame.return_requested = true;
        frame.return_code = code;
    }

    /// Helper: Copy function body
    fn copyBody(self: *FunctionManager, body: [][]const u8) ![][]const u8 {
        const new_body = try self.allocator.alloc([]const u8, body.len);
        errdefer self.allocator.free(new_body);
        var filled: usize = 0;
        errdefer for (new_body[0..filled]) |line| self.allocator.free(line);
        for (body, 0..) |line, i| {
            new_body[i] = try self.allocator.dupe(u8, line);
            filled = i + 1;
        }
        return new_body;
    }

    /// List all functions. Returns a heap-allocated slice (no silent truncation).
    pub fn listFunctions(self: *FunctionManager) ![][]const u8 {
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer names.deinit(self.allocator);

        var iter = self.functions.iterator();
        while (iter.next()) |entry| {
            try names.append(self.allocator, entry.key_ptr.*);
        }

        return try names.toOwnedSlice(self.allocator);
    }
};

/// Function parser - parses function definitions from script lines
pub const FunctionParser = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) FunctionParser {
        return .{ .allocator = allocator };
    }

    /// Parse function definition: function name { ... } or name() { ... }
    /// Does this line both open and close the function body by itself?
    ///
    /// Quote-aware, so a `{` or `}` inside a string does not count towards the
    /// nesting - `hi() { echo "}"; }` closes at the last brace, not the quoted
    /// one.
    /// The opening `{` of a one-line definition and the `}` that matches it.
    ///
    /// Matching matters rather than taking the last `}` on the line: with the
    /// last one, `g() { echo A; }; h() { echo B; }` gave `g` a body running into
    /// h's definition, and a `}` inside a string -- `g() { echo "}"; }` -- cut
    /// the body short. Quotes and backslash escapes are skipped, in the same
    /// shape as `isSingleLineDefinition`.
    /// How far a line moves the brace nesting, ignoring braces inside quotes.
    ///
    /// The plain count a caller writes by hand sees a `}` in a string, so
    /// `f() { echo "}"; }` looks like it closes one brace too many.
    pub fn braceDelta(line: []const u8) i32 {
        var delta: i32 = 0;
        var in_sq = false;
        var in_dq = false;
        var i: usize = 0;

        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (c == '\\' and !in_sq and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '\'' and !in_dq) {
                in_sq = !in_sq;
            } else if (c == '"' and !in_sq) {
                in_dq = !in_dq;
            } else if (!in_sq and !in_dq) {
                if (c == '{') delta += 1 else if (c == '}') delta -= 1;
            }
        }
        return delta;
    }

    pub fn braceSpan(line: []const u8) ?struct { open: usize, close: usize } {
        var depth: i32 = 0;
        var open_at: ?usize = null;
        var in_sq = false;
        var in_dq = false;
        var i: usize = 0;

        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (c == '\\' and !in_sq and i + 1 < line.len) {
                i += 1;
                continue;
            }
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
                depth += 1;
                if (open_at == null) open_at = i;
            } else if (c == '}') {
                depth -= 1;
                if (depth == 0) {
                    if (open_at) |o| return .{ .open = o, .close = i };
                }
            }
        }
        return null;
    }

    fn isSingleLineDefinition(line: []const u8) bool {
        var depth: i32 = 0;
        var opened = false;
        var in_sq = false;
        var in_dq = false;
        var i: usize = 0;

        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (c == '\\' and !in_sq and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '\'' and !in_dq) {
                in_sq = !in_sq;
            } else if (c == '"' and !in_sq) {
                in_dq = !in_dq;
            } else if (!in_sq and !in_dq) {
                if (c == '{') {
                    depth += 1;
                    opened = true;
                } else if (c == '}') {
                    depth -= 1;
                }
            }
        }

        return opened and depth == 0;
    }

    /// Split one line of shell into statements on its top-level `;`.
    ///
    /// Quotes, nested braces and control-flow words all suppress the split, so
    /// `for x in a b; do echo $x; done` stays one statement and `case` clause
    /// separators (`;;`) are not mistaken for two empty ones.
    fn splitStatements(
        allocator: std.mem.Allocator,
        body: []const u8,
        out: *[1000][]const u8,
    ) !usize {
        var count: usize = 0;
        var cf_depth: u32 = 0;
        var br_depth: u32 = 0;
        var seg_start: usize = 0;
        var in_sq = false;
        var in_dq = false;
        var i: usize = 0;

        while (i < body.len) : (i += 1) {
            const c = body[i];
            if (c == '\\' and !in_sq and i + 1 < body.len) {
                i += 1;
                continue;
            }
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
                br_depth += 1;
            } else if (c == '}' and br_depth > 0) {
                br_depth -= 1;
            }

            if (isControlFlowWord(body, i, "for ") or
                isControlFlowWord(body, i, "while ") or
                isControlFlowWord(body, i, "until ") or
                isControlFlowWord(body, i, "if ") or
                isControlFlowWord(body, i, "case "))
            {
                cf_depth += 1;
            } else if (isControlFlowEnd(body, i, "done") or
                isControlFlowEnd(body, i, "fi") or
                isControlFlowEnd(body, i, "esac"))
            {
                if (cf_depth > 0) cf_depth -= 1;
            }

            if (c == ';' and cf_depth == 0 and br_depth == 0) {
                // `;;` ends a case clause; it is not a statement separator.
                if (i + 1 < body.len and body[i + 1] == ';') {
                    i += 1;
                    continue;
                }
                const part = std.mem.trim(u8, body[seg_start..i], &std.ascii.whitespace);
                if (part.len > 0 and count < out.len) {
                    out[count] = try allocator.dupe(u8, part);
                    count += 1;
                }
                seg_start = i + 1;
            }
        }

        const last = std.mem.trim(u8, body[seg_start..], &std.ascii.whitespace);
        if (last.len > 0 and count < out.len) {
            out[count] = try allocator.dupe(u8, last);
            count += 1;
        }

        return count;
    }

    /// Parse a function definition starting at `lines[start]`.
    ///
    /// `name` and `body` are owned by the caller. `rest` is not: it borrows from
    /// `lines[end]` and holds whatever followed the definition on that line, for
    /// the caller to run as its own command.
    pub fn parseFunction(self: *FunctionParser, lines: [][]const u8, start: usize) !struct { name: []const u8, body: [][]const u8, end: usize, rest: []const u8 } {
        const first_line = std.mem.trim(u8, lines[start], &std.ascii.whitespace);

        var name: []const u8 = undefined;
        var start_line = start;

        // Check for "function name {" syntax
        if (std.mem.startsWith(u8, first_line, "function ")) {
            const after_keyword = std.mem.trim(u8, first_line[9..], &std.ascii.whitespace);

            // Extract function name (everything before { or whitespace)
            const name_end = std.mem.indexOfAny(u8, after_keyword, " \t{") orelse after_keyword.len;
            name = try self.allocator.dupe(u8, after_keyword[0..name_end]);

            // Check if { is on the same line
            if (std.mem.indexOf(u8, first_line, "{")) |_| {
                start_line = start;
            } else {
                start_line = start + 1;
            }
        }
        // Check for "name() {" syntax
        else if (std.mem.indexOf(u8, first_line, "()")) |paren_pos| {
            const name_part = std.mem.trim(u8, first_line[0..paren_pos], &std.ascii.whitespace);
            name = try self.allocator.dupe(u8, name_part);

            // Check if { is on the same line
            if (std.mem.indexOf(u8, first_line, "{")) |_| {
                start_line = start;
            } else {
                start_line = start + 1;
            }
        } else {
            return error.InvalidFunctionSyntax;
        }
        errdefer self.allocator.free(name);

        // A definition that opens and closes on its own line has its whole
        // body between those braces, and the loop below cannot see it: the
        // line carrying `{` is excluded from the body, so `hi() { echo x; }`
        // parsed to a function with no body at all - defined, callable,
        // silent. `source` avoided it by routing one-liners elsewhere; `-c`
        // and a script file argument came straight here.
        if (isSingleLineDefinition(first_line)) {
            const span = braceSpan(first_line) orelse return error.InvalidFunctionSyntax;
            const inner = std.mem.trim(u8, first_line[span.open + 1 .. span.close], &std.ascii.whitespace);

            var single_buf: [1000][]const u8 = undefined;
            const single_count = try splitStatements(self.allocator, inner, &single_buf);
            errdefer for (single_buf[0..single_count]) |s| self.allocator.free(s);

            const body = try self.allocator.alloc([]const u8, single_count);
            @memcpy(body, single_buf[0..single_count]);

            // Anything after the closing brace is a separate command sharing
            // the line, as in `g() { echo hi; }; g`. The caller runs it; it was
            // being dropped, so the definition took effect and the call did not.
            var rest = std.mem.trim(u8, first_line[span.close + 1 ..], &std.ascii.whitespace);
            if (rest.len > 0 and rest[0] == ';') {
                rest = std.mem.trim(u8, rest[1..], &std.ascii.whitespace);
            }

            return .{ .name = name, .body = body, .end = start, .rest = rest };
        }

        // Find matching closing brace using quote-, escape-, comment-, and
        // `${...}`-aware scanning so `echo "}"` or `# {` inside a multiline
        // function body never corrupts the brace depth.
        var body_list: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (body_list.items) |l| self.allocator.free(l);
            body_list.deinit(self.allocator);
        }
        var brace_count: i32 = 0;
        var found_opening = false;
        var i = start_line;
        var in_sq = false;
        var in_dq = false;

        while (i < lines.len) : (i += 1) {
            const line = lines[i];

            // Count braces, remembering where the one that closes the
            // definition sits: a closing line can carry a command after it, as
            // in `}; g`, and that command was being dropped.
            var close_at: ?usize = null;
            var ci: usize = 0;
            while (ci < line.len) : (ci += 1) {
                const c = line[ci];
                if (in_sq) {
                    if (c == '\'') in_sq = false;
                    continue;
                }
                if (c == '\\' and ci + 1 < line.len) {
                    ci += 1;
                    continue;
                }
                if (in_dq) {
                    if (c == '"') in_dq = false;
                    continue;
                }
                if (c == '\'') {
                    in_sq = true;
                    continue;
                }
                if (c == '"') {
                    in_dq = true;
                    continue;
                }
                if (c == '#' and (ci == 0 or line[ci - 1] == ' ' or line[ci - 1] == '\t' or line[ci - 1] == ';')) {
                    break; // rest of line is a comment
                }
                // Skip `${...}` parameter expansion braces
                if (c == '$' and ci + 1 < line.len and line[ci + 1] == '{') {
                    var pe_depth: usize = 1;
                    ci += 2;
                    while (ci < line.len and pe_depth > 0) : (ci += 1) {
                        if (line[ci] == '\\' and ci + 1 < line.len) {
                            ci += 1;
                        } else if (line[ci] == '{') {
                            pe_depth += 1;
                        } else if (line[ci] == '}') {
                            pe_depth -= 1;
                            if (pe_depth == 0) break;
                        }
                    }
                    continue;
                }
                if (c == '{') {
                    brace_count += 1;
                    found_opening = true;
                } else if (c == '}') {
                    brace_count -= 1;
                    if (found_opening and brace_count == 0 and close_at == null) {
                        close_at = ci;
                    }
                }
            }

            // Don't include the opening { line or closing } line in body
            if (i > start_line or (i == start_line and std.mem.indexOf(u8, line, "{") == null)) {
                if (brace_count > 0) {
                    const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
                    if (trimmed.len > 0 and !std.mem.eql(u8, trimmed, "{")) {
                        const duped = try self.allocator.dupe(u8, trimmed);
                        errdefer self.allocator.free(duped);
                        try body_list.append(self.allocator, duped);
                    }
                }
            }

            // Check if we've found the closing brace
            if (found_opening and brace_count == 0) {
                const body = try body_list.toOwnedSlice(self.allocator);

                var rest: []const u8 = "";
                if (close_at) |ca| {
                    rest = std.mem.trim(u8, line[ca + 1 ..], &std.ascii.whitespace);
                    if (rest.len > 0 and rest[0] == ';') {
                        rest = std.mem.trim(u8, rest[1..], &std.ascii.whitespace);
                    }
                }

                return .{
                    .name = name,
                    .body = body,
                    .end = i,
                    .rest = rest,
                };
            }
        }

        return error.UnmatchedBraces;
    }
};

/// Parse a typed parameter list from a `def` command.
///
/// Syntax: `def name [param1: type, param2: type, --flag(-f): bool] -> return_type { ... }`
///
/// Supported parameter forms:
///   `name`            -- untyped positional param
///   `name: type`      -- typed positional param
///   `name = default`  -- param with default value
///   `name?: type`     -- optional param
///   `--flag(-f): bool` -- flag param (bool by default)
///   `...rest`          -- rest param (collects remaining args)
pub fn parseTypedParams(allocator: std.mem.Allocator, input: []const u8) ![]TypedParam {
    const trimmed = std.mem.trim(u8, input, &std.ascii.whitespace);

    // Must start with '[' and end with ']'
    if (trimmed.len < 2 or trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') {
        return error.InvalidParameterSyntax;
    }

    const inner = trimmed[1 .. trimmed.len - 1];

    var params_buf: [32]TypedParam = undefined;
    var param_count: usize = 0;
    errdefer {
        for (params_buf[0..param_count]) |tp| {
            allocator.free(tp.name);
            if (tp.type_hint) |t| allocator.free(t);
            if (tp.default_value) |d| allocator.free(d);
        }
    }

    var parts = std.mem.splitScalar(u8, inner, ',');
    while (parts.next()) |part| {
        const p = std.mem.trim(u8, part, &std.ascii.whitespace);
        if (p.len == 0) continue;

        if (param_count >= params_buf.len) return error.TooManyParameters;

        var param = TypedParam{
            .name = "",
        };
        errdefer {
            if (param.name.len > 0) allocator.free(param.name);
            if (param.type_hint) |t| allocator.free(t);
            if (param.default_value) |d| allocator.free(d);
        }

        // Check for rest param: ...name
        if (std.mem.startsWith(u8, p, "...")) {
            param.is_rest = true;
            const rest_name = std.mem.trim(u8, p[3..], &std.ascii.whitespace);
            param.name = try allocator.dupe(u8, rest_name);
            param.type_hint = try allocator.dupe(u8, "list");
            params_buf[param_count] = param;
            param_count += 1;
            continue;
        }

        // Check for flag param: --flag(-f): type
        if (std.mem.startsWith(u8, p, "--")) {
            param.is_flag = true;

            // Find the flag name (before optional short form or colon)
            const flag_part = p[2..];
            const paren_pos = std.mem.indexOfScalar(u8, flag_part, '(');
            const colon_pos = std.mem.indexOfScalar(u8, flag_part, ':');

            const name_end = paren_pos orelse colon_pos orelse flag_part.len;
            param.name = try allocator.dupe(u8, flag_part[0..name_end]);

            // Parse short flag: (-f) — ensure index pp + 3 is in bounds
            if (paren_pos) |pp| {
                if (pp + 3 < flag_part.len and flag_part[pp + 1] == '-' and flag_part[pp + 3] == ')') {
                    param.short_flag = flag_part[pp + 2];
                }
            }

            // Parse type after colon
            if (colon_pos) |cp| {
                const type_str = std.mem.trim(u8, flag_part[cp + 1 ..], &std.ascii.whitespace);
                param.type_hint = try allocator.dupe(u8, type_str);
            } else {
                param.type_hint = try allocator.dupe(u8, "bool");
            }

            params_buf[param_count] = param;
            param_count += 1;
            continue;
        }

        // Positional param: name[?][: type][ = default]
        var remaining = p;

        // Check for default value: name = default
        const eq_pos = std.mem.indexOf(u8, remaining, " = ");
        if (eq_pos) |ep| {
            param.default_value = try allocator.dupe(u8, std.mem.trim(u8, remaining[ep + 3 ..], &std.ascii.whitespace));
            remaining = remaining[0..ep];
        }

        // Check for type annotation: name: type
        const colon_pos = std.mem.indexOfScalar(u8, remaining, ':');
        if (colon_pos) |cp| {
            param.type_hint = try allocator.dupe(u8, std.mem.trim(u8, remaining[cp + 1 ..], &std.ascii.whitespace));
            remaining = remaining[0..cp];
        }

        // Check for optional marker: name?
        const name_str = std.mem.trim(u8, remaining, &std.ascii.whitespace);
        if (name_str.len > 0 and name_str[name_str.len - 1] == '?') {
            param.is_optional = true;
            param.name = try allocator.dupe(u8, name_str[0 .. name_str.len - 1]);
        } else {
            param.name = try allocator.dupe(u8, name_str);
        }

        params_buf[param_count] = param;
        param_count += 1;
    }

    const result = try allocator.alloc(TypedParam, param_count);
    @memcpy(result, params_buf[0..param_count]);
    return result;
}

/// Parse a return type annotation from ` -> type` in a def line.
/// Returns the type string if found, null otherwise.
pub fn parseReturnType(allocator: std.mem.Allocator, line: []const u8) !?[]const u8 {
    // Look for ` -> ` before the opening `{`
    const brace_pos = std.mem.indexOfScalar(u8, line, '{') orelse line.len;
    const before_brace = line[0..brace_pos];

    if (std.mem.indexOf(u8, before_brace, " -> ")) |arrow_pos| {
        const type_str = std.mem.trim(u8, before_brace[arrow_pos + 4 ..], &std.ascii.whitespace);
        if (type_str.len > 0) {
            return try allocator.dupe(u8, type_str);
        }
    }
    return null;
}

/// Validate arguments against typed parameters at call time.
/// Returns an error message if validation fails, null if OK.
pub fn validateTypedArgs(
    allocator: std.mem.Allocator,
    params: []const TypedParam,
    args: []const []const u8,
) !?[]const u8 {
    // Count required positional params
    var required_count: usize = 0;
    for (params) |p| {
        if (!p.is_flag and !p.is_rest and !p.is_optional and p.default_value == null) {
            required_count += 1;
        }
    }

    // Count provided positional args (excluding flags)
    var provided_positional: usize = 0;
    for (args) |arg| {
        if (!std.mem.startsWith(u8, arg, "--") and !std.mem.startsWith(u8, arg, "-")) {
            provided_positional += 1;
        } else {
            // Check if it's a known flag
            var is_flag = false;
            for (params) |p| {
                if (p.is_flag) {
                    if (std.mem.startsWith(u8, arg, "--")) {
                        const flag_name = arg[2..];
                        if (std.mem.eql(u8, flag_name, p.name)) {
                            is_flag = true;
                            break;
                        }
                    } else if (arg.len == 2 and arg[0] == '-' and p.short_flag != null and arg[1] == p.short_flag.?) {
                        is_flag = true;
                        break;
                    }
                }
            }
            if (!is_flag) provided_positional += 1;
        }
    }

    if (provided_positional < required_count) {
        return try std.fmt.allocPrint(allocator, "missing required argument: expected at least {d} positional arguments, got {d}", .{ required_count, provided_positional });
    }

    return null;
}

// ============================================================================
// Tests
// ============================================================================

test "CallFrame positional_params capacity" {
    // Verify that the fixed-size positional_params array is large enough
    // for typical use cases but bounded to catch abuse.
    const frame = CallFrame.init(std.testing.allocator, "test");
    try std.testing.expect(frame.positional_params.len >= 10);
    try std.testing.expect(frame.positional_params.len <= 1024);
}

test "FunctionDef struct fields" {
    // Ensure Function has the fields we rely on. @hasField is version-agnostic;
    // the raw @typeInfo().fields shape changed across zig releases.
    try std.testing.expect(@hasField(Function, "is_exported"));
}

test "FunctionManager listFunctions is heap-allocated with no truncation" {
    var mgr = FunctionManager.init(std.testing.allocator);
    defer mgr.deinit();

    const names = try mgr.listFunctions();
    defer std.testing.allocator.free(names);

    // Empty manager returns empty slice, but it's properly heap-allocated
    try std.testing.expectEqual(@as(usize, 0), names.len);
}

/// Is a control-flow keyword starting here, at a word boundary?
///
/// Lives here rather than in the shell layer because both the single-line
/// function parser above and `shell/function_definition.zig` split a body on
/// its top-level semicolons and must agree about what a top level is.
pub fn isControlFlowWord(input: []const u8, pos: usize, keyword: []const u8) bool {
    if (pos > 0 and input[pos - 1] != ' ' and input[pos - 1] != '\t' and input[pos - 1] != ';') return false;
    if (pos + keyword.len > input.len) return false;
    return std.mem.eql(u8, input[pos..][0..keyword.len], keyword);
}

/// Is a control-flow closing word (`done`, `fi`, `esac`) at this position?
pub fn isControlFlowEnd(input: []const u8, pos: usize, word: []const u8) bool {
    if (pos > 0 and input[pos - 1] != ' ' and input[pos - 1] != '\t' and input[pos - 1] != ';') return false;
    if (pos + word.len > input.len) return false;
    if (!std.mem.eql(u8, input[pos..][0..word.len], word)) return false;
    if (pos + word.len < input.len) {
        const next = input[pos + word.len];
        return next == ' ' or next == '\t' or next == ';' or next == '\n';
    }
    return true;
}
