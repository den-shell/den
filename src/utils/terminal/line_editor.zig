//! Line Editor - Full-featured line editing with Vi/Emacs modes
//!
//! This module provides an interactive line editor with:
//! - Vi and Emacs editing modes
//! - History navigation with prefix search
//! - Reverse incremental search (Ctrl+R)
//! - Tab completion with fuzzy matching
//! - Visual selection mode
//! - Kill ring (cut/paste history)
//! - Undo/redo support
//! - Multi-line input handling
//! - Macro recording/playback
//! - Inline suggestions from history

const std = @import("std");
const posix = std.posix;
const builtin = @import("builtin");
const zunic = @import("zunic");

// Import from sibling modules
const terminal_mod = @import("terminal.zig");
const Terminal = terminal_mod.Terminal;
const windows = terminal_mod.windows;
const ansi = @import("../ansi.zig");
const EscapeSequence = @import("escape.zig").EscapeSequence;
const types = @import("types.zig");
const CompletionFn = types.CompletionFn;
const EditingMode = types.EditingMode;
const ViMode = types.ViMode;
const Flow = types.Flow;
const keymap = @import("keymap.zig");
const Widget = keymap.Widget;

// Import from parent utils directory
const SyntaxHighlighter = @import("../syntax_highlight.zig").SyntaxHighlighter;
const cpu_opt = @import("../cpu_opt.zig");
const signals = @import("../signals.zig");
const compound = @import("../../parser/compound.zig");

fn historyEntryMatches(entry: []const u8, query: ?[]const u8, current_line: []const u8) bool {
    if (std.mem.eql(u8, entry, current_line)) return false;
    return if (query) |prefix| std.mem.startsWith(u8, entry, prefix) else true;
}

fn findPreviousHistoryMatch(
    history: []const ?[]const u8,
    from: usize,
    query: ?[]const u8,
    current_line: []const u8,
) ?usize {
    var i = @min(from, history.len);
    while (i > 0) {
        i -= 1;
        const entry = history[i] orelse continue;
        if (historyEntryMatches(entry, query, current_line)) return i;
    }
    return null;
}

fn findNextHistoryMatch(
    history: []const ?[]const u8,
    from: usize,
    query: ?[]const u8,
    current_line: []const u8,
) ?usize {
    if (from >= history.len) return null;
    var i = from + 1;
    while (i < history.len) : (i += 1) {
        const entry = history[i] orelse continue;
        if (historyEntryMatches(entry, query, current_line)) return i;
    }
    return null;
}

/// Whether `entry` is worth offering as the inline completion of `input`.
/// An entry that only adds whitespace has nothing to accept.
fn suggestionUsable(entry: []const u8, input: []const u8) bool {
    if (entry.len <= input.len) return false;
    return std.mem.trim(u8, entry[input.len..], &std.ascii.whitespace).len != 0;
}

/// Pick the ghost-text suggestion for `input` from `history` (oldest first).
///
/// Recency decides: the newest command starting with what the user typed is
/// what they're reaching for, which is why the scan runs backwards. A
/// case-insensitive pass only runs when nothing matched exactly, so a stray
/// Shift still suggests something instead of nothing.
fn findSuggestion(history: []const ?[]const u8, count: usize, input: []const u8) ?[]const u8 {
    if (input.len == 0) return null;
    const upto = @min(count, history.len);

    var i = upto;
    while (i > 0) {
        i -= 1;
        const entry = history[i] orelse continue;
        if (std.mem.startsWith(u8, entry, input) and suggestionUsable(entry, input)) return entry;
    }

    i = upto;
    while (i > 0) {
        i -= 1;
        const entry = history[i] orelse continue;
        if (entry.len <= input.len) continue;
        if (std.ascii.eqlIgnoreCase(entry[0..input.len], input) and suggestionUsable(entry, input)) {
            return entry;
        }
    }

    return null;
}

fn completionReplacement(path_prefix: []const u8, candidate: []const u8, scratch: []u8) ?[]const u8 {
    if (path_prefix.len == 0 or std.mem.startsWith(u8, candidate, path_prefix)) return candidate;

    // Older/custom completion callbacks may return a basename for `dir/<Tab>`.
    // Preserve compatibility with those while treating candidates containing
    // an internal slash as complete words (the native completion contract).
    const without_trailing_slash = std.mem.trimEnd(u8, candidate, "/");
    if (std.mem.indexOfScalar(u8, without_trailing_slash, '/') != null) return candidate;
    if (path_prefix.len + candidate.len > scratch.len) return null;

    @memcpy(scratch[0..path_prefix.len], path_prefix);
    @memcpy(scratch[path_prefix.len .. path_prefix.len + candidate.len], candidate);
    return scratch[0 .. path_prefix.len + candidate.len];
}

fn completionText(candidate: []const u8) []const u8 {
    return if (candidate.len > 0 and (candidate[0] == '\x02' or candidate[0] == '\x03' or candidate[0] == '\x04'))
        candidate[1..]
    else
        candidate;
}

fn normalizedShellWord(word: []const u8, scratch: []u8) ?[]const u8 {
    if (word.len > scratch.len) return null;

    var out: usize = 0;
    var quote: ?u8 = null;
    var escaped = false;
    for (word) |c| {
        if (escaped) {
            scratch[out] = c;
            out += 1;
            escaped = false;
            continue;
        }
        if (c == '\\' and quote != '\'') {
            escaped = true;
            continue;
        }
        if (quote) |q| {
            if (c == q) {
                quote = null;
            } else {
                scratch[out] = c;
                out += 1;
            }
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            continue;
        }
        scratch[out] = c;
        out += 1;
    }
    if (escaped) {
        scratch[out] = '\\';
        out += 1;
    }
    return scratch[0..out];
}

fn longestCommonCompletionPrefix(completions: []const []const u8) []const u8 {
    if (completions.len == 0) return "";

    const first = completionText(completions[0]);
    var common_len = first.len;
    for (completions[1..]) |candidate| {
        const text = completionText(candidate);
        common_len = @min(common_len, text.len);
        var i: usize = 0;
        while (i < common_len and first[i] == text[i]) : (i += 1) {}
        common_len = i;
        if (common_len == 0) break;
    }
    return first[0..common_len];
}

fn shellWordStart(input: []const u8, cursor: usize) usize {
    const end = @min(cursor, input.len);
    var word_start: usize = 0;
    var quote: ?u8 = null;
    var escaped = false;

    for (input[0..end], 0..) |c, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\' and quote != '\'') {
            escaped = true;
            continue;
        }
        if (quote) |q| {
            if (c == q) quote = null;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '|' or c == '&' or c == ';' or c == '(' or c == ')') {
            word_start = i + 1;
        }
    }
    return word_start;
}

fn replaceBufferRange(
    buffer: []u8,
    length: *usize,
    start: usize,
    end: usize,
    replacement: []const u8,
) bool {
    if (start > end or end > length.*) return false;

    const old_range_len = end - start;
    const tail_len = length.* - end;
    const new_len = length.* - old_range_len + replacement.len;
    if (new_len > buffer.len) return false;

    const new_tail_start = start + replacement.len;
    if (new_tail_start > end) {
        std.mem.copyBackwards(u8, buffer[new_tail_start .. new_tail_start + tail_len], buffer[end .. end + tail_len]);
    } else if (new_tail_start < end) {
        std.mem.copyForwards(u8, buffer[new_tail_start .. new_tail_start + tail_len], buffer[end .. end + tail_len]);
    }
    @memcpy(buffer[start .. start + replacement.len], replacement);
    length.* = new_len;
    return true;
}

