//! Command Expansion Module
//! Handles variable, brace, glob, and alias expansion for commands

const std = @import("std");
const types = @import("../types/mod.zig");
const IO = @import("../utils/io.zig").IO;
const expansion_mod = @import("../utils/expansion.zig");
const Expansion = expansion_mod.Expansion;
const Glob = @import("../utils/glob.zig").Glob;
const BraceExpander = @import("../utils/brace.zig").BraceExpander;
const Shell = @import("../shell.zig").Shell;
const builtin = @import("builtin");

/// Expand variables, braces, and globs in a command chain.
///
/// Each command is expanded at most once (tracked via `cmd.expanded`), so this
/// can safely run after the executor has already lazily expanded some segments.
pub fn expandCommandChain(self: *Shell, chain: *types.CommandChain) !void {
    for (chain.commands) |*cmd| {
        try expandCommand(self, cmd);
    }
}

/// Expand variables, braces, and globs in a single parsed command.
///
/// Idempotent: returns immediately if the command was already expanded. This
/// lets the executor defer expansion to execution time so each segment of a
/// chain (`a && b`, `a; b`) expands against the environment as mutated by
/// prior segments, while still being safe if the shell expanded it up-front.
/// Storage an expander borrows. Declared by the caller so the expander's
/// `positional_params` slice outlives the call that built it.
pub const ExpanderStorage = struct {
    positional: [64][]const u8 = undefined,
};

/// Build an expander configured from the shell: positional parameters, the
/// command-substitution callback, arrays, nameref attributes, `set -u`, and the
/// current function frame's locals.
///
/// Shared so that anything expanding a word -- command arguments, array
/// assignment elements -- gets the same view of the shell rather than its own
/// partial copy.
pub fn makeExpander(self: *Shell, storage: *ExpanderStorage) Expansion {
    var param_count: usize = 0;
    if (self.function_manager.currentFrame()) |frame| {
        var i: usize = 0;
        while (i < frame.positional_params_count) : (i += 1) {
            if (frame.positional_params[i]) |param| {
                storage.positional[param_count] = param;
                param_count += 1;
            }
        }
    } else {
        for (self.positional_params) |maybe_param| {
            if (maybe_param) |param| {
                storage.positional[param_count] = param;
                param_count += 1;
            }
        }
    }

    const pid_for_expansion: i32 = if (builtin.os.tag == .windows)
        0
    else
        @intCast(self.job_manager.getLastPid());

    var expander = Expansion.initWithShell(
        self.allocator,
        &self.environment,
        self.last_exit_code,
        storage.positional[0..param_count],
        self.shell_name,
        pid_for_expansion,
        self.last_arg,
        self,
    );
    const shell_mod = @import("../shell.zig");
    expander.exec_command_fn = &shell_mod.execCommandCallback;
    expander.arrays = &self.arrays;
    expander.assoc_arrays = &self.assoc_arrays;
    expander.var_attributes = &self.var_attributes;
    expander.option_nounset = self.option_nounset;
    if (self.function_manager.currentFrame()) |frame| {
        expander.local_vars = &frame.local_vars;
    }
    return expander;
}

/// How a word was quoted in the source, which decides what happens to it.
pub const Quoting = enum {
    /// Unquoted: everything applies, including splitting and globbing.
    none,
    /// Double-quoted: parameters and substitutions expand, but the result is
    /// one word and is not globbed, and a leading `~` stays literal.
    double,
    /// Double-quoted in a word whose quoting the tokenizer already encoded as
    /// backslash escapes in front of glob characters -- which is how a command's
    /// arguments arrive. Brace and glob expansion still run, because that is
    /// what consumes those escapes.
    ///
    /// It is also why `printf "[%s]" "{a,b}"` brace-expands in den where bash
    /// leaves it alone. That divergence predates this function; it is named here
    /// rather than quietly folded into `double`, whose meaning is the correct
    /// one and which is what array elements use.
    double_pre_escaped,
    /// Single-quoted: nothing applies at all.
    single,
};

