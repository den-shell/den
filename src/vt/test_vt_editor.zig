//! Virtual-terminal test suite powered by `libghostty-vt`.
//!
//! Runs Den's actual `LineEditor` and `PromptRenderer` output through an
//! in-memory Ghostty terminal to assert on rendered text, cursor position,
//! resize reflow, SGR styling, bracketed paste safety, OSC 7/133/7501, and
//! key encoding — with zero flakiness and no real TTY needed.

const std = @import("std");
const vt = @import("terminal.zig");
const line_editor_mod = @import("../utils/terminal/line_editor.zig");
const prompt_mod = @import("../prompt/renderer.zig");
const prompt_types = @import("../prompt/types.zig");

const VirtualTerminal = vt.VirtualTerminal;
const LineEditor = line_editor_mod.LineEditor;
const PromptRenderer = prompt_mod.PromptRenderer;
const PromptContext = prompt_types.PromptContext;
const PromptTemplate = prompt_types.PromptTemplate;

test "VT: basic rendering, cursor tracking, and HTML/VT formatting" {
    const allocator = std.testing.allocator;
    var term = try VirtualTerminal.create(allocator, .{ .cols = 40, .rows = 10 });
    defer term.destroy();

    term.feed("\x1b[32mhello\x1b[0m \x1b[1;34mden\x1b[0m\r\nsecond line");

    const plain = try term.plainViewportAlloc(allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "hello den") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "second line") != null);

    const cur = term.cursor();
    try std.testing.expectEqual(@as(u16, 11), cur.x);
    try std.testing.expectEqual(@as(u16, 1), cur.y);

    const html = try term.formatAlloc(allocator, .html, .styles, false);
    defer allocator.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<div style=") != null);

    const vt_snap = try term.formatAlloc(allocator, .vt, .all, false);
    defer allocator.free(vt_snap);

    // Replaying the VT snapshot into a fresh terminal must reproduce the viewport!
    var clone = try VirtualTerminal.create(allocator, .{ .cols = 40, .rows = 10 });
    defer clone.destroy();
    clone.feed(vt_snap);

    const clone_plain = try clone.plainViewportAlloc(allocator);
    defer allocator.free(clone_plain);
    try std.testing.expect(std.mem.indexOf(u8, clone_plain, "hello den") != null);
    try std.testing.expect(std.mem.indexOf(u8, clone_plain, "second line") != null);
}

test "VT: resize reflows soft-wrapped lines cleanly (desktop <-> mobile)" {
    const allocator = std.testing.allocator;
    var term = try VirtualTerminal.create(allocator, .{ .cols = 80, .rows = 10 });
    defer term.destroy();

    term.feed("abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ");
    try std.testing.expectEqual(@as(u16, 0), term.cursor().y);

    // Narrow to iPhone-like width (32 columns) — Ghostty reflows across rows
    try term.resize(32, 20);
    try std.testing.expectEqual(@as(u16, 32), term.cols());
    try std.testing.expect(term.cursor().y >= 1);

    // Unwrapped plain string still has the full logical line intact
    const unwrapped = try term.plainViewportUnwrappedAlloc(allocator);
    defer allocator.free(unwrapped);
    try std.testing.expect(std.mem.indexOf(u8, unwrapped, "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ") != null);

    // Widen back to desktop width (80 columns) — reflows back onto 1 row
    try term.resize(80, 10);
    try std.testing.expectEqual(@as(u16, 0), term.cursor().y);
}