/// Line editor with history support
pub const LineEditor = struct {
    allocator: std.mem.Allocator,
    buffer: [4096]u8 = undefined,
    cursor: usize = 0,
    length: usize = 0,
    terminal: Terminal = .{},
    prompt: []const u8 = "",
    ps2_prompt: []const u8 = "> ", // Continuation prompt for multi-line input
    history: ?[]?[]const u8 = null,
    history_count: ?*usize = null,
    history_index: ?usize = null,
    saved_line: ?[]const u8 = null, // Save current line when browsing history
    saved_history_cursor: usize = 0,
    history_search_query: ?[]const u8 = null, // Original input used to filter history by prefix
    completion_fn: ?CompletionFn = null, // Callback for tab completion
    // Completion cycling state
    completion_list: ?[][]const u8 = null,
    completion_index: usize = 0,
    completion_word_start: usize = 0,
    completion_path_prefix: ?[]const u8 = null, // Save the path prefix (e.g., "Documents/Projects/")
    // Inline suggestion state
    suggestion: ?[]const u8 = null, // Ghost text: slice of suggestion_entry past what's typed
    suggestion_entry: ?[]const u8 = null, // Owned copy of the history entry it came from
    // Syntax highlighting
    syntax_highlighting: bool = true, // Enable/disable syntax highlighting
    // Wrap-aware redraw: cursor's display row (0-based) within the wrapped line
    // at the last redrawLine(), so the next redraw can move back to the block top.
    rendered_cursor_row: usize = 0,
    // Inline autosuggestions (fish-style)
    autosuggestions: bool = true, // Enable/disable inline autosuggestions
    suggestion_min_chars: usize = 1, // Minimum chars typed before suggesting
    // Prompt refresh callback
    prompt_refresh_fn: ?*const fn (*LineEditor) anyerror!void = null,
    // User data for callbacks (e.g., pointer to Shell)
    user_data: ?*anyopaque = null,
    // Reverse search mode (Ctrl+R)
    reverse_search_mode: bool = false,
    reverse_search_query: [256]u8 = undefined,
    reverse_search_query_len: usize = 0,
    reverse_search_match: ?[]const u8 = null,
    reverse_search_history_index: usize = 0,
    // Undo/Redo support (heap-sliced per entry so LineEditor stays <8 KB instead of 278 KB)
    undo_stack: [50]?UndoState = @splat(null),
    undo_stack_size: usize = 0,
    undo_index: usize = 0, // Current position in undo stack
    // Multi-line input support
    multiline_buffer: ?std.ArrayList(u8) = null, // Accumulated multi-line input
    in_multiline: bool = false, // Currently in multi-line mode
    // Editing mode (Emacs or Vi)
    editing_mode: EditingMode = .emacs,
    // Vi mode state
    vi_mode: ViMode = .insert,
    // Vi pending operator (for d, c, y commands)
    vi_pending_op: ?u8 = null,
    /// Set by universal-argument, so digits typed next replace its value instead
    /// of extending it.
    universal_pending: bool = false,
    /// The numeric argument a command will act on, built up by digit-argument
    /// and universal-argument. Vi's counts are the same mechanism, which is why
    /// this is not named after either mode.
    numeric_arg: usize = 0,
    // Vi last command for repeat with '.'
    vi_last_cmd: ?u8 = null,
    vi_last_count: usize = 1,
    // Emacs-style kill ring (heap-sliced per entry)
    kill_ring: [16]?[]u8 = @splat(null),
    kill_ring_count: usize = 0,
    kill_ring_index: usize = 0, // Current position for yank-pop
    // Fuzzy search mode (Ctrl+S to toggle during reverse search)
    fuzzy_search_mode: bool = false,
    // Visual selection mode (Ctrl+Space to start, movement keys to expand)
    visual_mode: bool = false,
    visual_start: usize = 0, // Start of selection
    // Macro recording/playback
    macro_recording: bool = false,
    macro_buffer: [1024]u8 = undefined,
    macro_len: usize = 0,
    macro_stored: [1024]u8 = undefined,
    macro_stored_len: usize = 0,
    // Transient prompt support
    transient_prompt: ?[]const u8 = null, // Minimal prompt to replace full prompt after Enter
    /// Emit prompt, command and working-directory markers for the terminal.
    shell_integration: bool = false,
    terminal_prompt_anchor: bool = false,
    shell_integration_pid: i32,
    reported_working_directory: ?[]const u8 = null,
    // Set when the line being returned contains bracketed-paste text. Pasted
    // text is literal input: the shell skips history expansion (`!`) for it.
    pasted: bool = false,
    // An inline suggestion was skipped because more input was already waiting
    // (fast typing, or a paste from a terminal without bracketed paste); it is
    // computed once the input goes idle.
    suggestion_pending: bool = false,
    // Discarding the rest of an escape sequence the editor has no use for
    // (a long CSI, or an OSC/DCS string such as a terminal's reply to a
    // query), so none of its bytes become typed text.
    discard_escape: DiscardEscape = .none,
    // When set, everything the editor draws is appended here instead of being
    // written to the terminal (tests inspect what would have been shown).
    output: ?*std.ArrayList(u8) = null,

    /// When true, input is never read from the terminal, so a test can drive the
    /// editor from pushBack alone. Inert in production; the matching output seam
    /// is `output` above.
    no_terminal: bool = false,

    /// Bytes to consume before reading the terminal again.
    ///
    /// One queue serves three jobs: replaying a recorded macro as real input,
    /// re-dispatching the tail of a key sequence that turned out not to match,
    /// and feeding a byte script to a test with no tty attached.
    input_queue: [256]u8 = undefined,
    input_queue_head: usize = 0,
    input_queue_len: usize = 0,

    // --- key dispatch ---
    /// Runs a user-defined widget (`zle -N`) by its index in the shell's list.
    /// Set by the shell, which owns the widgets and the functions behind them;
    /// the editor only knows how to ask. Same seam as prompt_refresh_fn.
    user_widget_fn: ?*const fn (*LineEditor, u16) anyerror!void = null,

    /// Keymaps to consult, owned by the shell. Null disables the keymap and
    /// leaves every key to the built-in handling below, which is the case
    /// before the shell has any (and in tests that do not set it).
    keymaps: ?*keymap.KeymapSet = null,
    /// Bytes of a key sequence read so far that is still ambiguous.
    pending: keymap.KeySeq = .{},
    /// Widget to run if `pending` stops growing: the sequence matched exactly,
    /// but a longer binding also starts with it, so the longer one gets first
    /// refusal. This is how `^X` coexists with `^X(`.
    pending_fallback: ?keymap.Binding = null,
    pending_fallback_len: u8 = 0,
    /// A vi character search is waiting for the key that says what to look for:
    /// 'f', 'F', 't' or 'T'. The next byte is that target, not a key of its own.
    vi_find_pending: ?u8 = null,
    /// The last character search, so `;` and `,` can do it again.
    vi_last_find: ?struct { kind: u8, target: u8 } = null,
    /// A text object is waiting for the key that says which one: 'i' for the
    /// inside of it, 'a' for the whole thing including its delimiters. Only
    /// reachable with an operator pending, since `diw` is the only way to ask.
    vi_textobj_pending: ?u8 = null,
    /// A mark operation is waiting for the key naming the mark: 'm' to set it,
    /// 'g' to go to it.
    vi_mark_pending: ?u8 = null,
    /// Where each mark `a`-`z` sits. Positions in the line being edited, so they
    /// are cleared when a new line starts.
    vi_marks: [26]?usize = @splat(null),

    /// Where the last yank put its text, and how much. Set by yank and yank-pop
    /// and cleared by anything else, since yank-pop only means something
    /// straight after a yank.
    last_yank_at: ?usize = null,
    last_yank_len: usize = 0,

    /// Counts edits to the line. Only ever compared against an earlier value.
    edit_seq: usize = 0,
    /// The keys of the command being typed in vi normal mode, kept so that one
    /// which turns out to change the line can be replayed by `.`.
    vi_change_keys: [128]u8 = undefined,
    vi_change_len: usize = 0,
    /// The last command that changed the line, as the keys that produced it.
    /// Replaying the keys rather than the effect is what makes `.` repeat a
    /// change with its original count and inserted text.
    vi_last_change: [128]u8 = undefined,
    vi_last_change_len: usize = 0,
    /// Set while `.` is feeding those keys back, so the replay is not itself
    /// recorded as the last change.
    vi_replaying_change: bool = false,
    /// How many replayed keys are still to come, so recording resumes once the
    /// replay is spent.
    vi_replay_remaining: usize = 0,

    /// Empty reads since the last byte arrived.
    idle_polls: u8 = 0,
    /// Empty reads to wait through before an ambiguous sequence resolves. Each
    /// is roughly the terminal's read timeout (~100ms), and 1 reproduces the
    /// timing a lone Escape has always had. zsh spells this $KEYTIMEOUT.
    key_timeout_polls: u8 = 1,
    /// Bytes handed to the built-in escape parser, which keeps accumulating
    /// until the sequence is complete.
    escape_seq: keymap.KeySeq = .{},
    in_escape: bool = false,

    const DiscardEscape = enum { none, csi, string, string_esc };

    const UndoState = struct {
        text: []u8,
        cursor: usize,
    };

    pub fn init(allocator: std.mem.Allocator, prompt: []const u8) LineEditor {
        return .{
            .allocator = allocator,
            .prompt = prompt,
            .shell_integration_pid = if (builtin.os.tag == .windows) 0 else std.c.getpid(),
        };
    }

    pub fn setHistory(self: *LineEditor, history: []?[]const u8, count: *usize) void {
        self.history = history;
        self.history_count = count;
    }

    pub fn setCompletionFn(self: *LineEditor, completion_fn: CompletionFn) void {
        self.completion_fn = completion_fn;
    }

    pub fn setPromptRefreshFn(self: *LineEditor, refresh_fn: *const fn (*LineEditor) anyerror!void) void {
        self.prompt_refresh_fn = refresh_fn;
    }

    pub fn setPs2Prompt(self: *LineEditor, ps2: []const u8) void {
        self.ps2_prompt = ps2;
    }

    /// Set the transient prompt (minimal prompt shown after command execution)
    pub fn setTransientPrompt(self: *LineEditor, transient: []const u8) void {
        self.transient_prompt = transient;
    }

    /// Next input byte: queued bytes first, then the terminal. Null means
    /// nothing is available right now (the terminal read times out ~100ms).
    fn nextByte(self: *LineEditor) !?u8 {
        if (self.input_queue_len > 0) {
            const b = self.input_queue[self.input_queue_head];
            self.input_queue_head = (self.input_queue_head + 1) % self.input_queue.len;
            self.input_queue_len -= 1;
            return b;
        }
        if (self.no_terminal) return null;
        return self.terminal.readByte();
    }

    /// Queue bytes to be consumed before any further terminal input. Silently
    /// drops anything past the queue's capacity: the alternative is failing a
    /// keystroke, and 256 bytes is far more than any key sequence or macro.
    fn pushBack(self: *LineEditor, bytes: []const u8) void {
        for (bytes) |b| {
            if (self.input_queue_len >= self.input_queue.len) return;
            const at = (self.input_queue_head + self.input_queue_len) % self.input_queue.len;
            self.input_queue[at] = b;
            self.input_queue_len += 1;
        }
    }

    /// Set the editing mode (Emacs or Vi)
    pub fn setEditingMode(self: *LineEditor, mode: EditingMode) void {
        self.editing_mode = mode;
        if (mode == .vi) {
            // Vi mode starts in insert mode
            self.vi_mode = .insert;
        }
    }

    /// Switch to Vi insert mode
    fn viEnterInsertMode(self: *LineEditor) void {
        self.vi_mode = .insert;
        self.vi_pending_op = null;
        self.numeric_arg = 0;
    }

    /// Switch to Vi normal mode
    fn viEnterNormalMode(self: *LineEditor) void {
        self.vi_mode = .normal;
        self.vi_pending_op = null;
        self.numeric_arg = 0;
        // Move cursor back one grapheme if at end of line (vi convention)
        if (self.cursor > 0 and self.cursor == self.length) {
            self.cursor = self.graphemeAt(self.cursor - 1).start.value;
        }
    }

    /// Move forward by one word (vi style), stepping by grapheme spans so
    /// multi-byte UTF-8 characters are never split mid-codepoint.
    fn moveForwardWord(self: *LineEditor) void {
        // Vi's `w` lands on the first character of the next word. This used to
        // skip the separators and then the word, which stops at the end of the
        // current word -- that is `e`, and it left `dw` deleting "alpha" out of
        // "alpha beta" rather than "alpha ".
        while (self.cursor < self.length and isWordChar(self.buffer[self.cursor])) {
            self.cursor = self.graphemeAt(self.cursor).end.value;
        }
        while (self.cursor < self.length and !isWordChar(self.buffer[self.cursor])) {
            self.cursor = self.graphemeAt(self.cursor).end.value;
        }
    }

    /// Move backward by one word (vi style), grapheme-aware.
    fn moveBackwardWord(self: *LineEditor) void {
        if (self.cursor == 0) return;
        self.cursor = self.graphemeAt(self.cursor - 1).start.value;
        // Skip non-word separators
        while (self.cursor > 0 and !isWordChar(self.buffer[self.cursor])) {
            self.cursor = self.graphemeAt(self.cursor - 1).start.value;
        }
        // Find start of word
        while (self.cursor > 0) {
            const prev_start = self.graphemeAt(self.cursor - 1).start.value;
            if (!isWordChar(self.buffer[prev_start])) break;
            self.cursor = prev_start;
        }
    }

    /// Move to end of current word, grapheme-aware.
    fn moveToEndOfWord(self: *LineEditor) void {
        if (self.cursor >= self.length) return;
        const first_next = self.graphemeAt(self.cursor).end.value;
        if (first_next >= self.length) return;
        self.cursor = first_next;
        // Skip non-word separators
        while (self.cursor < self.length and !isWordChar(self.buffer[self.cursor])) {
            const next = self.graphemeAt(self.cursor).end.value;
            if (next >= self.length) return;
            self.cursor = next;
        }
        // Advance while the following grapheme is still a word character
        while (self.cursor < self.length) {
            const next = self.graphemeAt(self.cursor).end.value;
            if (next >= self.length or !isWordChar(self.buffer[next])) break;
            self.cursor = next;
        }
    }

    fn isWordChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
    }

    /// Check if input is incomplete and needs continuation
    /// Returns true if:
    /// - Line ends with backslash (line continuation)
    /// - Unclosed single or double quotes
    /// - Unclosed parentheses, brackets, or braces
    pub fn isIncomplete(input: []const u8) bool {
        if (input.len == 0) return false;

        // Check for backslash continuation at end of line
        // A trailing backslash (not escaped) indicates continuation
        var trailing_backslashes: usize = 0;
        var i: usize = input.len;
        while (i > 0) {
            i -= 1;
            if (input[i] == '\\') {
                trailing_backslashes += 1;
            } else {
                break;
            }
        }
        // Odd number of backslashes at end means continuation
        if (trailing_backslashes % 2 == 1) return true;

        // Check for unclosed quotes and brackets
        var in_single_quote = false;
        var in_double_quote = false;
        var paren_depth: i32 = 0;
        var brace_depth: i32 = 0;
        var bracket_depth: i32 = 0;

        i = 0;
        while (i < input.len) : (i += 1) {
            const c = input[i];

            // Handle escape sequences (only in double quotes or unquoted)
            if (c == '\\' and !in_single_quote and i + 1 < input.len) {
                i += 1; // Skip escaped character
                continue;
            }

            // Handle quotes
            if (c == '\'' and !in_double_quote) {
                in_single_quote = !in_single_quote;
                continue;
            }
            if (c == '"' and !in_single_quote) {
                in_double_quote = !in_double_quote;
                continue;
            }

            // Only count brackets outside quotes
            if (!in_single_quote and !in_double_quote) {
                switch (c) {
                    '(' => paren_depth += 1,
                    ')' => paren_depth -= 1,
                    '{' => brace_depth += 1,
                    '}' => brace_depth -= 1,
                    '[' => bracket_depth += 1,
                    ']' => bracket_depth -= 1,
                    else => {},
                }
            }
        }

        // Input is incomplete if any quotes are unclosed or brackets unbalanced
        if (in_single_quote or in_double_quote or paren_depth > 0 or brace_depth > 0 or bracket_depth > 0) return true;

        // ...or if the shell grammar says more must follow: an open `for`,
        // `while`, `if` or `case`, a trailing `&&`/`||`/`|`, a here-document
        // without its terminator. Enter then continues on a PS2 line rather
        // than running half a command.
        return compound.completeness(std.heap.page_allocator, input) == .incomplete;
    }

    /// Read a line with editing support
    // -----------------------------------------------------------------------
    // Widgets
    //
    // Named editing actions, so a key can be bound to one by name. Most are a
    // single call to a method that already existed; the ones defined here are
    // the actions that only existed as inline switch arms, plus the composites
    // where Den overloads a key by context.
    // -----------------------------------------------------------------------

    /// Ctrl+C: abandon whatever is in progress.
    fn sendBreak(self: *LineEditor) !Flow {
        if (self.reverse_search_mode) {
            try self.cancelReverseSearch();
            try self.writeBytes("\r\n");
            self.length = 0;
            self.cursor = 0;
            try self.displayPrompt();
            self.resetRenderedRowToPrompt();
            return .cont;
        }

        if (self.completion_list != null) {
            self.clearCompletionState();
            try self.writeBytes("^C\r\n");
            try self.displayPrompt();
            self.length = 0;
            self.cursor = 0;
            self.resetRenderedRowToPrompt();
            return .cont;
        }

        if (self.multiline_buffer) |*mlb| {
            mlb.deinit(self.allocator);
            self.multiline_buffer = null;
            self.in_multiline = false;
        }

        // Nothing typed: just a fresh prompt. Avoids a duplicate prompt after
        // Ctrl+C'ing an external command.
        if (self.length == 0) {
            try self.writeBytes("\r\n");
            try self.displayPrompt();
            self.resetRenderedRowToPrompt();
            return .cont;
        }

        try self.writeBytes("^C\r\n");
        return .interrupt;
    }

    /// Ctrl+D: end of input on an empty line, otherwise delete forward.
    fn deleteCharOrEof(self: *LineEditor) !Flow {
        if (self.length == 0) {
            if (self.completion_list != null) try self.clearCompletionDisplay();
            try self.writeBytes("\r\n");
            return .eof;
        }
        try self.deleteChar();
        return .cont;
    }

    /// Insert the key that was typed.
    fn selfInsert(self: *LineEditor, key: []const u8) !void {
        if (key.len == 0) return;
        const b = key[0];
        if (b >= 0xC2) try self.insertUtf8(b) else try self.insertChar(b);
    }

    /// Insert the next key literally, whatever it is.
    fn quotedInsert(self: *LineEditor) !void {
        const b = (try self.nextByte()) orelse return;
        try self.insertChar(b);
    }

    fn killWholeLine(self: *LineEditor) !void {
        if (self.length == 0) return;
        self.saveUndoState();
        self.pushToKillRing(self.buffer[0..self.length]);
        self.length = 0;
        self.cursor = 0;
        try self.redrawLine();
    }

    fn undefinedKey(self: *LineEditor) !void {
        try self.writeBytes("\x07");
    }

    /// Read any remaining UTF-8 continuation bytes for `lead` into `out`.
    fn readUtf8Codepoint(self: *LineEditor, lead: u8, out: *[4]u8) !usize {
        out[0] = lead;
        const total = utf8SeqLen(lead);
        var got: usize = 1;
        while (got < total) : (got += 1) {
            const b = (try self.nextByte()) orelse break;
            if (!isUtf8Continuation(b)) {
                self.pushBack(&.{b});
                break;
            }
            out[got] = b;
        }
        return got;
    }

    /// Overwrite the grapheme under the cursor (vi replace mode).
    fn viReplaceChar(self: *LineEditor, key: []const u8) !void {
        if (key.len == 0 or self.cursor >= self.length) return;
        var repl: [4]u8 = undefined;
        const repl_len: usize = if (key.len > 1) blk: {
            const n = @min(key.len, repl.len);
            @memcpy(repl[0..n], key[0..n]);
            break :blk n;
        } else if (key[0] >= 0xC2)
            try self.readUtf8Codepoint(key[0], &repl)
        else blk: {
            repl[0] = key[0];
            break :blk 1;
        };

        const span = self.graphemeAt(self.cursor);
        const old_len = span.end.value - span.start.value;
        const new_total = self.length - old_len + repl_len;
        if (new_total > self.buffer.len) return;

        self.saveUndoState();
        const tail_len = self.length - span.end.value;
        if (repl_len < old_len) {
            std.mem.copyForwards(
                u8,
                self.buffer[span.start.value + repl_len .. span.start.value + repl_len + tail_len],
                self.buffer[span.end.value..self.length],
            );
        } else if (repl_len > old_len) {
            std.mem.copyBackwards(
                u8,
                self.buffer[span.start.value + repl_len .. span.start.value + repl_len + tail_len],
                self.buffer[span.end.value..self.length],
            );
        }
        @memcpy(self.buffer[span.start.value .. span.start.value + repl_len], repl[0..repl_len]);
        self.length = new_total;
        const after_repl = span.start.value + repl_len;
        if (after_repl < self.length) {
            self.cursor = after_repl;
        } else {
            self.cursor = span.start.value;
        }
        try self.redrawLine();
    }

    /// Add a character (ASCII or UTF-8) to the incremental-search query.
    fn isearchInsert(self: *LineEditor, key: []const u8) !void {
        if (key.len == 0) return;
        var bytes: [4]u8 = undefined;
        const n: usize = if (key.len > 1) blk: {
            const k = @min(key.len, bytes.len);
            @memcpy(bytes[0..k], key[0..k]);
            break :blk k;
        } else if (key[0] >= 0xC2)
            try self.readUtf8Codepoint(key[0], &bytes)
        else blk: {
            bytes[0] = key[0];
            break :blk 1;
        };
        if (self.reverse_search_query_len + n > self.reverse_search_query.len) return;
        @memcpy(self.reverse_search_query[self.reverse_search_query_len .. self.reverse_search_query_len + n], bytes[0..n]);
        self.reverse_search_query_len += n;
        if (self.history_count) |count| self.reverse_search_history_index = count.*;
        try self.updateReverseSearch();
    }

    /// Remove the last grapheme/UTF-8 character from the incremental-search query.
    fn isearchDeleteChar(self: *LineEditor) !void {
        if (self.reverse_search_query_len == 0) return;
        var q = self.reverse_search_query_len - 1;
        while (q > 0 and isUtf8Continuation(self.reverse_search_query[q])) : (q -= 1) {}
        self.reverse_search_query_len = q;
        if (self.history_count) |count| self.reverse_search_history_index = count.*;
        try self.updateReverseSearch();
    }

    /// A key with no meaning during incremental search accepts the match and is
    /// then run as itself -- zsh's rule. Den used to drop it silently.
    fn isearchAcceptAndRedispatch(self: *LineEditor, key: []const u8) !void {
        try self.acceptReverseSearch();
        self.pushBack(key);
    }

    // Vi mode transitions.

    /// Step out of line editing so a shell function can run: leave raw mode,
    /// stop bracketed paste, and move off the prompt line.
    pub fn pauseForWidget(self: *LineEditor) !void {
        self.clearSuggestion();
        terminal_mod.setBracketedPasteActive(false);
        self.writeBytes("\x1B[?2004l") catch {};
        try self.writeBytes("\r\n");
        try self.terminal.disableRawMode();
    }

    /// Step back in afterwards and repaint the line.
    pub fn resumeAfterWidget(self: *LineEditor) !void {
        try self.terminal.enableRawMode();
        terminal_mod.setBracketedPasteActive(true);
        self.writeBytes("\x1B[?2004h") catch {};
        self.resetRenderedRowToPrompt();
        try self.redrawLine();
    }

    /// Replace the line with what a widget left behind.
    pub fn setLineContents(self: *LineEditor, text: []const u8, cursor: usize) void {
        self.length = @min(text.len, self.buffer.len);
        @memcpy(self.buffer[0..self.length], text[0..self.length]);
        self.cursor = @min(cursor, self.length);
    }

    /// The line as it stands, for a widget to read.
    pub fn lineContents(self: *const LineEditor) []const u8 {
        return self.buffer[0..self.length];
    }

    /// Whether this widget's job is to build the numeric argument, in which case
    /// running it must not clear what it has built so far.
    fn isArgumentWidget(widget: Widget) bool {
        return switch (widget) {
            .digit_argument, .universal_argument, .vi_digit_or_beginning_of_line => true,
            else => false,
        };
    }

    /// Consume a pending numeric prefix, defaulting to 1.
    ///
    /// Only vi normal mode ever sets one, so the repeatable widgets can call
    /// this unconditionally: in emacs the count is always 0 and this is 1.
    fn takeCount(self: *LineEditor) usize {
        const n = if (self.numeric_arg == 0) 1 else self.numeric_arg;
        self.numeric_arg = 0;
        self.universal_pending = false;
        return n;
    }

    fn viAddNext(self: *LineEditor) void {
        if (self.cursor < self.length) {
            self.cursor = self.graphemeAt(self.cursor).end.value;
        }
        self.viEnterInsertMode();
    }

    fn viAddEol(self: *LineEditor) void {
        self.cursor = self.length;
        self.viEnterInsertMode();
    }

    fn viInsertBol(self: *LineEditor) void {
        self.cursor = 0;
        self.viEnterInsertMode();
    }

    /// There is only one line to open onto, so this goes to its end.
    fn viOpenLine(self: *LineEditor) void {
        self.cursor = self.length;
        self.viEnterInsertMode();
    }

    fn viSubstitute(self: *LineEditor) !void {
        if (self.cursor < self.length) try self.deleteChar();
        self.viEnterInsertMode();
    }

    fn viChangeWholeLine(self: *LineEditor) !void {
        self.length = 0;
        self.cursor = 0;
        self.viEnterInsertMode();
        try self.redrawLine();
    }

    fn viChangeEol(self: *LineEditor) !void {
        self.length = self.cursor;
        self.viEnterInsertMode();
        try self.redrawLine();
    }

    /// Drive the keymap over a script of bytes, the way readLine's loop does,
    /// and settle anything left pending as the read timeout would. This is the
    /// entry point for testing key dispatch without a terminal.
    fn feedKeys(self: *LineEditor, bytes: []const u8) !Flow {
        self.pushBack(bytes);
        while (try self.nextByte()) |b| {
            // Mirrors readLine's per-byte handling.
            if (self.macro_recording) self.recordKey(b);
            if (try self.keymapProbe(b)) |flow| switch (flow) {
                .cont => {},
                else => return flow,
            };
        }
        if (self.pending.len > 0) return try self.resolvePending();
        return .cont;
    }

    /// Which way a key moves the highlight in the completion menu.
    const MenuDirection = enum { up, down, left, right };

    /// Move the highlight within the completion menu.
    ///
    /// The list is laid out column-major (idx = col * rows + row), so down/up
    /// step within a column and left/right step between columns -- matching what
    /// the user sees, instead of both axes moving linearly.
    fn menuSelectMove(self: *LineEditor, dir: MenuDirection) !void {
        const list = self.completion_list orelse return;
        const len = list.len;
        if (len == 0) return;
        const grid = self.completionGrid();
        const nr = @max(1, grid.rows);
        const col = self.completion_index / nr;
        const row = self.completion_index % nr;

        switch (dir) {
            .down => {
                // Next row in this column; wrap to the column's top.
                const ni = col * nr + (row + 1);
                self.completion_index = if (row + 1 < nr and ni < len) ni else col * nr;
            },
            .up => {
                if (row > 0) {
                    self.completion_index -= 1;
                } else {
                    // Wrap to the bottom-most populated row of this column.
                    var r = nr - 1;
                    while (col * nr + r >= len) r -= 1;
                    self.completion_index = col * nr + r;
                }
            },
            .right => {
                // Next column, same row; wrap to the first column.
                const ni = (col + 1) * nr + row;
                self.completion_index = if (col + 1 < grid.cols and ni < len) ni else row;
            },
            .left => {
                if (col > 0) {
                    self.completion_index = (col - 1) * nr + row;
                } else {
                    // Wrap to the last column that has an item in this row.
                    var c = grid.cols - 1;
                    while (c * nr + row >= len) c -= 1;
                    self.completion_index = c * nr + row;
                }
            },
        }
        try self.applyCurrentCompletion();
        try self.updateCompletionListHighlight();
    }

    /// Keys the completion menu handles itself, so the menu guard must not
    /// dismiss it before they run: accept-line takes the highlighted entry, Tab
    /// cycles, and the rest already check for an open menu.
    fn managesCompletionMenu(widget: Widget) bool {
        return switch (widget) {
            .accept_line,
            .expand_or_complete,
            .reverse_menu_complete,
            .den_escape,
            .send_break,
            .delete_char_or_eof,
            => true,
            else => false,
        };
    }

    /// While the completion menu is open it owns the arrow keys, and any other
    /// key dismisses it before doing its usual job.
    ///
    /// This is deliberately imperative rather than a `menuselect` keymap: zsh's
    /// menuselect falls through to the parent keymap for everything it does not
    /// bind, and implementing that fallthrough would cost a second lookup on
    /// every keystroke for this one feature.
    fn menuGuard(self: *LineEditor, widget: Widget) !bool {
        if (self.completion_list == null) return false;
        const dir: ?MenuDirection = switch (widget) {
            .up_line_or_history => .up,
            .down_line_or_history => .down,
            .backward_char => .left,
            .forward_char, .forward_char_or_autosuggest => .right,
            else => null,
        };
        if (dir) |d| {
            try self.menuSelectMove(d);
            return true;
        }
        if (!managesCompletionMenu(widget)) self.clearCompletionState();
        return false;
    }

    /// What an unbound key does. This is where ordinary typing is handled: the
    /// keymaps bind no printable characters, so every one of them lands here.
    fn dispatchUnbound(self: *LineEditor, seq: []const u8) !Flow {
        if (seq.len != 1) return .cont;
        const id = self.activeKeymapId();
        if (keymap.fallbackWidget(id, seq[0])) |widget| {
            if (try self.menuGuard(widget)) return .cont;
            return self.invokeWidget(widget, seq);
        }
        // An unbound control character does nothing, which is what the previous
        // hand-written dispatch did for the ones it had no arm for. Bind
        // `undefined-key` to one explicitly to get a beep instead.
        if (id == .vicmd) {
            // Mirrors vi normal mode discarding a pending operator and count on
            // any key it does not understand.
            self.vi_pending_op = null;
            self.numeric_arg = 0;
        }
        return .cont;
    }

    /// Which keymap is in force right now.
    fn activeKeymapId(self: *const LineEditor) keymap.KeymapId {
        if (self.reverse_search_mode) return .isearch;
        if (self.editing_mode == .vi) return switch (self.vi_mode) {
            .normal => .vicmd,
            .replace => .vireplace,
            .insert => .viins,
        };
        return .emacs;
    }

    /// Offer a byte to the keymap.
    ///
    /// Returns null when the keymap has nothing to say and the byte should take
    /// the built-in path below -- which is every byte that begins no binding, so
    /// ordinary typing costs one lookup and nothing else.
    fn keymapProbe(self: *LineEditor, byte: u8) !?Flow {
        // Accumulate the keys of a vi command, so one that turns out to change
        // the line can be replayed by `.`. This comes first so that the keys
        // consumed as data below -- a search target, a mark name, a text object
        // -- are recorded too: without them `.` would replay `di` and not `diw`.
        // Insert-mode keys count as well, being part of what `cw` did. `.`
        // itself is never recorded, and neither is the replay it drives.
        if (self.vi_replaying_change) {
            if (self.vi_replay_remaining == 0) {
                self.vi_replaying_change = false;
            } else {
                self.vi_replay_remaining -= 1;
            }
        }
        const recording_vi = self.editing_mode == .vi and !self.vi_replaying_change;
        if (recording_vi) {
            const starting_command = self.vi_mode == .normal and !self.viCommandInFlight();
            if (starting_command) self.vi_change_len = 0;
            self.viRecordKey(byte);
        }
        const mode_before = self.vi_mode;
        const edits_before = self.edit_seq;

        // A vi character search takes the next key as its target, not as a key.
        // This has to come before the keymap, or `df,` would look `,` up and
        // find the repeat-find binding instead of using it as the target.
        if (self.vi_find_pending) |kind| {
            self.vi_find_pending = null;
            try self.viRunFind(kind, byte);
            if (recording_vi) self.viSettleChange(mode_before, edits_before);
            return .cont;
        }

        // Likewise the key naming a mark.
        if (self.vi_mark_pending) |kind| {
            self.vi_mark_pending = null;
            try self.viRunMark(kind, byte);
            if (recording_vi) self.viSettleChange(mode_before, edits_before);
            return .cont;
        }

        // Likewise the key naming a text object: in `diw` the `w` says which
        // object, and `ci"` needs the quote as data rather than as a binding.
        if (self.vi_textobj_pending) |scope| {
            self.vi_textobj_pending = null;
            const op = self.vi_pending_op;
            self.vi_pending_op = null;
            if (op) |operator| {
                if (self.viTextObject(scope == 'i', byte)) |span| {
                    try self.applyOperatorToRange(operator, span.from, span.to);
                }
            }
            self.numeric_arg = 0;
            if (recording_vi) self.viSettleChange(mode_before, edits_before);
            return .cont;
        }

        var probe = self.pending;
        if (!probe.push(byte)) {
            // Longer than any bindable sequence; give up on it.
            self.clearPending();
            return null;
        }

        // With no KeymapSet -- a bare editor in a test, or before the shell hands
        // its keymaps over -- fall back to the compiled-in defaults, which are
        // static data. Without this the editor would have nothing but
        // self-insert, so Enter would not even submit.
        const id = self.activeKeymapId();
        const found = if (self.keymaps) |maps|
            maps.getConst(id).lookup(probe.slice())
        else
            keymap.lookupDefaults(id, probe.slice());

        switch (found) {
            .exact => |binding| {
                self.clearPending();
                if (try self.menuGuard(binding.widget)) return .cont;
                const flow = try self.invokeBinding(binding, probe.slice());
                if (recording_vi) self.viSettleChange(mode_before, edits_before);
                return flow;
            },
            .exact_prefix => |binding| {
                // Wait for the longer binding, remembering this one.
                self.pending = probe;
                self.pending_fallback = binding;
                self.pending_fallback_len = probe.len;
                return .cont;
            },
            .prefix => {
                self.pending = probe;
                return .cont;
            },
            .none => {
                if (self.pending.len == 0) {
                    const flow = try self.dispatchUnbound(probe.slice());
                    if (recording_vi) self.viSettleChange(mode_before, edits_before);
                    return flow;
                }
                // Mid-sequence and nothing matches.
                self.clearPending();
                const flow = try self.flushUnmatched(probe);
                if (recording_vi) self.viSettleChange(mode_before, edits_before);
                return flow;
            },
        }
    }

    fn clearPending(self: *LineEditor) void {
        self.pending.clear();
        self.pending_fallback = null;
        self.pending_fallback_len = 0;
    }

    /// Nothing matches this sequence and nothing will.
    ///
    /// Dispatch its first byte as an unbound key and put the rest back, so a
    /// partially typed sequence is typed rather than lost: with only `éé` bound,
    /// a single `é` followed by Enter used to discard both the character and the
    /// Enter. Consuming the first byte guarantees progress.
    fn flushUnmatched(self: *LineEditor, seq: keymap.KeySeq) !Flow {
        if (seq.len == 0) return .cont;

        // An escape sequence the tables do not list goes to the built-in parser,
        // which understands the forms they leave out.
        if (seq.bytes[0] == 0x1B) {
            self.handOffToEscapeParser(seq);
            return .cont;
        }

        if (seq.len > 1) self.pushBack(seq.slice()[1..]);
        return self.dispatchUnbound(seq.slice()[0..1]);
    }

    /// Resume the built-in escape handling for a sequence the keymap rejected.
    fn handOffToEscapeParser(self: *LineEditor, seq: keymap.KeySeq) void {
        if (seq.len == 0 or seq.bytes[0] != 0x1B) return; // nothing else to try

        // OSC, DCS, APC and PM strings -- a terminal answering a colour or
        // device query -- run until BEL or ESC \ and are never input. They are
        // longer than any key, so discard the rest rather than accumulating it
        // and then letting the tail, including whatever key follows, be read as
        // part of a sequence.
        if (seq.len >= 2 and (seq.bytes[1] == ']' or seq.bytes[1] == 'P' or
            seq.bytes[1] == '_' or seq.bytes[1] == '^'))
        {
            self.discard_escape = .string;
            return;
        }

        self.escape_seq = seq;
        self.in_escape = true;
    }

    /// Nothing more arrived: settle an ambiguous sequence.
    fn resolvePending(self: *LineEditor) !Flow {
        const seq = self.pending;
        const fallback = self.pending_fallback;
        const fallback_len = self.pending_fallback_len;
        self.clearPending();

        if (fallback) |binding| {
            // Run the shorter binding and re-dispatch whatever followed it.
            if (seq.len > fallback_len) self.pushBack(seq.slice()[fallback_len..]);
            if (try self.menuGuard(binding.widget)) return .cont;

            const recording_vi = self.editing_mode == .vi and !self.vi_replaying_change;
            const mode_before = self.vi_mode;
            const edits_before = self.edit_seq;
            const flow = try self.invokeBinding(binding, seq.slice()[0..fallback_len]);
            if (recording_vi) self.viSettleChange(mode_before, edits_before);
            return flow;
        }
        return self.flushUnmatched(seq);
    }

    /// Remember the keys of a vi command so `.` can run it again.
    ///
    /// The command is accumulated as it is typed; once dispatch is done, whether
    /// it changed the line decides if it becomes the last change. A `c` command
    /// leaves insert mode open, so recording continues until normal mode returns
    /// and the inserted text is part of what `.` replays.
    fn viRecordKey(self: *LineEditor, byte: u8) void {
        if (self.vi_change_len < self.vi_change_keys.len) {
            self.vi_change_keys[self.vi_change_len] = byte;
            self.vi_change_len += 1;
        }
    }

    /// Decide what the key just dispatched means for `.`.
    ///
    /// Still inserting means the command is unfinished -- `cw` is not done until
    /// Escape -- so keep accumulating. Otherwise a command that edited the line
    /// becomes the last change, and one that only moved around is discarded.
    fn viSettleChange(self: *LineEditor, mode_before: ViMode, edits_before: usize) void {
        if (self.vi_mode == .insert or self.vi_mode == .replace) return;

        // The command is still being typed: an operator waiting for its motion,
        // a search or text object waiting for its key, a count part-way through,
        // an unfinished key sequence. None of those change the line by
        // themselves, so they must not be mistaken for a motion and discarded.
        if (self.viCommandInFlight()) return;

        const changed = self.edit_seq != edits_before;
        const left_insert = mode_before != .normal and self.vi_mode == .normal;
        if (changed or left_insert) {
            self.viCommitChange();
            return;
        }
        // A motion, or anything else that left the line alone.
        self.vi_change_len = 0;
    }

    /// Whether a vi command is part-way through being typed.
    fn viCommandInFlight(self: *const LineEditor) bool {
        return self.vi_pending_op != null or
            self.vi_find_pending != null or
            self.vi_textobj_pending != null or
            self.vi_mark_pending != null or
            self.numeric_arg != 0 or
            self.pending.len > 0;
    }

    fn viCommitChange(self: *LineEditor) void {
        if (self.vi_change_len == 0) return;
        @memcpy(self.vi_last_change[0..self.vi_change_len], self.vi_change_keys[0..self.vi_change_len]);
        self.vi_last_change_len = self.vi_change_len;
        self.vi_change_len = 0;
    }

    /// Feed the last change's keys back through dispatch.
    fn viRepeatChange(self: *LineEditor) !void {
        if (self.vi_last_change_len == 0) return;
        self.vi_replaying_change = true;
        self.vi_replay_remaining = self.vi_last_change_len;
        self.pushBack(self.vi_last_change[0..self.vi_last_change_len]);
    }

    /// Record or jump to a mark.
    ///
    /// Only `a`-`z` are stored. Going to a mark is an exclusive motion, so
    /// ``d`a`` covers the text between here and there without the character the
    /// cursor sits on at the far end.
    fn viRunMark(self: *LineEditor, kind: u8, name: u8) !void {
        if (name < 'a' or name > 'z') {
            self.vi_pending_op = null;
            self.numeric_arg = 0;
            return;
        }
        const slot = name - 'a';

        if (kind == 'm') {
            self.vi_marks[slot] = self.cursor;
            return;
        }

        const target = self.vi_marks[slot] orelse {
            // Vi does nothing for a mark that was never set.
            self.vi_pending_op = null;
            self.numeric_arg = 0;
            return;
        };
        const to = @min(target, self.length);

        if (self.vi_pending_op) |op| {
            self.vi_pending_op = null;
            try self.applyOperatorToRange(op, @min(self.cursor, to), @max(self.cursor, to));
            return;
        }

        self.cursor = to;
        try self.redrawLine();
    }

    /// The span a text object covers, or null when the cursor is not in one.
    ///
    /// `inner` is the inside: the word itself, or what sits between a pair of
    /// delimiters. Otherwise the delimiters come too, and for a word so does the
    /// whitespace after it -- which is what `daw` removing a word and its gap
    /// relies on.
    fn viTextObject(self: *const LineEditor, inner: bool, kind: u8) ?struct { from: usize, to: usize } {
        if (self.length == 0) return null;

        if (kind == 'w' or kind == 'W') {
            const at = @min(self.cursor, self.length - 1);
            const on_word = isWordChar(self.buffer[at]);

            var from = at;
            while (from > 0 and isWordChar(self.buffer[from - 1]) == on_word) from -= 1;
            var to = at + 1;
            while (to < self.length and isWordChar(self.buffer[to]) == on_word) to += 1;

            if (!inner and on_word) {
                // `aw` takes the run of whitespace after the word, or the one
                // before it when the word ends the line.
                const end_of_word = to;
                while (to < self.length and !isWordChar(self.buffer[to])) to += 1;
                if (to == end_of_word) {
                    while (from > 0 and !isWordChar(self.buffer[from - 1])) from -= 1;
                }
            }
            return .{ .from = from, .to = to };
        }

        // Delimiter pairs. A quote is its own closer, so the pair is found by
        // walking the line; brackets nest, so they are counted outwards.
        const pair: ?struct { open: u8, close: u8 } = switch (kind) {
            '"' => .{ .open = '"', .close = '"' },
            '\'' => .{ .open = '\'', .close = '\'' },
            '`' => .{ .open = '`', .close = '`' },
            '(', ')', 'b' => .{ .open = '(', .close = ')' },
            '[', ']' => .{ .open = '[', .close = ']' },
            '{', '}', 'B' => .{ .open = '{', .close = '}' },
            '<', '>' => .{ .open = '<', .close = '>' },
            else => null,
        };
        const p = pair orelse return null;

        var open_at: ?usize = null;
        var close_at: ?usize = null;

        if (p.open == p.close) {
            // Take the pair the cursor falls inside, or the next one after it.
            var i: usize = 0;
            while (i < self.length) : (i += 1) {
                if (self.buffer[i] != p.open) continue;
                var j = i + 1;
                while (j < self.length and self.buffer[j] != p.close) j += 1;
                if (j >= self.length) break;
                if (self.cursor <= j) {
                    open_at = i;
                    close_at = j;
                    break;
                }
                i = j;
            }
        } else {
            // Nearest unmatched opener at or before the cursor.
            var depth: usize = 0;
            var i = @min(self.cursor, self.length - 1) + 1;
            while (i > 0) {
                i -= 1;
                const c = self.buffer[i];
                if (c == p.close and i != self.cursor) {
                    depth += 1;
                } else if (c == p.open) {
                    if (depth == 0) {
                        open_at = i;
                        break;
                    }
                    depth -= 1;
                }
            }
            if (open_at) |start| {
                var d: usize = 0;
                var j = start + 1;
                while (j < self.length) : (j += 1) {
                    const c = self.buffer[j];
                    if (c == p.open) {
                        d += 1;
                    } else if (c == p.close) {
                        if (d == 0) {
                            close_at = j;
                            break;
                        }
                        d -= 1;
                    }
                }
            }
        }

        const start = open_at orelse return null;
        const end = close_at orelse return null;
        if (inner) {
            if (end <= start + 1) return null; // nothing between them
            return .{ .from = start + 1, .to = end };
        }
        return .{ .from = start, .to = end + 1 };
    }

    /// Where a vi character search lands, or null if the character is not there.
    ///
    /// `f`/`t` look forward from after the cursor, `F`/`T` back from before it;
    /// the `till` forms stop one short, beside the character rather than on it.
    fn viFindTarget(self: *const LineEditor, kind: u8, target: u8) ?usize {
        switch (kind) {
            'f', 't' => {
                var i = self.cursor + 1;
                while (i < self.length) : (i += 1) {
                    if (self.buffer[i] == target) {
                        return if (kind == 't') (if (i == 0) null else i - 1) else i;
                    }
                }
                return null;
            },
            'F', 'T' => {
                if (self.cursor == 0) return null;
                var i = self.cursor;
                while (i > 0) {
                    i -= 1;
                    if (self.buffer[i] == target) {
                        return if (kind == 'T') (if (i + 1 >= self.length) null else i + 1) else i;
                    }
                }
                return null;
            },
            else => return null,
        }
    }

    /// Run a character search, applying a pending operator over what it covers.
    ///
    /// Forward searches are inclusive, so `df,` takes the comma; backward ones
    /// are exclusive, leaving the character under the cursor alone.
    fn viRunFind(self: *LineEditor, kind: u8, target: u8) !void {
        self.vi_last_find = .{ .kind = kind, .target = target };

        const found = self.viFindTarget(kind, target) orelse {
            // Vi does nothing at all when the character is not on the line, and
            // a pending operator is dropped rather than applied to something
            // arbitrary.
            self.vi_pending_op = null;
            self.numeric_arg = 0;
            return;
        };

        if (self.vi_pending_op) |op| {
            self.vi_pending_op = null;
            const forward = kind == 'f' or kind == 't';
            const from = @min(self.cursor, found);
            var to = @max(self.cursor, found);
            if (forward and to < self.length) to += 1;
            try self.applyOperatorToRange(op, from, to);
            return;
        }

        self.cursor = found;
        try self.redrawLine();
    }

    /// How far a motion reaches when an operator is applied over it.
    ///
    /// Vi distinguishes the two: `dw` stops before the next word, while `de`
    /// takes the last character of this one. Returns null for anything that is
    /// not a motion, which aborts a pending operator.
    const MotionExtent = enum { exclusive, inclusive };

    fn motionExtent(widget: Widget) ?MotionExtent {
        return switch (widget) {
            .backward_char,
            .forward_char,
            .vi_forward_word,
            .vi_backward_word,
            .beginning_of_line,
            .vi_digit_or_beginning_of_line,
            .backward_word,
            .forward_word,
            => .exclusive,

            .vi_forward_word_end,
            .vi_end_of_line,
            .end_of_line,
            => .inclusive,

            else => null,
        };
    }

    /// The operator key itself, for recognising the doubled form.
    fn operatorKey(widget: Widget) ?u8 {
        return switch (widget) {
            .vi_delete => 'd',
            .vi_change => 'c',
            .vi_yank => 'y',
            else => null,
        };
    }

    /// Remove `start..end`, saving it to the kill ring.
    fn deleteRange(self: *LineEditor, start: usize, end: usize) !void {
        if (end <= start or start >= self.length) return;
        const stop = @min(end, self.length);
        self.saveUndoState();
        self.pushToKillRing(self.buffer[start..stop]);

        const remaining = self.length - stop;
        var i: usize = 0;
        while (i < remaining) : (i += 1) {
            self.buffer[start + i] = self.buffer[stop + i];
        }
        self.length = start + remaining;
        self.cursor = start;
    }

    /// Apply a pending operator to the whole line, which is what repeating the
    /// operator key means: `dd`, `cc`, `yy`.
    fn applyOperatorToLine(self: *LineEditor, op: u8) !void {
        switch (op) {
            'y' => self.pushToKillRing(self.buffer[0..self.length]),
            'd' => try self.deleteRange(0, self.length),
            'c' => {
                try self.deleteRange(0, self.length);
                self.viEnterInsertMode();
            },
            else => {},
        }
        try self.redrawLine();
    }

    /// Run `widget` as a motion and apply the pending operator over the text it
    /// moved across.
    fn applyOperatorOverMotion(
        self: *LineEditor,
        op: u8,
        widget: Widget,
        extent: MotionExtent,
        key: []const u8,
    ) !void {
        const start = self.cursor;
        _ = try self.invokeWidget(widget, key);
        const moved_to = self.cursor;

        var from = @min(start, moved_to);
        var to = @max(start, moved_to);
        // An inclusive motion takes the character it lands on as well.
        if (extent == .inclusive and to < self.length) to += 1;
        if (from > self.length) from = self.length;

        try self.applyOperatorToRange(op, from, to);
    }

    /// Apply an operator to an explicit range, as a text object or a character
    /// search produces.
    fn applyOperatorToRange(self: *LineEditor, op: u8, from: usize, to: usize) !void {
        switch (op) {
            'y' => {
                if (to > from) self.pushToKillRing(self.buffer[from..@min(to, self.length)]);
                // Yanking leaves the cursor at the start of the region.
                self.cursor = from;
            },
            'd' => try self.deleteRange(from, to),
            'c' => {
                try self.deleteRange(from, to);
                self.viEnterInsertMode();
            },
            else => {},
        }
        try self.redrawLine();
    }

    /// Run a binding. Macro bindings (`bindkey -s`) push their text into the
    /// input to be dispatched as if typed; everything else is a widget.
    pub fn invokeBinding(self: *LineEditor, binding: keymap.Binding, key: []const u8) !Flow {
        // An operator is waiting for a motion. Resolving it here rather than in
        // invokeWidget means it composes with whatever the motion keys are bound
        // to, so rebinding `w` also changes what `dw` covers.
        if (self.vi_pending_op) |op| {
            // A character search is a motion whose target has not arrived yet,
            // so it keeps the operator armed; viRunFind applies it once the
            // target key comes in. `;` and `,` run straight away and consume it.
            switch (binding.widget) {
                .vi_find_char,
                .vi_find_char_back,
                .vi_till_char,
                .vi_till_char_back,
                .vi_repeat_find,
                .vi_repeat_find_reverse,
                .vi_goto_mark,
                => return self.invokeWidget(binding.widget, key),
                else => {},
            }

            // With an operator waiting, `i` and `a` are the text-object scopes
            // rather than ways into insert mode, which is what `diw` and `ca(`
            // are asking for.
            switch (binding.widget) {
                .vi_insert => {
                    self.vi_textobj_pending = 'i';
                    return .cont;
                },
                .vi_add_next => {
                    self.vi_textobj_pending = 'a';
                    return .cont;
                },
                else => {},
            }

            self.vi_pending_op = null;

            // The operator key again means the whole line: `dd`, `cc`, `yy`.
            if (operatorKey(binding.widget)) |again| {
                if (again == op) {
                    try self.applyOperatorToLine(op);
                    return .cont;
                }
                // A different operator replaces the pending one.
                self.vi_pending_op = again;
                return .cont;
            }

            // A count still belongs to the motion, so let it through untouched.
            if (binding.widget == .digit_argument) {
                self.vi_pending_op = op;
                return self.invokeWidget(binding.widget, key);
            }

            if (motionExtent(binding.widget)) |extent| {
                // Vi's one irregular pair: `cw` on a word behaves as `ce`, so it
                // changes the word without swallowing the space after it. `dw`
                // does take the space.
                var motion = binding.widget;
                var reach = extent;
                if (op == 'c' and motion == .vi_forward_word and
                    self.cursor < self.length and isWordChar(self.buffer[self.cursor]))
                {
                    motion = .vi_forward_word_end;
                    reach = .inclusive;
                }
                try self.applyOperatorOverMotion(op, motion, reach, key);
                return .cont;
            }

            // Not a motion: vi abandons the operator and the key does nothing.
            self.numeric_arg = 0;
            return .cont;
        }

        if (operatorKey(binding.widget)) |op| {
            self.vi_pending_op = op;
            return .cont;
        }

        if (binding.widget == .push_input) {
            const maps = self.keymaps orelse return .cont;
            if (maps.getString(binding.index)) |text| self.pushBack(text);
            return .cont;
        }
        return self.invokeWidgetIndexed(binding.widget, key, binding.index);
    }

    /// Run a widget. `key` is the byte sequence that triggered it, which the
    /// inserting widgets need (zsh calls it $KEYS).
    pub fn invokeWidget(self: *LineEditor, widget: Widget, key: []const u8) !Flow {
        return self.invokeWidgetIndexed(widget, key, 0);
    }

    /// As invokeWidget, with the binding's index for the widgets that need it.
    pub fn invokeWidgetIndexed(self: *LineEditor, widget: Widget, key: []const u8, key_index: u16) !Flow {
        // yank-pop only means something directly after a yank, so any other
        // action ends the run.
        if (widget != .yank and widget != .yank_pop) self.last_yank_at = null;

        // The argument belongs to one command. Widgets that honour it consume it
        // through takeCount; clearing it here as well means one that ignores it
        // cannot leave it behind for the next command.
        defer if (!isArgumentWidget(widget)) {
            self.numeric_arg = 0;
        };

        switch (widget) {
            .accept_line => return self.acceptLine(),
            .send_break => return self.sendBreak(),
            .delete_char_or_eof => return self.deleteCharOrEof(),
            .undefined_key => try self.undefinedKey(),
            .ignore, .unbound => {},

            .beginning_of_line => try self.moveCursorHome(),
            .end_of_line => try self.moveCursorEnd(),
            .end_of_line_or_autosuggest => {
                if (self.suggestion != null and self.cursor == self.length) {
                    try self.acceptSuggestion();
                } else {
                    try self.moveCursorEnd();
                }
            },
            .backward_char => for (0..self.takeCount()) |_| try self.moveCursorLeft(),
            .forward_char => for (0..self.takeCount()) |_| try self.moveCursorRight(),
            .forward_char_or_autosuggest => {
                if (self.suggestion != null and self.cursor == self.length) {
                    try self.acceptSuggestion();
                } else {
                    try self.moveCursorRight();
                }
            },
            .backward_word => for (0..self.takeCount()) |_| try self.moveCursorWordLeft(),
            .forward_word => for (0..self.takeCount()) |_| try self.moveCursorWordRight(),
            .vi_forward_word => {
                for (0..self.takeCount()) |_| self.moveForwardWord();
                try self.redrawLine();
            },
            .vi_backward_word => {
                for (0..self.takeCount()) |_| self.moveBackwardWord();
                try self.redrawLine();
            },
            .vi_forward_word_end => {
                for (0..self.takeCount()) |_| self.moveToEndOfWord();
                try self.redrawLine();
            },

            .self_insert => for (0..self.takeCount()) |_| try self.selfInsert(key),
            .vi_replace_char => try self.viReplaceChar(key),
            .quoted_insert => try self.quotedInsert(),
            .backward_delete_char => for (0..self.takeCount()) |_| try self.backspace(),
            .delete_char => for (0..self.takeCount()) |_| try self.deleteChar(),
            .transpose_chars => for (0..self.takeCount()) |_| try self.transposeChars(),

            .kill_line => try self.killToEnd(),
            .backward_kill_line => try self.killToStart(),
            .kill_whole_line => try self.killWholeLine(),
            .kill_word => for (0..self.takeCount()) |_| try self.killWordForward(),
            .backward_kill_word => for (0..self.takeCount()) |_| try self.killWordBackward(),
            .yank => try self.yank(),
            .kill_region_or_backward_kill_line => {
                if (self.visual_mode) try self.cutSelection() else try self.killToStart();
            },
            .copy_region_or_backward_kill_word => {
                if (self.visual_mode) {
                    try self.copySelection();
                } else {
                    for (0..self.takeCount()) |_| try self.killWordBackward();
                }
            },

            .set_mark_command => try self.startVisualMode(),
            .copy_region_as_kill => try self.copySelection(),
            .kill_region => try self.cutSelection(),

            .up_line_or_history => for (0..self.takeCount()) |_| try self.historyPrevious(),
            .down_line_or_history => for (0..self.takeCount()) |_| try self.historyNext(),
            .history_incremental_search_backward => {
                if (self.reverse_search_mode) {
                    try self.continueReverseSearch();
                } else {
                    try self.startReverseSearch();
                }
            },
            .toggle_fuzzy_search => try self.toggleFuzzySearch(),
            .accept_search => try self.acceptReverseSearch(),
            .cancel_search => try self.cancelReverseSearch(),
            .isearch_insert => try self.isearchInsert(key),
            .isearch_delete_char => try self.isearchDeleteChar(),
            .isearch_accept_and_redispatch => try self.isearchAcceptAndRedispatch(key),

            .expand_or_complete => try self.handleTabCompletion(false),
            .reverse_menu_complete => try self.handleTabCompletion(true),
            .autosuggest_accept => try self.acceptSuggestion(),

            .undo => try self.undo(),
            .redo => try self.redo(),
            .yank_pop => try self.yankPop(),

            .start_kbd_macro => try self.startMacroRecording(),
            .end_kbd_macro => {
                // The keys that triggered this were recorded on their way in.
                if (self.macro_len >= key.len) self.macro_len -= key.len;
                try self.stopMacroRecording();
            },
            .call_last_kbd_macro => try self.playMacro(),

            .clear_screen => try self.clearScreen(),
            .redisplay => try self.redrawLine(),

            .digit_argument => {
                // The digit is the last byte of the sequence, not the first:
                // emacs binds this to `^[3`, where the first byte is the Escape.
                const digit = if (key.len > 0) key[key.len - 1] else 0;
                if (digit >= '0' and digit <= '9') {
                    // Digits after universal-argument give the argument outright
                    // rather than extending the 4 it set.
                    if (self.universal_pending) {
                        self.numeric_arg = 0;
                        self.universal_pending = false;
                    }
                    self.numeric_arg = @min(self.numeric_arg *| 10 +| (digit - '0'), 100_000);
                }
            },
            .universal_argument => {
                // Four, then four times that for each repeat. Digits typed after
                // it replace the value rather than multiplying it, which falls
                // out of digit-argument building from zero -- so reset here.
                self.numeric_arg = if (self.numeric_arg == 0) 4 else @min(self.numeric_arg *| 4, 100_000);
                self.universal_pending = true;
            },
            .vi_digit_or_beginning_of_line => {
                if (self.numeric_arg == 0) {
                    try self.moveCursorHome();
                } else {
                    self.numeric_arg = @min(self.numeric_arg *| 10, 100_000);
                }
            },
            .vi_end_of_line => {
                // Vi's `$`: start of the last grapheme, not past it.
                self.cursor = if (self.length > 0) self.graphemeAt(self.length - 1).start.value else 0;
                try self.redrawLine();
            },
            // Operators are resolved in invokeBinding, which has the pending
            // state; reaching here means one was invoked directly.
            .vi_delete, .vi_change, .vi_yank => self.vi_pending_op = operatorKey(widget),

            // A character search needs the key that follows it, so it arms the
            // pending state and the dispatcher feeds the next byte in.
            .vi_repeat_change => try self.viRepeatChange(),
            .vi_set_mark => self.vi_mark_pending = 'm',
            .vi_goto_mark => self.vi_mark_pending = 'g',
            .vi_find_char => self.vi_find_pending = 'f',
            .vi_find_char_back => self.vi_find_pending = 'F',
            .vi_till_char => self.vi_find_pending = 't',
            .vi_till_char_back => self.vi_find_pending = 'T',
            .vi_repeat_find => {
                if (self.vi_last_find) |last| try self.viRunFind(last.kind, last.target);
            },
            .vi_repeat_find_reverse => {
                if (self.vi_last_find) |last| {
                    const reversed: u8 = switch (last.kind) {
                        'f' => 'F',
                        'F' => 'f',
                        't' => 'T',
                        'T' => 't',
                        else => last.kind,
                    };
                    try self.viRunFind(reversed, last.target);
                    // `,` does not become the search that `;` repeats.
                    self.vi_last_find = .{ .kind = last.kind, .target = last.target };
                }
            },

            .vi_cmd_mode => {
                self.viEnterNormalMode();
                try self.redrawLine();
            },
            .vi_insert => self.viEnterInsertMode(),
            .vi_add_next => self.viAddNext(),
            .vi_add_eol => self.viAddEol(),
            .vi_insert_bol => self.viInsertBol(),
            .vi_open_line_below, .vi_open_line_above => self.viOpenLine(),
            .vi_substitute => try self.viSubstitute(),
            .vi_change_whole_line => try self.viChangeWholeLine(),
            .vi_change_eol => try self.viChangeEol(),
            .overwrite_mode => self.vi_mode = .replace,

            .den_escape => try self.handleStandaloneEscape(),
            .bracketed_paste => try self.handlePaste(),

            // Macro bindings are resolved by invokeBinding, which has the
            // index they need.
            .push_input => {},

            .user_widget => {
                if (self.user_widget_fn) |run| try run(self, key_index);
            },
            .unknown => {},
        }
        return .cont;
    }

    /// Accept the current line.
    ///
    /// Returns `.cont` when the key was absorbed -- an incremental-search or
    /// completion-menu accept, or a continuation line that still needs more
    /// input -- and `.accepted` with an owned slice when there is a complete
    /// command to run.
    ///
    /// Terminal writes stay here: the transient-prompt repaint has to happen
    /// before the final CRLF, and the PS2 path writes its own. Leaving raw mode
    /// stays in readLine, so it keeps its ordering against the bracketed-paste
    /// `defer` that disables paste mode on every exit path.
    fn acceptLine(self: *LineEditor) !Flow {
        // Erase any inline (ghost-text) suggestion before submitting. The cursor
        // sits at the end of the typed input with the dim suggestion drawn to
        // its right; without this the suggestion (e.g. "; exit") gets left on
        // the executed command line.
        if (self.suggestion != null) {
            try self.writeBytes("\x1b[0K");
            self.clearSuggestion();
        }

        // In reverse search, Enter accepts the match.
        if (self.reverse_search_mode) {
            try self.acceptReverseSearch();
            if (self.length > 0) {
                try self.writeBytes("\r\n");
                return .{ .accepted = try self.allocator.dupe(u8, self.buffer[0..self.length]) };
            }
            return .cont;
        }

        // If a completion grid is showing, Enter accepts the highlighted entry
        // and returns to editing. A second Enter submits it; selecting a
        // directory must never unexpectedly execute `cd` just because the
        // chooser was confirmed.
        if (self.completion_list != null) {
            try self.applyCurrentCompletion();
            self.clearCompletionState();
            return .cont;
        }

        const current_line = self.buffer[0..self.length];

        // Build complete input (accumulated + current line).
        var complete_input: []const u8 = undefined;
        if (self.multiline_buffer) |*mlb| {
            try mlb.append(self.allocator, '\n');
            try mlb.appendSlice(self.allocator, current_line);
            complete_input = mlb.items;
        } else {
            complete_input = current_line;
        }

        // Incomplete input continues on the next line.
        if (isIncomplete(complete_input)) {
            if (self.multiline_buffer == null) {
                self.multiline_buffer = .empty;
                try self.multiline_buffer.?.appendSlice(self.allocator, current_line);
            }
            self.in_multiline = true;

            try self.writeBytes("\r\n");
            try self.savePromptStart();
            try self.writePromptCrlf();

            self.length = 0;
            self.cursor = 0;
            self.resetRenderedRowToPrompt();
            return .cont;
        }

        // Input is complete - redraw with the transient prompt if enabled.
        if (self.transient_prompt) |transient| {
            if (self.terminal_prompt_anchor) {
                try self.clearEditedLine();
            } else {
                // Count newlines in the original prompt to handle multi-line prompts.
                var newline_count: usize = 0;
                for (self.prompt) |ch| {
                    if (ch == '\n') newline_count += 1;
                }
                // Move the cursor up for each newline in the prompt.
                if (newline_count > 0) {
                    var move_buf: [32]u8 = undefined;
                    const move_seq = std.fmt.bufPrint(&move_buf, "\x1b[{d}A", .{newline_count}) catch "\x1b[1A";
                    try self.writeBytes(move_seq);
                }
                // Move to start of line and clear from here to end of screen.
                try self.writeBytes("\r\x1b[J");
            }
            // Write the transient (minimal) prompt plus the typed command.
            try self.writeBytes(transient);
            try self.writeBytes(self.buffer[0..self.length]);
        }

        try self.writeBytes("\r\n");

        // Return the complete multi-line input, or the single line.
        if (self.multiline_buffer) |*mlb| {
            const result = try self.allocator.dupe(u8, mlb.items);
            mlb.deinit(self.allocator);
            self.multiline_buffer = null;
            self.in_multiline = false;
            return .{ .accepted = result };
        }

        if (self.length == 0) return .{ .accepted = try self.allocator.dupe(u8, "") };
        return .{ .accepted = try self.allocator.dupe(u8, self.buffer[0..self.length]) };
    }

    pub fn markCommandStart(self: *LineEditor) void {
        if (self.shell_integration) self.writeBytes("\x1b]133;C\x1b\\") catch {};
    }

    pub fn markCommandEnd(self: *LineEditor, status: ?i32) void {
        if (!self.shell_integration) return;
        if (status) |code| {
            var buffer: [40]u8 = undefined;
            const marker = std.fmt.bufPrint(&buffer, "\x1b]133;D;{d}\x1b\\", .{code}) catch return;
            self.writeBytes(marker) catch {};
        } else {
            self.writeBytes("\x1b]133;D\x1b\\") catch {};
        }
    }

    fn writeWorkingDirectory(self: *LineEditor, cwd: []const u8) bool {
        const prefix = "\x1b]7;file://";
        const suffix = "\x1b\\";
        const hex = "0123456789ABCDEF";
        var marker: [4096]u8 = undefined;
        @memcpy(marker[0..prefix.len], prefix);
        var end: usize = prefix.len;
        const unc = builtin.os.tag == .windows and std.mem.startsWith(u8, cwd, "\\\\");
        if (builtin.os.tag == .windows and !unc) {
            marker[end] = '/';
            end += 1;
        }
        for (cwd, 0..) |byte, index| {
            const slash = byte == '/' or (builtin.os.tag == .windows and byte == '\\');
            // In a Windows UNC path the leading pair introduces the authority.
            if (unc and index < 2) continue;
            const drive_separator = builtin.os.tag == .windows and index == 1 and byte == ':';
            if (std.ascii.isAlphanumeric(byte) or slash or drive_separator or
                byte == '-' or byte == '.' or byte == '_' or byte == '~')
            {
                if (end + 1 + suffix.len > marker.len) return false;
                marker[end] = if (slash) '/' else byte;
                end += 1;
            } else {
                if (end + 3 + suffix.len > marker.len) return false;
                marker[end..][0..3].* = .{ '%', hex[byte >> 4], hex[byte & 15] };
                end += 3;
            }
        }
        @memcpy(marker[end..][0..suffix.len], suffix);
        self.writeBytes(marker[0 .. end + suffix.len]) catch return false;
        return true;
    }

    pub fn reportWorkingDirectory(self: *LineEditor, force: bool) void {
        if (!self.shell_integration) return;
        // Forked subshells keep a copy of the editor. They do not own the
        // terminal's working directory, and their output can interleave.
        if (builtin.os.tag != .windows and std.c.getpid() != self.shell_integration_pid) return;
        var buffer: [4096]u8 = undefined;
        if (std.c.getcwd(&buffer, buffer.len) == null) return;
        const cwd = std.mem.sliceTo(&buffer, 0);
        const previous = self.reported_working_directory;
        if (previous) |last| {
            if (std.mem.eql(u8, last, cwd)) {
                if (force and self.workingDirectoryOutputIsTerminal()) _ = self.writeWorkingDirectory(cwd);
                return;
            }
        }
        if (!self.workingDirectoryOutputIsTerminal() or !self.writeWorkingDirectory(cwd)) return;
        if (previous) |last| self.allocator.free(last);
        self.reported_working_directory = self.allocator.dupe(u8, cwd) catch null;
    }

    fn workingDirectoryOutputIsTerminal(self: *const LineEditor) bool {
        if (self.output != null) return true;
        if (builtin.os.tag == .windows) return ansi.isTerminal();
        // The line editor writes to stderr on Unix, including inside a
        // function or group whose descriptors were already redirected.
        const output = std.Io.File{ .handle = posix.STDERR_FILENO, .flags = .{ .nonblocking = false } };
        return output.isTty(std.Options.debug_io) catch false;
    }

    pub fn readLine(self: *LineEditor) !?[]u8 {
        if (self.shell_integration) {
            self.reportWorkingDirectory(true);
            self.writeBytes("\x1b]133;A\x1b\\") catch {};
        }

        // Display prompt BEFORE entering raw mode so ANSI codes work
        try self.displayPrompt();

        // Enable raw mode after displaying prompt
        try self.terminal.enableRawMode();
        errdefer self.terminal.disableRawMode() catch {};

        // Enable bracketed paste so the terminal wraps pasted text in
        // ESC[200~ ... ESC[201~. The defer disables it on every exit path so we
        // never leave the user's terminal stuck in bracketed-paste mode after
        // Den hands control back. See handlePaste for how the text is consumed.
        terminal_mod.setBracketedPasteActive(true);
        self.writeBytes("\x1B[?2004h") catch {};
        defer {
            terminal_mod.setBracketedPasteActive(false);
            self.writeBytes("\x1B[?2004l") catch {};
        }
        if (self.shell_integration) self.writeBytes("\x1b]133;B\x1b\\") catch {};

        // Reset state
        self.cursor = 0;
        self.length = 0;
        self.pasted = false;
        self.suggestion_pending = false;
        self.discard_escape = .none;
        // Fresh line: the prompt was just printed. For a multi-line prompt the
        // cursor sits on the prompt's last row, so seed the tracked row with how
        // many rows the prompt spans (0 for a single-line prompt) — otherwise the
        // first repaint moves up too little and duplicates the prompt.
        const init_cols: usize = if (signals.getWindowSize()) |ws|
            (if (ws.cols == 0) 80 else ws.cols)
        else |_|
            80;
        self.rendered_cursor_row = self.promptLayout(init_cols).rows;
        self.clearHistorySearch();
        // Every new line starts in insert mode, as zsh's viins does. Without
        // this, a line accepted from normal mode leaves the next line in normal
        // mode and the first characters typed are swallowed as vi commands.
        if (self.editing_mode == .vi) self.viEnterInsertMode();

        self.clearPending();
        self.escape_seq.clear();
        self.in_escape = false;
        self.idle_polls = 0;
        self.vi_find_pending = null;
        self.vi_textobj_pending = null;
        self.vi_mark_pending = null;
        // Marks point into the line being edited, so a new line starts without any.
        self.vi_marks = @splat(null);
        self.vi_change_len = 0;
        self.vi_replaying_change = false;
        self.vi_replay_remaining = 0;

        while (true) {
            // Poll pending signals (SIGTERM / SIGINT) so the editor never
            // ignores termination while waiting at the prompt.
            if (self.terminal.script == null) {
                if (signals.checkSignal()) |sig| {
                    switch (sig) {
                        .terminate => {
                            try self.terminal.disableRawMode();
                            return null;
                        },
                        .interrupt => {
                            try self.terminal.disableRawMode();
                            return error.Interrupted;
                        },
                        .winch, .none => {},
                    }
                }
            }

            // Check for window resize (SIGWINCH)
            if (signals.checkWindowSizeChanged()) {
                // Terminal was resized - redraw the current line
                try self.handleWindowResize();
            }

            const maybe_byte = try self.nextByte();
            if (maybe_byte == null) {
                // An ambiguous key sequence settles once input stops arriving:
                // `^X` on its own runs nothing because `^X(` might still be
                // coming, but a lone `^[` is Escape rather than the start of a
                // cursor-key sequence.
                if (self.pending.len > 0) {
                    self.idle_polls += 1;
                    if (self.idle_polls >= self.key_timeout_polls) {
                        self.idle_polls = 0;
                        switch (try self.resolvePending()) {
                            .cont => {},
                            .accepted => |line| {
                                try self.terminal.disableRawMode();
                                return line;
                            },
                            .eof => {
                                try self.terminal.disableRawMode();
                                return null;
                            },
                            .interrupt => {
                                try self.terminal.disableRawMode();
                                return error.Interrupted;
                            },
                        }
                        continue;
                    }
                }

                // A lone Escape has no parser terminator. Once the terminal's
                // read timeout expires, handle it as a standalone key instead
                // of leaving the editor stuck waiting for another byte.
                if (self.in_escape) {
                    if (self.escape_seq.len == 1) try self.handleStandaloneEscape();
                    self.in_escape = false;
                    self.escape_seq.clear();
                }

                // Input went idle: show the suggestion a burst of input skipped.
                if (self.suggestion_pending) {
                    self.suggestion_pending = false;
                    if (self.autosuggestions and self.cursor == self.length and self.length >= self.suggestion_min_chars and !self.reverse_search_mode) {
                        try self.updateSuggestion();
                        try self.displaySuggestion();
                    }
                }

                // No data, sleep briefly (10ms)
                std.Io.sleep(std.Options.debug_io, std.Io.Duration.fromNanoseconds(@as(i96, 10_000_000)), .awake) catch {};
                continue;
            }
            const byte = maybe_byte.?;
            self.idle_polls = 0;

            // Swallow the tail of an escape sequence we do not handle. This has
            // to come before anything that could act on the byte, including the
            // keymap and macro recording: these bytes are a terminal talking
            // back, not keys.
            switch (self.discard_escape) {
                .none => {},
                .csi => {
                    if (byte >= 0x40 and byte <= 0x7E) self.discard_escape = .none;
                    continue;
                },
                .string => {
                    if (byte == 0x07) self.discard_escape = .none else if (byte == 0x1B) self.discard_escape = .string_esc;
                    continue;
                },
                .string_esc => {
                    self.discard_escape = if (byte == '\\') .none else .string;
                    continue;
                },
            }

            // Record before dispatching, so a macro captures the keys as typed.
            // The sequence that stops recording is trimmed by end-kbd-macro, and
            // the one that starts it is discarded when the buffer resets.
            if (self.macro_recording) self.recordKey(byte);

            // Every key goes through the keymap. Skipped only while the escape
            // parser is mid-sequence on something the tables do not enumerate.
            if (!self.in_escape) {
                if (try self.keymapProbe(byte)) |flow| switch (flow) {
                    .cont => continue,
                    .accepted => |line| {
                        try self.terminal.disableRawMode();
                        return line;
                    },
                    .eof => {
                        try self.terminal.disableRawMode();
                        return null;
                    },
                    .interrupt => {
                        try self.terminal.disableRawMode();
                        return error.Interrupted;
                    },
                };
            }

            // Handle escape sequences
            if (self.in_escape) {
                _ = self.escape_seq.push(byte);

                // OSC, DCS, APC and PM strings (e.g. a terminal answering a
                // colour query) run until BEL or ESC \ and are never input.
                if (self.escape_seq.len == 2 and (byte == ']' or byte == 'P' or byte == '_' or byte == '^')) {
                    self.discard_escape = .string;
                    self.in_escape = false;
                    self.escape_seq.clear();
                    continue;
                }

                if (EscapeSequence.parse(self.escape_seq.slice())) |seq| {
                    try self.handleEscapeSequence(seq);
                    self.in_escape = false;
                    self.escape_seq.clear();
                } else if (self.escape_seq.len >= keymap.max_key_seq_len) {
                    // Longer than any key we know: drop the rest of it too,
                    // rather than inserting its tail as text.
                    if (self.escape_seq.bytes[1] == '[' and !(byte >= 0x40 and byte <= 0x7E)) {
                        self.discard_escape = .csi;
                    }
                    self.in_escape = false;
                    self.escape_seq.clear();
                }
                continue;
            }

            // Escape started a sequence the keymap does not enumerate; let the
            // built-in parser accumulate the rest.
            if (byte == 0x1B) {
                self.escape_seq.clear();
                _ = self.escape_seq.push(byte);
                self.in_escape = true;
                continue;
            }
        }
    }

    fn displayPrompt(self: *LineEditor) !void {
        try self.savePromptStart();
        // In raw mode ONLCR is off, so a bare '\n' in a multi-line prompt would
        // line-feed without returning to column 0 and the prompt would
        // stair-step to the right (e.g. after Ctrl+C). Translate newlines to
        // CRLF when raw; the initial prompt runs in cooked mode and doesn't need it.
        if (self.terminal.is_raw) {
            try self.writePromptCrlf();
        } else {
            try self.writeBytes(self.prompt);
        }
        // Flush stdout to ensure prompt is displayed before entering raw mode
        if (comptime builtin.os.tag != .windows) {
            // Force flush by calling fsync on stdout
            _ = std.c.fsync(posix.STDOUT_FILENO);
        }
    }

    /// Clear history search state (called when user modifies the line during search)
    fn clearHistorySearch(self: *LineEditor) void {
        if (self.history_search_query) |query| {
            self.allocator.free(query);
            self.history_search_query = null;
        }
        self.history_index = null;
        if (self.saved_line) |saved| {
            self.allocator.free(saved);
            self.saved_line = null;
        }
        self.saved_history_cursor = 0;
    }

    /// Start one history-navigation session. `history_index == count` is the
    /// explicit "original typed line" position, which also keeps a failed first
    /// search from allocating the saved line and query again on every Up press.
    fn beginHistorySearch(self: *LineEditor, count: usize) !void {
        if (self.history_index != null) return;

        // Defensive cleanup makes a new prompt independent from any prior
        // navigation session, including one that found no matching entries.
        self.clearHistorySearch();

        self.saved_line = try self.allocator.dupe(u8, self.buffer[0..self.length]);
        errdefer {
            self.allocator.free(self.saved_line.?);
            self.saved_line = null;
            self.saved_history_cursor = 0;
        }

        self.saved_history_cursor = self.cursor;
        if (self.cursor > 0) {
            self.history_search_query = try self.allocator.dupe(u8, self.buffer[0..self.cursor]);
        }
        self.history_index = count;
    }

    /// Start reverse search mode (Ctrl+R)
    fn startReverseSearch(self: *LineEditor) !void {
        _ = self.history orelse return;
        const count = self.history_count orelse return;
        if (count.* == 0) return;

        self.reverse_search_mode = true;
        self.reverse_search_query_len = 0;
        self.reverse_search_history_index = count.*;
        try self.updateReverseSearch();
    }

    /// Update reverse search with current query
    /// Supports both substring match (default) and fuzzy match (toggle with Ctrl+S)
    fn updateReverseSearch(self: *LineEditor) !void {
        const history = self.history orelse return;
        _ = self.history_count orelse return;

        const query = self.reverse_search_query[0..self.reverse_search_query_len];

        if (self.fuzzy_search_mode) {
            // Fuzzy search: find best matching entry by score
            var best_match: ?[]const u8 = null;
            var best_score: u8 = 0;
            var best_index: usize = 0;

            var i = self.reverse_search_history_index;
            while (i > 0) {
                i -= 1;
                if (history[i]) |entry| {
                    if (query.len == 0) {
                        self.reverse_search_match = entry;
                        self.reverse_search_history_index = i;
                        try self.redrawReverseSearch();
                        return;
                    }
                    const score = cpu_opt.fuzzyScore(entry, query);
                    if (score > best_score) {
                        best_score = score;
                        best_match = entry;
                        best_index = i;
                    }
                }
            }

            if (best_match) |match| {
                self.reverse_search_match = match;
                self.reverse_search_history_index = best_index;
            }
        } else {
            // Substring search: find exact substring match
            var i = self.reverse_search_history_index;
            while (i > 0) {
                i -= 1;
                if (history[i]) |entry| {
                    // Check if entry contains the query
                    if (query.len == 0 or std.mem.indexOf(u8, entry, query) != null) {
                        self.reverse_search_match = entry;
                        self.reverse_search_history_index = i;
                        try self.redrawReverseSearch();
                        return;
                    }
                }
            }
        }

        // No match found - keep current match or show no results
        try self.redrawReverseSearch();
    }

    /// Toggle between fuzzy and substring search modes
    fn toggleFuzzySearch(self: *LineEditor) !void {
        self.fuzzy_search_mode = !self.fuzzy_search_mode;
        // Re-run search with new mode
        if (self.history_count) |count| {
            self.reverse_search_history_index = count.*;
        }
        try self.updateReverseSearch();
    }

    /// Continue reverse search (find next match) - called when user presses Ctrl+R again
    fn continueReverseSearch(self: *LineEditor) !void {
        if (!self.reverse_search_mode) return;
        if (self.reverse_search_history_index > 0) {
            self.reverse_search_history_index -= 1;
            try self.updateReverseSearch();
        }
    }

    /// Redraw the reverse search prompt and matched line
    fn redrawReverseSearch(self: *LineEditor) !void {
        if (self.terminal_prompt_anchor) {
            try self.clearEditedLine();
        } else {
            try self.writeBytes("\r\x1B[K");
        }

        // Show reverse search prompt (indicate fuzzy mode with 'f').
        // Format dynamically and truncate long matches to terminal width so
        // matching a >512-byte history entry never overflows a fixed buffer.
        const query = self.reverse_search_query[0..self.reverse_search_query_len];
        const mode_prefix = if (self.fuzzy_search_mode) "fuzzy-" else "";
        const term_cols: usize = if (signals.getWindowSize()) |ws|
            (if (ws.cols > 0) @as(usize, ws.cols) else 80)
        else |_|
            80;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);

        if (self.reverse_search_match) |match| {
            try out.appendSlice(self.allocator, "(");
            try out.appendSlice(self.allocator, mode_prefix);
            try out.appendSlice(self.allocator, "reverse-i-search)`");
            try out.appendSlice(self.allocator, query);
            try out.appendSlice(self.allocator, "': ");
            const max_match_cols = if (term_cols > out.items.len + 4) term_cols - out.items.len - 1 else 64;
            const max_match_bytes = @min(match.len, max_match_cols * 4);
            var end: usize = 0;
            var cols_used: usize = 0;
            var clusters = zunic.text(match[0..max_match_bytes]).graphemes().measured().iterator();
            while (clusters.next()) |span| {
                const w = @as(usize, span.columns);
                if (cols_used + w > max_match_cols) break;
                cols_used += w;
                end = span.end.value;
            }
            try out.appendSlice(self.allocator, match[0..end]);
            if (end < match.len) try out.appendSlice(self.allocator, "...");
        } else {
            try out.appendSlice(self.allocator, "(failed ");
            try out.appendSlice(self.allocator, mode_prefix);
            try out.appendSlice(self.allocator, "reverse-i-search)`");
            try out.appendSlice(self.allocator, query);
            try out.appendSlice(self.allocator, "': ");
        }

        try self.writeBytes(out.items);
    }

    /// Accept reverse search result
    fn acceptReverseSearch(self: *LineEditor) !void {
        if (self.reverse_search_match) |match| {
            // Copy match to buffer
            const len = @min(match.len, self.buffer.len);
            @memcpy(self.buffer[0..len], match[0..len]);
            self.length = len;
            self.cursor = len;
        }
        try self.cancelReverseSearch();
    }

    /// Cancel reverse search mode
    fn cancelReverseSearch(self: *LineEditor) !void {
        self.reverse_search_mode = false;
        self.reverse_search_match = null;
        self.reverse_search_query_len = 0;
        self.reverse_search_history_index = 0;

        self.cursor = self.length;
        if (self.terminal_prompt_anchor) {
            try self.redrawLine();
        } else {
            try self.writeBytes("\r\x1B[K");
            try self.writePromptCrlf();
            try self.writeBytes(self.buffer[0..self.length]);
        }
    }

    /// Start visual selection mode (Ctrl+Space)
    fn startVisualMode(self: *LineEditor) !void {
        self.visual_mode = true;
        self.visual_start = self.cursor;
        try self.redrawLine();
    }

    /// Cancel visual selection mode (Escape)
    fn cancelVisualMode(self: *LineEditor) !void {
        self.visual_mode = false;
        try self.redrawLine();
    }

    /// Get the selected text range (start, end)
    fn getSelectionRange(self: *LineEditor) struct { start: usize, end: usize } {
        if (self.cursor < self.visual_start) {
            return .{ .start = self.cursor, .end = self.visual_start };
        } else {
            return .{ .start = self.visual_start, .end = self.cursor };
        }
    }

    /// Copy selected text to kill ring
    fn copySelection(self: *LineEditor) !void {
        if (!self.visual_mode) return;

        const range = self.getSelectionRange();
        if (range.end > range.start) {
            self.pushToKillRing(self.buffer[range.start..range.end]);
        }
        try self.cancelVisualMode();
    }

    /// Cut selected text (copy to kill ring and delete)
    fn cutSelection(self: *LineEditor) !void {
        if (!self.visual_mode) return;

        self.saveUndoState();
        const range = self.getSelectionRange();

        if (range.end > range.start) {
            // Save to kill ring
            self.pushToKillRing(self.buffer[range.start..range.end]);

            // Delete the selection
            const deleted_len = range.end - range.start;
            const remaining = self.length - range.end;
            var i: usize = 0;
            while (i < remaining) : (i += 1) {
                self.buffer[range.start + i] = self.buffer[range.end + i];
            }
            self.length -= deleted_len;
            self.cursor = range.start;
        }

        self.visual_mode = false;
        try self.redrawLine();
    }

    fn writeSelectedInput(self: *LineEditor) !void {
        const range = self.getSelectionRange();

        // Write text before selection
        if (range.start > 0) {
            try self.writeBytes(self.buffer[0..range.start]);
        }

        // Write selected text with inverted colors
        if (range.end > range.start) {
            try self.writeBytes("\x1B[7m"); // Inverse video (highlight)
            try self.writeBytes(self.buffer[range.start..range.end]);
            try self.writeBytes("\x1B[27m"); // Normal video
        }

        // Write text after selection
        if (range.end < self.length) {
            try self.writeBytes(self.buffer[range.end..self.length]);
        }
    }

    /// Start macro recording (Ctrl+X ()
    fn startMacroRecording(self: *LineEditor) !void {
        self.macro_recording = true;
        self.macro_len = 0;
        // Could show indicator in prompt
    }

    /// Stop macro recording and save (Ctrl+X ))
    fn stopMacroRecording(self: *LineEditor) !void {
        if (self.macro_recording) {
            self.macro_recording = false;
            // Copy to stored macro
            @memcpy(self.macro_stored[0..self.macro_len], self.macro_buffer[0..self.macro_len]);
            self.macro_stored_len = self.macro_len;
        }
    }

    /// Record a key to the macro buffer
    fn recordKey(self: *LineEditor, key: u8) void {
        if (self.macro_recording and self.macro_len < self.macro_buffer.len) {
            self.macro_buffer[self.macro_len] = key;
            self.macro_len += 1;
        }
    }

    /// Play back the stored macro (Ctrl+X e)
    fn playMacro(self: *LineEditor) !void {
        if (self.macro_stored_len == 0) return;

        // Queue the recorded bytes so the read loop dispatches them as real
        // keys. Replaying them by inserting characters directly, as this used
        // to, could only ever reproduce typing -- no movement, no deletion, no
        // history recall.
        self.pushBack(self.macro_stored[0..self.macro_stored_len]);
    }

    fn insertChar(self: *LineEditor, char: u8) !void {
        if (self.length >= self.buffer.len) return;

        // Save state for undo
        self.saveUndoState();

        // Clear history search when user types
        self.clearHistorySearch();

        // Clear old suggestion from screen if present
        if (self.suggestion != null) {
            try self.writeBytes("\x1b[0K"); // Clear from cursor to end of line
        }

        // Move characters after cursor to the right
        if (self.cursor < self.length) {
            var i = self.length;
            while (i > self.cursor) : (i -= 1) {
                self.buffer[i] = self.buffer[i - 1];
            }
        }

        self.buffer[self.cursor] = char;
        self.cursor += 1;
        self.length += 1;

        if (self.cursor < self.length) {
            self.finishGraphemeAtCursor();
            try self.redrawLine();
            return;
        }
        try self.writeBytes(self.buffer[self.cursor - 1 .. self.cursor]);

        // Update and display suggestion only if cursor is at end and threshold met
        if (self.autosuggestions and self.cursor == self.length and self.length >= self.suggestion_min_chars) {
            try self.refreshSuggestionUnlessBusy();
        }
    }

    /// Recompute the inline suggestion, unless more input is already queued.
    ///
    /// Bytes that arrive faster than a person types are a paste from a
    /// terminal without bracketed paste (or keys typed ahead). Offering ghost
    /// text between them is wasted work at best, and at worst lets a cursor
    /// key in that stream accept a history entry into the middle of the pasted
    /// text. The suggestion is computed when the input goes idle instead.
    fn refreshSuggestionUnlessBusy(self: *LineEditor) !void {
        if (self.terminal.hasPendingInput()) {
            self.clearSuggestion();
            self.suggestion_pending = true;
            return;
        }
        self.suggestion_pending = false;
        try self.updateSuggestion();
        try self.displaySuggestion();
    }

    fn backspace(self: *LineEditor) !void {
        if (self.cursor == 0) return;
        try self.deleteGrapheme(self.graphemeAt(self.cursor - 1));
        if (self.autosuggestions and self.cursor == self.length and self.length >= self.suggestion_min_chars) {
            try self.refreshSuggestionUnlessBusy();
        }
    }

    /// Read a multibyte UTF-8 codepoint before inserting it into the buffer.
    fn insertUtf8(self: *LineEditor, lead: u8) !void {
        var bytes: [4]u8 = undefined;
        bytes[0] = lead;
        const total = utf8SeqLen(lead);
        var got: usize = 1;
        while (got < total) : (got += 1) {
            const b = (try self.nextByte()) orelse break;
            if (!isUtf8Continuation(b)) {
                // Malformed sequence. Hand the stray byte back to the read loop
                // so it is dispatched as its own key: inserting it here typed a
                // raw control character into the buffer when something like
                // Ctrl+C or Tab arrived mid-codepoint.
                self.pushBack(&.{b});
                break;
            }
            bytes[got] = b;
        }
        if (self.length + got > self.buffer.len) return;

        self.saveUndoState();
        self.clearHistorySearch();
        if (self.suggestion != null) {
            try self.writeBytes("\x1b[0K");
        }

        // Make room and copy the codepoint's bytes at the cursor.
        var i = self.length;
        while (i > self.cursor) : (i -= 1) {
            self.buffer[i + got - 1] = self.buffer[i - 1];
        }
        for (bytes[0..got], 0..) |b, k| self.buffer[self.cursor + k] = b;
        self.cursor += got;
        self.length += got;
        self.finishGraphemeAtCursor();

        // Wrap-aware repaint (positions the cursor correctly across rows).
        try self.redrawLine();

        if (self.autosuggestions and self.cursor == self.length and self.length >= self.suggestion_min_chars) {
            try self.refreshSuggestionUnlessBusy();
        }
    }

    /// Consume a bracketed paste: after ESC[200~, every byte up to ESC[201~ is
    /// literal text. Nothing in it is a key: no completion, no suggestion
    /// acceptance, no editing command, and the shell skips history expansion
    /// for the line (see `pasted`). A paste never submits itself; the user
    /// presses Enter, as in bash, zsh and fish.
    fn handlePaste(self: *LineEditor) !void {
        self.saveUndoState();
        self.clearHistorySearch();
        self.clearCompletionState();
        // Ghost text computed before the paste describes a different line, and
        // accepting it afterwards (Right, End) would overwrite what was pasted.
        if (self.suggestion != null) {
            try self.writeBytes("\x1b[0K");
            self.clearSuggestion();
        }
        self.suggestion_pending = false;

        var pasted: std.ArrayList(u8) = .empty;
        defer pasted.deinit(self.allocator);

        // Terminator state machine for ESC [ 2 0 1 ~
        const term = [_]u8{ 0x1B, '[', '2', '0', '1', '~' };
        var matched: usize = 0;

        while (true) {
            if (self.terminal.script == null and signals.hasPendingSignal()) break;
            const byte = (try self.nextByte()) orelse {
                // No byte ready yet — wait briefly; a paste arrives as a burst,
                // so this only spins at the very end.
                std.Io.sleep(std.Options.debug_io, std.Io.Duration.fromNanoseconds(@as(i96, 1_000_000)), .awake) catch {};
                continue;
            };

            // Track progress toward the paste-end terminator.
            if (byte == term[matched]) {
                matched += 1;
                if (matched == term.len) break; // full terminator seen
                continue;
            }

            // Mismatch: bytes tentatively consumed as a partial terminator were
            // actually pasted content — keep them, then reconsider this byte.
            if (matched > 0) {
                try pasted.appendSlice(self.allocator, term[0..matched]);
                matched = 0;
                if (byte == term[0]) {
                    matched = 1;
                    continue;
                }
            }

            try pasted.append(self.allocator, byte);
        }

        try self.insertPastedText(pasted.items);
    }

    /// Insert `text` at the cursor as typed text, with line breaks kept.
    ///
    /// Each pasted newline ends a row the way Enter ends an unfinished command:
    /// the row moves into the multi-line buffer and editing continues on a PS2
    /// row. Nothing runs until Enter, and then the lines run exactly as if they
    /// had been typed one after another. (This used to turn newlines into
    /// spaces, which changed what a multi-line paste meant: `for x in a b`
    /// newline `do` became `for x in a b do`.)
    pub fn insertPastedText(self: *LineEditor, text: []const u8) !void {
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(self.allocator);
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            switch (c) {
                '\r' => {
                    // CRLF and lone CR are line breaks too.
                    if (i + 1 < text.len and text[i + 1] == '\n') continue;
                    try clean.append(self.allocator, '\n');
                },
                '\n' => try clean.append(self.allocator, '\n'),
                // A tab would move the terminal cursor to a tab stop the
                // redraw cannot account for.
                '\t' => try clean.append(self.allocator, ' '),
                // Other control bytes (including ESC) are not text; inserting
                // them would put raw terminal commands into the buffer.
                0...0x08, 0x0B...0x0C, 0x0E...0x1F, 0x7F => {},
                else => try clean.append(self.allocator, c),
            }
        }
        // A copied line usually ends with its newline; that must not leave an
        // empty continuation row behind.
        const body = std.mem.trimEnd(u8, clean.items, "\n");
        if (body.len == 0) return;
        self.pasted = true;

        // Text after the cursor stays after the pasted text.
        const tail = try self.allocator.dupe(u8, self.buffer[self.cursor..self.length]);
        defer self.allocator.free(tail);
        self.length = self.cursor;

        var rows = std.mem.splitScalar(u8, body, '\n');
        var first = true;
        while (rows.next()) |row| {
            if (!first) try self.pasteLineBreak();
            first = false;
            self.appendLiteral(row);
        }
        const cursor = self.length;
        self.appendLiteral(tail);
        self.cursor = cursor;
        self.finishGraphemeAtCursor();
        try self.redrawLine();
    }

    /// Append bytes at the end of the buffer without interpreting or drawing
    /// them; the caller redraws once.
    fn appendLiteral(self: *LineEditor, bytes: []const u8) void {
        const n = @min(bytes.len, self.buffer.len - self.length);
        @memcpy(self.buffer[self.length .. self.length + n], bytes[0..n]);
        self.length += n;
        self.cursor = self.length;
    }

    /// Finish the current row of a paste and continue on a PS2 row.
    fn pasteLineBreak(self: *LineEditor) !void {
        self.cursor = self.length;
        try self.redrawLine();
        const row = self.buffer[0..self.length];
        if (self.multiline_buffer) |*mlb| {
            try mlb.append(self.allocator, '\n');
            try mlb.appendSlice(self.allocator, row);
        } else {
            self.multiline_buffer = .empty;
            try self.multiline_buffer.?.appendSlice(self.allocator, row);
        }
        self.in_multiline = true;
        try self.writeBytes("\r\n");
        try self.savePromptStart();
        try self.writePromptCrlf();
        self.length = 0;
        self.cursor = 0;
        self.resetRenderedRowToPrompt();
    }

    fn deleteChar(self: *LineEditor) !void {
        if (self.cursor == self.length) return;
        try self.deleteGrapheme(self.graphemeAt(self.cursor));
    }

    fn deleteGrapheme(self: *LineEditor, span: zunic.Span) !void {
        self.saveUndoState();
        self.clearHistorySearch();
        self.clearSuggestion();
        self.suggestion_pending = false;

        const tail_len = self.length - span.end.value;
        std.mem.copyForwards(u8, self.buffer[span.start.value .. span.start.value + tail_len], self.buffer[span.end.value..self.length]);
        self.length -= span.end.value - span.start.value;
        self.cursor = span.start.value;
        self.finishGraphemeAtCursor();
        try self.redrawLine();
    }

    /// UTF-8: true if `b` is a continuation byte (10xxxxxx).
    fn isUtf8Continuation(b: u8) bool {
        return (b & 0xC0) == 0x80;
    }

    /// UTF-8: byte length of the codepoint whose lead byte is `b`. Invalid lead
    /// bytes count as one byte so editing never stalls on malformed input.
    fn utf8SeqLen(b: u8) usize {
        if (b < 0x80) return 1;
        if ((b & 0xE0) == 0xC0) return 2;
        if ((b & 0xF0) == 0xE0) return 3;
        if ((b & 0xF8) == 0xF0) return 4;
        return 1;
    }

    /// Scan from the beginning so boundaries also account for regional-indicator pairs.
    /// Clamps safely instead of hitting `unreachable` if `offset >= self.length`.
    fn graphemeAt(self: *const LineEditor, offset: usize) zunic.Span {
        if (self.length == 0) {
            return .{ .start = .{ .value = 0 }, .end = .{ .value = 0 } };
        }
        const target = @min(offset, self.length - 1);
        var clusters = zunic.text(self.buffer[0..self.length]).graphemes().iterator();
        var last_span: zunic.Span = .{ .start = .{ .value = 0 }, .end = .{ .value = self.length } };
        while (clusters.next()) |span| {
            if (target < span.end.value) return span;
            last_span = span;
        }
        return last_span;
    }

    /// An insertion or deletion can join the text on either side of the caret.
    fn finishGraphemeAtCursor(self: *LineEditor) void {
        if (self.cursor == self.length) return;
        const span = self.graphemeAt(self.cursor);
        if (span.start.value < self.cursor) self.cursor = span.end.value;
    }

    /// Total display columns of buffer[from..to].
    fn displayWidth(self: *LineEditor, from: usize, to: usize) usize {
        return textDisplayWidth(self.buffer[from..to]);
    }

    fn textDisplayWidth(text: []const u8) usize {
        return zunic.text(text).width();
    }

    fn moveCursorLeft(self: *LineEditor) !void {
        if (self.cursor == 0) return;
        self.cursor = self.graphemeAt(self.cursor - 1).start.value;
        try self.redrawLine();
    }

    fn moveCursorRight(self: *LineEditor) !void {
        if (self.cursor == self.length) return;
        self.cursor = self.graphemeAt(self.cursor).end.value;
        try self.redrawLine();
    }

    /// Find the start of the previous word
    fn findPreviousWord(self: *LineEditor) usize {
        if (self.cursor == 0) return 0;

        var pos = self.cursor;

        // Skip any whitespace immediately before cursor
        while (pos > 0 and std.ascii.isWhitespace(self.buffer[pos - 1])) {
            pos -= 1;
        }

        // Skip non-whitespace (the word)
        while (pos > 0 and !std.ascii.isWhitespace(self.buffer[pos - 1])) {
            pos -= 1;
        }

        return pos;
    }

    /// Find the start of the next word
    fn findNextWord(self: *LineEditor) usize {
        if (self.cursor >= self.length) return self.length;

        var pos = self.cursor;

        // Skip non-whitespace (current word)
        while (pos < self.length and !std.ascii.isWhitespace(self.buffer[pos])) {
            pos += 1;
        }

        // Skip whitespace to get to next word
        while (pos < self.length and std.ascii.isWhitespace(self.buffer[pos])) {
            pos += 1;
        }

        return pos;
    }

    /// Move cursor to the start of the previous word
    fn moveCursorWordLeft(self: *LineEditor) !void {
        const target = self.findPreviousWord();
        while (self.cursor > target) {
            try self.moveCursorLeft();
        }
    }

    /// Move cursor to the start of the next word
    fn moveCursorWordRight(self: *LineEditor) !void {
        const target = self.findNextWord();
        while (self.cursor < target) {
            try self.moveCursorRight();
        }
    }

    fn transposeChars(self: *LineEditor) !void {
        // Need at least 2 graphemes to transpose
        if (self.length < 2 or self.cursor == 0) return;

        const span2 = if (self.cursor == self.length)
            self.graphemeAt(self.length - 1)
        else
            self.graphemeAt(self.cursor);
        if (span2.start.value == 0) return;
        const span1 = self.graphemeAt(span2.start.value - 1);

        const len1 = span1.end.value - span1.start.value;
        const len2 = span2.end.value - span2.start.value;
        if (len1 == 0 or len2 == 0 or span1.end.value != span2.start.value) return;

        self.saveUndoState();
        self.clearHistorySearch();

        // Swap the two grapheme byte slices using a small scratch copy
        var tmp_buf: [64]u8 = undefined;
        const total = len1 + len2;
        if (total <= tmp_buf.len) {
            @memcpy(tmp_buf[0..len2], self.buffer[span2.start.value..span2.end.value]);
            @memcpy(tmp_buf[len2..total], self.buffer[span1.start.value..span1.end.value]);
            @memcpy(self.buffer[span1.start.value .. span1.start.value + total], tmp_buf[0..total]);
        } else {
            const heap_tmp = try self.allocator.alloc(u8, total);
            defer self.allocator.free(heap_tmp);
            @memcpy(heap_tmp[0..len2], self.buffer[span2.start.value..span2.end.value]);
            @memcpy(heap_tmp[len2..total], self.buffer[span1.start.value..span1.end.value]);
            @memcpy(self.buffer[span1.start.value .. span1.start.value + total], heap_tmp);
        }

        self.cursor = span1.start.value + total;
        try self.redrawLine();
    }

    fn moveCursorHome(self: *LineEditor) !void {
        while (self.cursor > 0) {
            try self.moveCursorLeft();
        }
    }

    fn moveCursorEnd(self: *LineEditor) !void {
        while (self.cursor < self.length) {
            try self.moveCursorRight();
        }
    }

    fn killToEnd(self: *LineEditor) !void {
        if (self.cursor >= self.length) return;

        // Save state for undo
        self.saveUndoState();

        // Clear history search when user kills text
        self.clearHistorySearch();

        // Save killed text to kill ring
        self.pushToKillRing(self.buffer[self.cursor..self.length]);

        try self.writeBytes("\x1B[K"); // Clear to end of line
        self.length = self.cursor;
    }

    fn killToStart(self: *LineEditor) !void {
        if (self.cursor == 0) return;

        // Save state for undo
        self.saveUndoState();

        // Clear history search when user kills text
        self.clearHistorySearch();

        // Save killed text to kill ring
        self.pushToKillRing(self.buffer[0..self.cursor]);

        // Move remaining characters to start
        const remaining = self.length - self.cursor;
        std.mem.copyForwards(u8, self.buffer[0..remaining], self.buffer[self.cursor..self.length]);
        self.length = remaining;
        self.cursor = 0;
        try self.redrawLine();
    }

    /// Push text to the kill ring
    fn pushToKillRing(self: *LineEditor, text: []const u8) void {
        if (text.len == 0 or text.len > 4096) return;

        // The slot after the newest one. This used to be `count % 16`, and since
        // `count` stops at 16 that meant every kill past the sixteenth
        // overwrote slot 0 and the ring stopped rotating.
        const idx = if (self.kill_ring_count == 0)
            0
        else
            (self.kill_ring_index + 1) % self.kill_ring.len;

        const copy = self.allocator.dupe(u8, text) catch return;
        if (self.kill_ring[idx]) |old| {
            self.allocator.free(old);
        }
        self.kill_ring[idx] = copy;

        if (self.kill_ring_count < self.kill_ring.len) {
            self.kill_ring_count += 1;
        }
        self.kill_ring_index = idx;
        // A fresh kill ends any yank-pop run.
        self.last_yank_at = null;
    }

    /// Replace the text a yank just inserted with the entry before it in the
    /// kill ring, which is what repeating yank-pop walks back through.
    fn yankPop(self: *LineEditor) !void {
        const at = self.last_yank_at orelse {
            // Only meaningful straight after a yank.
            try self.writeBytes("\x07");
            return;
        };
        const populated = @min(self.kill_ring_count, self.kill_ring.len);
        if (populated < 2) {
            try self.writeBytes("\x07");
            return;
        }

        self.saveUndoState();

        // Drop what the last yank put in.
        const old_len = self.last_yank_len;
        const remaining = self.length - (at + old_len);
        var i: usize = 0;
        while (i < remaining) : (i += 1) {
            self.buffer[at + i] = self.buffer[at + old_len + i];
        }
        self.length -= old_len;

        // Step back one entry and insert that instead.
        self.kill_ring_index = (self.kill_ring_index + populated - 1) % populated;
        const entry = self.kill_ring[self.kill_ring_index] orelse {
            self.cursor = at;
            try self.redrawLine();
            return;
        };
        const len = entry.len;
        if (self.length + len > self.buffer.len) {
            self.cursor = at;
            try self.redrawLine();
            return;
        }

        var j = self.length;
        while (j > at) {
            j -= 1;
            self.buffer[j + len] = self.buffer[j];
        }
        @memcpy(self.buffer[at .. at + len], entry);
        self.length += len;
        self.cursor = at + len;

        self.last_yank_at = at;
        self.last_yank_len = len;
        try self.redrawLine();
    }

    /// Yank (paste) from kill ring (Ctrl+Y)
    fn yank(self: *LineEditor) !void {
        if (self.kill_ring_count == 0) return;

        const idx = self.kill_ring_index;
        const entry = self.kill_ring[idx] orelse return;
        const len = entry.len;
        if (len == 0) return;

        // Save state for undo
        self.saveUndoState();

        // Check if there's room
        if (self.length + len > self.buffer.len) return;

        // Make room for yanked text
        var i = self.length;
        while (i > self.cursor) {
            i -= 1;
            self.buffer[i + len] = self.buffer[i];
        }

        // Insert yanked text
        @memcpy(self.buffer[self.cursor .. self.cursor + len], entry);
        self.length += len;
        self.last_yank_at = self.cursor;
        self.last_yank_len = len;
        self.cursor += len;

        // Redraw line
        try self.redrawLine();
    }

    /// Kill word forward (Alt+D / Esc D)
    fn killWordForward(self: *LineEditor) !void {
        if (self.cursor >= self.length) return;

        // Save state for undo
        self.saveUndoState();

        // Find end of word
        var end = self.cursor;
        // Skip whitespace
        while (end < self.length and std.ascii.isWhitespace(self.buffer[end])) {
            end += 1;
        }
        // Skip word characters
        while (end < self.length and !std.ascii.isWhitespace(self.buffer[end])) {
            end += 1;
        }

        if (end == self.cursor) return;

        // Save to kill ring
        self.pushToKillRing(self.buffer[self.cursor..end]);

        // Remove the word
        const remaining = self.length - end;
        var i: usize = 0;
        while (i < remaining) : (i += 1) {
            self.buffer[self.cursor + i] = self.buffer[end + i];
        }
        self.length = self.cursor + remaining;

        // Redraw
        try self.redrawLine();
    }

    /// Kill word backward (Ctrl+W)
    fn killWordBackward(self: *LineEditor) !void {
        if (self.cursor == 0) return;

        // Save state for undo
        self.saveUndoState();

        // Find start of word
        var start = self.cursor;
        // Skip whitespace backward
        while (start > 0 and std.ascii.isWhitespace(self.buffer[start - 1])) {
            start -= 1;
        }
        // Skip word characters backward
        while (start > 0 and !std.ascii.isWhitespace(self.buffer[start - 1])) {
            start -= 1;
        }

        if (start == self.cursor) return;

        // Save to kill ring
        self.pushToKillRing(self.buffer[start..self.cursor]);

        // Remove the word
        const killed_len = self.cursor - start;
        const remaining = self.length - self.cursor;
        var i: usize = 0;
        while (i < remaining) : (i += 1) {
            self.buffer[start + i] = self.buffer[self.cursor + i];
        }
        self.length -= killed_len;
        self.cursor = start;

        // Redraw
        try self.redrawLine();
    }

    fn clearScreen(self: *LineEditor) !void {
        // Clear entire screen and move cursor to home
        try self.writeBytes("\x1B[2J\x1B[H");

        // Refresh prompt if callback is set (to update current directory, etc.)
        if (self.prompt_refresh_fn) |refresh_fn| {
            try refresh_fn(self);
        }

        try self.savePromptStart();
        self.rendered_cursor_row = 0;
        try self.redrawLine();
    }

    fn handleEscapeSequence(self: *LineEditor, seq: EscapeSequence) !void {
        // Shift+Tab cycles completions in reverse (mirror of Tab).
        if (seq == .back_tab) {
            if (!self.reverse_search_mode) try self.handleTabCompletion(true);
            return;
        }

        // If we have an active completion list, arrow keys navigate the grid.
        // The list is laid out column-major (idx = col * rows + row), so down/up
        // step within a column and left/right step between columns — matching what
        // the user sees, instead of both axes moving linearly.
        if (self.completion_list != null) {
            const dir: ?MenuDirection = switch (seq) {
                .down_arrow => .down,
                .up_arrow => .up,
                .right_arrow => .right,
                .left_arrow => .left,
                else => null,
            };
            if (dir) |d| {
                try self.menuSelectMove(d);
                return;
            }
            // Clear completion on other keys
            self.clearCompletionState();
        }

        // Normal arrow key handling (no active completions)
        switch (seq) {
            .up_arrow => try self.historyPrevious(),
            .down_arrow => try self.historyNext(),
            .left_arrow => try self.moveCursorLeft(),
            .right_arrow => {
                // If there's a suggestion and cursor is at end, accept it
                if (self.suggestion != null and self.cursor == self.length) {
                    try self.acceptSuggestion();
                } else {
                    try self.moveCursorRight();
                }
            },
            .ctrl_left, .alt_b => try self.moveCursorWordLeft(),
            .ctrl_right, .alt_f => try self.moveCursorWordRight(),
            .alt_d => try self.killWordForward(),
            .alt_backspace => try self.killWordBackward(),
            .modified_delete => try self.killWordForward(),
            .home => try self.moveCursorHome(),
            .end_key => {
                // End key also accepts suggestion if present
                if (self.suggestion != null and self.cursor == self.length) {
                    try self.acceptSuggestion();
                } else {
                    try self.moveCursorEnd();
                }
            },
            .delete => try self.deleteChar(),
            .paste_start => try self.handlePaste(),
            .paste_end => {}, // stray paste-end without a start: ignore
            else => {},
        }
    }

    fn handleStandaloneEscape(self: *LineEditor) !void {
        if (self.editing_mode == .vi and (self.vi_mode == .insert or self.vi_mode == .replace)) {
            self.viEnterNormalMode();
            try self.redrawLine();
        } else if (self.reverse_search_mode) {
            try self.cancelReverseSearch();
        } else if (self.visual_mode) {
            try self.cancelVisualMode();
        } else if (self.completion_list != null) {
            self.clearCompletionState();
        }
    }

    fn historyPrevious(self: *LineEditor) !void {
        const history = self.history orelse return;
        const count = self.history_count orelse return;
        if (count.* == 0) return;

        try self.beginHistorySearch(count.*);
        self.clearSuggestion();

        const current_index = self.history_index.?;
        const current_line = self.buffer[0..self.length];
        if (findPreviousHistoryMatch(history[0..count.*], current_index, self.history_search_query, current_line)) |i| {
            try self.replaceLine(history[i].?);
            self.history_index = i;
        }

        // At the oldest distinct match, keep the line and search position stable.
    }

    fn historyNext(self: *LineEditor) !void {
        const history = self.history orelse return;
        const count = self.history_count orelse return;

        const current_index = self.history_index orelse return; // Not browsing history
        self.clearSuggestion();

        const current_line = self.buffer[0..self.length];
        if (findNextHistoryMatch(history[0..count.*], current_index, self.history_search_query, current_line)) |i| {
            try self.replaceLine(history[i].?);
            self.history_index = i;
            return;
        }

        // Moving newer past the newest match restores the exact original line,
        // including an empty line, and ends the navigation session.
        if (self.saved_line) |saved| {
            try self.replaceLineAtCursor(saved, self.saved_history_cursor);
        } else {
            try self.replaceLine("");
        }
        self.clearHistorySearch();
    }

    fn replaceLine(self: *LineEditor, text: []const u8) !void {
        try self.replaceLineAtCursor(text, text.len);
    }

    fn replaceLineAtCursor(self: *LineEditor, text: []const u8, cursor: usize) !void {
        // Swap in the new buffer, then do a full wrap-/multi-line-aware repaint.
        // (The old manual "home + clear-to-EOL + write" overwrote the prompt's
        // last line — dropping the prompt symbol — and couldn't handle a prompt
        // that spans rows.)
        self.length = @min(text.len, self.buffer.len);
        @memcpy(self.buffer[0..self.length], text[0..self.length]);
        self.cursor = @min(cursor, self.length);
        try self.redrawLine();
    }

    fn writeBytes(self: *LineEditor, bytes: []const u8) !void {
        if (self.output) |out| {
            try out.appendSlice(self.allocator, bytes);
            return;
        }

        if (builtin.os.tag == .windows) {
            const handle = @import("windows_compat").GetStdHandle(@import("windows_compat").STD_OUTPUT_HANDLE) orelse return error.NoStdOut;
            const stdout = std.Io.File{ .handle = handle, .flags = .{ .nonblocking = false } };
            try stdout.writeStreamingAll(std.Options.debug_io, bytes);
        } else {
            const result = std.c.write(posix.STDERR_FILENO, bytes.ptr, bytes.len);
            if (result < 0) return error.WriteError;
        }
    }

    /// Sort completions by fuzzy match score (best matches first)
    fn sortCompletionsByFuzzyScore(self: *LineEditor, pattern: []const u8) !void {
        const completions = self.completion_list orelse return;
        if (completions.len <= 1) return;

        // Create array of (index, score) pairs
        const ScoredCompletion = struct {
            index: usize,
            score: u32,
            text: []const u8,
        };

        var scored = try self.allocator.alloc(ScoredCompletion, completions.len);
        defer self.allocator.free(scored);

        for (completions, 0..) |completion, i| {
            // Strip marker if present (\x02 subcommand, \x03 branch, \x04 package script)
            const text = completionText(completion);
            const without_trailing_slash = std.mem.trimEnd(u8, text, "/");
            const match_text = std.fs.path.basename(without_trailing_slash);

            scored[i] = .{
                .index = i,
                .score = fuzzyMatchScore(pattern, match_text),
                .text = text,
            };
        }

        // Sort by score (descending), then by the order the completion provider
        // supplied. That order is already deterministic and carries ranking this
        // scorer can't see — which commands the user actually runs, for one — so
        // re-sorting equal scores lexically here would throw it away and put
        // `clang` ahead of the `claude` the provider deliberately promoted.
        std.mem.sort(ScoredCompletion, scored, {}, struct {
            fn lessThan(_: void, a: ScoredCompletion, b: ScoredCompletion) bool {
                if (a.score != b.score) return a.score > b.score;
                return a.index < b.index;
            }
        }.lessThan);

        // Reorder completions array based on scores
        var new_completions = try self.allocator.alloc([]const u8, completions.len);
        for (scored, 0..) |item, i| {
            new_completions[i] = completions[item.index];
        }

        // Free old array and replace with sorted one
        self.allocator.free(completions);
        self.completion_list = new_completions;
    }

    /// Fuzzy match score - returns 0 if no match, higher scores are better matches
    fn fuzzyMatchScore(pattern: []const u8, text: []const u8) u32 {
        if (pattern.len == 0) return 0;
        if (text.len == 0) return 0;

        var score: u32 = 0;
        var pattern_idx: usize = 0;
        var text_idx: usize = 0;
        var consecutive: u32 = 0;

        while (pattern_idx < pattern.len and text_idx < text.len) {
            const p_char = std.ascii.toLower(pattern[pattern_idx]);
            const t_char = std.ascii.toLower(text[text_idx]);

            if (p_char == t_char) {
                // Match found
                score += 1;
                consecutive += 1;

                // Bonus for consecutive matches
                if (consecutive > 1) {
                    score += consecutive * 2;
                }

                // Bonus for match at start
                if (pattern_idx == 0 and text_idx == 0) {
                    score += 10;
                }

                // Bonus for match after separator
                if (text_idx > 0 and (text[text_idx - 1] == '/' or text[text_idx - 1] == '_' or text[text_idx - 1] == '-')) {
                    score += 5;
                }

                pattern_idx += 1;
            } else {
                consecutive = 0;
            }

            text_idx += 1;
        }

        // Must match all pattern characters
        if (pattern_idx < pattern.len) {
            return 0;
        }

        return score;
    }

    /// Handle tab completion
    fn handleTabCompletion(self: *LineEditor, reverse: bool) !void {
        const completion_fn = self.completion_fn orelse return;

        // Erase any inline (ghost-text) autosuggestion before completing. Leaving
        // it drawn lets it collide with the completion grid / applied word on
        // redraw, which can corrupt what's shown on the input line.
        if (self.suggestion != null) {
            try self.writeBytes("\x1b[0K");
            self.clearSuggestion();
        }

        // Get current line up to cursor
        const input = self.buffer[0..self.cursor];

        // If input is empty or only whitespace, insert spaces like a normal tab
        const trimmed = std.mem.trim(u8, input, &std.ascii.whitespace);
        if (trimmed.len == 0) {
            try self.insertChar(' ');
            try self.insertChar(' ');
            try self.insertChar(' ');
            try self.insertChar(' ');
            return;
        }

        const word_start = self.findWordStart();

        // Check if we're cycling through existing completions
        const is_cycling = blk: {
            if (self.completion_list) |_| {
                // Check if the word start position is the same
                if (self.completion_word_start == word_start) {
                    break :blk true;
                }
            }
            break :blk false;
        };

        if (is_cycling) {
            // Cycle to the next (Tab) or previous (Shift+Tab) completion.
            const n = self.completion_list.?.len;
            self.completion_index = if (reverse)
                (self.completion_index + n - 1) % n
            else
                (self.completion_index + 1) % n;
            try self.applyCurrentCompletion();
            // Update the list to show new highlight
            try self.updateCompletionListHighlight();
        } else {
            // Clear old state
            self.clearCompletionState();

            // Get new completions
            const completions = try completion_fn(input, self.allocator);

            if (completions.len == 0) {
                // No completions, beep
                for (completions) |c| {
                    self.allocator.free(c);
                }
                self.allocator.free(completions);
                try self.writeBytes("\x07");
                return;
            }

            if (completions.len == 1) {
                // A completion candidate represents the whole active word.
                // Replacing that range handles nested paths and also preserves
                // any command text to the right of the cursor.
                const completion = completions[0];
                const typed_word = self.buffer[word_start..self.cursor];

                // Strip marker if present (e.g., \x02 for scripts/commands)
                const actual_completion = completionText(completion);

                const path_prefix = if (std.mem.lastIndexOfScalar(u8, typed_word, '/')) |last_slash|
                    typed_word[0 .. last_slash + 1]
                else
                    "";
                var replacement_buf: [4096]u8 = undefined;
                if (completionReplacement(path_prefix, actual_completion, &replacement_buf)) |replacement| {
                    if (!try self.replaceCompletionWord(word_start, replacement)) {
                        try self.writeBytes("\x07");
                    }
                } else {
                    try self.writeBytes("\x07");
                }

                // Clean up
                for (completions) |c| {
                    self.allocator.free(c);
                }
                self.allocator.free(completions);
            } else {
                // Multiple completions - save state and show list
                self.completion_list = completions;
                self.completion_index = 0;
                self.completion_word_start = word_start;

                // Save the path prefix from the original input
                const current_word = self.buffer[word_start..self.cursor];
                const path_prefix = blk: {
                    if (std.mem.lastIndexOfScalar(u8, current_word, '/')) |last_slash| {
                        break :blk current_word[0 .. last_slash + 1];
                    } else {
                        break :blk "";
                    }
                };
                self.completion_path_prefix = if (path_prefix.len > 0)
                    try self.allocator.dupe(u8, path_prefix)
                else
                    null;

                // Sort completions by fuzzy match score
                const typed_word = self.buffer[word_start..self.cursor];
                const stripped_word = if (path_prefix.len > 0) typed_word[path_prefix.len..] else typed_word;
                try self.sortCompletionsByFuzzyScore(stripped_word);

                // Extend to the unambiguous common prefix before presenting the
                // chooser. For `cd my/pa`, candidates `my/path-a/` and
                // `my/path-b/` immediately fill `my/path-` while still offering
                // both selectable destinations.
                const common_prefix = longestCommonCompletionPrefix(self.completion_list.?);
                var typed_normalized_buf: [4096]u8 = undefined;
                var common_normalized_buf: [4096]u8 = undefined;
                const typed_normalized = normalizedShellWord(typed_word, &typed_normalized_buf) orelse typed_word;
                const common_normalized = normalizedShellWord(common_prefix, &common_normalized_buf) orelse common_prefix;
                if (common_normalized.len > typed_normalized.len and
                    std.mem.startsWith(u8, common_normalized, typed_normalized))
                {
                    if (!try self.replaceCompletionWord(word_start, common_prefix)) {
                        try self.writeBytes("\x07");
                    }
                }

                // Show the list
                try self.displayCompletionList();
            }
        }
    }

    /// Replace the active word without disturbing text after the cursor. This is
    /// shared by single-match completion and the interactive chooser.
    fn replaceCompletionWord(self: *LineEditor, word_start: usize, replacement: []const u8) !bool {
        const old_cursor = self.cursor;
        const old_word_width = self.displayWidth(word_start, old_cursor);

        if (!replaceBufferRange(&self.buffer, &self.length, word_start, old_cursor, replacement)) {
            return false;
        }
        self.cursor = word_start + replacement.len;

        // Keep the chooser rendered below the input line: repaint only the
        // changed span and its preserved tail, then return to the new word end.
        try self.writeBytes("\x1b[?25l");
        if (old_word_width > 0) {
            var move_buf: [32]u8 = undefined;
            const move_back = try std.fmt.bufPrint(&move_buf, "\x1b[{d}D", .{old_word_width});
            try self.writeBytes(move_back);
        }
        try self.writeBytes("\x1b[K");
        try self.writeBytes(self.buffer[word_start..self.length]);

        const tail_width = self.displayWidth(self.cursor, self.length);
        if (tail_width > 0) {
            var move_buf: [32]u8 = undefined;
            const move_back = try std.fmt.bufPrint(&move_buf, "\x1b[{d}D", .{tail_width});
            try self.writeBytes(move_back);
        }
        try self.writeBytes("\x1b[?25h");
        return true;
    }

    /// Apply the current completion from the cycling list
    fn applyCurrentCompletion(self: *LineEditor) !void {
        const completions = self.completion_list orelse return;
        const completion = completions[self.completion_index];

        // Strip marker if present
        const actual_completion = completionText(completion);

        // Use the saved path prefix only for compatibility with custom
        // callbacks that return basenames. Native candidates are complete words.
        const path_prefix = self.completion_path_prefix orelse "";
        var replacement_buf: [4096]u8 = undefined;
        const replacement = completionReplacement(path_prefix, actual_completion, &replacement_buf) orelse {
            try self.writeBytes("\x07");
            return;
        };
        if (!try self.replaceCompletionWord(self.completion_word_start, replacement)) {
            try self.writeBytes("\x07");
        }
    }

    /// Display completion list
    /// The column-major grid dimensions the completion list is rendered with.
    /// Display, highlight, and arrow-key navigation all derive layout from this so
    /// they stay in sync (idx = col * rows + row).
    fn completionGrid(self: *LineEditor) struct { rows: usize, cols: usize, col_width: usize } {
        const completions = self.completion_list orelse return .{ .rows = 0, .cols = 0, .col_width = 1 };
        if (completions.len == 0) return .{ .rows = 0, .cols = 0, .col_width = 1 };
        var max_width: usize = 0;
        for (completions) |c| {
            const width = textDisplayWidth(completionText(c));
            if (width > max_width) max_width = width;
        }
        const term_width = if (signals.getWindowSize()) |ws| (if (ws.cols == 0) 80 else ws.cols) else |_| 80;
        const col_width = max_width + 2;
        const num_cols = @max(1, term_width / col_width);
        const num_rows = (completions.len + num_cols - 1) / num_cols;
        return .{ .rows = num_rows, .cols = num_cols, .col_width = col_width };
    }

    fn displayCompletionList(self: *LineEditor) !void {
        const completions = self.completion_list orelse return;

        // Hide cursor to prevent flicker during redraw
        try self.writeBytes("\x1b[?25l");
        // Save cursor, show list, restore cursor
        try self.writeBytes("\x1b[s");
        try self.writeBytes("\r\n");

        const grid = self.completionGrid();
        const col_width = grid.col_width;
        const num_cols = grid.cols;
        const num_rows = grid.rows;

        // Print in column-major order
        var row: usize = 0;
        while (row < num_rows) : (row += 1) {
            var col: usize = 0;
            while (col < num_cols) : (col += 1) {
                const idx = col * num_rows + row;
                if (idx >= completions.len) break;

                const completion = completions[idx];
                const is_branch = completion.len > 0 and completion[0] == '\x03';
                const is_pkg_script = completion.len > 0 and completion[0] == '\x04';
                const display_text = completionText(completion);
                const is_dir = display_text.len > 0 and display_text[display_text.len - 1] == '/';
                const name_part = if (is_dir) display_text[0 .. display_text.len - 1] else display_text;

                // Highlight current selection
                if (idx == self.completion_index) {
                    try self.writeBytes("\x1b[30;47m");
                    try self.writeBytes(display_text);
                    try self.writeBytes("\x1b[0m");
                } else if (is_branch) {
                    try self.writeBytes("\x1b[1;35m");
                    try self.writeBytes(display_text);
                    try self.writeBytes("\x1b[0m");
                } else if (is_pkg_script) {
                    try self.writeBytes("\x1b[1;32m");
                    try self.writeBytes(display_text);
                    try self.writeBytes("\x1b[0m");
                } else if (is_dir) {
                    try self.writeBytes("\x1b[1;36m");
                    try self.writeBytes(name_part);
                    try self.writeBytes("\x1b[0m/");
                } else {
                    try self.writeBytes(display_text);
                }

                // Add padding
                if (col < num_cols - 1 and idx < completions.len - 1) {
                    const padding = col_width - textDisplayWidth(display_text);
                    var p: usize = 0;
                    while (p < padding) : (p += 1) {
                        try self.writeBytes(" ");
                    }
                }
            }
            if (row < num_rows - 1) {
                try self.writeBytes("\r\n");
            }
        }

        try self.writeBytes("\x1b[u");
        // Show cursor again
        try self.writeBytes("\x1b[?25h");
    }

    /// Update the completion list highlight
    fn updateCompletionListHighlight(self: *LineEditor) !void {
        const completions = self.completion_list orelse return;

        try self.writeBytes("\x1b[?25l");
        try self.writeBytes("\x1b[s");
        try self.writeBytes("\r\n");

        const grid = self.completionGrid();
        const col_width = grid.col_width;
        const num_cols = grid.cols;
        const num_rows = grid.rows;

        var row: usize = 0;
        while (row < num_rows) : (row += 1) {
            var col: usize = 0;
            while (col < num_cols) : (col += 1) {
                const idx = col * num_rows + row;
                if (idx >= completions.len) break;

                const completion = completions[idx];
                const is_branch = completion.len > 0 and completion[0] == '\x03';
                const is_pkg_script = completion.len > 0 and completion[0] == '\x04';
                const display_text = completionText(completion);
                const is_dir = display_text.len > 0 and display_text[display_text.len - 1] == '/';
                const name_part = if (is_dir) display_text[0 .. display_text.len - 1] else display_text;

                if (idx == self.completion_index) {
                    try self.writeBytes("\x1b[30;47m");
                    try self.writeBytes(display_text);
                    try self.writeBytes("\x1b[0m");
                } else if (is_branch) {
                    try self.writeBytes("\x1b[1;35m");
                    try self.writeBytes(display_text);
                    try self.writeBytes("\x1b[0m");
                } else if (is_pkg_script) {
                    try self.writeBytes("\x1b[1;32m");
                    try self.writeBytes(display_text);
                    try self.writeBytes("\x1b[0m");
                } else if (is_dir) {
                    try self.writeBytes("\x1b[1;36m");
                    try self.writeBytes(name_part);
                    try self.writeBytes("\x1b[0m/");
                } else {
                    try self.writeBytes(display_text);
                }

                if (col < num_cols - 1 and idx < completions.len - 1) {
                    const padding = col_width - textDisplayWidth(display_text);
                    var p: usize = 0;
                    while (p < padding) : (p += 1) {
                        try self.writeBytes(" ");
                    }
                }
            }
            if (row < num_rows - 1) {
                try self.writeBytes("\r\n");
            }
        }

        try self.writeBytes("\x1b[u");
        try self.writeBytes("\x1b[?25h");
    }

    /// Clear the completion list display
    fn clearCompletionDisplay(self: *LineEditor) !void {
        const completions = self.completion_list orelse return;

        _ = completions;
        const num_rows = self.completionGrid().rows;

        try self.writeBytes("\x1b[s");

        var i: usize = 0;
        while (i < num_rows) : (i += 1) {
            try self.writeBytes("\r\n");
            try self.writeBytes("\x1b[2K");
        }

        try self.writeBytes("\x1b[u");
    }

    /// Clear completion state
    fn clearCompletionState(self: *LineEditor) void {
        if (self.completion_list) |list| {
            self.clearCompletionDisplay() catch {};

            for (list) |item| {
                self.allocator.free(item);
            }
            self.allocator.free(list);
            self.completion_list = null;
        }
        if (self.completion_path_prefix) |prefix| {
            self.allocator.free(prefix);
            self.completion_path_prefix = null;
        }
        self.completion_index = 0;
        self.completion_word_start = 0;
    }

    /// Redraw the current line
    /// Visible width of the prompt in columns, ignoring ANSI/OSC escape
    /// sequences (which occupy zero columns) and counting wide codepoints as 2.
    fn promptVisibleWidth(self: *LineEditor) usize {
        var cols: usize = 0;
        var i: usize = 0;
        const p = self.activePrompt();
        while (i < p.len) {
            if (p[i] == 0x1B) {
                i += 1;
                if (i < p.len and p[i] == '[') {
                    i += 1;
                    while (i < p.len and !(p[i] >= 0x40 and p[i] <= 0x7E)) : (i += 1) {}
                    if (i < p.len) i += 1;
                } else if (i < p.len and p[i] == ']') {
                    i += 1;
                    while (i < p.len) {
                        if (p[i] == 0x07) {
                            i += 1;
                            break;
                        }
                        if (p[i] == 0x1B and i + 1 < p.len and p[i + 1] == '\\') {
                            i += 2;
                            break;
                        }
                        i += 1;
                    }
                } else {
                    i += 1;
                }
                continue;
            }
            if (p[i] == '\n') {
                cols = 0;
                i += 1;
                continue;
            }
            var clusters = zunic.text(p[i..]).graphemes().measured().iterator();
            const span = clusters.next().?;
            cols += @as(usize, span.columns);
            i += span.end.value;
        }
        return cols;
    }

    /// How the prompt lays out across terminal rows: `rows` is how many rows it
    /// spans *below* its first row (0 for a single-line prompt), and `last_col`
    /// is the column where it ends — i.e. where the input buffer begins. Honors
    /// embedded newlines (multi-line prompts) and wrapping, skipping zero-width
    /// ANSI/OSC escapes. Without this the redraw assumed a single-row prompt and
    /// reprinted the whole prompt on every repaint when it contained a newline.
    fn promptLayout(self: *LineEditor, cols: usize) struct { rows: usize, last_col: usize } {
        const w = if (cols == 0) 80 else cols;
        var row: usize = 0;
        var col: usize = 0;
        var i: usize = 0;
        const p = self.activePrompt();
        while (i < p.len) {
            if (p[i] == 0x1B) {
                i += 1;
                if (i < p.len and p[i] == '[') {
                    i += 1;
                    while (i < p.len and !(p[i] >= 0x40 and p[i] <= 0x7E)) : (i += 1) {}
                    if (i < p.len) i += 1;
                } else if (i < p.len and p[i] == ']') {
                    i += 1;
                    while (i < p.len) {
                        if (p[i] == 0x07) {
                            i += 1;
                            break;
                        }
                        if (p[i] == 0x1B and i + 1 < p.len and p[i + 1] == '\\') {
                            i += 2;
                            break;
                        }
                        i += 1;
                    }
                } else {
                    i += 1;
                }
                continue;
            }
            if (p[i] == '\n') {
                row += 1;
                col = 0;
                i += 1;
                continue;
            }
            var clusters = zunic.text(p[i..]).graphemes().measured().iterator();
            const span = clusters.next().?;
            const cw = @as(usize, span.columns);
            if (col + cw > w) {
                row += 1;
                col = 0;
            }
            col += cw;
            i += span.end.value;
        }
        return .{ .rows = row, .last_col = col };
    }

    /// Write the prompt with each `\n` emitted as `\r\n`. In raw mode ONLCR is
    /// off, so a bare newline moves down without returning to column 0; a
    /// multi-line prompt repainted that way stair-steps. Used by repaint paths
    /// (the initial displayPrompt runs in cooked mode and doesn't need this).
    /// Reset the tracked cursor row to the freshly-drawn prompt's row span, so the
    /// next repaint moves up the right amount after an in-place prompt redraw.
    fn resetRenderedRowToPrompt(self: *LineEditor) void {
        const cols: usize = if (signals.getWindowSize()) |ws|
            (if (ws.cols == 0) 80 else ws.cols)
        else |_|
            80;
        self.rendered_cursor_row = self.promptLayout(cols).rows;
    }

    fn writePromptCrlf(self: *LineEditor) !void {
        const prompt = self.activePrompt();
        var start: usize = 0;
        var i: usize = 0;
        while (i < prompt.len) : (i += 1) {
            if (prompt[i] == '\n') {
                try self.writeBytes(prompt[start..i]);
                try self.writeBytes("\r\n");
                start = i + 1;
            }
        }
        try self.writeBytes(prompt[start..]);
    }

    /// The prompt in front of the row being edited: PS2 on the continuation
    /// rows of a multi-line command, the main prompt otherwise. A repaint of a
    /// continuation row must not redraw (or measure) the main prompt there.
    fn activePrompt(self: *const LineEditor) []const u8 {
        return if (self.in_multiline) self.ps2_prompt else self.prompt;
    }

    fn savePromptStart(self: *LineEditor) !void {
        if (self.terminal_prompt_anchor) try self.writeBytes("\x1b]6973;S\x1b\\");
    }

    fn clearEditedLine(self: *LineEditor) !void {
        if (self.terminal_prompt_anchor) {
            // The terminal knows where the prompt moved during reflow.
            try self.writeBytes("\x1b]6973;R\x1b\\");
            return;
        }

        if (self.rendered_cursor_row > 0) {
            var buf: [32]u8 = undefined;
            const seq = std.fmt.bufPrint(&buf, "\x1B[{d}A", .{self.rendered_cursor_row}) catch unreachable;
            try self.writeBytes(seq);
        }
        try self.writeBytes("\r\x1B[0J");
    }

    const CellPosition = struct { row: usize, col: usize };

    fn inputLayout(self: *const LineEditor, cols: usize, start: CellPosition) struct {
        cursor: CellPosition,
        end: CellPosition,
    } {
        var position = start;
        var cursor: ?CellPosition = null;
        var clusters = zunic.text(self.buffer[0..self.length]).graphemes().measured().iterator();
        while (clusters.next()) |span| {
            const width = @min(@as(usize, span.columns), cols);
            if (width > 0 and position.col + width > cols) {
                position.row += 1;
                position.col = 0;
            }
            if (cursor == null and self.cursor < span.end.value) cursor = position;
            position.col += width;
        }
        return .{ .cursor = cursor orelse position, .end = position };
    }

    /// Wrap-aware full-line repaint. Repaints the prompt + buffer and positions
    /// the cursor at its true (row, col), correctly handling lines that wrap
    /// across multiple terminal rows AND prompts that span multiple rows (an
    /// embedded newline or a prompt wider than the terminal).
    fn redrawLine(self: *LineEditor) !void {
        const cols: usize = if (signals.getWindowSize()) |ws|
            (if (ws.cols == 0) 80 else ws.cols)
        else |_|
            80;

        const prompt = self.promptLayout(cols);
        const input = self.inputLayout(cols, .{ .row = prompt.rows, .col = prompt.last_col });
        const wraps_at_end = input.end.col == cols;
        const last_row = input.end.row + @intFromBool(wraps_at_end);
        const cursor_col = input.cursor.col % cols;
        const cursor_row = input.cursor.row + @intFromBool(input.cursor.col == cols);

        var buf: [32]u8 = undefined;

        try self.clearEditedLine();

        // Translate the prompt's own newlines to CRLF: redrawLine runs
        //    in raw mode (ONLCR off), so a bare \n line-feeds without returning to
        //    column 0 and a multi-line prompt would stair-step to the right.
        try self.writePromptCrlf();

        if (self.visual_mode) {
            try self.writeSelectedInput();
        } else if (self.syntax_highlighting and self.length > 0) {
            var highlighter = SyntaxHighlighter.init(self.allocator);
            const highlighted = highlighter.highlight(self.buffer[0..self.length]) catch null;
            if (highlighted) |h| {
                defer self.allocator.free(h);
                try self.writeBytes(h);
            } else {
                try self.writeBytes(self.buffer[0..self.length]);
            }
        } else if (self.length > 0) {
            try self.writeBytes(self.buffer[0..self.length]);
        }

        // If content fills the last row exactly, step into the next row.
        if (wraps_at_end) {
            try self.writeBytes("\r\n");
        }

        // Move up from the end row to the cursor's row.
        if (last_row > cursor_row) {
            const seq = std.fmt.bufPrint(&buf, "\x1B[{d}A", .{last_row - cursor_row}) catch "";
            try self.writeBytes(seq);
        }

        // Absolute column within the row.
        try self.writeBytes("\r");
        if (cursor_col > 0) {
            const seq = std.fmt.bufPrint(&buf, "\x1B[{d}C", .{cursor_col}) catch "";
            try self.writeBytes(seq);
        }

        self.rendered_cursor_row = cursor_row;
    }

    /// Handle terminal window resize (SIGWINCH)
    fn handleWindowResize(self: *LineEditor) !void {
        if (self.terminal_prompt_anchor and self.reverse_search_mode) return self.redrawReverseSearch();

        if (!self.terminal_prompt_anchor and self.completion_list != null) {
            try self.clearCompletionDisplay();
        }

        // Repaint at the new width. Keep rendered_cursor_row as-is: redrawLine
        // moves up by it to reach the first row of the current block before
        // clearing. Zeroing it here made redrawLine clear from the *current* row
        // (the prompt's last line) downward, leaving the prompt's first line(s)
        // behind — e.g. an initial SIGWINCH duplicated a two-line prompt's first
        // row, showing "~\n~\n❯" on a fresh terminal.
        try self.redrawLine();

        if (self.completion_list != null) {
            try self.displayCompletionList();
        }

        if (self.suggestion != null) {
            try self.displaySuggestion();
        }
    }

    /// Find the start of the current word (for completion)
    fn findWordStart(self: *LineEditor) usize {
        return shellWordStart(self.buffer[0..self.length], self.cursor);
    }

    /// Search history for a suggestion matching current input
    fn updateSuggestion(self: *LineEditor) !void {
        self.clearSuggestion();

        if (!self.autosuggestions) return;
        if (self.length == 0) return;
        const history = self.history orelse return;
        const count_ptr = self.history_count orelse return;

        const current_input = self.buffer[0..self.length];
        const match = findSuggestion(history, count_ptr.*, current_input) orelse return;

        const owned = try self.allocator.dupe(u8, match);
        self.suggestion_entry = owned;
        self.suggestion = owned[self.length..];
    }

    /// Display the suggestion in gray text.
    ///
    /// Clipped to what fits on the current row. Ghost text that wrapped would
    /// leave the cursor a row below where the caller left it (the relative
    /// cursor-left below can't climb rows) and could scroll the screen out from
    /// under the next redraw. The full entry is still what Right/End accepts.
    fn displaySuggestion(self: *LineEditor) !void {
        const sugg = self.suggestion orelse return;
        if (sugg.len == 0) return;

        const cols: usize = if (signals.getWindowSize()) |ws|
            (if (ws.cols == 0) 80 else ws.cols)
        else |_|
            80;

        const layout = self.promptLayout(cols);
        // Leave the final cell of the row empty: filling it puts the terminal in
        // a deferred-wrap state where the cursor's column is ambiguous.
        const end = self.inputLayout(cols, .{ .row = layout.rows, .col = layout.last_col }).end;
        const used = end.col % cols;
        const room = cols - used - 1;
        if (room == 0) return;

        // Take whole graphemes only, up to the columns left on this row.
        var bytes: usize = 0;
        var width: usize = 0;
        var clusters = zunic.text(sugg).graphemes().measured().iterator();
        while (clusters.next()) |span| {
            const w = @as(usize, span.columns);
            if (width + w > room) break;
            bytes = span.end.value;
            width += w;
        }
        if (width == 0) return;

        try self.writeBytes("\x1b[90m");
        try self.writeBytes(sugg[0..bytes]);
        try self.writeBytes("\x1b[0m");

        var buf: [16]u8 = undefined;
        const seq = std.fmt.bufPrint(&buf, "\x1b[{d}D", .{width}) catch return;
        try self.writeBytes(seq);
    }

    /// Clear the suggestion
    fn clearSuggestion(self: *LineEditor) void {
        if (self.suggestion_entry) |entry| {
            self.allocator.free(entry);
            self.suggestion_entry = null;
        }
        self.suggestion = null;
    }

    /// Accept the current suggestion
    fn acceptSuggestion(self: *LineEditor) !void {
        const entry = self.suggestion_entry orelse return;
        if (entry.len > self.buffer.len or entry.len <= self.length) {
            self.clearSuggestion();
            return;
        }

        // A case-insensitive match means what's on screen isn't a prefix of the
        // entry, so adopt the entry verbatim rather than splicing onto a
        // differently-cased stem.
        const typed_matches = std.mem.eql(u8, self.buffer[0..self.length], entry[0..self.length]);
        @memcpy(self.buffer[0..entry.len], entry);
        const tail = entry[self.length..];
        self.length = entry.len;
        self.cursor = entry.len;

        if (typed_matches) {
            try self.writeBytes(tail);
            self.clearSuggestion();
        } else {
            self.clearSuggestion();
            try self.redrawLine();
        }
    }

    /// Save current state to undo stack
    fn saveUndoState(self: *LineEditor) void {
        // Bumped on every edit, so the `.` recorder can tell a change from a
        // motion without comparing the whole buffer on each keystroke.
        self.edit_seq +%= 1;

        // Free any redo tail being discarded
        if (self.undo_index < self.undo_stack_size) {
            var k = self.undo_index;
            while (k < self.undo_stack_size) : (k += 1) {
                if (self.undo_stack[k]) |st| {
                    self.allocator.free(st.text);
                    self.undo_stack[k] = null;
                }
            }
            self.undo_stack_size = self.undo_index;
        }

        const copy = self.allocator.dupe(u8, self.buffer[0..self.length]) catch return;

        if (self.undo_stack_size >= self.undo_stack.len) {
            if (self.undo_stack[0]) |oldest| {
                self.allocator.free(oldest.text);
            }
            var i: usize = 0;
            while (i < self.undo_stack.len - 1) : (i += 1) {
                self.undo_stack[i] = self.undo_stack[i + 1];
            }
            self.undo_stack[self.undo_stack.len - 1] = null;
            self.undo_stack_size = self.undo_stack.len - 1;
        }

        self.undo_stack[self.undo_stack_size] = .{
            .text = copy,
            .cursor = self.cursor,
        };
        self.undo_stack_size += 1;
        self.undo_index = self.undo_stack_size;
    }

    /// Undo last edit (Ctrl+_)
    fn undo(self: *LineEditor) !void {
        if (self.undo_index == 0 or self.undo_stack_size == 0) {
            try self.writeBytes("\x07");
            return;
        }

        if (self.undo_index == self.undo_stack_size) {
            self.saveUndoState();
            self.undo_index -= 1;
        }

        self.undo_index -= 1;
        if (self.undo_stack[self.undo_index]) |st| {
            try self.restoreUndoState(st);
        }
    }

    /// Step forward again through the undo stack.
    ///
    /// Undo leaves `undo_index` behind `undo_stack_size`, with the states it
    /// stepped back over still above it, so redo is the mirror of that walk.
    fn redo(self: *LineEditor) !void {
        if (self.undo_index + 1 >= self.undo_stack_size) {
            try self.writeBytes("\x07");
            return;
        }
        self.undo_index += 1;
        self.edit_seq +%= 1;
        if (self.undo_stack[self.undo_index]) |st| {
            try self.restoreUndoState(st);
        }
    }

    fn restoreUndoState(self: *LineEditor, state: UndoState) !void {
        const len = @min(state.text.len, self.buffer.len);
        @memcpy(self.buffer[0..len], state.text[0..len]);
        self.length = len;
        self.cursor = @min(state.cursor, len);
        self.last_yank_at = null;

        try self.redrawLine();
    }

    pub fn deinit(self: *LineEditor) void {
        self.terminal.disableRawMode() catch {};
        for (&self.undo_stack) |*slot| {
            if (slot.*) |st| {
                self.allocator.free(st.text);
                slot.* = null;
            }
        }
        self.undo_stack_size = 0;
        self.undo_index = 0;
        for (&self.kill_ring) |*slot| {
            if (slot.*) |entry| {
                self.allocator.free(entry);
                slot.* = null;
            }
        }
        self.kill_ring_count = 0;
        self.kill_ring_index = 0;
        if (self.reported_working_directory) |cwd| self.allocator.free(cwd);
        self.reported_working_directory = null;
        if (self.saved_line) |saved| {
            self.allocator.free(saved);
            self.saved_line = null;
        }
        if (self.history_search_query) |query| {
            self.allocator.free(query);
            self.history_search_query = null;
        }
        if (self.multiline_buffer) |*mlb| {
            mlb.deinit(self.allocator);
            self.multiline_buffer = null;
            self.in_multiline = false;
        }
        self.clearCompletionState();
        self.clearSuggestion();
    }
};

