//! Wire protocol helpers for `dend` (newline-delimited JSON + base64 payloads).
//!
//! Designed to be ultra-minimal, zero-dependency, and trivial to consume from
//! both `den session` / `den --connect` (Zig) and `@stacksjs/realtime` (Bun/TS).

const std = @import("std");

pub const max_line_bytes: usize = 2 * 1024 * 1024;

pub const SnapshotFormat = enum {
    vt,
    html,
    plain,
    runs,

    pub fn fromSlice(s: []const u8) SnapshotFormat {
        if (std.mem.eql(u8, s, "html")) return .html;
        if (std.mem.eql(u8, s, "plain")) return .plain;
        if (std.mem.eql(u8, s, "runs")) return .runs;
        return .vt;
    }

    pub fn asSlice(self: SnapshotFormat) []const u8 {
        return switch (self) {
            .vt => "vt",
            .html => "html",
            .plain => "plain",
            .runs => "runs",
        };
    }
};

pub const SessionMeta = struct {
    id: []const u8,
    name: []const u8,
    cols: u16,
    rows: u16,
    cursor_x: u16,
    cursor_y: u16,
    cursor_visible: bool,
    cursor_style: []const u8 = "block",
    cursor_blink: bool = true,
    alt_screen: bool,
    bracketed_paste: bool,
    mouse_tracking: bool = false,
    focus_reporting: bool = false,
    pinned: bool = false,
    alive: bool,
    exit_code: ?i32,
    clients: usize,
    seq: u64,
    cwd: []const u8,
    title: []const u8,
    foreground_cmd: []const u8 = "",
    group: []const u8 = "",
    tab_id: []const u8 = "",
    restart_cmd: []const u8 = "",
    agent_state: []const u8,
    agent_app: []const u8,
    agent_progress: ?u8,
    progress_state: []const u8 = "none",
    progress: ?u8 = null,
    prompt_phase: []const u8,
    total_rows: usize = 0,
    scrollback_rows: usize = 0,
    bell_count: u64 = 0,
    last_exit_code: ?u8 = null,
    uptime_sec: i64 = 0,
    idle_sec: i64 = 0,
};