test "VT: OSC 0 title, OSC 7 pwd, OSC 133 semantic prompt, and OSC 7501 program status" {
    const allocator = std.testing.allocator;

    const ReplyCapture = struct {
        buf: std.ArrayList(u8) = .empty,
        alloc: std.mem.Allocator,

        fn onReply(ctx: ?*anyopaque, data: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.buf.appendSlice(self.alloc, data) catch {};
        }
    };

    var cap = ReplyCapture{ .alloc = allocator };
    defer cap.buf.deinit(allocator);

    var term = try VirtualTerminal.create(allocator, .{
        .cols = 80,
        .rows = 24,
        .reply_fn = &ReplyCapture.onReply,
        .reply_ctx = &cap,
    });
    defer term.destroy();

    // Title (OSC 2) + working directory (OSC 7)
    term.feed("\x1b]2;Claude Code ~/code/storefront\x1b\\");
    term.feed("\x1b]7;file://localhost/Users/chris/code/storefront\x1b\\");
    try std.testing.expectEqualStrings("Claude Code ~/code/storefront", term.getTitle());
    try std.testing.expect(std.mem.indexOf(u8, term.getPwd(), "/Users/chris/code/storefront") != null);

    // Semantic prompt (OSC 133 A -> B -> C -> D;0)
    term.feed("\x1b]133;A\x1b\\❯ \x1b]133;B\x1b\\ls\r\n\x1b]133;C\x1b\\out\r\n\x1b]133;D;0\x1b\\");
    try std.testing.expectEqual(vt.PromptPhase.command_end, term.prompt_phase);
    try std.testing.expectEqual(@as(?u8, 0), term.last_exit_code);

    // OSC 7501 query triggers automatic reply via write_pty!
    term.feed("\x1b]7501;?\x1b\\");
    try std.testing.expect(std.mem.indexOf(u8, cap.buf.items, "7501;?:") != null);

    // OSC 7501 program status report (Rex / coding-agent status protocol)
    term.feed("\x1b]7501;state=working:app=claude:progress=42\x1b\\");
    try std.testing.expectEqual(vt.ProgramStatus.State.working, term.program_status.state);
    try std.testing.expectEqualStrings("claude", term.program_status.app());
    try std.testing.expectEqual(@as(?u8, 42), term.program_status.progress);

    term.feed("\x1b]7501;state=blocked:app=claude\x1b\\");
    try std.testing.expectEqual(vt.ProgramStatus.State.blocked, term.program_status.state);
}

test "VT: OSC 9/777 notifications, OSC 9;4 progress bar, OSC 52 clipboard, and scrollback search" {
    const allocator = std.testing.allocator;

    const EventCapture = struct {
        last_title: std.ArrayList(u8) = .empty,
        last_body: std.ArrayList(u8) = .empty,
        last_clip: std.ArrayList(u8) = .empty,
        alloc: std.mem.Allocator,

        fn onNotify(ctx: ?*anyopaque, title: []const u8, body: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.last_title.clearRetainingCapacity();
            self.last_body.clearRetainingCapacity();
            self.last_title.appendSlice(self.alloc, title) catch {};
            self.last_body.appendSlice(self.alloc, body) catch {};
        }

        fn onClip(ctx: ?*anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.last_clip.clearRetainingCapacity();
            self.last_clip.appendSlice(self.alloc, text) catch {};
        }
    };

    var cap = EventCapture{ .alloc = allocator };
    defer cap.last_title.deinit(allocator);
    defer cap.last_body.deinit(allocator);
    defer cap.last_clip.deinit(allocator);

    var term = try VirtualTerminal.create(allocator, .{
        .cols = 80,
        .rows = 12,
        .reply_ctx = &cap,
        .notify_fn = &EventCapture.onNotify,
        .clipboard_fn = &EventCapture.onClip,
    });
    defer term.destroy();

    // OSC 777 desktop notification
    term.feed("\x1b]777;notify;Build Done;All 12 checkout tests passed\x1b\\");
    try std.testing.expectEqualStrings("Build Done", cap.last_title.items);
    try std.testing.expectEqualStrings("All 12 checkout tests passed", cap.last_body.items);

    // OSC 9;4 progress bar
    term.feed("\x1b]9;4;1;64\x1b\\");
    try std.testing.expectEqual(vt.ProgressState.set, term.progress_state);
    try std.testing.expectEqual(@as(?u8, 64), term.progress_value);

    // OSC 52 clipboard write ("hello clip" = aGVsbG8gY2xpcA==)
    term.feed("\x1b]52;c;aGVsbG8gY2xpcA==\x1b\\");
    try std.testing.expectEqualStrings("hello clip", cap.last_clip.items);

    // Scrollback search (case-insensitive)
    term.feed("line one\r\nApplePayButton added\r\nline three\r\n");
    var matches = try term.searchLinesAlloc(allocator, "applepay", 10);
    defer {
        for (matches.items) |m| allocator.free(m.text);
        matches.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), matches.items.len);
    try std.testing.expect(std.mem.indexOf(u8, matches.items[0].text, "ApplePayButton") != null);
}

test "VT: paste safety & bracketed paste encoding" {
    const allocator = std.testing.allocator;
    var term = try VirtualTerminal.create(allocator, .{ .cols = 80, .rows = 24 });
    defer term.destroy();

    try std.testing.expect(VirtualTerminal.isSafePaste("echo hello world"));
    try std.testing.expect(!VirtualTerminal.isSafePaste("echo safe\nrm -rf /"));
    try std.testing.expect(!VirtualTerminal.isSafePaste("foo\x1b[201~bar"));

    // Enable bracketed paste mode via DECSET 2004
    term.feed("\x1b[?2004h");
    try std.testing.expect(term.isBracketedPaste());

    const framed = try term.encodePasteAlloc(allocator, "hello");
    defer allocator.free(framed);
    try std.testing.expectEqualStrings("\x1b[200~hello\x1b[201~", framed);
}