// Tests for isIncomplete
test "isIncomplete: trailing backslash" {
    try std.testing.expect(LineEditor.isIncomplete("echo hello \\"));
    try std.testing.expect(LineEditor.isIncomplete("ls -la \\"));
    try std.testing.expect(LineEditor.isIncomplete("\\"));
}

test "isIncomplete: escaped backslash" {
    try std.testing.expect(!LineEditor.isIncomplete("echo hello \\\\"));
    try std.testing.expect(!LineEditor.isIncomplete("path\\\\"));
}

test "isIncomplete: triple backslash" {
    try std.testing.expect(LineEditor.isIncomplete("echo \\\\\\"));
}

test "isIncomplete: unclosed single quote" {
    try std.testing.expect(LineEditor.isIncomplete("echo 'hello"));
    try std.testing.expect(LineEditor.isIncomplete("echo 'hello world"));
    try std.testing.expect(LineEditor.isIncomplete("'"));
}

test "isIncomplete: closed single quote" {
    try std.testing.expect(!LineEditor.isIncomplete("echo 'hello'"));
    try std.testing.expect(!LineEditor.isIncomplete("echo 'hello world'"));
    try std.testing.expect(!LineEditor.isIncomplete("''"));
}

test "isIncomplete: unclosed double quote" {
    try std.testing.expect(LineEditor.isIncomplete("echo \"hello"));
    try std.testing.expect(LineEditor.isIncomplete("echo \"hello world"));
    try std.testing.expect(LineEditor.isIncomplete("\""));
}