/// A `$@`-style reference inside a word: where it sits, and what it selects.
pub const AtReference = struct {
    /// Index of the `$`.
    start: usize,
    /// One past the end of the reference.
    end: usize,
    /// What goes to `positionalFields`: `@`, `@:2`, `@:2:2`.
    content: []const u8,
};

/// Find the first `$@`-style reference in `word`.
///
/// Only the `@` forms qualify. `$*` and `${*}` join their parameters into a
/// single field, which the ordinary path already does correctly, and `${#@}` is a
/// count rather than a list -- it begins with `#`, so it is not matched here.
///
/// A `$` behind a backslash is escaped, and a `$` inside single quotes within the
/// word is literal; both are skipped.
pub fn findAtReference(word: []const u8) ?AtReference {
    var i: usize = 0;
    var in_single = false;
    while (i < word.len) : (i += 1) {
        const c = word[i];
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (c == '\'') {
            in_single = !in_single;
            continue;
        }
        if (in_single or c != '$' or i + 1 >= word.len) continue;

        if (word[i + 1] == '@') {
            return .{ .start = i, .end = i + 2, .content = word[i + 1 .. i + 2] };
        }
        if (word[i + 1] != '{') continue;

        var depth: u32 = 1;
        var j = i + 2;
        while (j < word.len) : (j += 1) {
            if (word[j] == '{') {
                depth += 1;
            } else if (word[j] == '}') {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        if (j >= word.len) continue;
        const content = word[i + 2 .. j];
        if (content.len > 0 and content[0] == '@') {
            return .{ .start = i, .end = j + 1, .content = content };
        }
    }
    return null;
}

/// Append one field per positional parameter, joining the surrounding text onto
/// the first and last.
///
/// `"pre$@post"` with parameters a b c is three fields: `prea`, `b`, `cpost`. A
/// word may hold more than one reference -- `"$@-$@"` with a b is `a`, `b-a`, `b`
/// -- so this walks the word rather than handling only the first, and carries a
/// partial field across each one.
///
/// Only the surrounding text gets `stripGlobEscapes`, because that came from the
/// word and carries the tokenizer's escapes. The parameters are already literal
/// values; stripping them would eat a backslash the caller actually passed.
pub fn appendAtFields(
    self: *Shell,
    expander: *Expansion,
    word: []const u8,
    out: *std.ArrayListUnmanaged([]const u8),
) !void {
    // The field currently being built: text before a reference, then its first
    // parameter, and after the last reference whatever text follows.
    var pending: std.ArrayListUnmanaged(u8) = .empty;
    defer pending.deinit(self.allocator);

    var emitted = false;
    var selected_any = false;
    var pos: usize = 0;

    while (true) {
        const rel = findAtReference(word[pos..]);
        if (rel == null) {
            const tail = try expandAround(self, expander, word[pos..]);
            defer self.allocator.free(tail);
            try pending.appendSlice(self.allocator, tail);
            break;
        }
        const ref = rel.?;

        const head = try expandAround(self, expander, word[pos .. pos + ref.start]);
        defer self.allocator.free(head);
        try pending.appendSlice(self.allocator, head);

        const maybe_fields = expansion_mod.positionalFields(expander, ref.content);
        if (maybe_fields == null) {
            // A `@` reference that does not produce fields: `${@:+y}` yields its
            // own word, `${@:=x}` and `${@:?m}` yield the parameters joined, and
            // `${@#p}` is a pattern. Expand it as ordinary text and keep
            // accumulating -- dropping it silently is what made
            // `"[${@:-x}][${@:=x}]"` lose its second half.
            //
            // Declining is not the same as selecting nothing: an empty result
            // below contributes no field, which is correct for `"$@"` with no
            // parameters.
            const literal = try expandAround(self, expander, word[pos + ref.start .. pos + ref.end]);
            defer self.allocator.free(literal);
            try pending.appendSlice(self.allocator, literal);
            pos += ref.end;
            continue;
        }
        const fields = maybe_fields.?;
        if (fields.len > 0) {
            selected_any = true;
            // The first parameter completes the field that was accumulating; the
            // last one starts the next. Anything between is a field of its own.
            try pending.appendSlice(self.allocator, fields[0]);
            if (fields.len > 1) {
                try out.append(self.allocator, try pending.toOwnedSlice(self.allocator));
                emitted = true;
                for (fields[1 .. fields.len - 1]) |mid| {
                    const copy = try self.allocator.dupe(u8, mid);
                    errdefer self.allocator.free(copy);
                    try out.append(self.allocator, copy);
                }
                try pending.appendSlice(self.allocator, fields[fields.len - 1]);
            }
        }
        pos += ref.end;
    }

    // Nothing emitted, nothing pending and no parameter selected means the word
    // was only an empty `"$@"`: it contributes no field at all, which is what
    // lets `f "$@"` with nothing set call f with no arguments. One empty
    // parameter is different -- `set -- ""` must still yield one empty field --
    // hence `selected_any` rather than testing the length alone.
    if (pending.items.len > 0 or emitted or selected_any) {
        try out.append(self.allocator, try pending.toOwnedSlice(self.allocator));
    }
}

/// Expand the text on one side of a `$@`, and take the tokenizer's glob escapes
/// off it. Returns an owned empty string for empty input rather than calling the
/// expander with nothing.
fn expandAround(self: *Shell, expander: *Expansion, text: []const u8) ![]u8 {
    if (text.len == 0) return try self.allocator.alloc(u8, 0);
    const expanded = try expander.expand(text);
    defer self.allocator.free(expanded);
    return try stripGlobEscapes(self.allocator, expanded);
}

/// Run one word through the expansion pipeline, appending the results to `out`.
///
/// The order is the shell's: parameter, command and arithmetic expansion (with
/// tilde expansion unless the word was quoted), then IFS field splitting of an
/// unquoted result, then brace expansion, then globbing, then stripping the
/// escapes the tokenizer added in front of quoted glob characters.
///
/// One word can therefore produce several, or none at all. `out` takes
/// ownership of every string appended to it.
pub fn expandWordInto(
    self: *Shell,
    expander: *Expansion,
    brace: *BraceExpander,
    glob: *Glob,
    cwd: []const u8,
    word: []const u8,
    quoting: Quoting,
    out: *std.ArrayListUnmanaged([]const u8),
) !void {
    if (quoting == .single) {
        // Nothing expands inside single quotes, not even a tilde. The escapes
        // the tokenizer puts in front of glob characters still come off, or the
        // backslashes would reach the command.
        const literal = try stripGlobEscapes(self.allocator, word);
        errdefer self.allocator.free(literal);
        try out.append(self.allocator, literal);
        return;
    }

    // `"$@"` is the one expansion that yields several fields from a quoted word:
    // one per positional parameter. Without this, `f "$@"` passed a single joined
    // argument -- $# read 1 where it should read 3 -- and any parameter containing
    // a space lost its boundary for good. `for` used to paper over the same gap by
    // matching the literal text `"$@"`.
    if (quoting != .none) {
        if (findAtReference(word)) |ref| {
            if (expansion_mod.positionalFields(expander, ref.content) != null) {
                try appendAtFields(self, expander, word, out);
                return;
            }
        }
    }

    expander.skip_tilde = quoting != .none;
    const expanded = try expander.expand(word);
    expander.skip_tilde = false;

    if (quoting == .double) {
        // One word, and nothing further applies to it.
        defer self.allocator.free(expanded);
        const element = try stripGlobEscapes(self.allocator, expanded);
        errdefer self.allocator.free(element);
        try out.append(self.allocator, element);
        return;
    }

    // Split only when the word was unquoted, something in it expanded, and the
    // result actually changed. A literal word containing spaces was already one
    // word by construction.
    const should_split = quoting == .none and
        containsExpansion(word) and !std.mem.eql(u8, word, expanded);

    if (should_split) {
        const ifs = self.environment.get("IFS") orelse " \t\n";
        const WordSplitter = @import("../utils/expansion.zig").WordSplitter;
        var splitter = WordSplitter.initWithIfs(self.allocator, ifs);
        const fields = try splitter.split(expanded);
        defer self.allocator.free(fields);
        // Fields point into `expanded`, so it is freed once, after they are used.
        defer self.allocator.free(expanded);

        for (fields) |field| {
            if (field.len == 0) continue;
            try braceAndGlobInto(self, brace, glob, cwd, field, out);
        }
        return;
    }

    defer self.allocator.free(expanded);
    try braceAndGlobInto(self, brace, glob, cwd, expanded, out);
}

/// Brace-expand a field, glob each result, and append what comes out.
///
/// `set -f` turns off the glob step and nothing else: brace expansion is a
/// separate mechanism and keeps working, which is what bash does. The flag was
/// being recorded by `set -f` and read by nothing, so pathname expansion
/// happened regardless and `set -f` did not do the one thing it is for.
fn braceAndGlobInto(
    self: *Shell,
    brace: *BraceExpander,
    glob: *Glob,
    cwd: []const u8,
    field: []const u8,
    out: *std.ArrayListUnmanaged([]const u8),
) !void {
    const brace_exp = try brace.expand(field);
    defer {
        for (brace_exp) |item| self.allocator.free(item);
        self.allocator.free(brace_exp);
    }

    if (self.option_noglob) {
        for (brace_exp) |brace_item| {
            const stripped = try stripGlobEscapes(self.allocator, brace_item);
            errdefer self.allocator.free(stripped);
            try out.append(self.allocator, stripped);
        }
        return;
    }

    for (brace_exp) |brace_item| {
        const glob_exp = try glob.expand(brace_item, cwd);
        defer {
            for (glob_exp) |p| self.allocator.free(p);
            self.allocator.free(glob_exp);
        }
        for (glob_exp) |path| {
            const stripped = try stripGlobEscapes(self.allocator, path);
            errdefer self.allocator.free(stripped);
            try out.append(self.allocator, stripped);
        }
    }
}

pub fn expandCommand(self: *Shell, cmd: *types.ParsedCommand) !void {
    if (cmd.expanded) return;

    var storage: ExpanderStorage = .{};
    var expander = makeExpander(self, &storage);
    var glob = Glob.init(self.allocator);
    glob.qualifiers_enabled = self.config.zsh.enabled and self.config.zsh.glob_qualifiers;
    var brace = BraceExpander.init(self.allocator);

    // Fetch CWD lazily only when arguments may require globbing, avoiding a
    // getcwd() syscall + 4 KB stack buffer on every simple command like `/usr/bin/true`.
    var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var cwd_slice: ?[]const u8 = null;
    const needs_cwd = blk_cwd: {
        if (cmd.args.len == 0 or self.option_noglob or std.mem.eql(u8, cmd.name, "[[")) break :blk_cwd false;
        for (cmd.args) |arg| {
            if (std.mem.indexOfAny(u8, arg, "*?[$`{") != null) break :blk_cwd true;
        }
        break :blk_cwd false;
    };
    if (needs_cwd) {
        const cwd_result = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.Unexpected;
        cwd_slice = std.mem.sliceTo(@as([*:0]u8, @ptrCast(cwd_result)), 0);
    }
    const cwd = cwd_slice orelse ".";

    // Expand this single command. The body is wrapped in a block so its
    // per-statement `defer`/`errdefer` cleanups run on scope exit, matching the
    // original per-iteration semantics when this was a loop over the chain.
    {
        // Save exit code before expansion to detect command substitution
        const exit_code_before = self.last_exit_code;

        // Expand command name (variables only, no globs for command names)
        const expanded_name = try expander.expand(cmd.name);
        self.allocator.free(cmd.name);
        cmd.name = expanded_name;

        // If exit code changed during name expansion, a command substitution ran.
        // Track this so variable assignment can preserve the exit code (bash behavior).
        if (self.last_exit_code != exit_code_before) {
            cmd.cmd_sub_exit_code = self.last_exit_code;
        }

        // [[ ]] is a shell keyword - skip glob expansion on its arguments
        // to preserve patterns like a* for pattern matching
        const skip_globs = std.mem.eql(u8, cmd.name, "[[");

        // Expand arguments (variables + braces + globs). Uses dynamic
        // allocation to avoid the old 128-arg cap — glob expansion can easily
        // produce thousands of arguments (e.g. `ls src/**/*.zig` in a large
        // project).
        var expanded_args: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer {
            for (expanded_args.items) |a| self.allocator.free(a);
            expanded_args.deinit(self.allocator);
        }

        var prev_arg_is_v: bool = false;
        for (cmd.args, 0..) |arg, arg_idx| {
            // For [[ -v varname ]], don't expand the variable name after -v
            const skip_expansion = skip_globs and prev_arg_is_v;
            if (skip_globs) {
                prev_arg_is_v = std.mem.eql(u8, arg, "-v");
            }

            // Check if this argument was quoted in the original source
            const arg_was_quoted = if (cmd.quoted_args) |qa|
                (if (arg_idx < qa.len) qa[arg_idx] else false)
            else
                false;

            // Handle spread operator: ...$var expands variable into multiple args
            if (std.mem.startsWith(u8, arg, "...")) {
                const spread_expr = arg[3..];
                if (spread_expr.len > 0) {
                    const spread_expanded = try expander.expand(spread_expr);
                    defer self.allocator.free(spread_expanded);

                    // Split the expanded value by whitespace into multiple arguments
                    var split_iter = std.mem.splitAny(u8, spread_expanded, " \t\n");
                    while (split_iter.next()) |part| {
                        if (part.len > 0) {
                            const duped = try self.allocator.dupe(u8, part);
                            errdefer self.allocator.free(duped);
                            try expanded_args.append(self.allocator, duped);
                        }
                    }
                    continue;
                }
            }

            // For [[ ]] only variable expansion happens, so that a pattern
            // like `a*` on the right of `==` survives to the matcher.
            if (skip_globs) {
                const var_expanded = if (skip_expansion)
                    try self.allocator.dupe(u8, arg)
                else blk: {
                    expander.skip_tilde = arg_was_quoted;
                    defer expander.skip_tilde = false;
                    break :blk try expander.expand(arg);
                };
                errdefer self.allocator.free(var_expanded);
                try expanded_args.append(self.allocator, var_expanded);
                continue;
            }

            // Everything else goes through the shared word pipeline, which is
            // also what an array assignment's elements use.
            try expandWordInto(
                self,
                &expander,
                &brace,
                &glob,
                cwd,
                arg,
                if (arg_was_quoted) .double_pre_escaped else .none,
                &expanded_args,
            );
        }

        // Replace args with expanded version only after every argument succeeded,
        // so an error mid-loop never leaves freed pointers inside `cmd.args`.
        const new_args = try expanded_args.toOwnedSlice(self.allocator);
        for (cmd.args) |old_arg| self.allocator.free(old_arg);
        self.allocator.free(cmd.args);
        if (cmd.quoted_args) |qa| {
            self.allocator.free(qa);
            cmd.quoted_args = null;
        }
        cmd.args = new_args;

        // Expand redirection targets (variables only, no globs)
        for (cmd.redirections, 0..) |*redir, i| {
            if (redir.kind == .herestring) {
                // Single-quoted herestrings have \$ escapes from the tokenizer.
                // For these, convert \$ → $ literally without variable expansion.
                // Unquoted/double-quoted herestrings don't have \$ and should be expanded.
                if (std.mem.indexOf(u8, redir.target, "\\$") != null) {
                    // Replace \$ with $ (literal) — no variable expansion
                    const target = redir.target;
                    var out = try std.ArrayListUnmanaged(u8).initCapacity(self.allocator, target.len);
                    errdefer out.deinit(self.allocator);
                    var j: usize = 0;
                    while (j < target.len) : (j += 1) {
                        if (j + 1 < target.len and target[j] == '\\' and target[j + 1] == '$') {
                            try out.append(self.allocator, '$');
                            j += 1; // skip the $
                        } else {
                            try out.append(self.allocator, target[j]);
                        }
                    }
                    const literal = try out.toOwnedSlice(self.allocator);
                    self.allocator.free(cmd.redirections[i].target);
                    cmd.redirections[i].target = literal;
                    continue;
                }
            }
            const expanded_target = try expander.expand(redir.target);
            self.allocator.free(cmd.redirections[i].target);
            cmd.redirections[i].target = expanded_target;
        }
    }

    cmd.expanded = true;
}

/// Strip backslash escapes before glob/brace metacharacters (*, ?, [, {)
/// These are added by the tokenizer for quoted metacharacters to prevent expansion
pub fn stripGlobEscapes(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, input, '\\') == null) {
        return allocator.dupe(u8, input);
    }
    var out = try std.ArrayListUnmanaged(u8).initCapacity(allocator, input.len);
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        if (input[i] == '\\' and i + 1 < input.len and
            (input[i + 1] == '*' or input[i + 1] == '?' or input[i + 1] == '[' or input[i + 1] == '{'))
        {
            // Skip the backslash, keep the metacharacter as literal
            i += 1;
            try out.append(allocator, input[i]);
        } else {
            try out.append(allocator, input[i]);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Expand aliases in a command chain with circular reference detection
pub fn expandAliases(self: *Shell, chain: *types.CommandChain) !void {
    // Track seen aliases to detect circular references
    var seen_aliases: [32][]const u8 = undefined;
    var seen_count: usize = 0;

    for (chain.commands) |*cmd| {
        seen_count = 0; // Reset for each command
        var current_name = cmd.name;

        // Don't expand aliases that shadow den-specific structured data builtins.
        // These are new builtins (str, path, math, date, into, from, to, etc.) that
        // may collide with pre-existing aliases from zsh/bash configs.
        if (isDenBuiltin(current_name)) continue;

        // Don't expand aliases for commands that match user-defined functions.
        // POSIX command resolution order: special builtins > functions > aliases > builtins > externals.
        // Functions must take priority over aliases.
        if (self.function_manager.hasFunction(current_name)) continue;

        // Expand aliases iteratively with circular detection
        while (self.aliases.get(current_name)) |alias_value| {
            // Check for circular reference
            for (seen_aliases[0..seen_count]) |seen| {
                if (std.mem.eql(u8, seen, current_name)) {
                    try IO.eprint("den: alias: circular reference detected: {s}\n", .{current_name});
                    return; // Stop expansion on circular reference
                }
            }

            // The table's own key stays valid for as long as the entry, whereas
            // `current_name` on the first pass is `cmd.name`, which the rewrite
            // below frees. Both the cycle check and the self-reference check
            // compare against this rather than the freed slice.
            const stable_name = self.aliases.getKey(current_name) orelse current_name;

            // Track this alias
            if (seen_count < seen_aliases.len) {
                seen_aliases[seen_count] = stable_name;
                seen_count += 1;
            } else {
                // Too many nested aliases
                try IO.eprint("den: alias: expansion depth limit exceeded\n", .{});
                return;
            }

            // Get the first word of the alias value as the new command name
            const trimmed = std.mem.trim(u8, alias_value, &std.ascii.whitespace);
            const first_space = std.mem.indexOfScalar(u8, trimmed, ' ');
            const first_word = if (first_space) |pos| trimmed[0..pos] else trimmed;

            // Replace the command name with this step of the expansion.
            //
            // Every step has to be applied, not just the first: `alias s='e'`
            // where `e` is itself an alias used to leave the name as `e`, which
            // is not a command, so a chained alias reported "command not found".
            // Each step prepends its own arguments ahead of what is already
            // there, so `alias a='b X'; alias b='echo Y'; a Z` runs
            // `echo Y X Z`, as zsh does.
            {
                // Split alias value into command name and extra args
                const new_cmd_name = try self.allocator.dupe(u8, first_word);
                self.allocator.free(cmd.name);
                cmd.name = new_cmd_name;

                // If alias has extra arguments, prepend them before existing args
                if (first_space) |pos| {
                    const extra_args_str = std.mem.trim(u8, trimmed[pos + 1 ..], &std.ascii.whitespace);
                    if (extra_args_str.len > 0) {
                        var extra_list: std.ArrayListUnmanaged([]const u8) = .empty;
                        var extra_quoted: std.ArrayListUnmanaged(bool) = .empty;
                        errdefer {
                            for (extra_list.items) |a| self.allocator.free(a);
                            extra_list.deinit(self.allocator);
                            extra_quoted.deinit(self.allocator);
                        }

                        // Quote-aware split of alias extra arguments
                        var cur: std.ArrayListUnmanaged(u8) = .empty;
                        defer cur.deinit(self.allocator);
                        var in_single = false;
                        var in_double = false;
                        var saw_quote = false;
                        var has_word = false;
                        var si: usize = 0;
                        while (si < extra_args_str.len) : (si += 1) {
                            const ch = extra_args_str[si];
                            if (in_single) {
                                if (ch == '\'') {
                                    in_single = false;
                                } else {
                                    try cur.append(self.allocator, ch);
                                }
                            } else if (in_double) {
                                if (ch == '"') {
                                    in_double = false;
                                } else if (ch == '\\' and si + 1 < extra_args_str.len) {
                                    const nc = extra_args_str[si + 1];
                                    if (nc == '"' or nc == '\\' or nc == '$' or nc == '`') {
                                        try cur.append(self.allocator, nc);
                                        si += 1;
                                    } else {
                                        try cur.append(self.allocator, ch);
                                    }
                                } else {
                                    try cur.append(self.allocator, ch);
                                }
                            } else if (ch == '\'') {
                                in_single = true;
                                saw_quote = true;
                                has_word = true;
                            } else if (ch == '"') {
                                in_double = true;
                                saw_quote = true;
                                has_word = true;
                            } else if (ch == '\\' and si + 1 < extra_args_str.len) {
                                si += 1;
                                try cur.append(self.allocator, extra_args_str[si]);
                                saw_quote = true;
                                has_word = true;
                            } else if (ch == ' ' or ch == '\t') {
                                if (has_word) {
                                    const w = try cur.toOwnedSlice(self.allocator);
                                    errdefer self.allocator.free(w);
                                    try extra_list.append(self.allocator, w);
                                    try extra_quoted.append(self.allocator, saw_quote);
                                    saw_quote = false;
                                    has_word = false;
                                }
                            } else {
                                try cur.append(self.allocator, ch);
                                has_word = true;
                            }
                        }
                        if (has_word) {
                            const w = try cur.toOwnedSlice(self.allocator);
                            errdefer self.allocator.free(w);
                            try extra_list.append(self.allocator, w);
                            try extra_quoted.append(self.allocator, saw_quote);
                        }

                        const extra_count = extra_list.items.len;
                        if (extra_count > 0) {
                            const total_len = extra_count + cmd.args.len;
                            const new_args = try self.allocator.alloc([]const u8, total_len);
                            errdefer self.allocator.free(new_args);

                            const new_quoted = if (cmd.quoted_args != null or std.mem.indexOfScalar(bool, extra_quoted.items, true) != null) blk: {
                                const qa = try self.allocator.alloc(bool, total_len);
                                @memcpy(qa[0..extra_count], extra_quoted.items);
                                if (cmd.quoted_args) |old_qa| {
                                    const copy_len = @min(old_qa.len, cmd.args.len);
                                    @memcpy(qa[extra_count .. extra_count + copy_len], old_qa[0..copy_len]);
                                    if (copy_len < cmd.args.len) {
                                        @memset(qa[extra_count + copy_len ..], false);
                                    }
                                } else {
                                    @memset(qa[extra_count..], false);
                                }
                                break :blk qa;
                            } else null;
                            errdefer if (new_quoted) |qa| self.allocator.free(qa);

                            @memcpy(new_args[0..extra_count], extra_list.items);
                            @memcpy(new_args[extra_count..], cmd.args);
                            // Ownership of extra_list elements moved to new_args
                            extra_list.deinit(self.allocator);
                            extra_quoted.deinit(self.allocator);

                            self.allocator.free(cmd.args);
                            cmd.args = new_args;
                            if (cmd.quoted_args) |old_qa| self.allocator.free(old_qa);
                            cmd.quoted_args = new_quoted;
                        } else {
                            extra_list.deinit(self.allocator);
                            extra_quoted.deinit(self.allocator);
                        }
                    }
                }
            }

            // POSIX behavior: if the first word of the expansion matches the
            // alias name, stop expanding to allow self-referencing aliases
            // like "ls" -> "ls --color=auto"
            if (std.mem.eql(u8, first_word, stable_name)) break;

            // Check if first word is also an alias
            current_name = first_word;
        }
    }
}

/// Check if a command name is a den-specific structured data builtin.
/// These builtins should not be overridden by aliases inherited from zsh/bash configs.
fn isDenBuiltin(name: []const u8) bool {
    const den_builtins = [_][]const u8{
        "str",    "path",   "math",   "date",    "into",     "from",     "to",
        "encode", "decode", "detect", "explore", "generate", "par-each", "seq-char",
        "bench",  "watch",  "use",
    };
    for (&den_builtins) |b| {
        if (std.mem.eql(u8, name, b)) return true;
    }
    return false;
}

/// Check if a string contains an unescaped variable reference ($var, ${var}, $(...), etc.)
/// Whether a word contains something that expands, and so whether its result
/// is a candidate for field splitting.
///
/// Backticks count. They did not before, so `printf "[%s]" \`echo p q\`` passed
/// one argument where bash passes two -- `$(...)` split correctly only because
/// it happens to contain a `$`.
fn containsExpansion(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
            continue;
        }
        if (s[i] == '$' or s[i] == '`') return true;
    }
    return false;
}

