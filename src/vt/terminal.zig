//! Virtual terminal wrapper over `libghostty-vt` (`ghostty-vt` Zig module).
//!
//! Used by both `dend` (the persistent PTY session multiplexer daemon) and
//! `zig build test-vt` (the virtual-terminal test harness for Den's line
//! editor and prompt renderer). Kept out of the core `den` shell binary so
//! `den` stays ~1.9 MB with ~2.4 ms startup.

const std = @import("std");
const ghostty = @import("ghostty-vt");

pub const Allocator = std.mem.Allocator;
pub const Format = ghostty.formatter.Format;
pub const Key = ghostty.input.Key;
pub const KeyAction = ghostty.input.KeyAction;
pub const KeyEvent = ghostty.input.KeyEvent;
pub const KeyMods = ghostty.input.KeyMods;
pub const KeyEncodeOptions = ghostty.input.KeyEncodeOptions;
pub const PasteOptions = ghostty.input.PasteOptions;
pub const SemanticPrompt = ghostty.SemanticPrompt;
pub const TerminalFormatter = ghostty.formatter.TerminalFormatter;

/// Agent / program status parsed from OSC 7501 (`ESC ] 7501 ; ... ST`).
pub const ProgramStatus = struct {
    pub const State = enum {
        none,
        idle,
        working,
        done,
        blocked,
        @"error",

        pub fn asSlice(self: State) []const u8 {
            return switch (self) {
                .none => "none",
                .idle => "idle",
                .working => "working",
                .done => "done",
                .blocked => "blocked",
                .@"error" => "error",
            };
        }
    };

    state: State = .none,
    app_buf: [32]u8 = undefined,
    app_len: usize = 0,
    progress: ?u8 = null,

    pub fn app(self: *const ProgramStatus) []const u8 {
        return self.app_buf[0..self.app_len];
    }
};

/// Last observed OSC 133 semantic prompt transition.
pub const PromptPhase = enum {
    unknown,
    prompt_start, // OSC 133;A
    input_start, // OSC 133;B
    output_start, // OSC 133;C
    command_end, // OSC 133;D

    pub fn asSlice(self: PromptPhase) []const u8 {
        return switch (self) {
            .unknown => "unknown",
            .prompt_start => "prompt",
            .input_start => "input",
            .output_start => "running",
            .command_end => "done",
        };
    }
};

/// OSC 9;4 native terminal progress bar state (Cargo, Bun, Vite, Ghostty).
pub const ProgressState = enum {
    none,
    set,
    @"error",
    indeterminate,
    pause,

    pub fn asSlice(self: ProgressState) []const u8 {
        return switch (self) {
            .none => "none",
            .set => "set",
            .@"error" => "error",
            .indeterminate => "indeterminate",
            .pause => "pause",
        };
    }
};

/// Callback invoked when `libghostty-vt` needs to reply to the PTY
/// (e.g., DA1/DA2 device attributes, DSR cursor position, DECRQM, OSC 7501 query).
pub const PtyReplyFn = *const fn (ctx: ?*anyopaque, data: []const u8) void;

/// Callback invoked when a running program emits OSC 9 or OSC 777 desktop notification.
pub const NotifyFn = *const fn (ctx: ?*anyopaque, title: []const u8, body: []const u8) void;

/// Callback invoked when a running program writes plain text to clipboard via OSC 52 / OSC 5522.
pub const ClipboardWriteFn = *const fn (ctx: ?*anyopaque, text: []const u8) void;

/// Callback invoked when a running program emits BEL (0x07).
pub const BellFn = *const fn (ctx: ?*anyopaque) void;

pub const InitOptions = struct {
    cols: u16 = 80,
    rows: u16 = 24,
    max_scrollback_bytes: usize = 2 * 1024 * 1024, // 2 MiB default per pane
    reply_fn: ?PtyReplyFn = null,
    reply_ctx: ?*anyopaque = null,
    notify_fn: ?NotifyFn = null,
    clipboard_fn: ?ClipboardWriteFn = null,
    bell_fn: ?BellFn = null,
};

pub const CursorInfo = struct {
    x: u16,
    y: u16,
    visible: bool,
};