test "isIncomplete: closed double quote" {
    try std.testing.expect(!LineEditor.isIncomplete("echo \"hello\""));
    try std.testing.expect(!LineEditor.isIncomplete("echo \"hello world\""));
    try std.testing.expect(!LineEditor.isIncomplete("\"\""));
}

test "isIncomplete: escaped quote in double quotes" {
    try std.testing.expect(LineEditor.isIncomplete("echo \"hello \\\""));
    try std.testing.expect(!LineEditor.isIncomplete("echo \"hello \\\"\""));
}

test "isIncomplete: quote inside other quote type" {
    try std.testing.expect(!LineEditor.isIncomplete("echo \"it's good\""));
    try std.testing.expect(!LineEditor.isIncomplete("echo 'he said \"hi\"'"));
}

test "isIncomplete: unclosed parentheses" {
    try std.testing.expect(LineEditor.isIncomplete("(echo hello"));
    try std.testing.expect(LineEditor.isIncomplete("((echo hello)"));
    try std.testing.expect(LineEditor.isIncomplete("("));
}

test "isIncomplete: closed parentheses" {
    try std.testing.expect(!LineEditor.isIncomplete("(echo hello)"));
    try std.testing.expect(!LineEditor.isIncomplete("((echo hello))"));
    try std.testing.expect(!LineEditor.isIncomplete("()"));
}