test "VT + Den PromptRenderer: right-prompt aligns cleanly with ANSI and wide emoji" {
    const allocator = std.testing.allocator;
    const width: u16 = 50;

    var term = try VirtualTerminal.create(allocator, .{ .cols = width, .rows = 6 });
    defer term.destroy();

    const template: PromptTemplate = .{
        .left_format = try allocator.dupe(u8, "\x1b[32m🚀 den\x1b[0m "),
        .right_format = try allocator.dupe(u8, "\x1b[36m[main]\x1b[0m"),
        .transient_enabled = false,
        .transient_format = null,
    };

    var renderer = try PromptRenderer.init(allocator, template);
    defer renderer.deinit();

    var ctx = PromptContext.init(allocator);
    defer ctx.deinit();

    const rendered = try renderer.render(&ctx, width);
    defer allocator.free(rendered);

    term.feed(rendered);

    // Must fit on a single row without wrapping onto row 1!
    try std.testing.expectEqual(@as(u16, 0), term.cursor().y);

    const plain = try term.plainViewportAlloc(allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "den") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "[main]") != null);
}

test "VT + Den LineEditor: real keystrokes, cursor motion, and shell integration rendered in Ghostty VT" {
    const allocator = std.testing.allocator;

    var term = try VirtualTerminal.create(allocator, .{ .cols = 80, .rows = 12 });
    defer term.destroy();

    var output = std.ArrayList(u8).empty;
    defer output.deinit(allocator);

    var editor = LineEditor.init(allocator, "❯ ");
    defer editor.deinit();
    editor.output = &output;
    editor.shell_integration = true;
    // Type "echo hllo", move left 3 chars, insert 'e', press Enter
    editor.terminal.script = "echo hllo\x1b[D\x1b[D\x1b[De\r";

    const line = (try editor.readLine()).?;
    defer allocator.free(line);
    try std.testing.expectEqualStrings("echo hello", line);

    // Feed everything LineEditor drew into Ghostty's real VT state machine!
    term.feed(output.items);

    const plain = try term.plainViewportAlloc(allocator);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "echo hello") != null);

    // Bracketed paste should be turned on during editing and turned back off on Enter!
    try std.testing.expect(!term.isBracketedPaste());

    // Shell integration (OSC 133) was emitted by LineEditor and parsed by libghostty-vt!
    try std.testing.expect(term.prompt_phase != .unknown);
}

test "VirtualTerminal: bounded formatTailAlloc caps large scrollback to tail rows" {
    const allocator = std.testing.allocator;
    var term = try VirtualTerminal.create(allocator, .{ .cols = 60, .rows = 10 });
    defer term.destroy();

    var buf: [64]u8 = undefined;
    var i: usize = 1;
    while (i <= 120) : (i += 1) {
        const line = try std.fmt.bufPrint(&buf, "ROW-{d:0>3}\r\n", .{i});
        term.feed(line);
    }

    const tail = try term.formatTailAlloc(allocator, .plain, .none, false, 15);
    defer allocator.free(tail);

    try std.testing.expect(std.mem.indexOf(u8, tail, "ROW-120") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "ROW-001") == null);
}

test "VirtualTerminal: encodeNamedKeyAlloc adapts to DECCKM application cursor mode" {
    const allocator = std.testing.allocator;
    var term = try VirtualTerminal.create(allocator, .{ .cols = 80, .rows = 24 });
    defer term.destroy();

    const normal_up = try term.encodeNamedKeyAlloc(allocator, "arrow_up", .{});
    defer allocator.free(normal_up);
    try std.testing.expectEqualStrings("\x1b[A", normal_up);

    // Enable DECCKM (Application Cursor Keys, used by vim/htop/fzf/claude)
    term.feed("\x1b[?1h");
    const app_up = try term.encodeNamedKeyAlloc(allocator, "arrow_up", .{});
    defer allocator.free(app_up);
    try std.testing.expectEqualStrings("\x1bOA", app_up);

    const ctrl_c = try term.encodeNamedKeyAlloc(allocator, "c", .{ .ctrl = true });
    defer allocator.free(ctrl_c);
    try std.testing.expectEqualStrings("\x03", ctrl_c);
}