/// Heap-pinned virtual terminal backed by `ghostty-vt`.
/// Must stay at a stable address after `init` because `stream.handler.terminal`
/// points to `&self.terminal` and callbacks recover `*VirtualTerminal` via
/// `@fieldParentPtr`.
pub const VirtualTerminal = struct {
    allocator: Allocator,
    terminal: ghostty.Terminal,
    stream: ghostty.TerminalStream,

    reply_fn: ?PtyReplyFn = null,
    reply_ctx: ?*anyopaque = null,
    notify_fn: ?NotifyFn = null,
    clipboard_fn: ?ClipboardWriteFn = null,
    bell_fn: ?BellFn = null,

    program_status: ProgramStatus = .{},
    progress_state: ProgressState = .none,
    progress_value: ?u8 = null,
    prompt_phase: PromptPhase = .unknown,
    last_exit_code: ?u8 = null,
    color_scheme: ghostty.device_status.ColorScheme = .dark,
    title_seq: u64 = 0,
    pwd_seq: u64 = 0,
    status_seq: u64 = 0,
    progress_seq: u64 = 0,
    notify_seq: u64 = 0,
    clipboard_seq: u64 = 0,
    bell_count: u64 = 0,

    pub fn create(allocator: Allocator, opts: InitOptions) !*VirtualTerminal {
        const self = try allocator.create(VirtualTerminal);
        errdefer allocator.destroy(self);

        const tiny_io = (ghostty.TinyIo.init).io();
        self.* = .{
            .allocator = allocator,
            .terminal = try ghostty.Terminal.init(tiny_io, allocator, .{
                .cols = opts.cols,
                .rows = opts.rows,
                .max_scrollback_bytes = opts.max_scrollback_bytes,
            }),
            .stream = undefined,
            .reply_fn = opts.reply_fn,
            .reply_ctx = opts.reply_ctx,
            .notify_fn = opts.notify_fn,
            .clipboard_fn = opts.clipboard_fn,
            .bell_fn = opts.bell_fn,
        };
        errdefer self.terminal.deinit(allocator);

        var handler = self.terminal.vtHandler();
        handler.effects = .readonly;
        handler.effects.write_pty = &onWritePty;
        handler.effects.bell = &onBell;
        handler.effects.desktop_notification = &onDesktopNotification;
        handler.effects.color_scheme = &onColorScheme;
        handler.effects.device_attributes = &onDeviceAttributes;
        handler.effects.size = &onSize;
        handler.effects.title_changed = &onTitleChanged;
        handler.effects.pwd_changed = &onPwdChanged;
        handler.effects.progress_report = &onProgressReport;
        handler.effects.program_status = &onProgramStatus;
        handler.effects.semantic_prompt = &onSemanticPrompt;
        handler.effects.reset = &onReset;
        handler.effects.clipboard_write = &onClipboardWrite;

        self.stream = ghostty.TerminalStream.init(.{
            .allocator = allocator,
            .handler = handler,
        });

        return self;
    }

    pub fn destroy(self: *VirtualTerminal) void {
        const alloc = self.allocator;
        self.stream.deinit();
        self.terminal.deinit(alloc);
        alloc.destroy(self);
    }

    /// Feed raw terminal output bytes (from PTY or line editor) into the VT state machine.
    pub fn feed(self: *VirtualTerminal, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.stream.nextSlice(bytes);
    }

    /// Resize the virtual terminal with Ghostty's native text reflow.
    pub fn resize(self: *VirtualTerminal, new_cols: u16, new_rows: u16) !void {
        if (new_cols == 0 or new_rows == 0) return error.InvalidValue;
        try self.terminal.resize(self.allocator, .{
            .cols = new_cols,
            .rows = new_rows,
        });
    }

    pub fn cols(self: *const VirtualTerminal) u16 {
        return self.terminal.cols;
    }

    pub fn rows(self: *const VirtualTerminal) u16 {
        return self.terminal.rows;
    }

    pub fn totalRows(self: *const VirtualTerminal) usize {
        return self.terminal.screens.active.pages.total_rows;
    }

    pub fn scrollbackRows(self: *const VirtualTerminal) usize {
        const total = self.totalRows();
        const visible: usize = self.rows();
        return if (total > visible) total - visible else 0;
    }

    pub fn cursorStyle(self: *const VirtualTerminal) []const u8 {
        return switch (self.terminal.screens.active.cursor.cursor_style) {
            .bar => "bar",
            .underline => "underline",
            .block, .block_hollow => "block",
        };
    }

    pub fn cursorBlink(self: *const VirtualTerminal) bool {
        return self.terminal.modes.get(.cursor_blinking);
    }

    pub fn cursor(self: *const VirtualTerminal) CursorInfo {
        const cur = self.terminal.screens.active.cursor;
        return .{
            .x = cur.x,
            .y = cur.y,
            .visible = self.terminal.modes.get(.cursor_visible),
        };
    }

    pub fn isAltScreen(self: *const VirtualTerminal) bool {
        return self.terminal.screens.active_key == .alternate;
    }

    pub fn isBracketedPaste(self: *const VirtualTerminal) bool {
        return self.terminal.modes.get(.bracketed_paste);
    }

    pub fn isMouseTracking(self: *const VirtualTerminal) bool {
        return self.terminal.flags.mouse_event != .none;
    }

    pub fn isFocusReporting(self: *const VirtualTerminal) bool {
        return self.terminal.modes.get(.focus_event);
    }

    /// Encode focus gained/lost (CSI I / CSI O) when mode 1004 is active.
    pub fn encodeFocus(self: *const VirtualTerminal, focused: bool) ?[]const u8 {
        if (!self.isFocusReporting()) return null;
        return if (focused) "\x1b[I" else "\x1b[O";
    }

    /// Update terminal color scheme and return CSI ? 997 ; 1|2 n notification if mode 2031 is active.
    pub fn setColorScheme(self: *VirtualTerminal, scheme: ghostty.device_status.ColorScheme) ?[]const u8 {
        self.color_scheme = scheme;
        if (!self.terminal.modes.get(.report_color_scheme)) return null;
        return switch (scheme) {
            .dark => "\x1b[?997;1n",
            .light => "\x1b[?997;2n",
        };
    }

    pub const MouseAction = enum {
        press,
        release,
        wheel_up,
        wheel_down,
    };

    /// Encode a mouse click/release/wheel event (1-indexed col, row) using the
    /// terminal's live mouse tracking & format modes (SGR 1006 or X10).
    pub fn encodeMouseBuf(
        self: *const VirtualTerminal,
        buf: []u8,
        action: MouseAction,
        button: u8,
        col: u16,
        row: u16,
    ) ?[]const u8 {
        if (!self.isMouseTracking()) return null;
        const x = @max(@as(u16, 1), @min(self.cols(), col));
        const y = @max(@as(u16, 1), @min(self.rows(), row));
        const cb: u8 = switch (action) {
            .press => button & 0x03,
            .release => if (self.terminal.flags.mouse_format == .sgr) (button & 0x03) else 3,
            .wheel_up => 64,
            .wheel_down => 65,
        };
        if (self.terminal.flags.mouse_format == .sgr or self.terminal.flags.mouse_format == .sgr_pixels) {
            const suffix: u8 = if (action == .release) 'm' else 'M';
            return std.fmt.bufPrint(buf, "\x1b[<{d};{d};{d}{c}", .{ cb, x, y, suffix }) catch null;
        }
        // Fallback classic X10 encoding (coords capped at 223).
        if (buf.len < 6) return null;
        const cx: u8 = @intCast(@min(@as(u16, 223), x) + 32);
        const cy: u8 = @intCast(@min(@as(u16, 223), y) + 32);
        buf[0] = 0x1b;
        buf[1] = '[';
        buf[2] = 'M';
        buf[3] = cb + 32;
        buf[4] = cx;
        buf[5] = cy;
        return buf[0..6];
    }

    pub fn getPwd(self: *const VirtualTerminal) []const u8 {
        return std.mem.trimEnd(u8, self.terminal.pwd.items, "\x00");
    }

    pub fn getTitle(self: *const VirtualTerminal) []const u8 {
        return std.mem.trimEnd(u8, self.terminal.title.items, "\x00");
    }

    /// Plain text of the currently visible viewport (`\n`-separated). Caller frees.
    pub fn plainViewportAlloc(self: *VirtualTerminal, allocator: Allocator) ![]u8 {
        const slice = try self.terminal.plainString(allocator);
        return @constCast(slice);
    }

    /// Plain text of the viewport with soft-wrapped lines joined. Caller frees.
    pub fn plainViewportUnwrappedAlloc(self: *VirtualTerminal, allocator: Allocator) ![]u8 {
        const slice = try self.terminal.plainStringUnwrapped(allocator);
        return @constCast(slice);
    }

    /// Format the active screen (including scrollback) as `.plain`, `.vt`, or `.html`.
    /// Caller owns and frees the returned slice.
    pub fn formatAlloc(
        self: *const VirtualTerminal,
        allocator: Allocator,
        fmt: Format,
        extra: TerminalFormatter.Extra,
        unwrap: bool,
    ) ![]u8 {
        return self.formatTailAlloc(allocator, fmt, extra, unwrap, 0);
    }

    /// Format the last `max_lines` rows of the active screen (or full scrollback
    /// when `max_lines == 0` or `total_rows <= max_lines`). Keeps live 60fps HTML
    /// streaming O(1) even with 2 MiB scrollback.
    pub fn formatTailAlloc(
        self: *const VirtualTerminal,
        allocator: Allocator,
        fmt: Format,
        extra: TerminalFormatter.Extra,
        unwrap: bool,
        max_lines: usize,
    ) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();

        var formatter = TerminalFormatter.init(&self.terminal, .{
            .emit = fmt,
            .unwrap = unwrap,
            .trim = !self.isAltScreen(),
            .palette = if (fmt == .html) &self.terminal.colors.palette.current else null,
        });
        formatter.extra = extra;

        if (max_lines > 0) {
            const pages = &self.terminal.screens.active.pages;
            if (pages.total_rows > max_lines) {
                const start_y: u32 = @intCast(pages.total_rows - max_lines);
                if (pages.pin(.{ .screen = .{ .x = 0, .y = start_y } })) |start_pin| {
                    if (pages.getBottomRight(.screen)) |end_pin| {
                        formatter.content = .{ .selection = ghostty.Selection.init(start_pin, end_pin, false) };
                    }
                }
            }
        }

        try formatter.format(&out.writer);
        return try out.toOwnedSlice();
    }

    /// Format the visible viewport rows as compact JSON cell-run rows (`O(viewport_rows)`).
    /// Each entry is `{"w":bool,"r":[[text,fg,bg,flags,url?],...]}` where `fg`/`bg` are
    /// `null` (default), integer `0..15` (standard ANSI palette index for live theme remapping),
    /// or `"#RRGGBB"` (256-color / 24-bit RGB). Caller owns and frees each slice and the list.
    pub fn formatRunsViewportAlloc(
        self: *const VirtualTerminal,
        allocator: Allocator,
    ) !std.ArrayList([]u8) {
        const total = self.totalRows();
        const vis: usize = self.rows();
        const start = if (total > vis) total - vis else 0;
        return self.formatRunsSliceAlloc(allocator, start, vis);
    }

    /// Format a bounded slice of screen rows `[start_row .. start_row + count)` as
    /// compact JSON cell-run rows for viewport streaming and lazy scrollback paging.
    pub fn formatRunsSliceAlloc(
        self: *const VirtualTerminal,
        allocator: Allocator,
        start_row: usize,
        count: usize,
    ) !std.ArrayList([]u8) {
        var out_rows = std.ArrayList([]u8).empty;
        errdefer {
            for (out_rows.items) |r| allocator.free(r);
            out_rows.deinit(allocator);
        }

        const pages = &self.terminal.screens.active.pages;
        const total = pages.total_rows;
        if (total == 0 or count == 0 or start_row >= total) return out_rows;

        const actual_count = @min(count, total - start_row);
        const end_row = start_row + actual_count - 1;
        const start_pin = pages.pin(.{ .screen = .{ .x = 0, .y = @intCast(start_row) } }) orelse return out_rows;
        const end_pin = pages.pin(.{ .screen = .{ .x = 0, .y = @intCast(end_row) } }) orelse return out_rows;

        const palette = &self.terminal.colors.palette.current;
        var page_it = start_pin.pageIterator(.right_down, end_pin);
        while (page_it.next()) |chunk| {
            const page = chunk.node.page();
            const has_links = page.hyperlinkCount() > 0;
            const rows_slice = chunk.rows();
            for (rows_slice) |*row| {
                const cells = page.getCells(row);
                const encoded = try encodeRunsRowAlloc(allocator, page, row, cells, palette, has_links);
                try out_rows.append(allocator, encoded);
            }
        }
        return out_rows;
    }

    /// Format the last `max_lines` rows as balanced per-line HTML fragments
    /// suitable for row-level diff/patch streaming (preserving DOM selection on
    /// unchanged lines across frames). Caller frees each slice and the list.
    pub fn formatHtmlLinesAlloc(
        self: *const VirtualTerminal,
        allocator: Allocator,
        unwrap: bool,
        max_lines: usize,
    ) !std.ArrayList([]u8) {
        // Palette colors are already resolved inline to `#RRGGBB` via `opts.palette`,
        // so `.none` avoids emitting a redundant `<style>` header on every diff frame.
        const html = try self.formatTailAlloc(allocator, .html, .none, unwrap, max_lines);
        defer allocator.free(html);
        return splitGhosttyHtmlLinesAlloc(allocator, html);
    }

    /// Split Ghostty's HTML output (`<div style="font-family: monospace;...">...</div>`)
    /// into standalone, tag-balanced per-row HTML fragments.
    pub fn splitGhosttyHtmlLinesAlloc(allocator: Allocator, html: []const u8) !std.ArrayList([]u8) {
        var lines: std.ArrayList([]u8) = .empty;
        errdefer {
            for (lines.items) |l| allocator.free(l);
            lines.deinit(allocator);
        }

        // Defensively skip any leading `<style>...</style>` block before the outer wrapper.
        var inner = html;
        if (std.mem.startsWith(u8, inner, "<style>")) {
            if (std.mem.indexOf(u8, inner, "</style>")) |end_style| {
                inner = std.mem.trimStart(u8, inner[end_style + 8 ..], "\r\n ");
            }
        }

        // Strip Ghostty's single outer wrapper `<div style="font-family: monospace; ...">...</div>`
        if (std.mem.startsWith(u8, inner, "<div ")) {
            if (std.mem.indexOfScalar(u8, inner, '>')) |gt| {
                if (std.mem.endsWith(u8, inner, "</div>") and gt + 1 <= inner.len - 6) {
                    inner = inner[gt + 1 .. inner.len - 6];
                }
            }
        }

        var open_tags: std.ArrayList([]const u8) = .empty;
        defer open_tags.deinit(allocator);

        var cur: std.ArrayList(u8) = .empty;
        defer cur.deinit(allocator);

        var i: usize = 0;
        while (i < inner.len) {
            const c = inner[i];
            if (c == '<') {
                if (std.mem.indexOfScalarPos(u8, inner, i + 1, '>')) |gt| {
                    const tag = inner[i .. gt + 1];
                    try cur.appendSlice(allocator, tag);
                    if (std.mem.startsWith(u8, tag, "</")) {
                        if (open_tags.items.len > 0) _ = open_tags.pop();
                    } else if (!std.mem.endsWith(u8, tag, "/>") and
                        (std.mem.startsWith(u8, tag, "<div ") or std.mem.startsWith(u8, tag, "<span ") or std.mem.startsWith(u8, tag, "<a ")))
                    {
                        try open_tags.append(allocator, tag);
                    }
                    i = gt + 1;
                    continue;
                }
            }
            if (c == '\n') {
                // Close any tags currently open across this line break, emit row, reopen on next row.
                var k: usize = open_tags.items.len;
                while (k > 0) {
                    k -= 1;
                    try cur.appendSlice(allocator, closeTagFor(open_tags.items[k]));
                }
                try lines.append(allocator, try cur.toOwnedSlice(allocator));
                for (open_tags.items) |open_tag| {
                    try cur.appendSlice(allocator, open_tag);
                }
                i += 1;
                continue;
            }
            try cur.append(allocator, c);
            i += 1;
        }

        // Flush final line
        var k: usize = open_tags.items.len;
        while (k > 0) {
            k -= 1;
            try cur.appendSlice(allocator, closeTagFor(open_tags.items[k]));
        }
        try lines.append(allocator, try cur.toOwnedSlice(allocator));
        return lines;
    }

    /// Clear scrollback and visible screen (`ED 3` + `ED 2` + `CUP home`) WITHOUT
    /// destroying shell/TUI state (`pwd`, `title`, `bracketed_paste`, `DECCKM`, `program_status`).
    pub fn clearScrollback(self: *VirtualTerminal) void {
        self.feed("\x1b[3J\x1b[2J\x1b[H");
    }

    /// Full reset of screen, scrollback, and semantic state.
    pub fn fullReset(self: *VirtualTerminal) void {
        self.terminal.fullReset();
        self.program_status = .{};
        self.progress_state = .none;
        self.progress_value = null;
        self.prompt_phase = .unknown;
        self.last_exit_code = null;
    }

    pub const SearchMatch = struct {
        line: usize,
        text: []u8,
    };

    pub const SearchResult = struct {
        matches: std.ArrayList(SearchMatch) = .empty,
        total_matches: usize = 0,

        pub fn deinit(self: *SearchResult, allocator: Allocator) void {
            for (self.matches.items) |m| allocator.free(m.text);
            self.matches.deinit(allocator);
        }
    };

    /// Case-insensitive line search across the terminal's full scrollback + viewport.
    /// When `reverse` is true, returns the newest matching lines first while still
    /// reporting the exact `total_matches` across the entire buffer.
    pub fn searchLinesAlloc(
        self: *const VirtualTerminal,
        allocator: Allocator,
        query: []const u8,
        max_matches: usize,
    ) !std.ArrayList(SearchMatch) {
        const res = try self.searchLinesFullAlloc(allocator, query, max_matches, false);
        return res.matches;
    }

    pub fn searchLinesFullAlloc(
        self: *const VirtualTerminal,
        allocator: Allocator,
        query: []const u8,
        max_matches: usize,
        reverse: bool,
    ) !SearchResult {
        var result: SearchResult = .{};
        errdefer result.deinit(allocator);
        if (query.len == 0 or max_matches == 0) return result;

        const full = try self.formatAlloc(allocator, .plain, .none, true);
        defer allocator.free(full);

        var all_hits: std.ArrayList(struct { line: usize, slice: []const u8 }) = .empty;
        defer all_hits.deinit(allocator);

        var it = std.mem.splitScalar(u8, full, '\n');
        var line_num: usize = 1;
        while (it.next()) |line| : (line_num += 1) {
            if (containsIgnoreCase(line, query)) {
                try all_hits.append(allocator, .{ .line = line_num, .slice = line });
            }
        }

        result.total_matches = all_hits.items.len;
        const take = @min(max_matches, all_hits.items.len);
        if (reverse) {
            var k: usize = 0;
            while (k < take) : (k += 1) {
                const hit = all_hits.items[all_hits.items.len - 1 - k];
                try result.matches.append(allocator, .{
                    .line = hit.line,
                    .text = try allocator.dupe(u8, hit.slice),
                });
            }
        } else {
            for (all_hits.items[0..take]) |hit| {
                try result.matches.append(allocator, .{
                    .line = hit.line,
                    .text = try allocator.dupe(u8, hit.slice),
                });
            }
        }
        return result;
    }

    /// Encode a structured key event using the terminal's current input modes.
    pub fn encodeKeyAlloc(
        self: *const VirtualTerminal,
        allocator: Allocator,
        event: KeyEvent,
    ) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();

        const opts: KeyEncodeOptions = .fromTerminal(&self.terminal);
        try ghostty.input.encodeKey(&out.writer, event, opts);
        return try out.toOwnedSlice();
    }

    /// Encode a named key (e.g. `"arrow_up"`, `"tab"`, `"escape"`, `"c"`) with
    /// modifiers using the terminal's live input modes (DECCKM, ModifyOtherKeys,
    /// Kitty Keyboard Protocol).
    pub fn encodeNamedKeyAlloc(
        self: *const VirtualTerminal,
        allocator: Allocator,
        name: []const u8,
        mods: KeyMods,
    ) ![]u8 {
        const parsed = parseNamedKey(name) orelse return error.UnknownKey;
        var utf8_buf: [4]u8 = undefined;
        var utf8: []const u8 = "";
        if (parsed.cp != 0 and !mods.ctrl and !mods.alt and !mods.super) {
            const cp_eff: u21 = if (mods.shift and parsed.cp >= 'a' and parsed.cp <= 'z')
                parsed.cp - 32
            else
                parsed.cp;
            const len = std.unicode.utf8Encode(cp_eff, &utf8_buf) catch 0;
            utf8 = utf8_buf[0..len];
        }
        return self.encodeKeyAlloc(allocator, .{
            .action = .press,
            .key = parsed.key,
            .mods = mods,
            .utf8 = utf8,
            .unshifted_codepoint = parsed.cp,
        });
    }

    /// Check whether pasted text is free of control/bracketed-paste breakout sequences.
    pub fn isSafePaste(data: []const u8) bool {
        return ghostty.input.isSafePaste(data);
    }

    /// Encode paste data according to the terminal's bracketed-paste mode.
    pub fn encodePasteAlloc(self: *const VirtualTerminal, allocator: Allocator, data: []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();

        const mutable = try allocator.dupe(u8, data);
        defer allocator.free(mutable);

        const parts = ghostty.input.encodePaste(mutable, .{
            .bracketed = self.isBracketedPaste(),
        });
        for (parts) |part| {
            try out.writer.writeAll(part);
        }
        return try out.toOwnedSlice();
    }

    // ---- ghostty-vt Effects callbacks ----

    fn fromHandler(handler: *ghostty.TerminalStream.Handler) *VirtualTerminal {
        return @fieldParentPtr("terminal", handler.terminal);
    }

    fn onWritePty(handler: *ghostty.TerminalStream.Handler, data: []const u8) void {
        const self = fromHandler(handler);
        if (self.reply_fn) |cb| cb(self.reply_ctx, data);
    }

    fn onBell(handler: *ghostty.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        self.bell_count +|= 1;
        if (self.bell_fn) |cb| cb(self.reply_ctx);
    }

    fn onDesktopNotification(
        handler: *ghostty.TerminalStream.Handler,
        notif: ghostty.StreamAction.ShowDesktopNotification,
    ) void {
        const self = fromHandler(handler);
        self.notify_seq +|= 1;
        if (self.notify_fn) |cb| cb(self.reply_ctx, notif.title, notif.body);
    }

    fn onProgressReport(
        handler: *ghostty.TerminalStream.Handler,
        report: ghostty.osc.Command.ProgressReport,
    ) void {
        const self = fromHandler(handler);
        self.progress_seq +|= 1;
        switch (report.state) {
            .remove => {
                self.progress_state = .none;
                self.progress_value = null;
            },
            .set => {
                self.progress_state = .set;
                self.progress_value = report.progress;
            },
            .@"error" => {
                self.progress_state = .@"error";
                self.progress_value = report.progress;
            },
            .indeterminate => {
                self.progress_state = .indeterminate;
                self.progress_value = null;
            },
            .pause => {
                self.progress_state = .pause;
                self.progress_value = report.progress;
            },
        }
    }

    fn onClipboardWrite(
        handler: *ghostty.TerminalStream.Handler,
        write_req: ghostty.clipboard.Write,
    ) void {
        const self = fromHandler(handler);
        self.clipboard_seq +|= 1;
        const max_clip: usize = 64 * 1024;
        for (write_req.contents) |item| {
            if (ghostty.clipboard.isTextMime(item.mime)) {
                const text = item.data[0..@min(item.data.len, max_clip)];
                if (self.clipboard_fn) |cb| cb(self.reply_ctx, text);
                break;
            }
        }
    }

    fn onColorScheme(handler: *ghostty.TerminalStream.Handler) ?ghostty.device_status.ColorScheme {
        const self = fromHandler(handler);
        return self.color_scheme;
    }

    fn onDeviceAttributes(_: *ghostty.TerminalStream.Handler) ghostty.device_attributes.Attributes {
        return .{
            .primary = .{
                .conformance_level = .vt220,
                .features = &.{ .columns_132, .selective_erase, .ansi_color },
            },
        };
    }

    fn onSize(handler: *ghostty.TerminalStream.Handler) ?ghostty.size_report.Size {
        const self = fromHandler(handler);
        return .{
            .rows = self.terminal.rows,
            .columns = self.terminal.cols,
            .cell_width = 8,
            .cell_height = 16,
        };
    }

    fn onTitleChanged(handler: *ghostty.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        self.title_seq +|= 1;
    }

    fn onPwdChanged(handler: *ghostty.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        self.pwd_seq +|= 1;
    }

    fn onProgramStatus(handler: *ghostty.TerminalStream.Handler, report: ghostty.osc.Command.ProgramStatus.Report) void {
        const self = fromHandler(handler);
        self.status_seq +|= 1;
        switch (report.state) {
            .clear => {
                self.program_status = .{};
            },
            .idle => self.program_status.state = .idle,
            .working => self.program_status.state = .working,
            .done => self.program_status.state = .done,
            .blocked => self.program_status.state = .blocked,
            .@"error" => self.program_status.state = .@"error",
        }
        if (report.readOption(.app)) |app_name| {
            const len = @min(app_name.len, self.program_status.app_buf.len);
            @memcpy(self.program_status.app_buf[0..len], app_name[0..len]);
            self.program_status.app_len = len;
        }
        self.program_status.progress = report.readOption(.progress);
    }

    fn onSemanticPrompt(handler: *ghostty.TerminalStream.Handler, prompt: SemanticPrompt) void {
        const self = fromHandler(handler);
        switch (prompt.kind) {
            .invalid => {},
            .prompt_start => self.prompt_phase = .prompt_start,
            .input_start => self.prompt_phase = .input_start,
            .output_start => self.prompt_phase = .output_start,
            .command_end => {
                self.prompt_phase = .command_end;
                self.last_exit_code = if (prompt.exit_code) |ec| @intCast(@max(0, @min(255, ec))) else null;
            },
        }
    }

    fn onReset(handler: *ghostty.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        self.program_status = .{};
        self.progress_state = .none;
        self.progress_value = null;
        self.prompt_phase = .unknown;
        self.last_exit_code = null;
    }
};