test "isIncomplete: unclosed braces" {
    try std.testing.expect(LineEditor.isIncomplete("{echo hello"));
    try std.testing.expect(LineEditor.isIncomplete("{{echo hello}"));
    try std.testing.expect(LineEditor.isIncomplete("{"));
}

test "isIncomplete: closed braces" {
    try std.testing.expect(!LineEditor.isIncomplete("{echo hello}"));
    try std.testing.expect(!LineEditor.isIncomplete("{{echo hello}}"));
    try std.testing.expect(!LineEditor.isIncomplete("{}"));
}

test "isIncomplete: unclosed brackets" {
    try std.testing.expect(LineEditor.isIncomplete("[test -f file"));
    try std.testing.expect(LineEditor.isIncomplete("[[test -f file]"));
    try std.testing.expect(LineEditor.isIncomplete("["));
}

test "isIncomplete: closed brackets" {
    try std.testing.expect(!LineEditor.isIncomplete("[test -f file]"));
    try std.testing.expect(!LineEditor.isIncomplete("[[test -f file]]"));
    try std.testing.expect(!LineEditor.isIncomplete("[]"));
}

test "isIncomplete: brackets inside quotes" {
    try std.testing.expect(!LineEditor.isIncomplete("echo \"[not a bracket\""));
    try std.testing.expect(!LineEditor.isIncomplete("echo '(not a paren)'"));
    try std.testing.expect(!LineEditor.isIncomplete("echo \"{not a brace}\""));
}