// ============================================================================
// Tests
// ============================================================================

test "containsExpansion basic" {
    try std.testing.expect(containsExpansion("$var"));
    try std.testing.expect(containsExpansion("hello $VAR world"));
    try std.testing.expect(containsExpansion("${BRACED}"));
    try std.testing.expect(containsExpansion("$(cmd)"));

    try std.testing.expect(!containsExpansion("plain text"));
    try std.testing.expect(!containsExpansion(""));
    try std.testing.expect(!containsExpansion("\\$escaped"));
}

test "containsVariableRef mixed" {
    // $var with preceding \$ shouldn't match the \$, but should match the $var
    try std.testing.expect(containsExpansion("\\$first $real"));
}

test "isDenBuiltin known builtins" {
    try std.testing.expect(isDenBuiltin("str"));
    try std.testing.expect(isDenBuiltin("path"));
    try std.testing.expect(isDenBuiltin("math"));
    try std.testing.expect(isDenBuiltin("watch"));
    try std.testing.expect(isDenBuiltin("use"));
}

test "isDenBuiltin unknown commands" {
    try std.testing.expect(!isDenBuiltin("ls"));
    try std.testing.expect(!isDenBuiltin("cat"));
    try std.testing.expect(!isDenBuiltin(""));
    try std.testing.expect(!isDenBuiltin("strXY"));
}