const NamedKey = struct {
    key: Key,
    cp: u21 = 0,
};

fn parseNamedKey(name: []const u8) ?NamedKey {
    if (name.len == 1) {
        const ch = std.ascii.toLower(name[0]);
        if (ch >= 'a' and ch <= 'z') {
            const key: Key = @fromBackingInt(@intCast(@backingInt(Key.key_a) + (ch - 'a')));
            return .{ .key = key, .cp = ch };
        }
        if (ch >= '0' and ch <= '9') {
            const key: Key = @fromBackingInt(@intCast(@backingInt(Key.digit_0) + (ch - '0')));
            return .{ .key = key, .cp = ch };
        }
        if (ch == ' ') return .{ .key = .space, .cp = ' ' };
    }
    if (std.ascii.eqlIgnoreCase(name, "enter") or std.ascii.eqlIgnoreCase(name, "return")) return .{ .key = .enter };
    if (std.ascii.eqlIgnoreCase(name, "tab")) return .{ .key = .tab };
    if (std.ascii.eqlIgnoreCase(name, "escape") or std.ascii.eqlIgnoreCase(name, "esc")) return .{ .key = .escape };
    if (std.ascii.eqlIgnoreCase(name, "backspace")) return .{ .key = .backspace };
    if (std.ascii.eqlIgnoreCase(name, "delete") or std.ascii.eqlIgnoreCase(name, "del")) return .{ .key = .delete };
    if (std.ascii.eqlIgnoreCase(name, "space")) return .{ .key = .space, .cp = ' ' };
    if (std.ascii.eqlIgnoreCase(name, "arrow_up") or std.ascii.eqlIgnoreCase(name, "arrowup") or std.ascii.eqlIgnoreCase(name, "up")) return .{ .key = .arrow_up };
    if (std.ascii.eqlIgnoreCase(name, "arrow_down") or std.ascii.eqlIgnoreCase(name, "arrowdown") or std.ascii.eqlIgnoreCase(name, "down")) return .{ .key = .arrow_down };
    if (std.ascii.eqlIgnoreCase(name, "arrow_left") or std.ascii.eqlIgnoreCase(name, "arrowleft") or std.ascii.eqlIgnoreCase(name, "left")) return .{ .key = .arrow_left };
    if (std.ascii.eqlIgnoreCase(name, "arrow_right") or std.ascii.eqlIgnoreCase(name, "arrowright") or std.ascii.eqlIgnoreCase(name, "right")) return .{ .key = .arrow_right };
    if (std.ascii.eqlIgnoreCase(name, "home")) return .{ .key = .home };
    if (std.ascii.eqlIgnoreCase(name, "end")) return .{ .key = .end };
    if (std.ascii.eqlIgnoreCase(name, "page_up") or std.ascii.eqlIgnoreCase(name, "pageup") or std.ascii.eqlIgnoreCase(name, "pgup")) return .{ .key = .page_up };
    if (std.ascii.eqlIgnoreCase(name, "page_down") or std.ascii.eqlIgnoreCase(name, "pagedown") or std.ascii.eqlIgnoreCase(name, "pgdn")) return .{ .key = .page_down };
    if (std.ascii.eqlIgnoreCase(name, "insert")) return .{ .key = .insert };
    return null;
}