test "isIncomplete: empty input" {
    try std.testing.expect(!LineEditor.isIncomplete(""));
}

test "isIncomplete: complete input" {
    try std.testing.expect(!LineEditor.isIncomplete("echo hello world"));
    try std.testing.expect(!LineEditor.isIncomplete("ls -la"));
    try std.testing.expect(!LineEditor.isIncomplete("git status"));
}

test "isIncomplete: nested structures" {
    try std.testing.expect(LineEditor.isIncomplete("echo \"$(cmd"));
    try std.testing.expect(!LineEditor.isIncomplete("echo \"$(cmd)\""));
}

test "suggestion offers the most recently run match" {
    const history = [_]?[]const u8{
        "claude --dangerously-skip-permissions",
        "claude upgrade",
        "claude --skip-permissions",
        "web",
        "claude --dangerously-skip-permissions",
    };

    try std.testing.expectEqualStrings(
        "claude --dangerously-skip-permissions",
        findSuggestion(&history, history.len, "cl").?,
    );
    try std.testing.expectEqualStrings(
        "claude upgrade",
        findSuggestion(&history, history.len, "claude u").?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), findSuggestion(&history, history.len, "zzz"));
    try std.testing.expectEqual(@as(?[]const u8, null), findSuggestion(&history, history.len, ""));
}

test "suggestion honours the live history count and ignores holes" {
    const history = [_]?[]const u8{ "git status", null, "git push", null, null };

    // Entries past history_count are stale slots, not suggestions.
    try std.testing.expectEqualStrings("git push", findSuggestion(&history, 3, "git").?);
    try std.testing.expectEqualStrings("git status", findSuggestion(&history, 2, "git").?);
    try std.testing.expectEqual(@as(?[]const u8, null), findSuggestion(&history, 0, "git"));
}

test "suggestion skips entries that add nothing to accept" {
    const history = [_]?[]const u8{ "make build", "make   " };

    // "make " only pads with spaces, so it is not worth suggesting over the
    // command that actually does something.
    try std.testing.expectEqualStrings("make build", findSuggestion(&history, history.len, "make").?);
    try std.testing.expectEqual(@as(?[]const u8, null), findSuggestion(&history, history.len, "make build"));
}

test "suggestion falls back to a case-insensitive match" {
    const history = [_]?[]const u8{ "Docker compose up", "git status" };

    try std.testing.expectEqualStrings(
        "Docker compose up",
        findSuggestion(&history, history.len, "docker").?,
    );

    // An exact match always wins over a case-insensitive one, however recent.
    const both = [_]?[]const u8{ "docker ps", "Docker compose up" };
    try std.testing.expectEqualStrings("docker ps", findSuggestion(&both, both.len, "docker").?);
}

test "history prefix navigation visits distinct matches in both directions" {
    const history = [_]?[]const u8{
        "git status",
        "echo unrelated",
        "git log",
        "git log",
        "git diff",
    };

    const newest = findPreviousHistoryMatch(&history, history.len, "git", "git");
    try std.testing.expectEqual(@as(?usize, 4), newest);

    const older = findPreviousHistoryMatch(&history, newest.?, "git", history[newest.?].?);
    try std.testing.expectEqual(@as(?usize, 3), older);

    // The adjacent duplicate is skipped because another Up press must visibly
    // advance through the matching commands.
    const oldest = findPreviousHistoryMatch(&history, older.?, "git", history[older.?].?);
    try std.testing.expectEqual(@as(?usize, 0), oldest);
    try std.testing.expectEqual(@as(?usize, null), findPreviousHistoryMatch(&history, oldest.?, "git", history[oldest.?].?));

    const newer = findNextHistoryMatch(&history, oldest.?, "git", history[oldest.?].?);
    try std.testing.expectEqual(@as(?usize, 2), newer);
    const newest_again = findNextHistoryMatch(&history, newer.?, "git", history[newer.?].?);
    try std.testing.expectEqual(@as(?usize, 4), newest_again);
}

test "history navigation keeps prefix semantics and ignores holes" {
    const history = [_]?[]const u8{
        "cargo test",
        null,
        "git status",
        "cargo build",
    };

    try std.testing.expectEqual(
        @as(?usize, 3),
        findPreviousHistoryMatch(&history, history.len, "cargo ", "cargo "),
    );
    try std.testing.expectEqual(
        @as(?usize, null),
        findPreviousHistoryMatch(&history, history.len, "arg", "arg"),
    );
}

test "history search session saves empty input once and resets cleanly" {
    var editor = LineEditor.init(std.testing.allocator, "");
    defer editor.deinit();

    try editor.beginHistorySearch(7);
    const saved = editor.saved_line.?;
    try std.testing.expectEqualStrings("", saved);
    try std.testing.expectEqual(@as(?usize, 7), editor.history_index);
    try std.testing.expectEqual(@as(?[]const u8, null), editor.history_search_query);

    try editor.beginHistorySearch(7);
    try std.testing.expect(saved.ptr == editor.saved_line.?.ptr);

    editor.clearHistorySearch();
    try std.testing.expectEqual(@as(?usize, null), editor.history_index);
    try std.testing.expectEqual(@as(?[]const u8, null), editor.saved_line);
}

test "history search uses text before cursor and restores the draft cursor" {
    var editor = LineEditor.init(std.testing.allocator, "");
    defer editor.deinit();

    const draft = "git status --short";
    @memcpy(editor.buffer[0..draft.len], draft);
    editor.length = draft.len;
    editor.cursor = "git".len;

    try editor.beginHistorySearch(4);
    try std.testing.expectEqualStrings(draft, editor.saved_line.?);
    try std.testing.expectEqualStrings("git", editor.history_search_query.?);
    try std.testing.expectEqual(@as(usize, 3), editor.saved_history_cursor);
}

test "equally scored completions keep the order the provider supplied" {
    var editor = LineEditor.init(std.testing.allocator, "");
    defer editor.deinit();

    // The provider promoted `claude` because that is what the user runs; the
    // editor's re-sort must not reshuffle it back behind `clang` on a tie.
    const supplied = [_][]const u8{ "claude", "clang", "clang++" };
    const list = try std.testing.allocator.alloc([]const u8, supplied.len);
    for (supplied, 0..) |item, i| list[i] = item;
    editor.completion_list = list;

    try editor.sortCompletionsByFuzzyScore("cla");

    const sorted = editor.completion_list.?;
    defer {
        std.testing.allocator.free(sorted);
        editor.completion_list = null;
    }
    try std.testing.expectEqualStrings("claude", sorted[0]);
    try std.testing.expectEqualStrings("clang", sorted[1]);
    try std.testing.expectEqualStrings("clang++", sorted[2]);
}

test "completion replacement does not duplicate nested path prefixes" {
    var scratch: [64]u8 = undefined;

    try std.testing.expectEqualStrings(
        "my/path-alpha/",
        completionReplacement("my/", "my/path-alpha/", &scratch).?,
    );
    try std.testing.expectEqualStrings(
        "my/path-alpha/",
        completionReplacement("my/", "path-alpha/", &scratch).?,
    );
    try std.testing.expectEqualStrings(
        "expanded/path-alpha/",
        completionReplacement("my/", "expanded/path-alpha/", &scratch).?,
    );
}

test "completion chooser extends the common nested path prefix" {
    const candidates = [_][]const u8{
        "my/path-alpha/",
        "my/path-beta/",
        "my/path-build/",
    };
    try std.testing.expectEqualStrings(
        "my/path-",
        longestCommonCompletionPrefix(&candidates),
    );

    const marked = [_][]const u8{ "\x02status", "\x02stash" };
    try std.testing.expectEqualStrings("sta", longestCommonCompletionPrefix(&marked));

    var typed_buf: [64]u8 = undefined;
    var common_buf: [64]u8 = undefined;
    const typed = normalizedShellWord("\"my dir/pa", &typed_buf).?;
    const common = normalizedShellWord("my\\ dir/path-", &common_buf).?;
    try std.testing.expect(std.mem.startsWith(u8, common, typed));
}

test "completion word start respects escaped spaces and quotes" {
    try std.testing.expectEqual(@as(usize, 3), shellWordStart("cd my\\ dir/pa", "cd my\\ dir/pa".len));
    try std.testing.expectEqual(@as(usize, 3), shellWordStart("cd \"my dir/pa", "cd \"my dir/pa".len));
    try std.testing.expectEqual(@as(usize, 16), shellWordStart("printf 'a b' && my", "printf 'a b' && my".len));
}

test "completion grid width uses terminal columns for Unicode" {
    try std.testing.expectEqual(@as(usize, 3), LineEditor.textDisplayWidth("abc"));
    try std.testing.expectEqual(@as(usize, 2), LineEditor.textDisplayWidth("界"));
    try std.testing.expectEqual(@as(usize, 1), LineEditor.textDisplayWidth("e\u{301}"));
    try std.testing.expectEqual(@as(usize, 2), LineEditor.textDisplayWidth("🚀"));
    try std.testing.expectEqual(@as(usize, 5), LineEditor.textDisplayWidth("界e\u{301}👩‍💻"));
    try std.testing.expectEqual(@as(usize, 4), LineEditor.textDisplayWidth("🇨🇦🇺🇸"));
}

test "completion word replacement preserves text after cursor" {
    var buffer: [64]u8 = undefined;
    const original = "cd my/pa --verbose";
    @memcpy(buffer[0..original.len], original);
    var length = original.len;

    const cursor = "cd my/pa".len;
    try std.testing.expect(replaceBufferRange(&buffer, &length, "cd ".len, cursor, "my/path-alpha/"));
    try std.testing.expectEqualStrings("cd my/path-alpha/ --verbose", buffer[0..length]);

    try std.testing.expect(replaceBufferRange(
        &buffer,
        &length,
        "cd ".len,
        "cd my/path-alpha/".len,
        "my/p/",
    ));
    try std.testing.expectEqualStrings("cd my/p/ --verbose", buffer[0..length]);
}

test "completion word replacement rejects overflow without mutation" {
    var buffer: [8]u8 = undefined;
    @memcpy(buffer[0..4], "cd x");
    var length: usize = 4;

    try std.testing.expect(!replaceBufferRange(&buffer, &length, 3, 4, "far-too-long"));
    try std.testing.expectEqual(@as(usize, 4), length);
    try std.testing.expectEqualStrings("cd x", buffer[0..length]);
}

test "setEditingMode selects vi and starts in insert mode" {
    var editor = LineEditor.init(std.testing.allocator, "");
    defer editor.deinit();

    try std.testing.expectEqual(EditingMode.emacs, editor.editing_mode);

    editor.setEditingMode(.vi);
    try std.testing.expectEqual(EditingMode.vi, editor.editing_mode);
    try std.testing.expectEqual(ViMode.insert, editor.vi_mode);

    editor.setEditingMode(.emacs);
    try std.testing.expectEqual(EditingMode.emacs, editor.editing_mode);
}

test "leaving vi normal mode is reset for the next line" {
    var editor = LineEditor.init(std.testing.allocator, "");
    defer editor.deinit();

    editor.setEditingMode(.vi);
    editor.viEnterNormalMode();
    try std.testing.expectEqual(ViMode.normal, editor.vi_mode);

    // readLine seeds each line with viEnterInsertMode; assert the reset it
    // performs, without needing a tty to run the loop itself.
    editor.viEnterInsertMode();
    try std.testing.expectEqual(ViMode.insert, editor.vi_mode);
    try std.testing.expectEqual(@as(?u8, null), editor.vi_pending_op);
    try std.testing.expectEqual(@as(usize, 0), editor.numeric_arg);
}

/// Build an editor wired to a capture buffer, with the typed text already in it.
fn testEditor(sink: *std.ArrayList(u8), text: []const u8) LineEditor {
    var editor = LineEditor.init(std.testing.allocator, "$ ");
    @memcpy(editor.buffer[0..text.len], text);
    editor.length = text.len;
    editor.cursor = text.len;
    editor.output = sink;
    editor.no_terminal = true;
    // The highlighter and the history-backed suggestions are not under test
    // here, and both do real work on every repaint.
    editor.syntax_highlighting = false;
    editor.autosuggestions = false;
    return editor;
}

test "acceptLine returns the typed line" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "echo hi");
    defer editor.deinit();

    switch (try editor.acceptLine()) {
        .accepted => |line| {
            defer std.testing.allocator.free(line);
            try std.testing.expectEqualStrings("echo hi", line);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqualStrings("\r\n", sink.items);
}

test "acceptLine returns an empty string for an empty line" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "");
    defer editor.deinit();

    switch (try editor.acceptLine()) {
        .accepted => |line| {
            defer std.testing.allocator.free(line);
            try std.testing.expectEqualStrings("", line);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "acceptLine continues an incomplete line and shows the PS2 prompt" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "echo \"foo");
    defer editor.deinit();

    try std.testing.expectEqual(Flow.cont, try editor.acceptLine());
    try std.testing.expect(editor.in_multiline);
    try std.testing.expect(editor.multiline_buffer != null);
    try std.testing.expectEqual(@as(usize, 0), editor.length);
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
    try std.testing.expect(std.mem.endsWith(u8, sink.items, editor.ps2_prompt));
}

test "acceptLine joins continuation lines" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "echo \"foo");
    defer editor.deinit();

    try std.testing.expectEqual(Flow.cont, try editor.acceptLine());

    const second = "bar\"";
    @memcpy(editor.buffer[0..second.len], second);
    editor.length = second.len;
    editor.cursor = second.len;

    switch (try editor.acceptLine()) {
        .accepted => |line| {
            defer std.testing.allocator.free(line);
            try std.testing.expectEqualStrings("echo \"foo\nbar\"", line);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(!editor.in_multiline);
    try std.testing.expectEqual(@as(?std.ArrayList(u8), null), editor.multiline_buffer);
}

test "accepting from vi normal mode joins continuation lines too" {
    // Regression test: vi normal mode used to run its own copy of accept-line
    // that ignored multiline_buffer, so this returned only "bar\"" and leaked
    // the accumulated buffer.
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "echo \"foo");
    defer editor.deinit();
    editor.setEditingMode(.vi);
    editor.vi_mode = .normal;
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    editor.keymaps = &maps;

    try std.testing.expectEqual(Flow.cont, try editor.feedKeys("\r"));
    try std.testing.expect(editor.multiline_buffer != null);

    const second = "bar\"";
    @memcpy(editor.buffer[0..second.len], second);
    editor.length = second.len;
    editor.cursor = second.len;

    switch (try editor.feedKeys("\r")) {
        .accepted => |line| {
            defer std.testing.allocator.free(line);
            try std.testing.expectEqualStrings("echo \"foo\nbar\"", line);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "acceptLine repaints with the transient prompt" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "ls");
    defer editor.deinit();
    editor.setTransientPrompt("> ");

    switch (try editor.acceptLine()) {
        .accepted => |line| {
            defer std.testing.allocator.free(line);
            try std.testing.expectEqualStrings("ls", line);
        },
        else => return error.TestUnexpectedResult,
    }
    // Clear to end of screen, the minimal prompt, then the command it replaces.
    try std.testing.expectEqualStrings("\r\x1b[J> ls\r\n", sink.items);
}

test "acceptLine erases a ghost suggestion before submitting" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "ech");
    defer editor.deinit();
    // `suggestion` is a borrowed view; only `suggestion_entry` owns memory.
    editor.suggestion = "o hi";

    switch (try editor.acceptLine()) {
        .accepted => |line| std.testing.allocator.free(line),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqualStrings("\x1b[0K\r\n", sink.items);
    try std.testing.expectEqual(@as(?[]const u8, null), editor.suggestion);
}