/// Append a JSON-escaped string (including surrounding quotes) to `out`.
pub fn appendJsonString(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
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

/// Append a `SessionMeta` JSON object to `out`.
pub fn appendSessionMetaJson(out: *std.ArrayList(u8), alloc: std.mem.Allocator, m: SessionMeta) !void {
    try out.appendSlice(alloc, "{\"id\":");
    try appendJsonString(out, alloc, m.id);
    try out.appendSlice(alloc, ",\"name\":");
    try appendJsonString(out, alloc, m.name);

    var num_buf: [320]u8 = undefined;
    const nums = try std.fmt.bufPrint(
        &num_buf,
        ",\"cols\":{d},\"rows\":{d},\"cursor\":{{\"x\":{d},\"y\":{d},\"visible\":{s},\"style\":\"{s}\",\"blink\":{s}}},\"alt_screen\":{s},\"bracketed_paste\":{s},\"mouse_tracking\":{s},\"focus_reporting\":{s},\"pinned\":{s},\"alive\":{s},\"clients\":{d},\"seq\":{d}",
        .{
            m.cols,
            m.rows,
            m.cursor_x,
            m.cursor_y,
            if (m.cursor_visible) "true" else "false",
            m.cursor_style,
            if (m.cursor_blink) "true" else "false",
            if (m.alt_screen) "true" else "false",
            if (m.bracketed_paste) "true" else "false",
            if (m.mouse_tracking) "true" else "false",
            if (m.focus_reporting) "true" else "false",
            if (m.pinned) "true" else "false",
            if (m.alive) "true" else "false",
            m.clients,
            m.seq,
        },
    );
    try out.appendSlice(alloc, nums);

    if (m.exit_code) |code| {
        const ec = try std.fmt.bufPrint(&num_buf, ",\"exit_code\":{d}", .{code});
        try out.appendSlice(alloc, ec);
    } else {
        try out.appendSlice(alloc, ",\"exit_code\":null");
    }

    try out.appendSlice(alloc, ",\"cwd\":");
    try appendJsonString(out, alloc, m.cwd);
    try out.appendSlice(alloc, ",\"title\":");
    try appendJsonString(out, alloc, m.title);
    try out.appendSlice(alloc, ",\"foreground_cmd\":");
    try appendJsonString(out, alloc, m.foreground_cmd);
    try out.appendSlice(alloc, ",\"group\":");
    try appendJsonString(out, alloc, m.group);
    try out.appendSlice(alloc, ",\"tab_id\":");
    try appendJsonString(out, alloc, m.tab_id);
    try out.appendSlice(alloc, ",\"restart_cmd\":");
    try appendJsonString(out, alloc, m.restart_cmd);
    try out.appendSlice(alloc, ",\"agent_state\":");
    try appendJsonString(out, alloc, m.agent_state);
    try out.appendSlice(alloc, ",\"agent_app\":");
    try appendJsonString(out, alloc, m.agent_app);

    if (m.agent_progress) |p| {
        const pr = try std.fmt.bufPrint(&num_buf, ",\"agent_progress\":{d}", .{p});
        try out.appendSlice(alloc, pr);
    } else {
        try out.appendSlice(alloc, ",\"agent_progress\":null");
    }

    try out.appendSlice(alloc, ",\"progress_state\":");
    try appendJsonString(out, alloc, m.progress_state);
    if (m.progress) |p| {
        const pr = try std.fmt.bufPrint(&num_buf, ",\"progress\":{d}", .{p});
        try out.appendSlice(alloc, pr);
    } else {
        try out.appendSlice(alloc, ",\"progress\":null");
    }

    try out.appendSlice(alloc, ",\"prompt_phase\":");
    try appendJsonString(out, alloc, m.prompt_phase);

    const extra_stats = try std.fmt.bufPrint(
        &num_buf,
        ",\"total_rows\":{d},\"scrollback_rows\":{d},\"bell_count\":{d},\"uptime_sec\":{d},\"idle_sec\":{d}",
        .{ m.total_rows, m.scrollback_rows, m.bell_count, @max(0, m.uptime_sec), @max(0, m.idle_sec) },
    );
    try out.appendSlice(alloc, extra_stats);

    if (m.last_exit_code) |lec| {
        const le = try std.fmt.bufPrint(&num_buf, ",\"last_exit_code\":{d}", .{lec});
        try out.appendSlice(alloc, le);
    } else {
        try out.appendSlice(alloc, ",\"last_exit_code\":null");
    }

    try out.append(alloc, '}');
}

/// Base64-encode `raw` directly into a newly allocated slice.
pub fn encodeBase64Alloc(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const out = try alloc.alloc(u8, enc.calcSize(raw.len));
    _ = enc.encode(out, raw);
    return out;
}

/// Base64-decode `b64` into a newly allocated slice.
pub fn decodeBase64Alloc(alloc: std.mem.Allocator, b64: []const u8) ![]u8 {
    const dec = std.base64.standard.Decoder;
    const size = try dec.calcSizeForSlice(b64);
    const out = try alloc.alloc(u8, size);
    errdefer alloc.free(out);
    try dec.decode(out, b64);
    return out;
}

/// Resolve the default Unix socket path (`$DEN_DAEMON_SOCK`, `$XDG_RUNTIME_DIR/den/dend.sock`, or `/tmp/den-$UID/dend.sock`).
pub fn defaultSocketPathAlloc(alloc: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("DEN_DAEMON_SOCK")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return alloc.dupe(u8, s);
    }
    if (std.c.getenv("XDG_RUNTIME_DIR")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return std.fmt.allocPrint(alloc, "{s}/den/dend.sock", .{s});
    }
    const uid = std.c.getuid();
    return std.fmt.allocPrint(alloc, "/tmp/den-{d}/dend.sock", .{uid});
}

test "protocol: SessionMeta JSON serialization and base64 roundtrip" {
    const alloc = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    try appendSessionMetaJson(&buf, alloc, .{
        .id = "s1",
        .name = "Claude \"Code\"",
        .cols = 120,
        .rows = 36,
        .cursor_x = 4,
        .cursor_y = 2,
        .cursor_visible = true,
        .alt_screen = false,
        .bracketed_paste = true,
        .alive = true,
        .exit_code = null,
        .clients = 2,
        .seq = 9,
        .cwd = "/Users/chris/code/storefront",
        .title = "Claude Code",
        .agent_state = "working",
        .agent_app = "claude",
        .agent_progress = 65,
        .prompt_phase = "running",
    });

    // Must parse as valid JSON!
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, buf.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("s1", parsed.value.object.get("id").?.string);
    try std.testing.expectEqualStrings("Claude \"Code\"", parsed.value.object.get("name").?.string);
    try std.testing.expectEqualStrings("working", parsed.value.object.get("agent_state").?.string);

    const b64 = try encodeBase64Alloc(alloc, "\x1b[32mhello\x1b[0m");
    defer alloc.free(b64);
    const dec = try decodeBase64Alloc(alloc, b64);
    defer alloc.free(dec);
    try std.testing.expectEqualStrings("\x1b[32mhello\x1b[0m", dec);
}