fn closeTagFor(open_tag: []const u8) []const u8 {
    if (std.mem.startsWith(u8, open_tag, "<a ")) return "</a>";
    if (std.mem.startsWith(u8, open_tag, "<span ")) return "</span>";
    return "</div>";
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const RunColor = union(enum) {
    none,
    ansi: u8, // 0..15 theme-remappable palette index
    rgb: [3]u8, // 256-color or 24-bit RGB resolved to sRGB

    fn eql(a: RunColor, b: RunColor) bool {
        return switch (a) {
            .none => b == .none,
            .ansi => |av| switch (b) {
                .ansi => |bv| av == bv,
                else => false,
            },
            .rgb => |av| switch (b) {
                .rgb => |bv| av[0] == bv[0] and av[1] == bv[1] and av[2] == bv[2],
                else => false,
            },
        };
    }

    fn fromGhostty(c: anytype, palette: anytype) RunColor {
        return switch (c.value()) {
            .none => .none,
            .palette => |idx| if (idx < 16)
                .{ .ansi = idx }
            else blk: {
                const rgb = palette[idx];
                break :blk .{ .rgb = .{ rgb.r, rgb.g, rgb.b } };
            },
            .rgb => |rgb| .{ .rgb = .{ rgb.r, rgb.g, rgb.b } },
        };
    }

    fn appendJson(self: RunColor, out: *std.ArrayList(u8), alloc: Allocator) !void {
        switch (self) {
            .none => try out.appendSlice(alloc, "null"),
            .ansi => |idx| {
                var buf: [8]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "{d}", .{idx}) catch unreachable;
                try out.appendSlice(alloc, s);
            },
            .rgb => |rgb| {
                var buf: [12]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ rgb[0], rgb[1], rgb[2] }) catch unreachable;
                try out.appendSlice(alloc, s);
            },
        }
    }
};