test "nextByte drains the pushback queue before the terminal" {
    var editor = LineEditor.init(std.testing.allocator, "");
    defer editor.deinit();
    editor.no_terminal = true;

    editor.pushBack("abc");
    try std.testing.expectEqual(@as(?u8, 'a'), try editor.nextByte());
    try std.testing.expectEqual(@as(?u8, 'b'), try editor.nextByte());
    try std.testing.expectEqual(@as(?u8, 'c'), try editor.nextByte());
    // Empty queue and no terminal: nothing available.
    try std.testing.expectEqual(@as(?u8, null), try editor.nextByte());
}

test "pushBack wraps around the ring and drops the overflow" {
    var editor = LineEditor.init(std.testing.allocator, "");
    defer editor.deinit();
    editor.no_terminal = true;

    // Advance the head so the next fill has to wrap.
    editor.pushBack("xy");
    _ = try editor.nextByte();
    _ = try editor.nextByte();

    var full: [300]u8 = @splat('z');
    editor.pushBack(&full);
    try std.testing.expectEqual(editor.input_queue.len, editor.input_queue_len);

    var seen: usize = 0;
    while (try editor.nextByte()) |b| : (seen += 1) {
        try std.testing.expectEqual(@as(u8, 'z'), b);
    }
    try std.testing.expectEqual(editor.input_queue.len, seen);
}

test "insertUtf8 hands a stray byte back instead of inserting it" {
    // Regression test: a control byte arriving mid-codepoint used to be written
    // into the buffer as a literal character.
    var editor = LineEditor.init(std.testing.allocator, "");
    defer editor.deinit();
    editor.no_terminal = true;

    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    editor.output = &sink;

    // 0xC3 starts a two-byte codepoint; 0x09 (Tab) is not a continuation byte.
    editor.pushBack(&.{0x09});
    try editor.insertUtf8(0xC3);

    // The stray byte goes back to the read loop to be dispatched as its own
    // key, rather than being typed into the line.
    try std.testing.expectEqual(@as(?u8, 0x09), try editor.nextByte());
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, editor.buffer[0..editor.length], 0x09));
    // The incomplete lead byte is still inserted. That is deliberate and
    // unchanged: `nextByte` also returns null when a slow terminal simply has
    // not delivered the continuation bytes yet, and dropping the character
    // there would silently swallow input.
    try std.testing.expectEqual(@as(usize, 1), editor.length);
    try std.testing.expectEqual(@as(u8, 0xC3), editor.buffer[0]);
}

test "invokeWidget moves the cursor" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "echo hi");
    defer editor.deinit();

    _ = try editor.invokeWidget(.beginning_of_line, "\x01");
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
    _ = try editor.invokeWidget(.end_of_line, "\x05");
    try std.testing.expectEqual(@as(usize, 7), editor.cursor);
    _ = try editor.invokeWidget(.backward_char, "\x02");
    try std.testing.expectEqual(@as(usize, 6), editor.cursor);
    _ = try editor.invokeWidget(.forward_char, "\x06");
    try std.testing.expectEqual(@as(usize, 7), editor.cursor);
}

test "invokeWidget edits the line" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "echo hi");
    defer editor.deinit();

    _ = try editor.invokeWidget(.backward_kill_word, "\x17");
    try std.testing.expectEqualStrings("echo ", editor.buffer[0..editor.length]);

    _ = try editor.invokeWidget(.self_insert, "y");
    try std.testing.expectEqualStrings("echo y", editor.buffer[0..editor.length]);

    _ = try editor.invokeWidget(.kill_whole_line, "");
    try std.testing.expectEqual(@as(usize, 0), editor.length);
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);

    // kill_whole_line saved to the kill ring, so yank brings it back.
    _ = try editor.invokeWidget(.yank, "\x19");
    try std.testing.expectEqualStrings("echo y", editor.buffer[0..editor.length]);
}

test "invokeWidget kill_line and backward_kill_line split at the cursor" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "echo hello");
    defer editor.deinit();

    editor.cursor = 5;
    _ = try editor.invokeWidget(.kill_line, "\x0b");
    try std.testing.expectEqualStrings("echo ", editor.buffer[0..editor.length]);

    _ = try editor.invokeWidget(.backward_kill_line, "\x15");
    try std.testing.expectEqual(@as(usize, 0), editor.length);
}

test "invokeWidget reports the flow for accept, break and eof" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);

    {
        var editor = testEditor(&sink, "ls");
        defer editor.deinit();
        switch (try editor.invokeWidget(.accept_line, "\r")) {
            .accepted => |line| {
                defer std.testing.allocator.free(line);
                try std.testing.expectEqualStrings("ls", line);
            },
            else => return error.TestUnexpectedResult,
        }
    }
    {
        // Ctrl+C with text present interrupts.
        var editor = testEditor(&sink, "ls");
        defer editor.deinit();
        try std.testing.expectEqual(Flow.interrupt, try editor.invokeWidget(.send_break, "\x03"));
    }
    {
        // Ctrl+C on an empty line just reprompts.
        var editor = testEditor(&sink, "");
        defer editor.deinit();
        try std.testing.expectEqual(Flow.cont, try editor.invokeWidget(.send_break, "\x03"));
    }
    {
        // Ctrl+D on an empty line is end of input.
        var editor = testEditor(&sink, "");
        defer editor.deinit();
        try std.testing.expectEqual(Flow.eof, try editor.invokeWidget(.delete_char_or_eof, "\x04"));
    }
    {
        // With text, it deletes forward instead.
        var editor = testEditor(&sink, "ab");
        defer editor.deinit();
        editor.cursor = 0;
        try std.testing.expectEqual(Flow.cont, try editor.invokeWidget(.delete_char_or_eof, "\x04"));
        try std.testing.expectEqualStrings("b", editor.buffer[0..editor.length]);
    }
}

test "invokeWidget undefined_key beeps and ignore does nothing" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "ab");
    defer editor.deinit();

    _ = try editor.invokeWidget(.undefined_key, "\x07");
    try std.testing.expectEqualStrings("\x07", sink.items);

    sink.clearRetainingCapacity();
    _ = try editor.invokeWidget(.ignore, "\x00");
    try std.testing.expectEqualStrings("", sink.items);
    try std.testing.expectEqualStrings("ab", editor.buffer[0..editor.length]);
}

test "invokeWidget quoted_insert takes the next byte literally" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "");
    defer editor.deinit();
    editor.no_terminal = true;

    editor.pushBack(&.{0x1B});
    _ = try editor.invokeWidget(.quoted_insert, "\x16");
    try std.testing.expectEqual(@as(usize, 1), editor.length);
    try std.testing.expectEqual(@as(u8, 0x1B), editor.buffer[0]);
}

test "invokeWidget CtrlU outside visual mode kills to start" {
    // Regression test: with text after the cursor, killToStart used to spin
    // forever writing cursor-left escapes, hanging the shell.
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "echo hello");
    defer editor.deinit();
    editor.cursor = 5;
    _ = try editor.invokeWidget(.kill_region_or_backward_kill_line, "\x15");
    try std.testing.expectEqualStrings("hello", editor.buffer[0..editor.length]);
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
}

test "invokeWidget CtrlU inside visual mode cuts the selection" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "echo hello");
    defer editor.deinit();
    editor.visual_mode = true;
    editor.visual_start = 0;
    editor.cursor = 4;
    _ = try editor.invokeWidget(.kill_region_or_backward_kill_line, "\x15");
    try std.testing.expectEqualStrings(" hello", editor.buffer[0..editor.length]);
}

test "the vicmd keymap routes A to vi-add-eol" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);

    // Typing `A` in normal mode must land on the same widget as invoking it.
    var a = testKeyEditor(&sink, &maps, "echo");
    defer a.deinit();
    a.setEditingMode(.vi);
    a.vi_mode = .normal;
    a.cursor = 0;
    _ = try a.feedKeys("A");

    var b = testKeyEditor(&sink, &maps, "echo");
    defer b.deinit();
    b.setEditingMode(.vi);
    b.vi_mode = .normal;
    b.cursor = 0;
    _ = try b.invokeWidget(.vi_add_eol, "A");

    try std.testing.expectEqual(a.cursor, b.cursor);
    try std.testing.expectEqual(a.vi_mode, b.vi_mode);
    try std.testing.expectEqual(ViMode.insert, b.vi_mode);
    try std.testing.expectEqual(@as(usize, 4), b.cursor);
}

test "invokeWidget isearch widgets drive the search query" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "");
    defer editor.deinit();
    editor.reverse_search_mode = true;

    _ = try editor.invokeWidget(.isearch_insert, "g");
    _ = try editor.invokeWidget(.isearch_insert, "i");
    _ = try editor.invokeWidget(.isearch_insert, "t");
    try std.testing.expectEqualStrings("git", editor.reverse_search_query[0..editor.reverse_search_query_len]);

    _ = try editor.invokeWidget(.isearch_delete_char, "\x7f");
    try std.testing.expectEqualStrings("gi", editor.reverse_search_query[0..editor.reverse_search_query_len]);

    // An unbound key accepts the search and is then re-run as itself.
    editor.no_terminal = true;
    _ = try editor.invokeWidget(.isearch_accept_and_redispatch, "\x01");
    try std.testing.expect(!editor.reverse_search_mode);
    try std.testing.expectEqual(@as(?u8, 0x01), try editor.nextByte());
}

/// An editor wired to a capture buffer and its own keymaps, with text in place.
fn testKeyEditor(sink: *std.ArrayList(u8), maps: *keymap.KeymapSet, text: []const u8) LineEditor {
    var editor = testEditor(sink, text);
    editor.keymaps = maps;
    return editor;
}

test "keymap dispatches single-byte bindings" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "echo hi");
    defer editor.deinit();

    _ = try editor.feedKeys("\x01"); // Ctrl+A
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
    _ = try editor.feedKeys("\x05"); // Ctrl+E
    try std.testing.expectEqual(@as(usize, 7), editor.cursor);
}

test "keymap dispatches a multi-byte sequence" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    try std.testing.expect(!editor.macro_recording);
    _ = try editor.feedKeys("\x18("); // Ctrl+X (
    try std.testing.expect(editor.macro_recording);
    _ = try editor.feedKeys("\x18)"); // Ctrl+X )
    try std.testing.expect(!editor.macro_recording);
}

test "a lone Ctrl+X types nothing when its sequence never completes" {
    // Regression test. Ctrl+X used to read the second byte itself with a
    // non-blocking read and drop the prefix when it had not arrived yet; the
    // late byte was then reprocessed as ordinary input, so a slow `^X(` typed a
    // literal '(' into the line. Ctrl+X is a prefix with no exact binding, so
    // settling it must run nothing at all.
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    _ = try editor.feedKeys("\x18");
    try std.testing.expectEqual(@as(usize, 0), editor.length);
    try std.testing.expect(!editor.macro_recording);
    try std.testing.expectEqual(@as(u8, 0), editor.pending.len);
}

test "a lone Escape settles as Escape, not as a cursor-key prefix" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "abc");
    defer editor.deinit();

    // Escape cancels visual selection, which is what den-escape does in emacs.
    editor.visual_mode = true;
    _ = try editor.feedKeys("\x1b");
    try std.testing.expect(!editor.visual_mode);
    try std.testing.expectEqual(@as(u8, 0), editor.pending.len);
}

test "keymap dispatches an arrow key by its bytes" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "abc");
    defer editor.deinit();

    editor.cursor = 2;
    _ = try editor.feedKeys("\x1b[D"); // Left
    try std.testing.expectEqual(@as(usize, 1), editor.cursor);
    _ = try editor.feedKeys("\x1b[C"); // Right
    try std.testing.expectEqual(@as(usize, 2), editor.cursor);
}

test "a user binding takes effect immediately" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "echo hi");
    defer editor.deinit();

    // Rebind Ctrl+T, which defaults to transpose-chars.
    try maps.get(.emacs).bind(std.testing.allocator, "\x14", .kill_whole_line, 0);
    _ = try editor.feedKeys("\x14");
    try std.testing.expectEqual(@as(usize, 0), editor.length);
}

test "an unbound printable character self-inserts" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    // The keymaps bind no printable characters, so ordinary typing is the
    // keymap's fallback rather than a separate code path.
    _ = try editor.feedKeys("hi");
    try std.testing.expectEqualStrings("hi", editor.buffer[0..editor.length]);
}

test "an unbound control character does nothing" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "abc");
    defer editor.deinit();

    // 0x1C has no binding and no fallback: silently ignored, as before. Bind
    // `undefined-key` to get a beep instead.
    _ = try editor.feedKeys(&.{0x1C});
    try std.testing.expectEqualStrings("abc", editor.buffer[0..editor.length]);
    try std.testing.expectEqualStrings("", sink.items);
}

test "an unbound key in vi normal mode discards a pending count" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "abcdef");
    defer editor.deinit();
    editor.setEditingMode(.vi);
    editor.vi_mode = .normal;

    _ = try editor.feedKeys("3");
    try std.testing.expectEqual(@as(usize, 3), editor.numeric_arg);
    _ = try editor.feedKeys("Z"); // unbound in vicmd
    try std.testing.expectEqual(@as(usize, 0), editor.numeric_arg);
}

test "an unbound key consumes its byte instead of falling through" {
    // This is what makes `bindkey -r` honest while the built-in handling is
    // still in place: unbinding records "does nothing" rather than deleting the
    // row, so Ctrl+A stops moving the cursor instead of reverting to it.
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "echo hi");
    defer editor.deinit();

    _ = try maps.get(.emacs).unbind(std.testing.allocator, "\x01");
    editor.cursor = 4;
    const flow = try editor.keymapProbe(0x01);
    try std.testing.expectEqual(@as(?Flow, Flow.cont), flow); // consumed
    try std.testing.expectEqual(@as(usize, 4), editor.cursor); // but did nothing
}

test "an unenumerated escape sequence is handed back to the escape parser" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "abc");
    defer editor.deinit();

    // ESC [ 1 ; 2 diverges from every table entry at the "2".
    _ = try editor.feedKeys("\x1b[1;2");
    try std.testing.expect(editor.in_escape);
    try std.testing.expectEqualStrings("\x1b[1;2", editor.escape_seq.slice());
    try std.testing.expectEqual(@as(u8, 0), editor.pending.len);
}

test "typing still works with no keymaps set" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "");
    defer editor.deinit();

    // The keymap is the only dispatch there is, so a bare editor must treat
    // every key as unbound rather than dropping it.
    _ = try editor.feedKeys("ok");
    try std.testing.expectEqualStrings("ok", editor.buffer[0..editor.length]);
}

test "activeKeymapId follows the editing and search modes" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var editor = testEditor(&sink, "");
    defer editor.deinit();

    try std.testing.expectEqual(keymap.KeymapId.emacs, editor.activeKeymapId());
    editor.setEditingMode(.vi);
    try std.testing.expectEqual(keymap.KeymapId.viins, editor.activeKeymapId());
    editor.vi_mode = .normal;
    try std.testing.expectEqual(keymap.KeymapId.vicmd, editor.activeKeymapId());
    editor.vi_mode = .replace;
    try std.testing.expectEqual(keymap.KeymapId.vireplace, editor.activeKeymapId());
    // Incremental search wins over the editing mode.
    editor.reverse_search_mode = true;
    try std.testing.expectEqual(keymap.KeymapId.isearch, editor.activeKeymapId());
}

test "a string binding pushes its text into the input" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    // bindkey -s '^X^Z' 'fg\n'
    const body = try std.testing.allocator.dupe(u8, "fg\n");
    const index = try maps.addString(std.testing.allocator, body);
    try maps.get(.emacs).bind(std.testing.allocator, "\x18\x1a", .push_input, index);

    // The text is queued rather than typed directly, so the read loop
    // dispatches it exactly as if the user had hit those keys.
    const flow = try editor.invokeBinding(.{ .widget = .push_input, .index = index }, "\x18\x1a");
    try std.testing.expectEqual(Flow.cont, flow);
    try std.testing.expectEqual(@as(usize, 3), editor.input_queue_len);
    try std.testing.expectEqual(@as(?u8, 'f'), try editor.nextByte());
    try std.testing.expectEqual(@as(?u8, 'g'), try editor.nextByte());
    try std.testing.expectEqual(@as(?u8, '\n'), try editor.nextByte());
}

test "a string binding's text is dispatched as real keys" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "echo hi");
    defer editor.deinit();

    // Bind Ctrl+T to a macro that is itself Ctrl+A, and check the cursor moves:
    // the pushed byte has to go back through key dispatch, not into the buffer.
    const body = try std.testing.allocator.dupe(u8, "\x01");
    const index = try maps.addString(std.testing.allocator, body);
    try maps.get(.emacs).bind(std.testing.allocator, "\x14", .push_input, index);

    try std.testing.expectEqual(@as(usize, 7), editor.cursor);
    _ = try editor.feedKeys("\x14");
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
}

test "a string binding with a missing string does nothing" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    try maps.get(.emacs).bind(std.testing.allocator, "\x18\x1a", .push_input, 7);
    _ = try editor.feedKeys("\x18\x1a");
    try std.testing.expectEqual(@as(usize, 0), editor.input_queue_len);
    try std.testing.expectEqual(@as(usize, 0), editor.length);
}

test "a macro records and replays real editing commands" {
    // Regression test: recordKey had no caller, so nothing was ever stored, and
    // playMacro only re-inserted printable bytes -- a macro could reproduce
    // typing but no movement or deletion.
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    // Record: Ctrl+X ( , then "ab", then Ctrl+A (move home), then Ctrl+X )
    _ = try editor.feedKeys("\x18(");
    try std.testing.expect(editor.macro_recording);
    try editor.insertChar('a');
    try editor.insertChar('b');
    _ = try editor.feedKeys("ab\x01\x18)");
    try std.testing.expect(!editor.macro_recording);

    // "ab" fell through the keymap (printables are not bound), so only the
    // dispatched keys were recorded -- but Ctrl+A was, and the trigger was not.
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, editor.macro_stored[0..editor.macro_stored_len], 0x18));
    try std.testing.expect(std.mem.indexOfScalar(u8, editor.macro_stored[0..editor.macro_stored_len], 0x01) != null);

    // Replaying queues the recorded bytes for the read loop.
    editor.cursor = editor.length;
    _ = try editor.invokeWidget(.call_last_kbd_macro, "\x18e");
    try std.testing.expect(editor.input_queue_len > 0);

    // Draining them re-runs Ctrl+A, which moves the cursor home.
    while (try editor.nextByte()) |b| {
        _ = try editor.keymapProbe(b);
    }
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
}

test "stopping a macro does not record its own trigger" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    _ = try editor.feedKeys("\x18(");
    _ = try editor.feedKeys("\x01\x18)");
    // Exactly the one key between the start and stop sequences.
    try std.testing.expectEqual(@as(usize, 1), editor.macro_stored_len);
    try std.testing.expectEqual(@as(u8, 0x01), editor.macro_stored[0]);
}

test "vi counts repeat a movement" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "abcdefgh");
    defer editor.deinit();
    editor.setEditingMode(.vi);
    editor.vi_mode = .normal;
    editor.cursor = 8;

    _ = try editor.feedKeys("3h");
    try std.testing.expectEqual(@as(usize, 5), editor.cursor);
    // The count is consumed, so the next h moves one.
    _ = try editor.feedKeys("h");
    try std.testing.expectEqual(@as(usize, 4), editor.cursor);
}

test "vi counts accumulate across digits" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "0123456789abcdef");
    defer editor.deinit();
    editor.setEditingMode(.vi);
    editor.vi_mode = .normal;
    editor.cursor = 16;

    // `0` is a count digit once one is being typed, so this is 12.
    _ = try editor.feedKeys("12h");
    try std.testing.expectEqual(@as(usize, 4), editor.cursor);
}

test "vi 0 with no count pending goes to the start of the line" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "abcdef");
    defer editor.deinit();
    editor.setEditingMode(.vi);
    editor.vi_mode = .normal;
    editor.cursor = 4;

    _ = try editor.feedKeys("0");
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
}

test "vi caret moves to the first non-blank" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "  indented");
    defer editor.deinit();
    editor.setEditingMode(.vi);
    editor.vi_mode = .normal;
    editor.cursor = 8;

    // A literal caret, not Ctrl+^ -- the table used to bind 0x1E by mistake.
    _ = try editor.feedKeys("^");
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
}

test "a count does nothing in emacs mode" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "abcdef");
    defer editor.deinit();
    editor.cursor = 4;

    try std.testing.expectEqual(@as(usize, 1), editor.takeCount());
    _ = try editor.invokeWidget(.backward_char, "\x02");
    try std.testing.expectEqual(@as(usize, 3), editor.cursor);
}

// ---------------------------------------------------------------------------
// Scripted sessions: readLine driven byte by byte, as a terminal would.
// ---------------------------------------------------------------------------

const PASTE_START = "\x1b[200~";
const PASTE_END = "\x1b[201~";
const ONE_LINER = "cd /tmp && for u in HELLO CHRIS PAWEL GLENN; do printf '%s@hq.training  ' \"$(echo $u | tr A-Z a-z)\"; echo MAIL_PASSWORD_$u 2>/dev/null | tail -1; done";

const Session = struct {
    editor: LineEditor,
    screen: std.ArrayList(u8) = .empty,
    history: [1000]?[]const u8 = @splat(null),
    history_count: usize = 0,

    fn init(self: *Session, script: []const u8) void {
        self.* = .{ .editor = LineEditor.init(std.testing.allocator, "$ ") };
        self.editor.terminal.script = script;
        self.editor.output = &self.screen;
        self.editor.setHistory(&self.history, &self.history_count);
    }

    fn deinit(self: *Session) void {
        self.editor.deinit();
        self.screen.deinit(std.testing.allocator);
    }

    fn remember(self: *Session, entry: []const u8) void {
        self.history[self.history_count] = entry;
        self.history_count += 1;
    }

    /// Run readLine and return what it submitted (caller frees).
    fn submit(self: *Session) ![]u8 {
        return (try self.editor.readLine()) orelse error.UnexpectedEof;
    }
};

test "bracketed paste inserts the text exactly and does not submit it" {
    var s: Session = undefined;
    s.init(PASTE_START ++ ONE_LINER ++ PASTE_END ++ "\r");
    defer s.deinit();
    const line = try s.submit();
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings(ONE_LINER, line);
    try std.testing.expect(s.editor.pasted);
    // What was drawn is the text itself, not a copy with `$u` doubled.
    try std.testing.expect(std.mem.indexOf(u8, s.screen.items, "$uMAIL") == null);
}

test "interactive editing moves and deletes whole graphemes" {
    var s: Session = undefined;
    s.init(PASTE_START ++ "a👩‍💻e\u{301}🇨🇦🇺🇸z" ++ PASTE_END ++
        "\x1b[D\x1b[D\x1b[D\x1b[3~\x7f\x1b[D\x1b[C!\r");
    defer s.deinit();
    const line = try s.submit();
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings("a👩‍💻!🇺🇸z", line);
}

test "a wide grapheme wraps before the last available cell" {
    var s: Session = undefined;
    s.init("");
    defer s.deinit();
    s.editor.appendLiteral("abc界");
    s.editor.cursor = 3;
    const layout = s.editor.inputLayout(4, .{ .row = 0, .col = 0 });
    try std.testing.expectEqual(LineEditor.CellPosition{ .row = 1, .col = 0 }, layout.cursor);
    try std.testing.expectEqual(LineEditor.CellPosition{ .row = 1, .col = 2 }, layout.end);
}

test "a paste without Enter runs nothing" {
    var s: Session = undefined;
    s.init(PASTE_START ++ "echo hi\n" ++ PASTE_END);
    defer s.deinit();
    try std.testing.expectError(error.EndOfStream, s.editor.readLine());
}

test "a multi-line paste becomes one multi-line command, submitted by Enter" {
    var s: Session = undefined;
    s.init(PASTE_START ++ "for i in 1 2\r\ndo\n  echo $i\ndone\n" ++ PASTE_END ++ "\r");
    defer s.deinit();
    const line = try s.submit();
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings("for i in 1 2\ndo\n  echo $i\ndone", line);
}

test "shell integration reports readiness after bracketed paste is active" {
    var s: Session = undefined;
    s.init("false\r");
    defer s.deinit();
    s.editor.shell_integration = true;
    const line = try s.submit();
    defer std.testing.allocator.free(line);
    s.editor.markCommandStart();
    s.editor.markCommandEnd(1);

    var after: usize = 0;
    for ([_][]const u8{ "\x1b]7;file://", "\x1b]133;A\x1b\\", "\x1b[?2004h", "\x1b]133;B\x1b\\", "\x1b[?2004l", "\x1b]133;C\x1b\\", "\x1b]133;D;1\x1b\\" }) |marker| {
        const index = std.mem.indexOfPos(u8, s.screen.items, after, marker) orelse return error.MissingMarker;
        after = index + marker.len;
    }
}

test "a cooperating terminal redraws the continuation from its own prompt position" {
    var s: Session = undefined;
    s.init("echo one &&\recho two\x1b[D\r");
    defer s.deinit();
    s.editor.terminal_prompt_anchor = true;
    s.editor.syntax_highlighting = false;
    const line = try s.submit();
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings("echo one &&\necho two", line);

    var after: usize = 0;
    for ([_][]const u8{
        "\x1b]6973;S\x1b\\$ ",
        "\x1b]6973;S\x1b\\> ",
        "\x1b]6973;R\x1b\\> echo two",
    }) |marker| {
        const index = std.mem.indexOfPos(u8, s.screen.items, after, marker) orelse return error.MissingMarker;
        after = index + marker.len;
    }
}

test "shell integration escapes directory bytes before emitting the OSC 7 marker" {
    var s: Session = undefined;
    s.init("");
    defer s.deinit();
    const path = if (builtin.os.tag == .windows) "C:\\a b\\%#é" else "/a b/%#é/\x07\\";
    const uri = if (builtin.os.tag == .windows) "file:///C:/a%20b/%25%23%C3%A9" else "file:///a%20b/%25%23%C3%A9/%07%5C";
    try std.testing.expect(s.editor.writeWorkingDirectory(path));
    try std.testing.expectEqualStrings("\x1b]7;" ++ uri ++ "\x1b\\", s.screen.items);
}

test "shell integration keeps unchanged command directories quiet" {
    var s: Session = undefined;
    s.init("");
    defer s.deinit();
    s.editor.shell_integration = true;
    s.editor.reportWorkingDirectory(true);
    const first_marker_length = s.screen.items.len;
    try std.testing.expect(first_marker_length > 0);
    s.editor.reportWorkingDirectory(false);
    try std.testing.expectEqual(first_marker_length, s.screen.items.len);
    s.editor.reportWorkingDirectory(true);
    try std.testing.expectEqual(2 * first_marker_length, s.screen.items.len);
}

test "pasting in the middle keeps the text after the cursor" {
    var s: Session = undefined;
    s.init("echo  end" ++ "\x1b[D\x1b[D\x1b[D\x1b[D" ++ PASTE_START ++ "middle" ++ PASTE_END ++ "\r");
    defer s.deinit();
    const line = try s.submit();
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings("echo middle end", line);
}

test "a pasted escape sequence or tab is not a key" {
    var s: Session = undefined;
    // ESC O C is Right arrow in application cursor mode.
    s.init(PASTE_START ++ "echo a\tb\x1bOC" ++ PASTE_END ++ "\r");
    defer s.deinit();
    const line = try s.submit();
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings("echo a bOC", line);
}

test "ghost text is never accepted into a burst of input" {
    // A terminal without bracketed paste delivers the paste as fast keys. A
    // stray Right arrow in that stream used to accept the history entry's
    // remainder mid-word: `do` + accepted `ne` + typed `ne` = `donene`.
    var s: Session = undefined;
    s.init(ONE_LINER[0 .. ONE_LINER.len - 2] ++ "\x1b[C" ++ ONE_LINER[ONE_LINER.len - 2 ..] ++ "\r");
    defer s.deinit();
    s.remember(ONE_LINER);
    const line = try s.submit();
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings(ONE_LINER, line);
}

