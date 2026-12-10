const std = @import("std");
const cmd_exp = @import("../shell/command_expansion.zig");
const builtin = @import("builtin");
const Shell = @import("../shell.zig").Shell;
const IO = @import("../utils/io.zig").IO;
const expansion_mod = @import("../utils/expansion.zig");
const Expansion = expansion_mod.Expansion;
const removeQuotes = expansion_mod.removeQuotes;
const BraceExpander = @import("../utils/brace.zig").BraceExpander;
const Glob = @import("../utils/glob.zig").Glob;

/// Control flow statement type
pub const ControlFlowType = enum {
    if_statement,
    while_loop,
    for_loop,
    case_statement,
    until_loop,
    select_menu,
    c_style_for_loop,
};

/// If statement structure
pub const IfStatement = struct {
    condition: []const u8,
    then_body: [][]const u8,
    elif_clauses: []ElifClause,
    else_body: ?[][]const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *IfStatement) void {
        self.allocator.free(self.condition);
        for (self.then_body) |line| {
            self.allocator.free(line);
        }
        self.allocator.free(self.then_body);

        for (self.elif_clauses) |*clause| {
            self.allocator.free(clause.condition);
            for (clause.body) |line| {
                self.allocator.free(line);
            }
            self.allocator.free(clause.body);
        }
        self.allocator.free(self.elif_clauses);

        if (self.else_body) |body| {
            for (body) |line| {
                self.allocator.free(line);
            }
            self.allocator.free(body);
        }
    }
};

pub const ElifClause = struct {
    condition: []const u8,
    body: [][]const u8,
};

/// While/Until loop structure
pub const WhileLoop = struct {
    condition: []const u8,
    body: [][]const u8,
    is_until: bool, // true for until, false for while
    allocator: std.mem.Allocator,

    pub fn deinit(self: *WhileLoop) void {
        self.allocator.free(self.condition);
        for (self.body) |line| {
            self.allocator.free(line);
        }
        self.allocator.free(self.body);
    }
};

/// For loop structure (traditional: for var in items)
pub const ForLoop = struct {
    variable: []const u8,
    items: [][]const u8,
    body: [][]const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ForLoop) void {
        self.allocator.free(self.variable);
        for (self.items) |item| {
            self.allocator.free(item);
        }
        self.allocator.free(self.items);
        for (self.body) |line| {
            self.allocator.free(line);
        }
        self.allocator.free(self.body);
    }
};

/// C-style for loop structure (for (init; condition; update))
pub const CStyleForLoop = struct {
    init: ?[]const u8, // Initial statement (e.g., i=0)
    condition: ?[]const u8, // Condition to check (e.g., i<10)
    update: ?[]const u8, // Update statement (e.g., i++)
    body: [][]const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *CStyleForLoop) void {
        if (self.init) |init| {
            self.allocator.free(init);
        }
        if (self.condition) |condition| {
            self.allocator.free(condition);
        }
        if (self.update) |update| {
            self.allocator.free(update);
        }
        for (self.body) |line| {
            self.allocator.free(line);
        }
        self.allocator.free(self.body);
    }
};

/// Select menu structure for interactive selection
pub const SelectMenu = struct {
    variable: []const u8, // Variable to store selected item
    items: [][]const u8, // Menu items
    body: [][]const u8, // Body to execute for each selection
    prompt: []const u8, // PS3 prompt (default: "#? ")
    allocator: std.mem.Allocator,

    pub fn deinit(self: *SelectMenu) void {
        self.allocator.free(self.variable);
        for (self.items) |item| {
            self.allocator.free(item);
        }
        self.allocator.free(self.items);
        for (self.body) |line| {
            self.allocator.free(line);
        }
        self.allocator.free(self.body);
        self.allocator.free(self.prompt);
    }
};

/// Case statement structure
pub const CaseStatement = struct {
    value: []const u8,
    cases: []CaseClause,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *CaseStatement) void {
        self.allocator.free(self.value);
        for (self.cases) |*case_clause| {
            for (case_clause.patterns) |pattern| {
                self.allocator.free(pattern);
            }
            self.allocator.free(case_clause.patterns);
            for (case_clause.body) |line| {
                self.allocator.free(line);
            }
            self.allocator.free(case_clause.body);
        }
        self.allocator.free(self.cases);
    }
};

/// Case clause terminator - determines behavior after executing a case
pub const CaseTerminator = enum {
    /// ;; - Normal termination, stop checking patterns
    normal,
    /// ;& - Fallthrough, execute next case body unconditionally
    fallthrough,
    /// ;;& - Continue, test next pattern(s)
    continue_testing,
};

pub const CaseClause = struct {
    patterns: [][]const u8,
    body: [][]const u8,
    terminator: CaseTerminator = .normal,
};