fn appendJsonStr(out: *std.ArrayList(u8), alloc: Allocator, s: []const u8) !void {
    try out.append(alloc, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                var buf: [6]u8 = undefined;
                const esc = std.fmt.bufPrint(&buf, "\\u00{x:0>2}", .{c}) catch unreachable;
                try out.appendSlice(alloc, esc);
            },
            else => try out.append(alloc, c),
        }
    }
    try out.append(alloc, '"');
}

fn encodeRunsRowAlloc(
    alloc: Allocator,
    page: anytype,
    row: anytype,
    cells: anytype,
    palette: anytype,
    has_links: bool,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    try out.appendSlice(alloc, if (row.wrap) "{\"w\":true,\"r\":[" else "{\"w\":false,\"r\":[");

    // Trim trailing default-styled empty cells so idle lines are tiny.
    var visible_len: usize = cells.len;
    while (visible_len > 0) {
        const c = &cells[visible_len - 1];
        const is_plain_empty = (c.content_tag == .codepoint and
            c.content.codepoint.data == 0 and
            !c.hasStyling() and
            !c.hyperlink and
            c.wide == .narrow);
        if (!is_plain_empty) break;
        visible_len -= 1;
    }

    var run_text = std.ArrayList(u8).empty;
    defer run_text.deinit(alloc);

    var has_active = false;
    var cur_fg: RunColor = .none;
    var cur_bg: RunColor = .none;
    var cur_flags: u16 = 0;
    var cur_url: ?[]const u8 = null;
    var emitted_runs: usize = 0;

    for (cells[0..visible_len]) |*cell| {
        if (cell.wide == .spacer_head or cell.wide == .spacer_tail) continue;

        var fg: RunColor = .none;
        var bg: RunColor = .none;
        var flags: u16 = 0;

        switch (cell.content_tag) {
            .codepoint, .codepoint_grapheme => {
                if (cell.hasStyling()) {
                    const st = page.styles.get(page.memory, cell.style_id).*;
                    fg = RunColor.fromGhostty(st.fg_color, palette);
                    bg = RunColor.fromGhostty(st.bg_color, palette);
                    if (st.flags.bold) flags |= 1;
                    if (st.flags.italic) flags |= 2;
                    if (st.flags.underline != .none) flags |= 4;
                    if (st.flags.strikethrough) flags |= 8;
                    if (st.flags.faint) flags |= 16;
                    if (st.flags.inverse) flags |= 32;
                }
            },
            .bg_color_palette => {
                const idx = cell.content.color_palette.data;
                bg = if (idx < 16) .{ .ansi = idx } else blk: {
                    const rgb = palette[idx];
                    break :blk .{ .rgb = .{ rgb.r, rgb.g, rgb.b } };
                };
            },
            .bg_color_rgb => {
                const rgb = cell.content.color_rgb;
                bg = .{ .rgb = .{ rgb.r, rgb.g, rgb.b } };
            },
        }
        if (cell.wide == .wide) flags |= 64;

        var url: ?[]const u8 = null;
        if (has_links and cell.hyperlink) {
            if (page.lookupHyperlink(cell)) |lid| {
                const link = page.hyperlink_set.get(page.memory, lid);
                url = link.uri.slice(page.memory);
            }
        }

        const same_url = if (cur_url == null and url == null)
            true
        else if (cur_url != null and url != null)
            std.mem.eql(u8, cur_url.?, url.?)
        else
            false;

        if (has_active and (!cur_fg.eql(fg) or !cur_bg.eql(bg) or cur_flags != flags or !same_url)) {
            try flushRunJson(&out, alloc, &emitted_runs, run_text.items, cur_fg, cur_bg, cur_flags, cur_url);
            run_text.clearRetainingCapacity();
            has_active = false;
        }

        if (!has_active) {
            cur_fg = fg;
            cur_bg = bg;
            cur_flags = flags;
            cur_url = url;
            has_active = true;
        }

        switch (cell.content_tag) {
            .codepoint, .codepoint_grapheme => {
                if (!cell.hasText()) {
                    try run_text.append(alloc, ' ');
                } else {
                    var ubuf: [4]u8 = undefined;
                    const cp: u21 = cell.content.codepoint.data;
                    const ulen = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                    if (ulen > 0) {
                        try run_text.appendSlice(alloc, ubuf[0..ulen]);
                    } else {
                        try run_text.appendSlice(alloc, "\xef\xbf\xbd");
                    }
                    if (cell.content_tag == .codepoint_grapheme) {
                        if (page.lookupGrapheme(cell)) |extra_cps| {
                            for (extra_cps) |ecp| {
                                const elen = std.unicode.utf8Encode(ecp, &ubuf) catch 0;
                                if (elen > 0) try run_text.appendSlice(alloc, ubuf[0..elen]);
                            }
                        }
                    }
                }
            },
            .bg_color_palette, .bg_color_rgb => {
                try run_text.append(alloc, ' ');
            },
        }
    }

    if (has_active and run_text.items.len > 0) {
        try flushRunJson(&out, alloc, &emitted_runs, run_text.items, cur_fg, cur_bg, cur_flags, cur_url);
    }

    try out.appendSlice(alloc, "]}");
    return out.toOwnedSlice(alloc);
}