test "after a pause the suggestion is shown and Right accepts it" {
    var s: Session = undefined;
    s.init("echo he" ++ [_]u8{Terminal.script_idle} ++ "\x1b[C\r");
    defer s.deinit();
    s.remember("echo hello world");
    const line = try s.submit();
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings("echo hello world", line);
}

test "terminal replies and unknown escape sequences are not typed" {
    var s: Session = undefined;
    s.init("echo ok" ++ "\x1b]11;rgb:1e1e/1e1e/1e1e\x07" ++ "\x1b[?1;2c" ++ "\x1b]0;title\x1b\\" ++ "\r");
    defer s.deinit();
    const line = try s.submit();
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings("echo ok", line);
}

test "Enter on an open loop continues on a PS2 line" {
    var s: Session = undefined;
    s.init("for i in a b; do\recho $i\rdone\r");
    defer s.deinit();
    const line = try s.submit();
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings("for i in a b; do\necho $i\ndone", line);
}

test "isIncomplete follows the shell grammar" {
    try std.testing.expect(LineEditor.isIncomplete("for i in 1 2; do"));
    try std.testing.expect(LineEditor.isIncomplete("cd /tmp &&"));
    try std.testing.expect(LineEditor.isIncomplete("if true; then echo y"));
    try std.testing.expect(LineEditor.isIncomplete("case $x in"));
    try std.testing.expect(!LineEditor.isIncomplete("for i in 1 2; do echo $i; done"));
    try std.testing.expect(!LineEditor.isIncomplete("echo done"));
    try std.testing.expect(!LineEditor.isIncomplete("echo a; done"));
}

/// A vi normal-mode editor with text already in it, cursor at the start.
fn viEditor(sink: *std.ArrayList(u8), maps: *keymap.KeymapSet, text: []const u8) LineEditor {
    var editor = testKeyEditor(sink, maps, text);
    editor.setEditingMode(.vi);
    editor.vi_mode = .normal;
    editor.cursor = 0;
    return editor;
}

test "vi dw deletes to the start of the next word" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta gamma");
    defer editor.deinit();

    _ = try editor.feedKeys("dw");
    try std.testing.expectEqualStrings("beta gamma", editor.buffer[0..editor.length]);
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
}

test "vi de deletes through the end of the word" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta");
    defer editor.deinit();

    // `e` is inclusive, so the last character of the word goes too.
    _ = try editor.feedKeys("de");
    try std.testing.expectEqualStrings(" beta", editor.buffer[0..editor.length]);
}

test "vi d$ deletes to the end of the line" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "keep this away");
    defer editor.deinit();

    editor.cursor = 5;
    _ = try editor.feedKeys("d$");
    try std.testing.expectEqualStrings("keep ", editor.buffer[0..editor.length]);
}

test "vi d0 deletes back to the start of the line" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "drop this keep");
    defer editor.deinit();

    editor.cursor = 10;
    _ = try editor.feedKeys("d0");
    try std.testing.expectEqualStrings("keep", editor.buffer[0..editor.length]);
}

test "vi db deletes back a word" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta gamma");
    defer editor.deinit();

    editor.cursor = 11; // start of "gamma"
    _ = try editor.feedKeys("db");
    try std.testing.expectEqualStrings("alpha gamma", editor.buffer[0..editor.length]);
}

test "vi dd and cc act on the whole line" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);

    var d = viEditor(&sink, &maps, "throw it all away");
    defer d.deinit();
    _ = try d.feedKeys("dd");
    try std.testing.expectEqual(@as(usize, 0), d.length);
    try std.testing.expectEqual(ViMode.normal, d.vi_mode);

    var c = viEditor(&sink, &maps, "throw it all away");
    defer c.deinit();
    _ = try c.feedKeys("cc");
    try std.testing.expectEqual(@as(usize, 0), c.length);
    // `c` leaves you inserting.
    try std.testing.expectEqual(ViMode.insert, c.vi_mode);
}

test "vi cw deletes the word and starts inserting" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta");
    defer editor.deinit();

    // `cw` acts as `ce`: the word goes, the space after it stays.
    _ = try editor.feedKeys("cw");
    try std.testing.expectEqualStrings(" beta", editor.buffer[0..editor.length]);
    try std.testing.expectEqual(ViMode.insert, editor.vi_mode);
}

test "vi a count applies to the operator's motion" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);

    // `d2w` and `2dw` both delete two words.
    var a = viEditor(&sink, &maps, "one two three");
    defer a.deinit();
    _ = try a.feedKeys("d2w");
    try std.testing.expectEqualStrings("three", a.buffer[0..a.length]);

    var b = viEditor(&sink, &maps, "one two three");
    defer b.deinit();
    _ = try b.feedKeys("2dw");
    try std.testing.expectEqualStrings("three", b.buffer[0..b.length]);
}

test "vi yank copies without deleting" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta");
    defer editor.deinit();

    _ = try editor.feedKeys("yw");
    try std.testing.expectEqualStrings("alpha beta", editor.buffer[0..editor.length]);
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);

    // The yanked text is on the kill ring, so it pastes back.
    _ = try editor.invokeWidget(.yank, "\x19");
    try std.testing.expectEqualStrings("alpha alpha beta", editor.buffer[0..editor.length]);
}

test "vi an operator followed by a non-motion is abandoned" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "leave me alone");
    defer editor.deinit();

    // `u` is undo, not a motion: vi drops the operator and nothing is deleted.
    _ = try editor.feedKeys("du");
    try std.testing.expectEqualStrings("leave me alone", editor.buffer[0..editor.length]);
    try std.testing.expectEqual(@as(?u8, null), editor.vi_pending_op);
}

test "vi $ lands on the last character, not past it" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "abcd");
    defer editor.deinit();

    _ = try editor.feedKeys("$");
    try std.testing.expectEqual(@as(usize, 3), editor.cursor);
    // So `x` there deletes a character rather than doing nothing.
    _ = try editor.feedKeys("x");
    try std.testing.expectEqualStrings("abc", editor.buffer[0..editor.length]);
}

test "vi a bare operator waits rather than acting" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "untouched");
    defer editor.deinit();

    _ = try editor.feedKeys("d");
    try std.testing.expectEqualStrings("untouched", editor.buffer[0..editor.length]);
    try std.testing.expectEqual(@as(?u8, 'd'), editor.vi_pending_op);
}

test "vi p pastes what an operator took" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta");
    defer editor.deinit();

    _ = try editor.feedKeys("dw");
    try std.testing.expectEqualStrings("beta", editor.buffer[0..editor.length]);
    _ = try editor.feedKeys("p");
    try std.testing.expectEqualStrings("alpha beta", editor.buffer[0..editor.length]);
}

test "vi w lands on the next word, not the end of this one" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta gamma");
    defer editor.deinit();

    // Regression: `w` used to stop on the separator, which is `e`'s job, and
    // left `dw` deleting the word without the space after it.
    _ = try editor.feedKeys("w");
    try std.testing.expectEqual(@as(usize, 6), editor.cursor);
    _ = try editor.feedKeys("w");
    try std.testing.expectEqual(@as(usize, 11), editor.cursor);
}

test "vi f moves to the character" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha, beta, gamma");
    defer editor.deinit();

    _ = try editor.feedKeys("f,");
    try std.testing.expectEqual(@as(usize, 5), editor.cursor);
    // `t` stops one short of it.
    _ = try editor.feedKeys("t,");
    try std.testing.expectEqual(@as(usize, 10), editor.cursor);
}

test "vi df deletes through the character" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha, beta");
    defer editor.deinit();

    _ = try editor.feedKeys("df,");
    try std.testing.expectEqualStrings(" beta", editor.buffer[0..editor.length]);
}

test "vi dt stops before the character" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha, beta");
    defer editor.deinit();

    _ = try editor.feedKeys("dt,");
    try std.testing.expectEqualStrings(", beta", editor.buffer[0..editor.length]);
}

test "vi F and T search backwards" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha, beta");
    defer editor.deinit();

    editor.cursor = 10;
    _ = try editor.feedKeys("F,");
    try std.testing.expectEqual(@as(usize, 5), editor.cursor);

    editor.cursor = 10;
    _ = try editor.feedKeys("T,");
    try std.testing.expectEqual(@as(usize, 6), editor.cursor);
}

test "vi dF deletes back to the character, keeping the one under the cursor" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha, beta");
    defer editor.deinit();

    editor.cursor = 7; // the 'b' of beta
    _ = try editor.feedKeys("dF,");
    try std.testing.expectEqualStrings("alphabeta", editor.buffer[0..editor.length]);
}

test "vi a search for a character that is absent does nothing" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta");
    defer editor.deinit();

    _ = try editor.feedKeys("dfZ");
    try std.testing.expectEqualStrings("alpha beta", editor.buffer[0..editor.length]);
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
    // The operator is dropped rather than left armed.
    try std.testing.expectEqual(@as(?u8, null), editor.vi_pending_op);
}

test "vi semicolon repeats a search and comma reverses it" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "a,b,c,d");
    defer editor.deinit();

    _ = try editor.feedKeys("f,");
    try std.testing.expectEqual(@as(usize, 1), editor.cursor);
    _ = try editor.feedKeys(";");
    try std.testing.expectEqual(@as(usize, 3), editor.cursor);
    _ = try editor.feedKeys(";");
    try std.testing.expectEqual(@as(usize, 5), editor.cursor);
    // `,` goes the other way, and does not replace what `;` repeats.
    _ = try editor.feedKeys(",");
    try std.testing.expectEqual(@as(usize, 3), editor.cursor);
    _ = try editor.feedKeys(";");
    try std.testing.expectEqual(@as(usize, 5), editor.cursor);
}

test "vi a find target is never read as a key binding" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "find the x here");
    defer editor.deinit();

    // `d` and `x` are both bound in vicmd; as a search target they are data.
    _ = try editor.feedKeys("fx");
    try std.testing.expectEqual(@as(usize, 9), editor.cursor);
    try std.testing.expectEqualStrings("find the x here", editor.buffer[0..editor.length]);
}

test "vi diw deletes the word under the cursor" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta gamma");
    defer editor.deinit();

    editor.cursor = 8; // inside "beta"
    _ = try editor.feedKeys("diw");
    try std.testing.expectEqualStrings("alpha  gamma", editor.buffer[0..editor.length]);
}

test "vi daw takes the word and the space after it" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta gamma");
    defer editor.deinit();

    editor.cursor = 8;
    _ = try editor.feedKeys("daw");
    try std.testing.expectEqualStrings("alpha gamma", editor.buffer[0..editor.length]);
}

test "vi daw on the last word takes the space before it" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta");
    defer editor.deinit();

    editor.cursor = 7;
    _ = try editor.feedKeys("daw");
    try std.testing.expectEqualStrings("alpha", editor.buffer[0..editor.length]);
}

test "vi ci quote replaces what is inside the quotes" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "echo \"old text\" done");
    defer editor.deinit();

    editor.cursor = 9; // inside the quotes
    _ = try editor.feedKeys("ci\"");
    try std.testing.expectEqualStrings("echo \"\" done", editor.buffer[0..editor.length]);
    try std.testing.expectEqual(ViMode.insert, editor.vi_mode);
}

test "vi da quote takes the quotes too" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "echo \"gone\" stays");
    defer editor.deinit();

    editor.cursor = 7;
    _ = try editor.feedKeys("da\"");
    try std.testing.expectEqualStrings("echo  stays", editor.buffer[0..editor.length]);
}

test "vi di paren works from inside nested brackets" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "f(a, g(b), c)");
    defer editor.deinit();

    editor.cursor = 7; // the 'b', inside the inner pair
    _ = try editor.feedKeys("di(");
    try std.testing.expectEqualStrings("f(a, g(), c)", editor.buffer[0..editor.length]);
}

test "vi da bracket takes the brackets" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "keep [drop this] keep");
    defer editor.deinit();

    editor.cursor = 8;
    _ = try editor.feedKeys("da[");
    try std.testing.expectEqualStrings("keep  keep", editor.buffer[0..editor.length]);
}

test "vi yi quote copies without deleting" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "x \"copy me\" y");
    defer editor.deinit();

    editor.cursor = 5;
    _ = try editor.feedKeys("yi\"");
    try std.testing.expectEqualStrings("x \"copy me\" y", editor.buffer[0..editor.length]);

    // The inside of the quotes is on the kill ring.
    editor.cursor = editor.length;
    _ = try editor.invokeWidget(.yank, "\x19");
    try std.testing.expectEqualStrings("x \"copy me\" ycopy me", editor.buffer[0..editor.length]);
}

test "vi a text object with no pair does nothing" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "no brackets here");
    defer editor.deinit();

    _ = try editor.feedKeys("di(");
    try std.testing.expectEqualStrings("no brackets here", editor.buffer[0..editor.length]);
    try std.testing.expectEqual(@as(?u8, null), editor.vi_pending_op);
}

test "vi i still enters insert mode with no operator pending" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "text");
    defer editor.deinit();

    // `i` is only a text-object scope while an operator waits; on its own it is
    // still the way into insert mode.
    _ = try editor.feedKeys("i");
    try std.testing.expectEqual(ViMode.insert, editor.vi_mode);
    try std.testing.expectEqual(@as(?u8, null), editor.vi_textobj_pending);
}

test "vi marks record a position and go back to it" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta gamma");
    defer editor.deinit();

    editor.cursor = 6;
    _ = try editor.feedKeys("ma");
    _ = try editor.feedKeys("$");
    try std.testing.expectEqual(@as(usize, 15), editor.cursor);
    _ = try editor.feedKeys("`a");
    try std.testing.expectEqual(@as(usize, 6), editor.cursor);
    // `'` is the same jump here, there being only one line.
    _ = try editor.feedKeys("$");
    _ = try editor.feedKeys("'a");
    try std.testing.expectEqual(@as(usize, 6), editor.cursor);
}

test "vi an operator reaches to a mark" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta gamma");
    defer editor.deinit();

    editor.cursor = 6;
    _ = try editor.feedKeys("ma");
    editor.cursor = 11;
    _ = try editor.feedKeys("d`a");
    try std.testing.expectEqualStrings("alpha gamma", editor.buffer[0..editor.length]);
}

test "vi a mark that was never set does nothing" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "untouched");
    defer editor.deinit();

    editor.cursor = 4;
    _ = try editor.feedKeys("d`z");
    try std.testing.expectEqualStrings("untouched", editor.buffer[0..editor.length]);
    try std.testing.expectEqual(@as(usize, 4), editor.cursor);
    try std.testing.expectEqual(@as(?u8, null), editor.vi_pending_op);
}

test "vi a mark name is never read as a key binding" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "alpha beta");
    defer editor.deinit();

    // `x` is bound to delete-char; as a mark name it is data.
    editor.cursor = 4;
    _ = try editor.feedKeys("mx");
    try std.testing.expectEqualStrings("alpha beta", editor.buffer[0..editor.length]);
    try std.testing.expectEqual(@as(?usize, 4), editor.vi_marks['x' - 'a']);
}

test "vi dot repeats a deletion" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "one two three four");
    defer editor.deinit();

    _ = try editor.feedKeys("dw");
    try std.testing.expectEqualStrings("two three four", editor.buffer[0..editor.length]);
    _ = try editor.feedKeys(".");
    try std.testing.expectEqualStrings("three four", editor.buffer[0..editor.length]);
    _ = try editor.feedKeys(".");
    try std.testing.expectEqualStrings("four", editor.buffer[0..editor.length]);
}

test "vi dot repeats with the original count" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "abcdefghij");
    defer editor.deinit();

    _ = try editor.feedKeys("3x");
    try std.testing.expectEqualStrings("defghij", editor.buffer[0..editor.length]);
    // Replaying the keys carries the count, so this takes three more.
    _ = try editor.feedKeys(".");
    try std.testing.expectEqualStrings("ghij", editor.buffer[0..editor.length]);
}

test "vi dot repeats a change including the inserted text" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "aaa bbb ccc");
    defer editor.deinit();

    // cw, type the replacement, Escape back to normal.
    _ = try editor.feedKeys("cwXX\x1b");
    try std.testing.expectEqualStrings("XX bbb ccc", editor.buffer[0..editor.length]);

    // Move to the next word and do the same again.
    _ = try editor.feedKeys("w");
    _ = try editor.feedKeys(".");
    try std.testing.expectEqualStrings("XX XX ccc", editor.buffer[0..editor.length]);
}

test "vi a motion is not something dot repeats" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "one two three");
    defer editor.deinit();

    _ = try editor.feedKeys("dw");
    try std.testing.expectEqualStrings("two three", editor.buffer[0..editor.length]);
    // Moving around leaves the last change alone, so `.` still deletes a word.
    _ = try editor.feedKeys("l");
    _ = try editor.feedKeys("h");
    _ = try editor.feedKeys(".");
    try std.testing.expectEqualStrings("three", editor.buffer[0..editor.length]);
}

test "vi dot with nothing recorded does nothing" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "unchanged");
    defer editor.deinit();

    _ = try editor.feedKeys(".");
    try std.testing.expectEqualStrings("unchanged", editor.buffer[0..editor.length]);
}

test "vi dot repeats a text object change" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "aa bb cc");
    defer editor.deinit();

    editor.cursor = 3; // inside "bb"
    _ = try editor.feedKeys("diw");
    try std.testing.expectEqualStrings("aa  cc", editor.buffer[0..editor.length]);

    editor.cursor = 4; // inside "cc"
    _ = try editor.feedKeys(".");
    try std.testing.expectEqualStrings("aa  ", editor.buffer[0..editor.length]);
}

test "redo steps forward through what undo stepped back over" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    try editor.insertChar('a');
    try editor.insertChar('b');
    try editor.insertChar('c');
    try std.testing.expectEqualStrings("abc", editor.buffer[0..editor.length]);

    _ = try editor.invokeWidget(.undo, "\x1f");
    try std.testing.expectEqualStrings("ab", editor.buffer[0..editor.length]);
    _ = try editor.invokeWidget(.undo, "\x1f");
    try std.testing.expectEqualStrings("a", editor.buffer[0..editor.length]);

    _ = try editor.invokeWidget(.redo, "\x12");
    try std.testing.expectEqualStrings("ab", editor.buffer[0..editor.length]);
    _ = try editor.invokeWidget(.redo, "\x12");
    try std.testing.expectEqualStrings("abc", editor.buffer[0..editor.length]);
}

test "redo at the newest state beeps and changes nothing" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    try editor.insertChar('x');
    sink.clearRetainingCapacity();
    _ = try editor.invokeWidget(.redo, "\x12");
    try std.testing.expectEqualStrings("x", editor.buffer[0..editor.length]);
    try std.testing.expectEqualStrings("\x07", sink.items);
}

test "a new edit after undo drops what redo would have replayed" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    try editor.insertChar('a');
    try editor.insertChar('b');
    _ = try editor.invokeWidget(.undo, "\x1f");
    try std.testing.expectEqualStrings("a", editor.buffer[0..editor.length]);

    // Editing from here replaces the future, as it does in any editor.
    try editor.insertChar('z');
    try std.testing.expectEqualStrings("az", editor.buffer[0..editor.length]);
    sink.clearRetainingCapacity();
    _ = try editor.invokeWidget(.redo, "\x12");
    try std.testing.expectEqualStrings("az", editor.buffer[0..editor.length]);
    try std.testing.expectEqualStrings("\x07", sink.items);
}

test "yank-pop replaces the yank with the entry before it" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    editor.pushToKillRing("first");
    editor.pushToKillRing("second");
    editor.pushToKillRing("third");

    _ = try editor.invokeWidget(.yank, "\x19");
    try std.testing.expectEqualStrings("third", editor.buffer[0..editor.length]);

    _ = try editor.invokeWidget(.yank_pop, "\x1by");
    try std.testing.expectEqualStrings("second", editor.buffer[0..editor.length]);

    _ = try editor.invokeWidget(.yank_pop, "\x1by");
    try std.testing.expectEqualStrings("first", editor.buffer[0..editor.length]);

    // It wraps round to the newest again.
    _ = try editor.invokeWidget(.yank_pop, "\x1by");
    try std.testing.expectEqualStrings("third", editor.buffer[0..editor.length]);
}

test "yank-pop keeps the text around it" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "[]");
    defer editor.deinit();

    editor.pushToKillRing("one");
    editor.pushToKillRing("two");
    editor.cursor = 1;

    _ = try editor.invokeWidget(.yank, "\x19");
    try std.testing.expectEqualStrings("[two]", editor.buffer[0..editor.length]);
    _ = try editor.invokeWidget(.yank_pop, "\x1by");
    try std.testing.expectEqualStrings("[one]", editor.buffer[0..editor.length]);
    try std.testing.expectEqual(@as(usize, 4), editor.cursor);
}

test "yank-pop without a yank first beeps" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "text");
    defer editor.deinit();

    editor.pushToKillRing("a");
    editor.pushToKillRing("b");
    sink.clearRetainingCapacity();
    _ = try editor.invokeWidget(.yank_pop, "\x1by");
    try std.testing.expectEqualStrings("text", editor.buffer[0..editor.length]);
    try std.testing.expectEqualStrings("\x07", sink.items);
}

test "anything between a yank and yank-pop ends the run" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    editor.pushToKillRing("one");
    editor.pushToKillRing("two");
    _ = try editor.invokeWidget(.yank, "\x19");
    _ = try editor.invokeWidget(.backward_char, "\x02");

    sink.clearRetainingCapacity();
    _ = try editor.invokeWidget(.yank_pop, "\x1by");
    try std.testing.expectEqualStrings("two", editor.buffer[0..editor.length]);
    try std.testing.expectEqualStrings("\x07", sink.items);
}

test "the kill ring keeps rotating past its size" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    // Regression: the write slot was `count % 16`, and count stops at 16, so
    // every kill past the sixteenth overwrote slot 0 and the older entries
    // became unreachable.
    var n: u8 = 0;
    while (n < 20) : (n += 1) {
        const text = [_]u8{ 'k', '0' + (n % 10) };
        editor.pushToKillRing(&text);
    }

    _ = try editor.invokeWidget(.yank, "\x19");
    try std.testing.expectEqualStrings("k9", editor.buffer[0..editor.length]);
    // Walking back reaches the entry before it, not the same slot again.
    _ = try editor.invokeWidget(.yank_pop, "\x1by");
    try std.testing.expectEqualStrings("k8", editor.buffer[0..editor.length]);
    _ = try editor.invokeWidget(.yank_pop, "\x1by");
    try std.testing.expectEqualStrings("k7", editor.buffer[0..editor.length]);
}

test "emacs binds M-y to yank-pop and vicmd binds Ctrl+R to redo" {
    var set = keymap.KeymapSet.init();
    defer set.deinit(std.testing.allocator);

    switch (set.getConst(.emacs).lookup("\x1by")) {
        .exact, .exact_prefix => |b| try std.testing.expectEqual(keymap.Widget.yank_pop, b.widget),
        else => return error.TestUnexpectedResult,
    }
    switch (set.getConst(.vicmd).lookup("\x12")) {
        .exact, .exact_prefix => |b| try std.testing.expectEqual(keymap.Widget.redo, b.widget),
        else => return error.TestUnexpectedResult,
    }
}

test "M-digit gives a command a numeric argument" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "one two three four five");
    defer editor.deinit();

    editor.cursor = 0;
    // M-3 then forward-word moves three words: "one| two| three| four".
    _ = try editor.feedKeys("\x1b3");
    try std.testing.expectEqual(@as(usize, 3), editor.numeric_arg);
    _ = try editor.feedKeys("\x1bf");
    try std.testing.expectEqual(@as(usize, 14), editor.cursor);

    // One word at a time from there, confirming the count was spent.
    _ = try editor.feedKeys("\x1bf");
    try std.testing.expectEqual(@as(usize, 19), editor.cursor);
}

test "a multi-digit argument accumulates" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    _ = try editor.feedKeys("\x1b1\x1b2");
    try std.testing.expectEqual(@as(usize, 12), editor.numeric_arg);
}

test "self-insert repeats with the argument" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    _ = try editor.feedKeys("\x1b5");
    _ = try editor.feedKeys("-");
    try std.testing.expectEqualStrings("-----", editor.buffer[0..editor.length]);
}

test "universal-argument is four, and four times again when repeated" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    _ = try editor.invokeWidget(.universal_argument, "");
    try std.testing.expectEqual(@as(usize, 4), editor.numeric_arg);
    _ = try editor.invokeWidget(.universal_argument, "");
    try std.testing.expectEqual(@as(usize, 16), editor.numeric_arg);

    _ = try editor.invokeWidget(.self_insert, "z");
    try std.testing.expectEqual(@as(usize, 16), editor.length);
}

test "digits after universal-argument give the argument outright" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    _ = try editor.invokeWidget(.universal_argument, "");
    try std.testing.expectEqual(@as(usize, 4), editor.numeric_arg);
    // 3, not 43: the digits replace the 4 rather than extending it.
    _ = try editor.invokeWidget(.digit_argument, "3");
    try std.testing.expectEqual(@as(usize, 3), editor.numeric_arg);
}

test "the argument applies to kills and history too" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "aa bb cc dd");
    defer editor.deinit();

    editor.cursor = editor.length;
    _ = try editor.feedKeys("\x1b2");
    _ = try editor.feedKeys("\x17"); // Ctrl+W twice over
    try std.testing.expectEqualStrings("aa bb ", editor.buffer[0..editor.length]);
}

test "an argument does not leak into the next command" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "abcdefgh");
    defer editor.deinit();

    editor.cursor = 0;
    _ = try editor.feedKeys("\x1b3");
    _ = try editor.feedKeys("\x06"); // Ctrl+F three times
    try std.testing.expectEqual(@as(usize, 3), editor.cursor);
    try std.testing.expectEqual(@as(usize, 0), editor.numeric_arg);

    // The next movement is a single step, not another three.
    _ = try editor.feedKeys("\x06");
    try std.testing.expectEqual(@as(usize, 4), editor.cursor);
}

test "a widget that ignores the argument still clears it" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "abcdefgh");
    defer editor.deinit();

    editor.cursor = 4;
    _ = try editor.feedKeys("\x1b7");
    _ = try editor.feedKeys("\x01"); // beginning-of-line ignores it
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
    try std.testing.expectEqual(@as(usize, 0), editor.numeric_arg);
}

test "emacs binds M-digit to digit-argument" {
    var set = keymap.KeymapSet.init();
    defer set.deinit(std.testing.allocator);

    for ("0123456789") |d| {
        const seq = [_]u8{ 0x1B, d };
        switch (set.getConst(.emacs).lookup(&seq)) {
            .exact, .exact_prefix => |b| try std.testing.expectEqual(keymap.Widget.digit_argument, b.widget),
            else => {
                std.debug.print("M-{c} is not bound\n", .{d});
                return error.TestUnexpectedResult;
            },
        }
    }
    // universal-argument has no default key, as in zsh, but is nameable.
    try std.testing.expectEqual(keymap.Widget.universal_argument, keymap.resolveWidget("universal-argument"));
}

test "vi counts still work after the rename" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = viEditor(&sink, &maps, "abcdefghij");
    defer editor.deinit();

    editor.cursor = 9;
    _ = try editor.feedKeys("4h");
    try std.testing.expectEqual(@as(usize, 5), editor.cursor);
}

test "a bound multibyte key sequence fires" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "gone");
    defer editor.deinit();

    // The two bytes of an accented e.
    try maps.get(.emacs).bind(std.testing.allocator, "\xc3\xa9", .kill_whole_line, 0);
    _ = try editor.feedKeys("\xc3\xa9");
    try std.testing.expectEqual(@as(usize, 0), editor.length);
}

test "a part-typed sequence is typed rather than lost" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    // Only the doubled form is bound, so one of them has to be inserted.
    try maps.get(.emacs).bind(std.testing.allocator, "\xc3\xa9\xc3\xa9", .kill_whole_line, 0);
    _ = try editor.feedKeys("\xc3\xa9!");
    try std.testing.expectEqualStrings("\xc3\xa9!", editor.buffer[0..editor.length]);
}

test "the key that breaks a sequence still runs" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "");
    defer editor.deinit();

    // `q` only begins `qz`, so typing `q1` must leave both characters.
    try maps.get(.emacs).bind(std.testing.allocator, "qz", .kill_whole_line, 0);
    _ = try editor.feedKeys("q1");
    try std.testing.expectEqualStrings("q1", editor.buffer[0..editor.length]);
}

test "an unmatched control byte is still dropped" {
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(std.testing.allocator);
    var maps = keymap.KeymapSet.init();
    defer maps.deinit(std.testing.allocator);
    var editor = testKeyEditor(&sink, &maps, "abc");
    defer editor.deinit();

    // Recovering a partial sequence must not start typing control characters:
    // 0x1C has no fallback, so it goes nowhere.
    try maps.get(.emacs).bind(std.testing.allocator, "\x1c\x1c", .kill_whole_line, 0);
    _ = try editor.feedKeys("\x1c!");
    try std.testing.expectEqualStrings("abc!", editor.buffer[0..editor.length]);
}