/// Turn a case pattern (already expanded, quotes still in place) into a glob
/// for `globMatch`: quotes are removed and every glob character they protected
/// is backslash-escaped, so it only matches itself.
pub fn quotedPatternToGlob(allocator: std.mem.Allocator, pattern: []const u8) ![]const u8 {
    if (std.mem.indexOfAny(u8, pattern, "'\"\\") == null) return pattern;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        const c = pattern[i];
        if (in_single) {
            if (c == '\'') {
                in_single = false;
                continue;
            }
        } else if (c == '\'' and !in_double) {
            in_single = true;
            continue;
        } else if (c == '"') {
            in_double = !in_double;
            continue;
        } else if (c == '\\' and i + 1 < pattern.len) {
            // Keep an escape as an escape; inside double quotes only \ " $ `
            // are escapes, anything else is a literal backslash.
            const next = pattern[i + 1];
            if (!in_double or next == '\\' or next == '"' or next == '$' or next == '`') {
                i += 1;
                try out.append(allocator, '\\');
                try out.append(allocator, next);
                continue;
            }
        }
        if ((in_single or in_double) and (c == '*' or c == '?' or c == '[' or c == ']' or c == '\\')) {
            try out.append(allocator, '\\');
        }
        try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

/// Control flow executor
pub const ControlFlowExecutor = struct {
    shell: *Shell,
    allocator: std.mem.Allocator,
    break_levels: u32,
    continue_levels: u32,

    pub fn init(shell: *Shell) ControlFlowExecutor {
        return .{
            .shell = shell,
            .allocator = shell.allocator,
            .break_levels = 0,
            .continue_levels = 0,
        };
    }

    /// Execute if statement
    pub fn executeIf(self: *ControlFlowExecutor, stmt: *IfStatement) !i32 {
        // Evaluate main condition
        const condition_result = self.evaluateCondition(stmt.condition);

        if (condition_result) {
            // Execute then body
            return self.executeBody(stmt.then_body);
        }

        // Check elif clauses
        for (stmt.elif_clauses) |elif| {
            const elif_result = self.evaluateCondition(elif.condition);
            if (elif_result) {
                return self.executeBody(elif.body);
            }
        }

        // Execute else body if present
        if (stmt.else_body) |else_body| {
            return self.executeBody(else_body);
        }

        return 0;
    }

    /// Execute while loop
    pub fn executeWhile(self: *ControlFlowExecutor, loop: *WhileLoop) !i32 {
        var last_exit: i32 = 0;
        self.shell.loop_depth += 1;
        defer self.shell.loop_depth -= 1;

        while (true) {
            const condition_result = self.evaluateCondition(loop.condition);
            if (self.unwinding()) return last_exit;

            // For while: continue if true, for until: continue if false
            const should_continue = if (loop.is_until) !condition_result else condition_result;

            if (!should_continue) break;

            last_exit = self.executeBody(loop.body);
            if (self.unwinding()) return last_exit;

            // Check for break
            if (self.break_levels > 0) {
                self.break_levels -= 1;
                if (self.break_levels > 0) return last_exit; // Still need to break outer loops
                break;
            }

            // Handle continue
            if (self.continue_levels > 0) {
                self.continue_levels -= 1;
                if (self.continue_levels > 0) return last_exit; // Continue outer loop
                continue;
            }

            // Check errexit
            if (self.shell.option_errexit and last_exit != 0) {
                break;
            }
        }

        return last_exit;
    }

    /// Execute for loop with array expansion support.
    /// Supports: `for i in a b c`, `for i in ${arr[@]}`, `for i in "${arr[@]}"`
    pub fn executeFor(self: *ControlFlowExecutor, loop: *ForLoop) !i32 {
        var last_exit: i32 = 0;
        self.shell.loop_depth += 1;
        defer self.shell.loop_depth -= 1;

        // Track quote metadata per expanded item so quoted items like "*.txt"
        // or elements of "${arr[@]}" are never subjected to pathname globbing.
        const ExpandedItem = struct {
            value: []const u8,
            quoted: bool,
        };

        var expanded_items = std.ArrayList(ExpandedItem).empty;
        defer {
            for (expanded_items.items) |item| {
                self.allocator.free(item.value);
            }
            expanded_items.deinit(self.allocator);
        }

        // Build positional params from function call frame or shell
        var pp_slice: [64][]const u8 = undefined;
        const pp = self.collectPositionalParams(&pp_slice);
        const pp_count = pp.len;

        // The shared builder, which is what connects a command substitution back
        // to den. Built by hand here, it had no shell reference and no
        // `exec_command_fn`, so `$(...)` in a for list fell back to running the
        // text under /bin/sh: `for k in $(bindkey -l)` answered
        // `/bin/sh: bindkey: command not found`, and den's functions, aliases and
        // builtins were all invisible to it.
        var storage: cmd_exp.ExpanderStorage = .{};
        var expander = cmd_exp.makeExpander(self.shell, &storage);
        const ifs_val = expander.environment.get("IFS") orelse " \t\n";

        for (loop.items) |item| {
            // Single-quoted literal item: no variable/brace expansion, no word
            // splitting, and no globbing.
            if (item.len >= 2 and item[0] == '\'' and item[item.len - 1] == '\'' and
                std.mem.indexOfScalar(u8, item[1 .. item.len - 1], '\'') == null)
            {
                try expanded_items.append(self.allocator, .{
                    .value = try self.allocator.dupe(u8, item[1 .. item.len - 1]),
                    .quoted = true,
                });
                continue;
            }

            const is_double_quoted = item.len >= 2 and item[0] == '"' and item[item.len - 1] == '"';

            // A *quoted* `$@` reference yields one item per positional parameter,
            // whatever text surrounds it.
            if (is_double_quoted) {
                const at_body = item[1 .. item.len - 1];
                if (cmd_exp.findAtReference(at_body)) |ref| {
                    if (expansion_mod.positionalFields(&expander, ref.content) != null) {
                        var at_fields = std.ArrayList([]const u8).empty;
                        defer {
                            for (at_fields.items) |f| self.allocator.free(f);
                            at_fields.deinit(self.allocator);
                        }
                        try cmd_exp.appendAtFields(self.shell, &expander, at_body, &at_fields);
                        for (at_fields.items) |f| {
                            try expanded_items.append(self.allocator, .{
                                .value = try self.allocator.dupe(u8, f),
                                .quoted = true,
                            });
                        }
                        continue;
                    }
                }
            }
            // Special case: "$*" or $* - all params joined by first char of IFS (or split if unquoted)
            if (std.mem.eql(u8, item, "\"$*\"") or std.mem.eql(u8, item, "$*")) {
                const quoted_star = item[0] == '"';
                if (pp_count > 0) {
                    if (quoted_star) {
                        var buf = std.ArrayList(u8).empty;
                        errdefer buf.deinit(self.allocator);
                        for (pp_slice[0..pp_count], 0..) |p, pi| {
                            if (pi > 0 and ifs_val.len > 0) {
                                try buf.append(self.allocator, ifs_val[0]);
                            }
                            try buf.appendSlice(self.allocator, p);
                        }
                        try expanded_items.append(self.allocator, .{
                            .value = try buf.toOwnedSlice(self.allocator),
                            .quoted = true,
                        });
                    } else {
                        for (pp_slice[0..pp_count]) |p| {
                            if (ifs_val.len > 0 and std.mem.indexOfAny(u8, p, ifs_val) != null) {
                                var word_iter = std.mem.tokenizeAny(u8, p, ifs_val);
                                while (word_iter.next()) |w| {
                                    try expanded_items.append(self.allocator, .{
                                        .value = try self.allocator.dupe(u8, w),
                                        .quoted = false,
                                    });
                                }
                            } else {
                                try expanded_items.append(self.allocator, .{
                                    .value = try self.allocator.dupe(u8, p),
                                    .quoted = false,
                                });
                            }
                        }
                    }
                }
                continue;
            }
            // Check for range expression: N..M or N..<M (unquoted only)
            if (!is_double_quoted and std.mem.indexOf(u8, item, "..") != null and
                std.mem.indexOfScalar(u8, item, '{') == null)
            {
                const expanded_item = expander.expand(item) catch item;
                defer if (expanded_item.ptr != item.ptr) self.allocator.free(expanded_item);

                if (std.mem.indexOf(u8, expanded_item, "..")) |exp_dot_pos| {
                    const exclusive = exp_dot_pos + 2 < expanded_item.len and expanded_item[exp_dot_pos + 2] == '<';
                    const end_start = if (exclusive) exp_dot_pos + 3 else exp_dot_pos + 2;
                    const start_str = std.mem.trim(u8, expanded_item[0..exp_dot_pos], &std.ascii.whitespace);
                    const end_str = std.mem.trim(u8, expanded_item[end_start..], &std.ascii.whitespace);

                    if (std.fmt.parseInt(i64, start_str, 10)) |range_start| {
                        if (std.fmt.parseInt(i64, end_str, 10)) |range_end| {
                            const start128: i128 = range_start;
                            const end128: i128 = range_end;
                            const step: i128 = if (start128 <= end128) 1 else -1;
                            const stop128: i128 = if (exclusive) end128 else end128 + step;
                            const dist: u128 = if (step > 0)
                                (if (stop128 > start128) @intCast(stop128 - start128) else 0)
                            else
                                (if (start128 > stop128) @intCast(start128 - stop128) else 0);
                            const max_range_items: u128 = 100_000;
                            if (dist > max_range_items) {
                                IO.eprint("den: for range exceeds maximum of {d} items\n", .{max_range_items}) catch {};
                                return error.OutOfMemory;
                            }
                            var val: i128 = start128;
                            while ((step > 0 and val < stop128) or (step < 0 and val > stop128)) : (val += step) {
                                var buf: [32]u8 = undefined;
                                const num_str = std.fmt.bufPrint(&buf, "{d}", .{@as(i64, @intCast(val))}) catch continue;
                                try expanded_items.append(self.allocator, .{
                                    .value = try self.allocator.dupe(u8, num_str),
                                    .quoted = true,
                                });
                            }
                            continue;
                        } else |_| {}
                    } else |_| {}
                }
            }

            // Check if item is a direct array expansion: ${arr[@]}, "${arr[@]}",
            // ${!arr[@]}, ${arr[*]}, "${arr[*]}". Expand directly from the array
            // storage so quoted "${arr[@]}" preserves elements containing spaces
            // without word splitting or globbing.
            const arr_check = if (is_double_quoted) item[1 .. item.len - 1] else item;
            if (arr_check.len >= 6 and std.mem.startsWith(u8, arr_check, "${") and arr_check[arr_check.len - 1] == '}' and
                (std.mem.endsWith(u8, arr_check, "[@]}") or std.mem.endsWith(u8, arr_check, "[*]}")))
            {
                const is_at = std.mem.endsWith(u8, arr_check, "[@]}");
                const inner = arr_check[2 .. arr_check.len - 4];
                const is_keys = inner.len > 1 and inner[0] == '!';
                const arr_name = if (is_keys) inner[1..] else inner;

                var elem_list = std.ArrayList([]const u8).empty;
                defer {
                    for (elem_list.items) |e| self.allocator.free(e);
                    elem_list.deinit(self.allocator);
                }
                var found_array = false;
                if (self.shell.arrays.get(arr_name)) |arr| {
                    found_array = true;
                    if (is_keys) {
                        for (arr.indices) |idx| {
                            try elem_list.append(self.allocator, try std.fmt.allocPrint(self.allocator, "{d}", .{idx}));
                        }
                    } else {
                        for (arr.values) |v| {
                            try elem_list.append(self.allocator, try self.allocator.dupe(u8, v));
                        }
                    }
                } else if (self.shell.assoc_arrays.get(arr_name)) |assoc| {
                    found_array = true;
                    var ait = assoc.iterator();
                    while (ait.next()) |entry| {
                        const s = if (is_keys) entry.key_ptr.* else entry.value_ptr.*;
                        try elem_list.append(self.allocator, try self.allocator.dupe(u8, s));
                    }
                }

                if (found_array) {
                    if (is_double_quoted and !is_at) {
                        // "${arr[*]}": single joined field with first char of IFS
                        if (elem_list.items.len > 0) {
                            var joined = std.ArrayList(u8).empty;
                            errdefer joined.deinit(self.allocator);
                            for (elem_list.items, 0..) |e, ei_idx| {
                                if (ei_idx > 0 and ifs_val.len > 0) try joined.append(self.allocator, ifs_val[0]);
                                try joined.appendSlice(self.allocator, e);
                            }
                            try expanded_items.append(self.allocator, .{
                                .value = try joined.toOwnedSlice(self.allocator),
                                .quoted = true,
                            });
                        }
                    } else if (is_double_quoted) {
                        // "${arr[@]}": one quoted item per element, no splitting or globbing
                        for (elem_list.items) |e| {
                            try expanded_items.append(self.allocator, .{
                                .value = try self.allocator.dupe(u8, e),
                                .quoted = true,
                            });
                        }
                    } else {
                        // Unquoted ${arr[@]} / ${arr[*]}: IFS word-split each element
                        for (elem_list.items) |e| {
                            if (ifs_val.len > 0) {
                                var word_iter = std.mem.tokenizeAny(u8, e, ifs_val);
                                while (word_iter.next()) |w| {
                                    try expanded_items.append(self.allocator, .{
                                        .value = try self.allocator.dupe(u8, w),
                                        .quoted = false,
                                    });
                                }
                            } else if (e.len > 0) {
                                try expanded_items.append(self.allocator, .{
                                    .value = try self.allocator.dupe(u8, e),
                                    .quoted = false,
                                });
                            }
                        }
                    }
                    continue;
                }
            }

            if (std.mem.indexOf(u8, arr_check, "${") != null and
                (std.mem.indexOf(u8, arr_check, "[@]") != null or std.mem.indexOf(u8, arr_check, "[*]") != null))
            {
                // Complex/embedded array expansion fallback
                const expanded = expander.expand(arr_check) catch arr_check;
                defer if (expanded.ptr != arr_check.ptr) self.allocator.free(expanded);

                if (is_double_quoted) {
                    try expanded_items.append(self.allocator, .{
                        .value = try self.allocator.dupe(u8, expanded),
                        .quoted = true,
                    });
                } else {
                    var word_iter = std.mem.tokenizeAny(u8, expanded, ifs_val);
                    while (word_iter.next()) |word| {
                        try expanded_items.append(self.allocator, .{
                            .value = try self.allocator.dupe(u8, word),
                            .quoted = false,
                        });
                    }
                }
            } else {
                // Regular item: for unquoted items with braces ({a,b,c} or {1..5}),
                // run BraceExpander before variable/glob expansion.
                var pre_items = std.ArrayList([]const u8).empty;
                defer {
                    for (pre_items.items) |pi_str| self.allocator.free(pi_str);
                    pre_items.deinit(self.allocator);
                }

                if (!is_double_quoted and std.mem.indexOfScalar(u8, item, '{') != null and
                    !std.mem.startsWith(u8, item, "${") and
                    (std.mem.indexOfScalar(u8, item, ',') != null or std.mem.indexOf(u8, item, "..") != null))
                {
                    var brace_exp = BraceExpander.init(self.allocator);
                    if (brace_exp.expand(item)) |brace_results| {
                        defer self.allocator.free(brace_results);
                        for (brace_results) |br| {
                            try pre_items.append(self.allocator, br);
                        }
                    } else |_| {
                        try pre_items.append(self.allocator, try self.allocator.dupe(u8, item));
                    }
                } else {
                    const expand_input = if (is_double_quoted) item[1 .. item.len - 1] else item;
                    try pre_items.append(self.allocator, try self.allocator.dupe(u8, expand_input));
                }

                for (pre_items.items) |expand_input| {
                    const expanded = expander.expand(expand_input) catch expand_input;
                    const expanded_owned = expanded.ptr != expand_input.ptr;

                    const has_var_ref = std.mem.indexOfScalar(u8, expand_input, '$') != null or
                        std.mem.indexOfScalar(u8, expand_input, '`') != null;
                    if (!is_double_quoted and has_var_ref and ifs_val.len > 0 and std.mem.indexOfAny(u8, expanded, ifs_val) != null) {
                        var word_iter = std.mem.tokenizeAny(u8, expanded, ifs_val);
                        while (word_iter.next()) |word| {
                            try expanded_items.append(self.allocator, .{
                                .value = try self.allocator.dupe(u8, word),
                                .quoted = false,
                            });
                        }
                        if (expanded_owned) self.allocator.free(expanded);
                    } else if (!is_double_quoted and std.mem.indexOfScalar(u8, expanded, '{') != null and
                        (std.mem.indexOfScalar(u8, expanded, ',') != null or std.mem.indexOf(u8, expanded, "..") != null))
                    {
                        // Handle brace expansion after variable expansion (e.g. {1..$n})
                        var brace_exp = BraceExpander.init(self.allocator);
                        if (brace_exp.expand(expanded)) |brace_results| {
                            defer self.allocator.free(brace_results);
                            for (brace_results) |br| {
                                try expanded_items.append(self.allocator, .{
                                    .value = br,
                                    .quoted = false,
                                });
                            }
                            if (expanded_owned) self.allocator.free(expanded);
                        } else |_| {
                            if (expanded_owned) {
                                try expanded_items.append(self.allocator, .{ .value = expanded, .quoted = false });
                            } else {
                                try expanded_items.append(self.allocator, .{
                                    .value = try self.allocator.dupe(u8, expand_input),
                                    .quoted = false,
                                });
                            }
                        }
                    } else if (expanded_owned) {
                        try expanded_items.append(self.allocator, .{
                            .value = expanded,
                            .quoted = is_double_quoted,
                        });
                    } else {
                        try expanded_items.append(self.allocator, .{
                            .value = try self.allocator.dupe(u8, expand_input),
                            .quoted = is_double_quoted,
                        });
                    }
                }
            }
        }

        // Glob-expand ONLY unquoted items that contain glob characters.
        var glob_expanded: std.ArrayListUnmanaged([]const u8) = .empty;
        defer glob_expanded.deinit(self.allocator);
        var glob_matches: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            for (glob_matches.items) |m| self.allocator.free(m);
            glob_matches.deinit(self.allocator);
        }
        // Get cwd for glob expansion
        var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len);
        const cwd = if (cwd_ptr) |p| std.mem.sliceTo(@as([*:0]u8, @ptrCast(p)), 0) else ".";

        for (expanded_items.items) |ei| {
            if (ei.quoted) {
                try glob_expanded.append(self.allocator, ei.value);
                continue;
            }
            var glob_inst = Glob.init(self.allocator);
            glob_inst.qualifiers_enabled = self.shell.config.zsh.enabled and self.shell.config.zsh.glob_qualifiers;
            if (glob_inst.hasGlobChars(ei.value)) {
                const matches = glob_inst.expand(ei.value, cwd) catch {
                    try glob_expanded.append(self.allocator, ei.value);
                    continue;
                };
                defer self.allocator.free(matches);
                if (matches.len == 1 and std.mem.eql(u8, matches[0], ei.value)) {
                    // No matches — keep original pattern
                    try glob_expanded.append(self.allocator, ei.value);
                    self.allocator.free(matches[0]);
                } else {
                    try glob_matches.ensureUnusedCapacity(self.allocator, matches.len);
                    for (matches) |m| {
                        glob_matches.appendAssumeCapacity(m);
                        try glob_expanded.append(self.allocator, m);
                    }
                }
            } else {
                try glob_expanded.append(self.allocator, ei.value);
            }
        }

        for (glob_expanded.items) |item| {
            try self.setLoopVariable(loop.variable, item);

            last_exit = self.executeBody(loop.body);
            if (self.unwinding()) return last_exit;

            // Check for break
            if (self.break_levels > 0) {
                self.break_levels -= 1;
                if (self.break_levels > 0) return last_exit; // Still need to break outer loops
                break;
            }

            // Handle continue
            if (self.continue_levels > 0) {
                self.continue_levels -= 1;
                if (self.continue_levels > 0) return last_exit; // Continue outer loop
                continue;
            }

            // Check errexit
            if (self.shell.option_errexit and last_exit != 0) {
                break;
            }
        }

        return last_exit;
    }

    /// Execute C-style for loop: for ((init; condition; update))
    pub fn executeCStyleFor(self: *ControlFlowExecutor, loop: *CStyleForLoop) !i32 {
        var last_exit: i32 = 0;
        self.shell.loop_depth += 1;
        defer self.shell.loop_depth -= 1;

        // Execute initialization as an arithmetic expression (if present)
        if (loop.init) |init_stmt| {
            _ = try self.evaluateArithmeticExpression(init_stmt);
        }

        // Loop while condition is true
        while (true) {
            // Check condition (if present, default to true if omitted)
            if (loop.condition) |condition| {
                const condition_result = try self.evaluateArithmeticCondition(condition);
                if (!condition_result) break;
            }

            // Execute body
            last_exit = self.executeBody(loop.body);
            if (self.unwinding()) return last_exit;

            // Check for break
            if (self.break_levels > 0) {
                self.break_levels -= 1;
                if (self.break_levels > 0) return last_exit; // Still need to break outer loops
                break;
            }

            // Execute update as an arithmetic expression (before checking continue, to match C semantics)
            if (loop.update) |update| {
                _ = try self.evaluateArithmeticExpression(update);
            }

            // Handle continue (after update)
            if (self.continue_levels > 0) {
                self.continue_levels -= 1;
                if (self.continue_levels > 0) return last_exit; // Continue outer loop
                continue;
            }

            // Check errexit
            if (self.shell.option_errexit and last_exit != 0) {
                break;
            }
        }

        return last_exit;
    }

    /// Execute select menu for interactive selection
    pub fn executeSelect(self: *ControlFlowExecutor, menu: *SelectMenu) !i32 {
        var last_exit: i32 = 0;
        self.shell.loop_depth += 1;
        defer self.shell.loop_depth -= 1;
        const stdin_handle = if (comptime builtin.os.tag == .windows) @import("windows_compat").GetStdHandle(@import("windows_compat").STD_INPUT_HANDLE) orelse return error.Unexpected else std.posix.STDIN_FILENO;
        const stderr_handle = if (comptime builtin.os.tag == .windows) @import("windows_compat").GetStdHandle(@import("windows_compat").STD_ERROR_HANDLE) orelse return error.Unexpected else std.posix.STDERR_FILENO;
        const stdin_file = std.Io.File{ .handle = stdin_handle, .flags = .{ .nonblocking = false } };
        const stderr_file = std.Io.File{ .handle = stderr_handle, .flags = .{ .nonblocking = false } };
        var stdin_buf: [4096]u8 = undefined;
        const stdin_reader = stdin_file.reader(std.Options.debug_io, &stdin_buf);
        var reader = stdin_reader.interface;
        var stderr_buf: [4096]u8 = undefined;
        var stderr_writer = stderr_file.writer(std.Options.debug_io, &stderr_buf);
        defer stderr_writer.interface.flush() catch {};

        // Display menu items once (on stderr, like bash)
        try stderr_file.writeStreamingAll(std.Options.debug_io, "\n");
        for (menu.items, 1..) |item, idx| {
            try stderr_writer.interface.print("{d}) {s}\n", .{ idx, item });
        }
        try stderr_writer.interface.flush();

        // Loop until break
        while (true) {
            // Display prompt on stderr (like bash)
            try stderr_file.writeStreamingAll(std.Options.debug_io, menu.prompt);

            // Read user input
            var input_buf: [1024]u8 = undefined;
            const input_line = (try reader.readUntilDelimiterOrEof(&input_buf, '\n')) orelse {
                // EOF reached, exit the select
                break;
            };

            const trimmed = std.mem.trim(u8, input_line, &std.ascii.whitespace);
            if (trimmed.len == 0) continue;

            // Parse selection number
            const selection = std.fmt.parseInt(usize, trimmed, 10) catch {
                // Invalid number, ask again
                try stderr_file.writeStreamingAll(std.Options.debug_io, "Invalid selection\n");
                continue;
            };

            if (selection == 0 or selection > menu.items.len) {
                try stderr_file.writeStreamingAll(std.Options.debug_io, "Invalid selection\n");
                continue;
            }

            // Set the variable to the selected item and REPLY to selection number
            const selected_item = menu.items[selection - 1];
            try self.setLoopVariable(menu.variable, selected_item);

            var reply_buf: [32]u8 = undefined;
            const reply_str = std.fmt.bufPrint(&reply_buf, "{d}", .{selection}) catch "0";
            try self.setLoopVariable("REPLY", reply_str);

            // Execute body
            last_exit = self.executeBody(menu.body);
            if (self.unwinding()) return last_exit;

            // Check for break
            if (self.break_levels > 0) {
                self.break_levels -= 1;
                if (self.break_levels > 0) return last_exit; // Still need to break outer loops
                break;
            }

            // Handle continue
            if (self.continue_levels > 0) {
                self.continue_levels -= 1;
                if (self.continue_levels > 0) return last_exit; // Continue outer loop
                continue;
            }

            // Check errexit
            if (self.shell.option_errexit and last_exit != 0) {
                break;
            }
        }

        return last_exit;
    }

    /// Execute case statement with fallthrough support
    /// Supports:
    ///   ;; - normal termination (stop matching)
    ///   ;& - fallthrough (execute next case body unconditionally)
    ///   ;;& - continue testing (test next pattern, execute if matches)
    pub fn executeCase(self: *ControlFlowExecutor, stmt: *CaseStatement) !i32 {
        // Expand the value and strip quotes
        const expanded_raw = try self.expandValue(stmt.value);
        defer self.allocator.free(expanded_raw);
        const expanded_value = removeQuotes(self.allocator, expanded_raw) catch expanded_raw;
        defer if (expanded_value.ptr != expanded_raw.ptr) self.allocator.free(expanded_value);

        var last_exit: i32 = 0;
        var execute_next_unconditionally = false;

        var i: usize = 0;
        while (i < stmt.cases.len) : (i += 1) {
            const case_clause = stmt.cases[i];
            var matched = false;

            // Check if we should execute unconditionally (due to ;& from previous case)
            if (execute_next_unconditionally) {
                matched = true;
                execute_next_unconditionally = false;
            } else {
                // Check patterns (expand and strip quotes from each pattern)
                for (case_clause.patterns) |pattern| {
                    const expanded_pattern = self.expandValue(pattern) catch pattern;
                    defer if (expanded_pattern.ptr != pattern.ptr) self.allocator.free(expanded_pattern);
                    // Quoted parts of a pattern match literally: `"a*"` is the
                    // two characters a and *, not a glob.
                    const unquoted_pattern = quotedPatternToGlob(self.allocator, expanded_pattern) catch expanded_pattern;
                    defer if (unquoted_pattern.ptr != expanded_pattern.ptr) self.allocator.free(unquoted_pattern);
                    if (try self.matchPattern(expanded_value, unquoted_pattern)) {
                        matched = true;
                        break;
                    }
                }
            }

            if (matched) {
                last_exit = self.executeBody(case_clause.body);

                // Check for break/continue in body
                if (self.break_levels > 0 or self.continue_levels > 0) {
                    return last_exit;
                }

                // Handle terminator
                switch (case_clause.terminator) {
                    .normal => {
                        // ;; - stop matching, exit case statement
                        return last_exit;
                    },
                    .fallthrough => {
                        // ;& - execute next case body unconditionally
                        execute_next_unconditionally = true;
                    },
                    .continue_testing => {
                        // ;;& - continue testing next patterns normally
                        // Just continue the loop, next iteration will test patterns
                    },
                }
            }
        }

        return last_exit;
    }

    /// Evaluate a condition (runs command and checks exit code)
    fn evaluateCondition(self: *ControlFlowExecutor, condition: []const u8) bool {
        const trimmed = std.mem.trim(u8, condition, &std.ascii.whitespace);

        // Fast-path: integer test comparisons `[ A -op B ]` / `[[ A -op B ]]`.
        // Hot loops re-evaluate their condition every iteration, so matching the
        // common integer-comparison form here avoids the full tokenize→expand→
        // dispatch-to-`test` pipeline. Returns null for anything that doesn't
        // cleanly match, so all other conditions behave exactly as before.
        if (self.fastIntTest(trimmed)) |result| return result;

        // Handle ! negation prefix
        if (std.mem.startsWith(u8, trimmed, "! ")) {
            const inner = std.mem.trim(u8, trimmed[2..], &std.ascii.whitespace);
            self.shell.executeCommand(inner) catch {
                return true; // negation of failure = true
            };
            return self.shell.last_exit_code != 0;
        }

        // Execute condition command
        self.shell.executeCommand(condition) catch {
            return false;
        };

        // Condition is true if exit code is 0
        return self.shell.last_exit_code == 0;
    }

    /// Fast-path for integer test conditions `[ A -op B ]` / `[[ A -op B ]]`.
    /// Returns the comparison result, or null if the condition is anything other
    /// than a single integer comparison of two plain-integer operands — in which
    /// case the caller falls back to the full `test` builtin path unchanged.
    fn fastIntTest(self: *ControlFlowExecutor, trimmed: []const u8) ?bool {
        var inner: []const u8 = undefined;
        if (trimmed.len > 6 and std.mem.startsWith(u8, trimmed, "[[ ") and std.mem.endsWith(u8, trimmed, " ]]")) {
            inner = trimmed[3 .. trimmed.len - 3];
        } else if (trimmed.len > 4 and std.mem.startsWith(u8, trimmed, "[ ") and std.mem.endsWith(u8, trimmed, " ]")) {
            inner = trimmed[2 .. trimmed.len - 2];
        } else return null;

        // Expect exactly three whitespace-separated fields: A OP B.
        var it = std.mem.tokenizeAny(u8, inner, " \t");
        const a = it.next() orelse return null;
        const op = it.next() orelse return null;
        const b = it.next() orelse return null;
        if (it.next() != null) return null;

        const a_val = self.resolveIntOperand(a) orelse return null;
        const b_val = self.resolveIntOperand(b) orelse return null;

        const result = if (std.mem.eql(u8, op, "-lt"))
            a_val < b_val
        else if (std.mem.eql(u8, op, "-le"))
            a_val <= b_val
        else if (std.mem.eql(u8, op, "-gt"))
            a_val > b_val
        else if (std.mem.eql(u8, op, "-ge"))
            a_val >= b_val
        else if (std.mem.eql(u8, op, "-eq"))
            a_val == b_val
        else if (std.mem.eql(u8, op, "-ne"))
            a_val != b_val
        else
            return null;

        self.shell.last_exit_code = if (result) 0 else 1;
        return result;
    }

    /// Resolve a test operand to an integer, or null if it is anything other than
    /// a plain integer literal or a simple `$name`/`${name}` holding an integer.
    /// Variable lookup matches the expander's priority: function-locals, then
    /// namerefs/environment. Special/dynamic vars and complex forms return null.
    fn resolveIntOperand(self: *ControlFlowExecutor, operand: []const u8) ?i64 {
        // Plain integer literal (optionally signed).
        if (std.fmt.parseInt(i64, operand, 10)) |n| {
            return n;
        } else |_| {}

        if (operand.len < 2 or operand[0] != '$') return null;
        var name = operand[1..];
        if (name[0] == '{') {
            if (name[name.len - 1] != '}') return null;
            name = name[1 .. name.len - 1];
        }
        if (name.len == 0) return null;
        // Simple identifier only: [A-Za-z_][A-Za-z0-9_]*
        if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return null;
        for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
        }

        const raw = blk: {
            if (self.shell.function_manager.currentFrame()) |frame| {
                if (frame.local_vars.get(name)) |v| break :blk v;
            }
            break :blk self.shell.getVariableValue(name) orelse return null;
        };
        const t = std.mem.trim(u8, raw, &std.ascii.whitespace);
        return std.fmt.parseInt(i64, t, 10) catch null;
    }

    /// Whether an `exit`, a `return` from the running function, or a pending
    /// SIGINT/SIGTERM is unwinding: no further command of the body or iteration may run.
    fn unwinding(self: *ControlFlowExecutor) bool {
        if (@import("../utils/signals.zig").hasPendingSignal()) return true;
        if (self.shell.exit_requested) return true;
        if (self.shell.function_manager.currentFrame()) |frame| {
            if (frame.return_requested) return true;
        }
        return false;
    }

    /// Execute a body of commands
    pub fn executeBody(self: *ControlFlowExecutor, body: [][]const u8) i32 {
        var last_exit: i32 = 0;

        for (body) |line| {
            const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
            if (trimmed.len == 0 or trimmed[0] == '#') continue;

            // Check for break (with optional level)
            if (std.mem.eql(u8, trimmed, "break") or std.mem.startsWith(u8, trimmed, "break ")) {
                // Outside any loop `break` does nothing, as in sh.
                if (self.shell.loop_depth == 0) continue;
                var levels: u32 = 1;
                if (std.mem.startsWith(u8, trimmed, "break ")) {
                    const level_str = std.mem.trim(u8, trimmed[6..], &std.ascii.whitespace);
                    levels = std.fmt.parseInt(u32, level_str, 10) catch 1;
                    if (levels == 0) levels = 1;
                }
                // `break 5` inside two loops leaves both, and nothing more.
                self.break_levels = @min(levels, self.shell.loop_depth);
                return 0;
            }

            // Check for continue (with optional level)
            if (std.mem.eql(u8, trimmed, "continue") or std.mem.startsWith(u8, trimmed, "continue ")) {
                if (self.shell.loop_depth == 0) continue;
                var levels: u32 = 1;
                if (std.mem.startsWith(u8, trimmed, "continue ")) {
                    const level_str = std.mem.trim(u8, trimmed[9..], &std.ascii.whitespace);
                    levels = std.fmt.parseInt(u32, level_str, 10) catch 1;
                    if (levels == 0) levels = 1;
                }
                self.continue_levels = @min(levels, self.shell.loop_depth);
                return 0;
            }

            // Execute command
            self.shell.executeCommand(trimmed) catch {
                last_exit = 1;
            };

            last_exit = self.shell.last_exit_code;

            // Transfer break/continue signals from shell builtins to executor
            if (self.shell.break_levels > 0) {
                self.break_levels = self.shell.break_levels;
                self.shell.break_levels = 0;
            }
            if (self.shell.continue_levels > 0) {
                self.continue_levels = self.shell.continue_levels;
                self.shell.continue_levels = 0;
            }

            // Check for break/continue request
            if (self.break_levels > 0 or self.continue_levels > 0) {
                return last_exit;
            }

            // `exit`, or `return` from the function this body runs in.
            if (self.unwinding()) return last_exit;

            // Check errexit
            if (self.shell.option_errexit and last_exit != 0) {
                return last_exit;
            }
        }

        return last_exit;
    }

    /// Expand a value (variables, command substitution, etc.)
    /// The positional parameters visible from here: a running function's own
    /// arguments when there is a frame, the shell's otherwise.
    ///
    /// The caller owns `buf` because the returned slice points into it - a
    /// helper that declared the array itself would hand back a view of its own
    /// dead stack frame.
    fn collectPositionalParams(self: *ControlFlowExecutor, buf: *[64][]const u8) []const []const u8 {
        var count: usize = 0;

        if (self.shell.function_manager.currentFrame()) |frame| {
            var pi: usize = 0;
            while (pi < frame.positional_params_count) : (pi += 1) {
                if (frame.positional_params[pi]) |param| {
                    buf[count] = param;
                    count += 1;
                }
            }
        } else {
            for (self.shell.positional_params) |maybe_param| {
                if (maybe_param) |param| {
                    buf[count] = param;
                    count += 1;
                }
            }
        }

        return buf[0..count];
    }

    /// Expand a control-flow operand the same way the command path would.
    ///
    /// This used to expand against the environment alone, so inside a function
    /// `$1` had nothing to resolve to and became the empty string. `case "$1"`
    /// then matched no pattern but `*`, and picked the wrong branch in silence
    /// - a wrong answer rather than an error, in the construct whose whole job
    /// is choosing a branch. Arrays were missing for the same reason.
    fn expandValue(self: *ControlFlowExecutor, value: []const u8) ![]const u8 {
        // Same builder, for the same reason: a `case` subject containing a
        // command substitution has to be evaluated by den.
        var storage: cmd_exp.ExpanderStorage = .{};
        var expander = cmd_exp.makeExpander(self.shell, &storage);

        return try expander.expand(value);
    }

    /// Match a pattern (supports full glob: *, ?, [abc], [a-z])
    fn matchPattern(self: *ControlFlowExecutor, value: []const u8, pattern: []const u8) !bool {
        _ = self;
        return globMatch(value, pattern);
    }

    pub fn globMatch(str: []const u8, pattern: []const u8) bool {
        return Glob.matchGlob(pattern, str);
    }

    /// Safely assign a loop/select variable (respects function-local vars and
    /// avoids leaving uninitialized hashmap slots on OOM).
    fn setLoopVariable(self: *ControlFlowExecutor, name: []const u8, val: []const u8) !void {
        const value_copy = try self.allocator.dupe(u8, val);
        errdefer self.allocator.free(value_copy);

        if (self.shell.function_manager.currentFrame()) |frame| {
            if (frame.local_vars.getPtr(name)) |existing| {
                self.allocator.free(existing.*);
                existing.* = value_copy;
                return;
            }
        }

        if (self.shell.environment.getPtr(name)) |existing| {
            self.allocator.free(existing.*);
            existing.* = value_copy;
            return;
        }

        const key_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key_copy);
        try self.shell.environment.put(key_copy, value_copy);
    }

    /// Evaluate an arithmetic expression (supporting comma-separated sub-expressions
    /// such as `i=0, j=10` or `i++, j--`) with full shell context (local vars,
    /// arrays, and positional parameters).
    fn evaluateArithmeticExpression(self: *ControlFlowExecutor, expr: []const u8) !i64 {
        const trimmed = std.mem.trim(u8, expr, &std.ascii.whitespace);
        if (trimmed.len == 0) return 0;

        const Arithmetic = @import("../utils/arithmetic.zig").Arithmetic;
        var arith = Arithmetic.initWithVariables(self.allocator, &self.shell.environment);
        arith.arrays = &self.shell.arrays;
        if (self.shell.function_manager.currentFrame()) |frame| {
            arith.local_vars = &frame.local_vars;
        }
        var pp_slice: [64][]const u8 = undefined;
        const pp = self.collectPositionalParams(&pp_slice);
        arith.positional_params = pp;

        // Split on top-level commas (outside parentheses/brackets)
        var result: i64 = 0;
        var start: usize = 0;
        var paren_depth: u32 = 0;
        var bracket_depth: u32 = 0;
        var i: usize = 0;
        while (i <= trimmed.len) : (i += 1) {
            const at_end = (i == trimmed.len);
            if (!at_end) {
                switch (trimmed[i]) {
                    '(' => paren_depth += 1,
                    ')' => if (paren_depth > 0) {
                        paren_depth -= 1;
                    },
                    '[' => bracket_depth += 1,
                    ']' => if (bracket_depth > 0) {
                        bracket_depth -= 1;
                    },
                    else => {},
                }
            }
            if (at_end or (trimmed[i] == ',' and paren_depth == 0 and bracket_depth == 0)) {
                const sub = std.mem.trim(u8, trimmed[start..i], &std.ascii.whitespace);
                if (sub.len > 0) {
                    result = arith.eval(sub) catch 0;
                }
                start = i + 1;
            }
        }
        return result;
    }

    /// Evaluate arithmetic condition for C-style for loops.
    /// In bash, for ((i=0; i<10; i++)), the condition is evaluated as an
    /// arithmetic expression: non-zero means true (continue), zero means false (stop).
    /// An empty condition means always true (infinite loop).
    fn evaluateArithmeticCondition(self: *ControlFlowExecutor, condition: []const u8) !bool {
        const trimmed = std.mem.trim(u8, condition, &std.ascii.whitespace);
        if (trimmed.len == 0) return true; // Empty condition is always true (bash behavior)

        const result = try self.evaluateArithmeticExpression(trimmed);
        return result != 0;
    }
};