fn flushRunJson(
    out: *std.ArrayList(u8),
    alloc: Allocator,
    emitted: *usize,
    text: []const u8,
    fg: RunColor,
    bg: RunColor,
    flags: u16,
    url: ?[]const u8,
) !void {
    if (emitted.* > 0) try out.append(alloc, ',');
    emitted.* += 1;
    try out.append(alloc, '[');
    try appendJsonStr(out, alloc, text);
    try out.append(alloc, ',');
    try fg.appendJson(out, alloc);
    try out.append(alloc, ',');
    try bg.appendJson(out, alloc);
    var fbuf: [16]u8 = undefined;
    const fstr = std.fmt.bufPrint(&fbuf, ",{d}", .{flags}) catch unreachable;
    try out.appendSlice(alloc, fstr);
    if (url) |u| {
        try out.append(alloc, ',');
        try appendJsonStr(out, alloc, u);
    }
    try out.append(alloc, ']');
}

test "vt: formatRunsViewportAlloc preserves ANSI indices, truecolor RGB, and flags" {
    const alloc = std.testing.allocator;
    const vt = try VirtualTerminal.create(alloc, .{ .cols = 40, .rows = 4 });
    defer vt.destroy();

    vt.feed("\x1b[1;31merr\x1b[0m \x1b[38;2;242;92;25mden\x1b[0m");

    var rows = try vt.formatRunsViewportAlloc(alloc);
    defer {
        for (rows.items) |r| alloc.free(r);
        rows.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 4), rows.items.len);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rows.items[0], .{});
    defer parsed.deinit();
    const runs = parsed.value.object.get("r").?.array.items;
    try std.testing.expect(runs.len >= 3);
    // Run 0: ["err", 1, null, 1] (bold red ANSI index 1)
    try std.testing.expectEqualStrings("err", runs[0].array.items[0].string);
    try std.testing.expectEqual(@as(i64, 1), runs[0].array.items[1].integer);
    try std.testing.expectEqual(@as(i64, 1), runs[0].array.items[3].integer);
    // Run 2: ["den", "#f25c19", null, 0]
    try std.testing.expectEqualStrings("den", runs[2].array.items[0].string);
    try std.testing.expectEqualStrings("#f25c19", runs[2].array.items[1].string);
}