test "VirtualTerminal: bell callback fires and totalRows tracks scrollback growth" {
    const allocator = std.testing.allocator;
    const BellState = struct {
        fired: usize = 0,
        fn cb(ctx: ?*anyopaque) void {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            st.fired += 1;
        }
    };
    var st = BellState{};
    var term = try VirtualTerminal.create(allocator, .{
        .cols = 40,
        .rows = 6,
        .reply_ctx = &st,
        .bell_fn = &BellState.cb,
    });
    defer term.destroy();

    term.feed("hello\x07\r\n");
    for (0..12) |_| term.feed("line\r\n");

    try std.testing.expectEqual(@as(usize, 1), st.fired);
    try std.testing.expectEqual(@as(u64, 1), term.bell_count);
    try std.testing.expect(term.totalRows() > 6);
}

test "VirtualTerminal: focus reporting (1004), SGR mouse (1000/1006), and color scheme (2031)" {
    const allocator = std.testing.allocator;
    var term = try VirtualTerminal.create(allocator, .{ .cols = 80, .rows = 24 });
    defer term.destroy();

    // Off by default
    try std.testing.expect(!term.isFocusReporting());
    try std.testing.expect(!term.isMouseTracking());
    try std.testing.expect(term.encodeFocus(true) == null);

    // Enable mode 1004 (focus), mode 1000+1006 (SGR mouse), and mode 2031 (color scheme reports)
    term.feed("\x1b[?1004h\x1b[?1000h\x1b[?1006h\x1b[?2031h");
    try std.testing.expect(term.isFocusReporting());
    try std.testing.expect(term.isMouseTracking());
    try std.testing.expectEqualStrings("\x1b[I", term.encodeFocus(true).?);
    try std.testing.expectEqualStrings("\x1b[O", term.encodeFocus(false).?);

    var mbuf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[<64;10;5M", term.encodeMouseBuf(&mbuf, .wheel_up, 0, 10, 5).?);
    try std.testing.expectEqualStrings("\x1b[<0;12;8M", term.encodeMouseBuf(&mbuf, .press, 0, 12, 8).?);
    try std.testing.expectEqualStrings("\x1b[<0;12;8m", term.encodeMouseBuf(&mbuf, .release, 0, 12, 8).?);

    try std.testing.expectEqualStrings("\x1b[?997;2n", term.setColorScheme(.light).?);
    try std.testing.expectEqualStrings("\x1b[?997;1n", term.setColorScheme(.dark).?);
}

test "VirtualTerminal: clearScrollback preserves pwd, title, and bracketed paste; reverse search returns newest first" {
    const allocator = std.testing.allocator;
    var term = try VirtualTerminal.create(allocator, .{ .cols = 60, .rows = 8 });
    defer term.destroy();

    term.feed("\x1b]2;Claude Studio\x07\x1b]7;file://localhost/tmp/work\x07\x1b[?2004h");
    term.feed("ERR one\r\nOK two\r\nERR three\r\nERR four\r\n");

    var rev = try term.searchLinesFullAlloc(allocator, "err", 2, true);
    defer rev.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), rev.total_matches);
    try std.testing.expectEqual(@as(usize, 2), rev.matches.items.len);
    try std.testing.expect(std.mem.indexOf(u8, rev.matches.items[0].text, "four") != null);
    try std.testing.expect(std.mem.indexOf(u8, rev.matches.items[1].text, "three") != null);

    term.clearScrollback();
    try std.testing.expectEqualStrings("Claude Studio", term.getTitle());
    try std.testing.expect(std.mem.indexOf(u8, term.getPwd(), "/tmp/work") != null);
    try std.testing.expect(term.isBracketedPaste());
}

test "VirtualTerminal: formatHtmlLinesAlloc splits styled output into balanced per-row HTML" {
    const allocator = std.testing.allocator;
    var term = try VirtualTerminal.create(allocator, .{ .cols = 60, .rows = 6 });
    defer term.destroy();

    term.feed("\x1b[32mGREEN LINE 1\r\nGREEN LINE 2\x1b[0m\r\nPLAIN LINE 3");
    var lines = try term.formatHtmlLinesAlloc(allocator, false, 50);
    defer {
        for (lines.items) |l| allocator.free(l);
        lines.deinit(allocator);
    }

    try std.testing.expect(lines.items.len >= 3);
    try std.testing.expect(std.mem.indexOf(u8, lines.items[0], "GREEN LINE 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.items[1], "GREEN LINE 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.items[2], "PLAIN LINE 3") != null);
    // Every line must be self-contained (balanced divs, no raw unclosed wrapper).
    for (lines.items) |l| {
        try std.testing.expect(std.mem.indexOf(u8, l, "white-space: pre;") == null);
    }
}
