//! `dend` — Persistent PTY + `libghostty-vt` session multiplexer server.
//!
//! Architecture:
//! - Single-threaded non-blocking `poll()` event loop (zero locks, minimal RSS,
//!   ~0% idle CPU).
//! - Each session owns a real POSIX PTY + a headless `libghostty-vt`
//!   `VirtualTerminal` that tracks grid, scrollback, reflow, colors, cursor,
//!   OSC 0/2 title, OSC 7 cwd, OSC 133 semantic prompts, and OSC 7501 agent
//!   program status (working/idle/blocked/done/error).
//! - Multiple clients (terminal `den session attach`, desktop Craft, mobile iOS,
//!   web via Stacks realtime bridge) can attach to the same pane simultaneously:
//!   - `"vt"` subscribers receive a `libghostty-vt` VT state snapshot on attach
//!     followed by immediate raw PTY output chunks.
//!   - `"html"` / `"plain"` subscribers receive coalesced (~60fps max) styled
//!     snapshots rendered natively by `libghostty-vt`'s formatter.

const std = @import("std");
const posix = std.posix;
const builtin = @import("builtin");
const vt_mod = @import("../vt/terminal.zig");
const pty_mod = @import("pty.zig");
const proto = @import("protocol.zig");
const mdns_mod = @import("mdns.zig");
const workspace_mod = @import("workspace.zig");

const VirtualTerminal = vt_mod.VirtualTerminal;
const PtyProcess = pty_mod.PtyProcess;
const SnapshotFormat = proto.SnapshotFormat;

extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern "c" fn mkdir(path: [*:0]const u8, mode: std.c.mode_t) c_int;
extern "c" fn chmod(path: [*:0]const u8, mode: std.c.mode_t) c_int;
extern "c" fn unlink(path: [*:0]const u8) c_int;

const O_NONBLOCK_C: c_int = switch (builtin.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => 0x0004,
    .linux => 0x0800,
    else => 0x0800,
};
const F_GETFL_C: c_int = 3;
const F_SETFL_C: c_int = 4;
const F_SETFD_C: c_int = 2;
const FD_CLOEXEC_C: c_int = 1;

const max_sessions: usize = 64;
const max_clients: usize = 128;
const max_client_outbuf: usize = 8 * 1024 * 1024; // 8 MiB slow-consumer cap
const max_input_bytes: usize = 64 * 1024; // 64 KiB cap per single input write
const frame_interval_ms: i64 = 16; // ~60 FPS ceiling for HTML/plain frame broadcasts
const live_frame_tail_lines: usize = 250; // Bounded tail rows for O(1) live streaming
const unauth_timeout_ms: i64 = 5000; // Drop unauthenticated TCP/socket clients after 5s

fn monotonicMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) == 0) {
        return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
    }
    return 0;
}

var stop_requested: std.atomic.Value(bool) = .init(false);

fn handleSignal(_: std.c.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

pub const Config = struct {
    /// Unix socket path (null to disable Unix listener).
    unix_path: ?[]const u8 = null,
    /// Optional TCP bind IPv4 + port (e.g. 127.0.0.1:7878).
    tcp_ip: ?[4]u8 = null,
    tcp_port: u16 = 7878,
    /// Shared auth token. Mandatory on TCP; optional on Unix socket if empty.
    auth_token: []const u8 = "",
    /// Default shell executable for newly created sessions.
    default_shell: ?[]const u8 = null,
    /// Optional idle auto-shutdown timeout in seconds (0 = run forever).
    idle_timeout_sec: i64 = 0,
    /// Optional workspace snapshot file path for crash-resilient save/restore.
    workspace_path: ?[]const u8 = null,
    /// Restore panes from `workspace_path` on startup.
    restore_workspace: bool = false,
    /// Advertise `_den._tcp` over native macOS Bonjour / mDNS when TCP is bound.
    advertise_mdns: bool = false,
    /// Optional mDNS service display name (defaults to host name).
    mdns_name: ?[]const u8 = null,
};

const Subscription = struct {
    session_id: []u8,
    format: SnapshotFormat,
    unwrap: bool = false,
    diff: bool = false,
};

const Client = struct {
    fd: posix.fd_t,
    authenticated: bool,
    connected_ms: i64 = 0,
    wants_events: bool = false,
    read_buf: std.ArrayList(u8) = .empty,
    write_buf: std.ArrayList(u8) = .empty,
    write_offset: usize = 0,
    subs: std.ArrayList(Subscription) = .empty,
    closed: bool = false,

    fn deinit(self: *Client, alloc: std.mem.Allocator) void {
        if (self.fd >= 0) _ = std.c.close(self.fd);
        self.read_buf.deinit(alloc);
        self.write_buf.deinit(alloc);
        for (self.subs.items) |sub| alloc.free(sub.session_id);
        self.subs.deinit(alloc);
    }

    fn enqueue(self: *Client, alloc: std.mem.Allocator, data: []const u8) void {
        self.enqueueWithReqId(alloc, data, null);
    }

    fn enqueueWithReqId(self: *Client, alloc: std.mem.Allocator, data: []const u8, req_id: ?i64) void {
        if (self.closed) return;
        const pending = self.write_buf.items.len - self.write_offset;
        if (pending + data.len + 32 > max_client_outbuf) {
            // Drop slow consumer rather than blowing daemon RAM.
            self.closed = true;
            return;
        }
        if (req_id) |rid| {
            // Inject `"req_id":<rid>` cleanly right before the closing `}\n` of any JSON object line.
            if (data.len >= 3 and data[0] == '{' and data[data.len - 2] == '}' and data[data.len - 1] == '\n') {
                var id_buf: [40]u8 = undefined;
                const suffix = std.fmt.bufPrint(&id_buf, ",\"req_id\":{d}}}\n", .{rid}) catch {
                    self.closed = true;
                    return;
                };
                self.write_buf.appendSlice(alloc, data[0 .. data.len - 2]) catch {
                    self.closed = true;
                    return;
                };
                self.write_buf.appendSlice(alloc, suffix) catch {
                    self.closed = true;
                    return;
                };
                return;
            }
        }
        self.write_buf.appendSlice(alloc, data) catch {
            self.closed = true;
        };
    }

    fn flushWrites(self: *Client, alloc: std.mem.Allocator) void {
        while (!self.closed and self.write_offset < self.write_buf.items.len) {
            const slice = self.write_buf.items[self.write_offset..];
            const n = std.c.write(self.fd, slice.ptr, slice.len);
            if (n < 0) {
                const e = posix.errno(n);
                if (e == .INTR) continue;
                if (e == .AGAIN) return;
                self.closed = true;
                return;
            }
            if (n == 0) {
                self.closed = true;
                return;
            }
            self.write_offset += @intCast(n);
        }
        if (self.write_offset >= self.write_buf.items.len) {
            self.write_buf.clearRetainingCapacity();
            self.write_offset = 0;
            // Reclaim memory after large snapshot/paste bursts so daemon RSS stays minimal.
            if (self.write_buf.capacity > 64 * 1024) {
                self.write_buf.shrinkAndFree(alloc, 0);
            }
        } else if (self.write_offset > 64 * 1024) {
            const remaining = self.write_buf.items.len - self.write_offset;
            std.mem.copyForwards(u8, self.write_buf.items[0..remaining], self.write_buf.items[self.write_offset..]);
            self.write_buf.items.len = remaining;
            self.write_offset = 0;
        }
    }

    fn hasPendingWrite(self: *const Client) bool {
        return !self.closed and self.write_offset < self.write_buf.items.len;
    }

    fn subscribe(self: *Client, alloc: std.mem.Allocator, session_id: []const u8, fmt: SnapshotFormat, unwrap: bool, diff: bool) !void {
        for (self.subs.items) |*s| {
            if (std.mem.eql(u8, s.session_id, session_id)) {
                s.format = fmt;
                s.unwrap = unwrap;
                s.diff = diff;
                return;
            }
        }
        try self.subs.append(alloc, .{
            .session_id = try alloc.dupe(u8, session_id),
            .format = fmt,
            .unwrap = unwrap,
            .diff = diff,
        });
    }

    fn unsubscribe(self: *Client, alloc: std.mem.Allocator, session_id: []const u8) bool {
        for (self.subs.items, 0..) |s, i| {
            if (std.mem.eql(u8, s.session_id, session_id)) {
                alloc.free(s.session_id);
                _ = self.subs.swapRemove(i);
                return true;
            }
        }
        return false;
    }

    fn findSub(self: *const Client, session_id: []const u8) ?Subscription {
        for (self.subs.items) |s| {
            if (std.mem.eql(u8, s.session_id, session_id)) return s;
        }
        return null;
    }
};

const OwnedEnvPair = struct {
    key: []u8,
    value: []u8,
};

const Pane = struct {
    id: []u8,
    name: []u8,
    spawn_shell: ?[]u8 = null,
    spawn_cmd: ?[]u8 = null,
    spawn_cwd: ?[]u8 = null,
    group: ?[]u8 = null,
    tab_id: ?[]u8 = null,
    restart_cmd: ?[]u8 = null,
    spawn_env: std.ArrayList(OwnedEnvPair) = .empty,
    server: *Server,
    pty: PtyProcess,
    vt: *VirtualTerminal,
    seq: u64 = 0,
    dirty_frame: bool = false,
    last_frame_ms: i64 = 0,
    created_ms: i64 = 0,
    last_output_ms: i64 = 0,
    last_frame_hashes: [4]u64 = .{ 0, 0, 0, 0 },
    has_frame_hash: [4]bool = .{ false, false, false, false },
    prev_line_hashes: [2]std.ArrayList(u64) = .{ .empty, .empty },
    prev_runs_hashes: std.ArrayList(u64) = .empty,
    last_title_seq: u64 = 0,
    last_pwd_seq: u64 = 0,
    last_status_seq: u64 = 0,
    last_progress_seq: u64 = 0,
    last_prompt_phase: vt_mod.PromptPhase = .unknown,
    last_cmd_exit_code: ?u8 = null,
    last_alt_screen: bool = false,
    last_mouse_tracking: bool = false,
    pinned: bool = false,
    fg_cmd_buf: [64]u8 = undefined,
    fg_cmd_len: usize = 0,
    os_cwd_buf: [512]u8 = undefined,
    os_cwd_len: usize = 0,
    last_proc_poll_ms: i64 = 0,

    fn create(
        alloc: std.mem.Allocator,
        srv: *Server,
        id_str: []const u8,
        name_str: []const u8,
        spawn_opts: PtyProcess.SpawnOptions,
    ) !*Pane {
        const self = try alloc.create(Pane);
        errdefer alloc.destroy(self);

        const id_copy = try alloc.dupe(u8, id_str);
        errdefer alloc.free(id_copy);

        const name_copy = try alloc.dupe(u8, name_str);
        errdefer alloc.free(name_copy);

        const shell_copy: ?[]u8 = if (spawn_opts.shell) |s| (if (s.len > 0) try alloc.dupe(u8, s) else null) else null;
        errdefer if (shell_copy) |s| alloc.free(s);

        const cmd_copy: ?[]u8 = if (spawn_opts.cmd) |c| (if (c.len > 0) try alloc.dupe(u8, c) else null) else null;
        errdefer if (cmd_copy) |c| alloc.free(c);

        const cwd_copy: ?[]u8 = if (spawn_opts.cwd) |d| (if (d.len > 0) try alloc.dupe(u8, d) else null) else null;
        errdefer if (cwd_copy) |d| alloc.free(d);

        var env_copies = std.ArrayList(OwnedEnvPair).empty;
        errdefer {
            for (env_copies.items) |p| {
                alloc.free(p.key);
                alloc.free(p.value);
            }
            env_copies.deinit(alloc);
        }
        for (spawn_opts.extra_env) |pair| {
            if (env_copies.items.len >= 32) break;
            const k = try alloc.dupe(u8, pair.key);
            errdefer alloc.free(k);
            const v = try alloc.dupe(u8, pair.value);
            try env_copies.append(alloc, .{ .key = k, .value = v });
        }

        var opts = spawn_opts;
        opts.session_id = id_copy;
        var pty = try PtyProcess.spawn(alloc, opts);
        errdefer pty.terminateAndClose();

        const now = monotonicMs();
        self.* = .{
            .id = id_copy,
            .name = name_copy,
            .spawn_shell = shell_copy,
            .spawn_cmd = cmd_copy,
            .spawn_cwd = cwd_copy,
            .spawn_env = env_copies,
            .server = srv,
            .pty = pty,
            .vt = undefined,
            .created_ms = now,
            .last_output_ms = now,
        };

        const scrollback_bytes = resolveMaxScrollbackBytes();
        self.vt = try VirtualTerminal.create(alloc, .{
            .cols = spawn_opts.cols,
            .rows = spawn_opts.rows,
            .max_scrollback_bytes = scrollback_bytes,
            .reply_fn = &onPtyReply,
            .reply_ctx = self,
            .notify_fn = &onNotify,
            .clipboard_fn = &onClipboard,
            .bell_fn = &onBell,
        });
        return self;
    }

    fn destroy(self: *Pane, alloc: std.mem.Allocator) void {
        self.pty.terminateAndClose();
        self.vt.destroy();
        if (self.spawn_shell) |s| alloc.free(s);
        if (self.spawn_cmd) |c| alloc.free(c);
        if (self.spawn_cwd) |d| alloc.free(d);
        if (self.group) |g| alloc.free(g);
        if (self.tab_id) |t| alloc.free(t);
        if (self.restart_cmd) |r| alloc.free(r);
        for (self.spawn_env.items) |p| {
            alloc.free(p.key);
            alloc.free(p.value);
        }
        self.spawn_env.deinit(alloc);
        self.prev_line_hashes[0].deinit(alloc);
        self.prev_line_hashes[1].deinit(alloc);
        self.prev_runs_hashes.deinit(alloc);
        alloc.free(self.id);
        alloc.free(self.name);
        alloc.destroy(self);
    }

    fn spawnEnvSlice(self: *const Pane, buf: *[32]PtyProcess.EnvPair) []const PtyProcess.EnvPair {
        const count = @min(self.spawn_env.items.len, buf.len);
        for (self.spawn_env.items[0..count], 0..) |p, idx| {
            buf[idx] = .{ .key = p.key, .value = p.value };
        }
        return buf[0..count];
    }

    fn restart(self: *Pane, alloc: std.mem.Allocator) !void {
        const cols = self.vt.cols();
        const rows = self.vt.rows();
        const cur_pwd = self.vt.getPwd();
        const effective_cwd: ?[]const u8 = if (cur_pwd.len > 0) cur_pwd else self.spawn_cwd;
        var env_buf: [32]PtyProcess.EnvPair = undefined;

        self.pty.terminateAndClose();
        self.vt.fullReset();
        self.pty = try PtyProcess.spawn(alloc, .{
            .shell = self.spawn_shell,
            .cmd = self.restart_cmd orelse self.spawn_cmd,
            .cwd = effective_cwd,
            .cols = cols,
            .rows = rows,
            .session_id = self.id,
            .extra_env = self.spawnEnvSlice(&env_buf),
        });
        self.seq +|= 1;
        self.dirty_frame = true;
        self.last_frame_ms = 0;
        self.has_frame_hash = .{ false, false, false, false };
        self.prev_line_hashes[0].clearRetainingCapacity();
        self.prev_line_hashes[1].clearRetainingCapacity();
        self.prev_runs_hashes.clearRetainingCapacity();
        const now = monotonicMs();
        self.created_ms = now;
        self.last_output_ms = now;
    }

    fn onPtyReply(ctx: ?*anyopaque, data: []const u8) void {
        const self: *Pane = @ptrCast(@alignCast(ctx.?));
        if (self.pty.alive and self.pty.master_fd >= 0) {
            self.pty.writeAll(data) catch {};
        }
    }

    fn onNotify(ctx: ?*anyopaque, title: []const u8, body: []const u8) void {
        const self: *Pane = @ptrCast(@alignCast(ctx.?));
        self.server.broadcastNotification(self, title, body);
    }

    fn onClipboard(ctx: ?*anyopaque, text: []const u8) void {
        const self: *Pane = @ptrCast(@alignCast(ctx.?));
        self.server.broadcastClipboard(self, text);
    }

    fn onBell(ctx: ?*anyopaque) void {
        const self: *Pane = @ptrCast(@alignCast(ctx.?));
        self.server.broadcastBell(self);
    }

    fn fgCmd(self: *const Pane) []const u8 {
        return self.fg_cmd_buf[0..self.fg_cmd_len];
    }

    fn effectiveCwd(self: *const Pane) []const u8 {
        const osc_pwd = self.vt.getPwd();
        if (osc_pwd.len > 0) return osc_pwd;
        if (self.os_cwd_len > 0) return self.os_cwd_buf[0..self.os_cwd_len];
        return self.spawn_cwd orelse "";
    }

    /// Periodically refresh OS-level foreground process name & cwd fallback (~1Hz).
    /// Returns true if either changed so connected clients get live icon/path updates.
    fn refreshProcessInfo(self: *Pane, now_ms: i64) bool {
        if (!self.pty.alive) return false;
        if (self.last_proc_poll_ms != 0 and now_ms - self.last_proc_poll_ms < 1000) return false;
        self.last_proc_poll_ms = now_ms;

        var changed = false;
        var name_tmp: [64]u8 = undefined;
        const next_fg = self.pty.foregroundProcessName(&name_tmp);
        if (!std.mem.eql(u8, self.fgCmd(), next_fg)) {
            @memcpy(self.fg_cmd_buf[0..next_fg.len], next_fg);
            self.fg_cmd_len = next_fg.len;
            changed = true;
        }

        if (self.vt.getPwd().len == 0) {
            var cwd_tmp: [512]u8 = undefined;
            const next_cwd = self.pty.liveWorkingDir(&cwd_tmp);
            if (!std.mem.eql(u8, self.os_cwd_buf[0..self.os_cwd_len], next_cwd)) {
                @memcpy(self.os_cwd_buf[0..next_cwd.len], next_cwd);
                self.os_cwd_len = next_cwd.len;
                changed = true;
            }
        }
        return changed;
    }

    fn meta(self: *const Pane, client_count: usize) proto.SessionMeta {
        const cur = self.vt.cursor();
        const effective_progress = self.vt.progress_value orelse self.vt.program_status.progress;
        const now_ms = monotonicMs();
        const up_sec = if (now_ms > self.created_ms) @divTrunc(now_ms - self.created_ms, 1000) else 0;
        const idle_s = if (now_ms > self.last_output_ms) @divTrunc(now_ms - self.last_output_ms, 1000) else 0;
        return .{
            .id = self.id,
            .name = self.name,
            .cols = self.vt.cols(),
            .rows = self.vt.rows(),
            .cursor_x = cur.x,
            .cursor_y = cur.y,
            .cursor_visible = cur.visible,
            .cursor_style = self.vt.cursorStyle(),
            .cursor_blink = self.vt.cursorBlink(),
            .alt_screen = self.vt.isAltScreen(),
            .bracketed_paste = self.vt.isBracketedPaste(),
            .mouse_tracking = self.vt.isMouseTracking(),
            .focus_reporting = self.vt.isFocusReporting(),
            .pinned = self.pinned,
            .alive = self.pty.alive,
            .exit_code = self.pty.exit_code,
            .clients = client_count,
            .seq = self.seq,
            .cwd = self.effectiveCwd(),
            .title = self.vt.getTitle(),
            .foreground_cmd = self.fgCmd(),
            .group = self.group orelse "",
            .tab_id = self.tab_id orelse "",
            .restart_cmd = self.restart_cmd orelse "",
            .agent_state = self.vt.program_status.state.asSlice(),
            .agent_app = self.vt.program_status.app(),
            .agent_progress = self.vt.program_status.progress,
            .progress_state = self.vt.progress_state.asSlice(),
            .progress = effective_progress,
            .prompt_phase = self.vt.prompt_phase.asSlice(),
            .total_rows = self.vt.totalRows(),
            .scrollback_rows = self.vt.scrollbackRows(),
            .bell_count = self.vt.bell_count,
            .last_exit_code = self.vt.last_exit_code,
            .uptime_sec = up_sec,
            .idle_sec = idle_s,
        };
    }

    fn metaChanged(self: *Pane) bool {
        const cur_alt = self.vt.isAltScreen();
        const cur_mouse = self.vt.isMouseTracking();
        const changed = self.vt.title_seq != self.last_title_seq or
            self.vt.pwd_seq != self.last_pwd_seq or
            self.vt.status_seq != self.last_status_seq or
            self.vt.progress_seq != self.last_progress_seq or
            self.vt.prompt_phase != self.last_prompt_phase or
            self.vt.last_exit_code != self.last_cmd_exit_code or
            cur_alt != self.last_alt_screen or
            cur_mouse != self.last_mouse_tracking;
        if (changed) {
            self.last_title_seq = self.vt.title_seq;
            self.last_pwd_seq = self.vt.pwd_seq;
            self.last_status_seq = self.vt.status_seq;
            self.last_progress_seq = self.vt.progress_seq;
            self.last_prompt_phase = self.vt.prompt_phase;
            self.last_cmd_exit_code = self.vt.last_exit_code;
            self.last_alt_screen = cur_alt;
            self.last_mouse_tracking = cur_mouse;
        }
        return changed;
    }
};

const PendingPrompt = struct {
    id: []u8,
    requester: *Client,
    req_id: ?i64 = null,
    created_ms: i64 = 0,
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    config: Config,
    unix_fd: posix.fd_t = -1,
    tcp_fd: posix.fd_t = -1,
    panes: std.ArrayList(*Pane) = .empty,
    clients: std.ArrayList(*Client) = .empty,
    pending_prompts: std.ArrayList(PendingPrompt) = .empty,
    next_id: u64 = 1,
    next_prompt_id: u64 = 1,
    started_ms: i64 = 0,
    last_activity_ms: i64 = 0,
    frames_sent: u64 = 0,
    frames_deduped: u64 = 0,
    auth_failures: u64 = 0,
    active_req_id: ?i64 = null,
    mdns: mdns_mod.MdnsAdvertiser = .{},
    workspace_dirty: bool = false,
    last_workspace_save_ms: i64 = 0,

    fn reply(self: *Server, client: *Client, data: []const u8) void {
        client.enqueueWithReqId(self.allocator, data, self.active_req_id);
    }

    pub fn init(allocator: std.mem.Allocator, config: Config) !Server {
        if (comptime builtin.os.tag == .windows) return error.UnsupportedPlatform;

        const now = monotonicMs();
        var self = Server{
            .allocator = allocator,
            .config = config,
            .started_ms = now,
            .last_activity_ms = now,
        };
        errdefer self.deinit();

        // Install signal handlers for clean shutdown + ignore SIGPIPE.
        installSignals();

        if (config.unix_path) |path| {
            self.unix_fd = try bindUnixSocket(allocator, path);
        }
        if (config.tcp_ip) |ip| {
            self.tcp_fd = try bindTcpSocket(ip, config.tcp_port);
            if (config.advertise_mdns) {
                self.mdns = mdns_mod.MdnsAdvertiser.start(allocator, config.mdns_name, config.tcp_port);
            }
        }
        if (self.unix_fd < 0 and self.tcp_fd < 0) return error.NoListenerConfigured;

        if (config.restore_workspace) {
            _ = self.restoreWorkspaceFromDisk() catch 0;
        }

        return self;
    }

    pub fn deinit(self: *Server) void {
        // Persist active workspace cleanly before shutting down panes.
        if (self.panes.items.len > 0) {
            self.saveWorkspaceToDisk() catch {};
        }
        self.mdns.stop();
        for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
        self.pending_prompts.deinit(self.allocator);
        for (self.clients.items) |c| {
            c.deinit(self.allocator);
            self.allocator.destroy(c);
        }
        self.clients.deinit(self.allocator);

        for (self.panes.items) |p| p.destroy(self.allocator);
        self.panes.deinit(self.allocator);

        if (self.unix_fd >= 0) {
            _ = std.c.close(self.unix_fd);
            self.unix_fd = -1;
            if (self.config.unix_path) |path| {
                if (self.allocator.dupeSentinel(u8, path, 0)) |z| {
                    defer self.allocator.free(z);
                    _ = unlink(z.ptr);
                } else |_| {}
            }
        }
        if (self.tcp_fd >= 0) {
            _ = std.c.close(self.tcp_fd);
            self.tcp_fd = -1;
        }
    }

    pub fn run(self: *Server) !void {
        var pollfds = std.ArrayList(posix.pollfd).empty;
        defer pollfds.deinit(self.allocator);

        var read_buf: [16384]u8 = undefined;

        while (!stop_requested.load(.acquire)) {
            pollfds.clearRetainingCapacity();

            const unix_idx: ?usize = if (self.unix_fd >= 0) blk: {
                const idx = pollfds.items.len;
                try pollfds.append(self.allocator, .{ .fd = self.unix_fd, .events = posix.POLL.IN, .revents = 0 });
                break :blk idx;
            } else null;

            const tcp_idx: ?usize = if (self.tcp_fd >= 0) blk: {
                const idx = pollfds.items.len;
                try pollfds.append(self.allocator, .{ .fd = self.tcp_fd, .events = posix.POLL.IN, .revents = 0 });
                break :blk idx;
            } else null;

            const pane_start = pollfds.items.len;
            const pane_count = self.panes.items.len;
            var any_dirty = false;
            for (self.panes.items[0..pane_count]) |pane| {
                if (pane.dirty_frame) any_dirty = true;
                try pollfds.append(self.allocator, .{
                    .fd = if (pane.pty.master_fd >= 0) pane.pty.master_fd else -1,
                    .events = posix.POLL.IN,
                    .revents = 0,
                });
            }

            const client_start = pollfds.items.len;
            const client_count = self.clients.items.len;
            for (self.clients.items[0..client_count]) |client| {
                var ev: i16 = posix.POLL.IN;
                if (client.hasPendingWrite()) ev |= posix.POLL.OUT;
                try pollfds.append(self.allocator, .{
                    .fd = client.fd,
                    .events = ev,
                    .revents = 0,
                });
            }

            // 16ms (~60fps) while coalescing frames; 250ms when idle.
            const timeout_ms: i32 = if (any_dirty) 16 else 250;
            _ = posix.poll(pollfds.items, timeout_ms) catch |err| {
                if (err == error.Interrupted) continue;
                return err;
            };

            // 1. Accept new Unix clients
            if (unix_idx) |idx| {
                if ((pollfds.items[idx].revents & posix.POLL.IN) != 0) {
                    self.acceptClients(self.unix_fd, self.config.auth_token.len == 0);
                }
            }

            // 2. Accept new TCP clients (always require auth)
            if (tcp_idx) |idx| {
                if ((pollfds.items[idx].revents & posix.POLL.IN) != 0) {
                    self.acceptClients(self.tcp_fd, false);
                }
            }

            // 3. Drain PTY outputs -> feed libghostty-vt -> broadcast to subscribers
            for (self.panes.items[0..pane_count], 0..) |pane, i| {
                const rev = pollfds.items[pane_start + i].revents;
                if ((rev & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) != 0) {
                    self.drainPaneOutput(pane, &read_buf);
                }
                if (pane.pty.pollExit()) {
                    // Drain any final bytes buffered in kernel PTY before closing master_fd.
                    if (pane.pty.master_fd >= 0) self.drainPaneOutput(pane, &read_buf);
                    pane.pty.closeMaster();
                    self.broadcastExit(pane);
                    self.broadcastMeta(pane);
                } else if (!pane.pty.alive and pane.pty.master_fd >= 0) {
                    pane.pty.closeMaster();
                }
            }

            // 4. Handle client reads & flush pending writes
            for (self.clients.items[0..client_count], 0..) |client, i| {
                const rev = pollfds.items[client_start + i].revents;
                if ((rev & (posix.POLL.ERR | posix.POLL.NVAL)) != 0) {
                    client.closed = true;
                    continue;
                }
                if ((rev & posix.POLL.OUT) != 0) {
                    client.flushWrites(self.allocator);
                }
                if ((rev & (posix.POLL.IN | posix.POLL.HUP)) != 0) {
                    self.readClientData(client, &read_buf);
                }
            }

            // 5. Flush coalesced HTML/plain frames at <= 60 FPS (16ms ceiling) + refresh OS process metadata (~1Hz)
            const now_ms = monotonicMs();
            for (self.panes.items) |pane| {
                if (pane.dirty_frame and (pane.last_frame_ms == 0 or now_ms - pane.last_frame_ms >= frame_interval_ms)) {
                    pane.dirty_frame = false;
                    pane.last_frame_ms = now_ms;
                    self.broadcastRenderedFrames(pane);
                }
                const proc_changed = pane.refreshProcessInfo(now_ms);
                if (pane.metaChanged() or proc_changed) {
                    self.broadcastMeta(pane);
                }
            }

            if (self.workspace_dirty and (self.last_workspace_save_ms == 0 or now_ms - self.last_workspace_save_ms >= 2000)) {
                self.workspace_dirty = false;
                self.last_workspace_save_ms = now_ms;
                self.saveWorkspaceToDisk() catch {};
            }

            if (self.panes.items.len > 0 or self.clients.items.len > 0) {
                self.last_activity_ms = now_ms;
            } else if (self.config.idle_timeout_sec > 0 and now_ms - self.last_activity_ms >= self.config.idle_timeout_sec * 1000) {
                break;
            }

            // 6. Sweep closed or unauthenticated-timed-out clients
            var ci: usize = 0;
            while (ci < self.clients.items.len) {
                const c = self.clients.items[ci];
                if (!c.authenticated and c.connected_ms > 0 and now_ms - c.connected_ms >= unauth_timeout_ms) {
                    c.closed = true;
                }
                if (c.closed) {
                    var pi: usize = 0;
                    while (pi < self.pending_prompts.items.len) {
                        if (self.pending_prompts.items[pi].requester == c) {
                            self.allocator.free(self.pending_prompts.items[pi].id);
                            _ = self.pending_prompts.swapRemove(pi);
                        } else {
                            pi += 1;
                        }
                    }
                    c.deinit(self.allocator);
                    self.allocator.destroy(c);
                    _ = self.clients.swapRemove(ci);
                } else {
                    c.flushWrites(self.allocator);
                    ci += 1;
                }
            }
        }
    }

    fn acceptClients(self: *Server, listen_fd: posix.fd_t, auto_auth: bool) void {
        while (self.clients.items.len < max_clients) {
            const conn = std.c.accept(listen_fd, null, null);
            if (conn < 0) return;
            setNonBlockingCloexec(conn);

            const client = self.allocator.create(Client) catch {
                _ = std.c.close(conn);
                return;
            };
            client.* = .{
                .fd = conn,
                .authenticated = auto_auth,
                .connected_ms = monotonicMs(),
            };
            self.clients.append(self.allocator, client) catch {
                client.deinit(self.allocator);
                self.allocator.destroy(client);
                return;
            };
        }
    }

    fn drainPaneOutput(self: *Server, pane: *Pane, buf: []u8) void {
        // Bound per-tick drain so one chatty pane cannot starve other panes/clients.
        var chunks: usize = 0;
        while (chunks < 16) : (chunks += 1) {
            const maybe_n = pane.pty.readNonBlocking(buf);
            const n = maybe_n orelse break;
            if (n == 0) {
                if (pane.pty.pollExit()) {
                    pane.pty.closeMaster();
                    self.broadcastExit(pane);
                    self.broadcastMeta(pane);
                } else if (!pane.pty.alive) {
                    pane.pty.closeMaster();
                }
                break;
            }
            const data = buf[0..n];
            pane.vt.feed(data);
            pane.seq +|= 1;
            pane.last_output_ms = monotonicMs();
            pane.dirty_frame = true;

            // Immediately forward raw VT bytes to "vt" subscribers for native latency.
            self.broadcastRawOutput(pane, data);
        }
    }

    fn readClientData(self: *Server, client: *Client, buf: []u8) void {
        while (!client.closed) {
            const n = std.c.read(client.fd, buf.ptr, buf.len);
            if (n < 0) {
                const e = posix.errno(n);
                if (e == .INTR) continue;
                if (e == .AGAIN) break;
                client.closed = true;
                return;
            }
            if (n == 0) {
                client.closed = true;
                return;
            }
            if (client.read_buf.items.len + @as(usize, @intCast(n)) > proto.max_line_bytes) {
                client.closed = true;
                return;
            }
            client.read_buf.appendSlice(self.allocator, buf[0..@intCast(n)]) catch {
                client.closed = true;
                return;
            };

            // Process complete newline-delimited JSON lines.
            while (std.mem.indexOfScalar(u8, client.read_buf.items, '\n')) |nl| {
                const line_copy = self.allocator.dupe(u8, std.mem.trim(u8, client.read_buf.items[0..nl], "\r ")) catch {
                    client.closed = true;
                    return;
                };
                defer self.allocator.free(line_copy);

                const remaining = client.read_buf.items.len - (nl + 1);
                if (remaining > 0) {
                    std.mem.copyForwards(u8, client.read_buf.items[0..remaining], client.read_buf.items[nl + 1 ..]);
                }
                client.read_buf.items.len = remaining;
                if (remaining == 0 and client.read_buf.capacity > 64 * 1024) {
                    client.read_buf.shrinkAndFree(self.allocator, 0);
                }

                if (line_copy.len > 0) {
                    self.handleCommand(client, line_copy);
                }
                if (client.closed) return;
            }
        }
    }

    fn handleCommand(self: *Server, client: *Client, line: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch {
            self.sendError(client, "invalid_json");
            return;
        };
        defer parsed.deinit();

        if (parsed.value != .object) {
            self.sendError(client, "expected_object");
            return;
        }
        const obj = parsed.value.object;
        self.active_req_id = getInt(obj, "req_id");
        defer self.active_req_id = null;

        const op_val = obj.get("op") orelse {
            self.sendError(client, "missing_op");
            return;
        };
        if (op_val != .string) {
            self.sendError(client, "invalid_op");
            return;
        }
        const op = op_val.string;

        if (std.mem.eql(u8, op, "auth")) {
            const tok = getString(obj, "token") orelse "";
            if (constantTimeEql(tok, self.config.auth_token)) {
                client.authenticated = true;
                self.reply(client, "{\"type\":\"auth_ok\"}\n");
            } else {
                self.auth_failures +|= 1;
                self.sendError(client, "auth_failed");
                client.flushWrites(self.allocator);
                client.closed = true;
            }
            return;
        }

        if (!client.authenticated) {
            self.sendError(client, "unauthenticated");
            return;
        }

        if (std.mem.eql(u8, op, "ping")) {
            self.reply(client, "{\"type\":\"pong\"}\n");
        } else if (std.mem.eql(u8, op, "health")) {
            self.cmdHealth(client);
        } else if (std.mem.eql(u8, op, "list")) {
            self.sendSessionList(client);
        } else if (std.mem.eql(u8, op, "get")) {
            self.cmdGet(client, obj);
        } else if (std.mem.eql(u8, op, "create")) {
            self.cmdCreate(client, obj);
        } else if (std.mem.eql(u8, op, "duplicate")) {
            self.cmdDuplicate(client, obj);
        } else if (std.mem.eql(u8, op, "attach")) {
            self.cmdAttach(client, obj);
        } else if (std.mem.eql(u8, op, "detach")) {
            if (getString(obj, "id")) |id| {
                _ = client.unsubscribe(self.allocator, id);
                if (self.findPane(id)) |pane| self.broadcastMeta(pane);
            }
            client.enqueue(self.allocator, "{\"type\":\"detached\"}\n");
        } else if (std.mem.eql(u8, op, "input")) {
            self.cmdInput(client, obj);
        } else if (std.mem.eql(u8, op, "key")) {
            self.cmdKey(client, obj);
        } else if (std.mem.eql(u8, op, "focus")) {
            self.cmdFocus(client, obj);
        } else if (std.mem.eql(u8, op, "mouse")) {
            self.cmdMouse(client, obj);
        } else if (std.mem.eql(u8, op, "theme")) {
            self.cmdTheme(client, obj);
        } else if (std.mem.eql(u8, op, "restart")) {
            self.cmdRestart(client, obj);
        } else if (std.mem.eql(u8, op, "resize")) {
            self.cmdResize(client, obj);
        } else if (std.mem.eql(u8, op, "snapshot")) {
            self.cmdSnapshot(client, obj);
        } else if (std.mem.eql(u8, op, "kill")) {
            self.cmdKill(client, obj);
        } else if (std.mem.eql(u8, op, "prune")) {
            self.cmdPrune(client);
        } else if (std.mem.eql(u8, op, "save_workspace")) {
            self.cmdSaveWorkspace(client);
        } else if (std.mem.eql(u8, op, "restore_workspace")) {
            self.cmdRestoreWorkspace(client);
        } else if (std.mem.eql(u8, op, "rename")) {
            self.cmdRename(client, obj);
        } else if (std.mem.eql(u8, op, "pin")) {
            self.cmdPin(client, obj);
        } else if (std.mem.eql(u8, op, "signal")) {
            self.cmdSignal(client, obj);
        } else if (std.mem.eql(u8, op, "search")) {
            self.cmdSearch(client, obj);
        } else if (std.mem.eql(u8, op, "clear")) {
            self.cmdClear(client, obj);
        } else if (std.mem.eql(u8, op, "scrollback")) {
            self.cmdScrollback(client, obj);
        } else if (std.mem.eql(u8, op, "set_meta")) {
            self.cmdSetMeta(client, obj);
        } else if (std.mem.eql(u8, op, "ui_prompt")) {
            self.cmdUiPrompt(client, obj);
        } else if (std.mem.eql(u8, op, "ui_reply")) {
            self.cmdUiReply(client, obj);
        } else if (std.mem.eql(u8, op, "subscribe_events")) {
            client.wants_events = true;
            self.sendSessionList(client);
        } else {
            self.sendError(client, "unknown_op");
        }
    }

    fn cmdCreate(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        if (self.panes.items.len >= max_sessions) {
            self.sendError(client, "max_sessions_reached");
            return;
        }

        var id_buf: [32]u8 = undefined;
        const id_str = std.fmt.bufPrint(&id_buf, "s{d}", .{self.next_id}) catch return;
        self.next_id += 1;

        const raw_name = getString(obj, "name") orelse id_str;
        const name = if (raw_name.len > 0) raw_name[0..@min(raw_name.len, 128)] else id_str;
        const cmd = getString(obj, "cmd");
        const cwd = getString(obj, "cwd");
        const shell = getString(obj, "shell") orelse self.config.default_shell;
        const cols: u16 = clampDim(getInt(obj, "cols"), 120, 20, 500);
        const rows: u16 = clampDim(getInt(obj, "rows"), 36, 5, 200);

        var env_pairs = std.ArrayList(PtyProcess.EnvPair).empty;
        defer env_pairs.deinit(self.allocator);
        if (obj.get("env")) |env_val| {
            if (env_val == .object) {
                var env_it = env_val.object.iterator();
                while (env_it.next()) |entry| {
                    if (entry.value_ptr.* == .string) {
                        env_pairs.append(self.allocator, .{
                            .key = entry.key_ptr.*,
                            .value = entry.value_ptr.*.string,
                        }) catch break;
                    }
                }
            }
        }

        const pane = Pane.create(self.allocator, self, id_str, name, .{
            .shell = shell,
            .cmd = cmd,
            .cwd = cwd,
            .cols = cols,
            .rows = rows,
            .extra_env = env_pairs.items,
        }) catch {
            self.sendError(client, "spawn_failed");
            return;
        };
        if (getString(obj, "group")) |g| {
            if (g.len > 0) pane.group = self.allocator.dupe(u8, g[0..@min(g.len, 128)]) catch null;
        }
        if (getString(obj, "tab_id")) |t| {
            if (t.len > 0) pane.tab_id = self.allocator.dupe(u8, t[0..@min(t.len, 128)]) catch null;
        }
        if (getString(obj, "restart_cmd")) |r| {
            if (r.len > 0) pane.restart_cmd = self.allocator.dupe(u8, r) catch null;
        }

        self.panes.append(self.allocator, pane) catch {
            pane.destroy(self.allocator);
            self.sendError(client, "out_of_memory");
            return;
        };
        self.workspace_dirty = true;

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"created\",\"session\":") catch return;
        proto.appendSessionMetaJson(&out, self.allocator, pane.meta(0)) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;
        self.reply(client, out.items);

        // Notify all authenticated clients so sidebars/tab lists update live.
        self.broadcastMeta(pane);
    }

    fn cmdAttach(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };

        const fmt = SnapshotFormat.fromSlice(getString(obj, "format") orelse "vt");
        const unwrap = getBool(obj, "unwrap") orelse false;
        const diff = (fmt == .html or fmt == .runs) and (getBool(obj, "diff") orelse false);

        // Optional resize on attach (desktop clients resize; mobile passive viewers can opt out).
        const should_resize = getBool(obj, "resize") orelse false;
        if (should_resize) {
            if (getInt(obj, "cols")) |c| {
                if (getInt(obj, "rows")) |r| {
                    const cols = clampDim(c, pane.vt.cols(), 20, 500);
                    const rows = clampDim(r, pane.vt.rows(), 5, 200);
                    if (cols != pane.vt.cols() or rows != pane.vt.rows()) {
                        pane.vt.resize(cols, rows) catch {};
                        pane.pty.resize(cols, rows);
                    }
                }
            }
        }

        client.subscribe(self.allocator, pane.id, fmt, unwrap, diff) catch {
            self.sendError(client, "out_of_memory");
            return;
        };

        // Zero-waste SSE/WebSocket resume: if client already has the latest seq,
        // send a tiny `up_to_date` ack instead of re-formatting and transmitting the full HTML!
        const since_seq = getInt(obj, "since_seq");
        if (since_seq != null and since_seq.? > 0 and @as(u64, @intCast(since_seq.?)) == pane.seq) {
            var out = std.ArrayList(u8).empty;
            defer out.deinit(self.allocator);
            out.appendSlice(self.allocator, "{\"type\":\"up_to_date\",\"id\":") catch return;
            proto.appendJsonString(&out, self.allocator, pane.id) catch return;
            var sbuf: [32]u8 = undefined;
            const sstr = std.fmt.bufPrint(&sbuf, ",\"seq\":{d},\"session\":", .{pane.seq}) catch return;
            out.appendSlice(self.allocator, sstr) catch return;
            proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch return;
            out.appendSlice(self.allocator, "}\n") catch return;
            client.enqueue(self.allocator, out.items);
        } else if (fmt == .runs) {
            self.sendRunsSnapshotToClient(client, pane);
        } else if (diff) {
            self.sendDiffSnapshotToClient(client, pane, unwrap);
        } else {
            self.sendSnapshotToClient(client, pane, fmt, unwrap, "snapshot");
        }
        self.broadcastMeta(pane);
    }

    fn cmdInput(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        if (!pane.pty.alive) {
            self.sendError(client, "session_exited");
            return;
        }

        var owned_bytes: ?[]u8 = null;
        defer if (owned_bytes) |b| self.allocator.free(b);

        const raw: []const u8 = if (getString(obj, "data")) |b64| blk: {
            owned_bytes = proto.decodeBase64Alloc(self.allocator, b64) catch {
                self.sendError(client, "invalid_base64");
                return;
            };
            break :blk owned_bytes.?;
        } else if (getString(obj, "text")) |txt|
            txt
        else {
            self.sendError(client, "missing_data");
            return;
        };

        if (raw.len > max_input_bytes) {
            self.sendError(client, "input_too_large");
            return;
        }

        const is_paste = getBool(obj, "paste") orelse false;
        if (is_paste) {
            const framed = pane.vt.encodePasteAlloc(self.allocator, raw) catch {
                self.sendError(client, "out_of_memory");
                return;
            };
            defer self.allocator.free(framed);
            pane.pty.writeAll(framed) catch {
                self.sendError(client, "write_failed");
                return;
            };
        } else {
            pane.pty.writeAll(raw) catch {
                self.sendError(client, "write_failed");
                return;
            };
        }
    }

    fn cmdKey(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const key_name = getString(obj, "key") orelse {
            self.sendError(client, "missing_key");
            return;
        };
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        if (!pane.pty.alive) {
            self.sendError(client, "session_exited");
            return;
        }
        const mods: vt_mod.KeyMods = .{
            .shift = getBool(obj, "shift") orelse false,
            .ctrl = getBool(obj, "ctrl") orelse false,
            .alt = getBool(obj, "alt") orelse false,
            .super = getBool(obj, "super") orelse false,
        };
        const encoded = pane.vt.encodeNamedKeyAlloc(self.allocator, key_name, mods) catch |err| {
            self.sendError(client, if (err == error.UnknownKey) "unknown_key" else "encode_failed");
            return;
        };
        defer self.allocator.free(encoded);
        if (encoded.len > 0) {
            pane.pty.writeAll(encoded) catch {
                self.sendError(client, "write_failed");
                return;
            };
        }
        self.reply(client, "{\"type\":\"key_ok\"}\n");
    }

    fn cmdFocus(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const focused = getBool(obj, "focused") orelse true;
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        if (pane.pty.alive) {
            if (pane.vt.encodeFocus(focused)) |seq| {
                pane.pty.writeAll(seq) catch {};
            }
        }
        self.reply(client, "{\"type\":\"focus_ok\"}\n");
    }

    fn cmdMouse(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        if (!pane.pty.alive) {
            self.sendError(client, "session_exited");
            return;
        }
        const act_str = getString(obj, "action") orelse "press";
        const action: vt_mod.VirtualTerminal.MouseAction = if (std.mem.eql(u8, act_str, "release"))
            .release
        else if (std.mem.eql(u8, act_str, "wheel_up"))
            .wheel_up
        else if (std.mem.eql(u8, act_str, "wheel_down"))
            .wheel_down
        else
            .press;
        const button: u8 = @intCast(@max(@as(i64, 0), @min(@as(i64, 3), getInt(obj, "button") orelse 0)));
        const col: u16 = clampDim(getInt(obj, "col"), 1, 1, 500);
        const row: u16 = clampDim(getInt(obj, "row"), 1, 1, 200);
        var mbuf: [32]u8 = undefined;
        if (pane.vt.encodeMouseBuf(&mbuf, action, button, col, row)) |seq| {
            pane.pty.writeAll(seq) catch {};
        }
        self.reply(client, "{\"type\":\"mouse_ok\"}\n");
    }

    fn cmdTheme(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const scheme_str = getString(obj, "scheme") orelse "dark";
        const is_light = std.ascii.eqlIgnoreCase(scheme_str, "light");
        const target_id = getString(obj, "id");
        for (self.panes.items) |pane| {
            if (target_id) |tid| {
                if (!std.mem.eql(u8, pane.id, tid) and !std.mem.eql(u8, pane.name, tid)) continue;
            }
            if (pane.vt.setColorScheme(if (is_light) .light else .dark)) |seq| {
                if (pane.pty.alive) pane.pty.writeAll(seq) catch {};
            }
        }
        self.reply(client, "{\"type\":\"theme_ok\"}\n");
    }

    fn cmdRestart(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        pane.restart(self.allocator) catch {
            self.sendError(client, "restart_failed");
            return;
        };

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"restarted\",\"session\":") catch return;
        proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;
        self.reply(client, out.items);
        self.broadcastMeta(pane);
    }

    fn cmdResize(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };

        const cols = clampDim(getInt(obj, "cols"), pane.vt.cols(), 20, 500);
        const rows = clampDim(getInt(obj, "rows"), pane.vt.rows(), 5, 200);
        if (cols != pane.vt.cols() or rows != pane.vt.rows()) {
            pane.vt.resize(cols, rows) catch {
                self.sendError(client, "resize_failed");
                return;
            };
            pane.pty.resize(cols, rows);
            pane.seq +|= 1;
            pane.dirty_frame = true;
            self.broadcastMeta(pane);
        }
    }

    fn cmdSnapshot(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        const fmt = SnapshotFormat.fromSlice(getString(obj, "format") orelse "plain");
        if (fmt == .runs) {
            self.sendRunsSnapshotToClient(client, pane);
            return;
        }
        const unwrap = getBool(obj, "unwrap") orelse false;
        const lines_opt: usize = if (getInt(obj, "lines")) |l|
            (if (l > 0) @intCast(@min(l, 20000)) else 0)
        else
            0;
        const payload = self.buildSnapshotFrameAlloc(pane, fmt, unwrap, "snapshot", lines_opt) catch {
            self.sendError(client, "format_failed");
            return;
        };
        defer self.allocator.free(payload);
        self.reply(client, payload);
    }

    fn cmdGet(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"session\",\"session\":") catch return;
        proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;
        self.reply(client, out.items);
    }

    fn cmdHealth(self: *Server, client: *Client) void {
        const now_ms = monotonicMs();
        const up_sec = if (now_ms > self.started_ms) @divTrunc(now_ms - self.started_ms, 1000) else 0;
        var total_scrollback_rows: usize = 0;
        for (self.panes.items) |p| total_scrollback_rows += p.vt.totalRows();
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &buf,
            "{{\"type\":\"health\",\"pid\":{d},\"uptime_sec\":{d},\"sessions\":{d},\"clients\":{d},\"max_sessions\":{d},\"total_scrollback_rows\":{d},\"frames_sent\":{d},\"frames_deduped\":{d},\"auth_failures\":{d},\"mdns_active\":{s},\"version\":\"den-vt-1.1\"}}\n",
            .{ std.c.getpid(), up_sec, self.panes.items.len, self.clients.items.len, max_sessions, total_scrollback_rows, self.frames_sent, self.frames_deduped, self.auth_failures, if (self.mdns.isActive()) "true" else "false" },
        ) catch return;
        self.reply(client, msg);
    }

    fn effectiveWorkspacePathAlloc(self: *const Server) ![]u8 {
        if (self.config.workspace_path) |p| {
            if (p.len > 0) return self.allocator.dupe(u8, p);
        }
        return workspace_mod.defaultWorkspacePathAlloc(self.allocator);
    }

    fn saveWorkspaceToDisk(self: *const Server) !void {
        const path = try self.effectiveWorkspacePathAlloc();
        defer self.allocator.free(path);

        var views = std.ArrayList(workspace_mod.PaneSnapshotView).empty;
        defer views.deinit(self.allocator);
        var env_bufs = std.ArrayList([32]PtyProcess.EnvPair).empty;
        defer env_bufs.deinit(self.allocator);
        try env_bufs.resize(self.allocator, self.panes.items.len);

        for (self.panes.items, 0..) |pane, idx| {
            try views.append(self.allocator, .{
                .name = pane.name,
                .cwd = pane.effectiveCwd(),
                .cmd = pane.spawn_cmd,
                .shell = pane.spawn_shell,
                .group = pane.group,
                .tab_id = pane.tab_id,
                .restart_cmd = pane.restart_cmd,
                .cols = pane.vt.cols(),
                .rows = pane.vt.rows(),
                .pinned = pane.pinned,
                .env = pane.spawnEnvSlice(&env_bufs.items[idx]),
            });
        }
        try workspace_mod.saveWorkspace(self.allocator, path, views.items);
    }

    fn restoreWorkspaceFromDisk(self: *Server) !usize {
        const path = try self.effectiveWorkspacePathAlloc();
        defer self.allocator.free(path);

        var saved = try workspace_mod.loadWorkspaceAlloc(self.allocator, path);
        defer {
            for (saved.items) |*s| s.deinit(self.allocator);
            saved.deinit(self.allocator);
        }

        var count: usize = 0;
        for (saved.items) |sp| {
            if (self.panes.items.len >= max_sessions) break;
            var id_buf: [32]u8 = undefined;
            const id_str = std.fmt.bufPrint(&id_buf, "s{d}", .{self.next_id}) catch break;
            self.next_id += 1;

            var env_buf: [32]PtyProcess.EnvPair = undefined;
            const env_n = @min(sp.env.items.len, env_buf.len);
            for (sp.env.items[0..env_n], 0..) |e, ei| {
                env_buf[ei] = .{ .key = e.key, .value = e.value };
            }

            const pane = Pane.create(self.allocator, self, id_str, sp.name, .{
                .shell = sp.shell orelse self.config.default_shell,
                .cmd = sp.restart_cmd orelse sp.cmd,
                .cwd = sp.cwd,
                .cols = sp.cols,
                .rows = sp.rows,
                .extra_env = env_buf[0..env_n],
            }) catch continue;
            pane.pinned = sp.pinned;
            if (sp.group) |g| pane.group = self.allocator.dupe(u8, g) catch null;
            if (sp.tab_id) |t| pane.tab_id = self.allocator.dupe(u8, t) catch null;
            if (sp.restart_cmd) |r| pane.restart_cmd = self.allocator.dupe(u8, r) catch null;

            self.panes.append(self.allocator, pane) catch {
                pane.destroy(self.allocator);
                break;
            };
            self.broadcastMeta(pane);
            count += 1;
        }
        return count;
    }

    fn cmdSaveWorkspace(self: *Server, client: *Client) void {
        const path = self.effectiveWorkspacePathAlloc() catch {
            self.sendError(client, "out_of_memory");
            return;
        };
        defer self.allocator.free(path);

        self.saveWorkspaceToDisk() catch {
            self.sendError(client, "save_failed");
            return;
        };
        self.workspace_dirty = false;
        self.last_workspace_save_ms = monotonicMs();

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        var nbuf: [48]u8 = undefined;
        out.appendSlice(self.allocator, "{\"type\":\"workspace_saved\",\"path\":") catch return;
        proto.appendJsonString(&out, self.allocator, path) catch return;
        const tail = std.fmt.bufPrint(&nbuf, ",\"count\":{d}}}\n", .{self.panes.items.len}) catch return;
        out.appendSlice(self.allocator, tail) catch return;
        self.reply(client, out.items);
    }

    fn cmdRestoreWorkspace(self: *Server, client: *Client) void {
        const restored = self.restoreWorkspaceFromDisk() catch {
            self.sendError(client, "restore_failed");
            return;
        };
        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        var nbuf: [48]u8 = undefined;
        const head = std.fmt.bufPrint(&nbuf, "{{\"type\":\"workspace_restored\",\"count\":{d},\"sessions\":[", .{restored}) catch return;
        out.appendSlice(self.allocator, head) catch return;
        for (self.panes.items, 0..) |pane, i| {
            if (i > 0) out.append(self.allocator, ',') catch return;
            proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch return;
        }
        out.appendSlice(self.allocator, "]}\n") catch return;
        self.reply(client, out.items);
    }

    fn cmdDuplicate(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        if (self.panes.items.len >= max_sessions) {
            self.sendError(client, "max_sessions_reached");
            return;
        }
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const src = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };

        var id_buf: [32]u8 = undefined;
        const id_str = std.fmt.bufPrint(&id_buf, "s{d}", .{self.next_id}) catch return;
        self.next_id += 1;

        var name_buf: [144]u8 = undefined;
        const dup_name = getString(obj, "name") orelse formatDuplicateName(&name_buf, src.name, id_str);

        const eff_cwd = src.effectiveCwd();
        const effective_cwd: ?[]const u8 = if (eff_cwd.len > 0) eff_cwd else null;
        var env_buf: [32]PtyProcess.EnvPair = undefined;

        const pane = Pane.create(self.allocator, self, id_str, dup_name, .{
            .shell = src.spawn_shell orelse self.config.default_shell,
            .cmd = src.spawn_cmd,
            .cwd = effective_cwd,
            .cols = src.vt.cols(),
            .rows = src.vt.rows(),
            .extra_env = src.spawnEnvSlice(&env_buf),
        }) catch {
            self.sendError(client, "spawn_failed");
            return;
        };

        self.panes.append(self.allocator, pane) catch {
            pane.destroy(self.allocator);
            self.sendError(client, "out_of_memory");
            return;
        };
        self.workspace_dirty = true;

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"created\",\"session\":") catch return;
        proto.appendSessionMetaJson(&out, self.allocator, pane.meta(0)) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;
        self.reply(client, out.items);
        self.broadcastMeta(pane);
    }

    fn cmdKill(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const force = getBool(obj, "force") orelse false;
        for (self.panes.items, 0..) |pane, i| {
            if (std.mem.eql(u8, pane.id, id) or std.mem.eql(u8, pane.name, id)) {
                if (pane.pinned and !force) {
                    self.sendError(client, "session_pinned");
                    return;
                }
                const canonical_id = self.allocator.dupe(u8, pane.id) catch {
                    self.sendError(client, "out_of_memory");
                    return;
                };
                defer self.allocator.free(canonical_id);
                for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
                self.pending_prompts.deinit(self.allocator);
                for (self.clients.items) |c| {
                    _ = c.unsubscribe(self.allocator, canonical_id);
                }
                pane.destroy(self.allocator);
                _ = self.panes.swapRemove(i);
                var out = std.ArrayList(u8).empty;
                defer out.deinit(self.allocator);
                out.appendSlice(self.allocator, "{\"type\":\"killed\",\"id\":") catch return;
                proto.appendJsonString(&out, self.allocator, canonical_id) catch return;
                out.appendSlice(self.allocator, "}\n") catch return;
                self.reply(client, out.items);
                for (self.clients.items) |other| {
                    if (other != client and other.authenticated and other.wants_events) {
                        other.enqueue(self.allocator, out.items);
                    }
                }
                return;
            }
        }
        self.sendError(client, "session_not_found");
    }

    fn cmdPrune(self: *Server, client: *Client) void {
        var removed_ids = std.ArrayList([]u8).empty;
        defer {
            for (removed_ids.items) |rid| self.allocator.free(rid);
            removed_ids.deinit(self.allocator);
        }

        var i: usize = 0;
        while (i < self.panes.items.len) {
            const pane = self.panes.items[i];
            if (!pane.pty.alive and !pane.pinned) {
                const rid = self.allocator.dupe(u8, pane.id) catch break;
                removed_ids.append(self.allocator, rid) catch {
                    self.allocator.free(rid);
                    break;
                };
                for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
                self.pending_prompts.deinit(self.allocator);
                for (self.clients.items) |c| {
                    _ = c.unsubscribe(self.allocator, rid);
                }
                pane.destroy(self.allocator);
                _ = self.panes.swapRemove(i);

                var ev = std.ArrayList(u8).empty;
                defer ev.deinit(self.allocator);
                ev.appendSlice(self.allocator, "{\"type\":\"killed\",\"id\":") catch {};
                proto.appendJsonString(&ev, self.allocator, rid) catch {};
                ev.appendSlice(self.allocator, "}\n") catch {};
                for (self.clients.items) |other| {
                    if (other != client and other.authenticated and other.wants_events) {
                        other.enqueue(self.allocator, ev.items);
                    }
                }
            } else {
                i += 1;
            }
        }

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        var cbuf: [48]u8 = undefined;
        const head = std.fmt.bufPrint(&cbuf, "{{\"type\":\"pruned\",\"count\":{d},\"ids\":[", .{removed_ids.items.len}) catch return;
        out.appendSlice(self.allocator, head) catch return;
        for (removed_ids.items, 0..) |rid, idx| {
            if (idx > 0) out.append(self.allocator, ',') catch return;
            proto.appendJsonString(&out, self.allocator, rid) catch return;
        }
        out.appendSlice(self.allocator, "]}\n") catch return;
        self.reply(client, out.items);
    }

    fn cmdRename(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const new_name = getString(obj, "name") orelse {
            self.sendError(client, "missing_name");
            return;
        };
        if (new_name.len == 0 or new_name.len > 128) {
            self.sendError(client, "invalid_name");
            return;
        }
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        const copy = self.allocator.dupe(u8, new_name) catch {
            self.sendError(client, "out_of_memory");
            return;
        };
        self.allocator.free(pane.name);
        pane.name = copy;
        pane.seq +|= 1;
        self.workspace_dirty = true;

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"renamed\",\"session\":") catch return;
        proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;
        self.reply(client, out.items);
        self.broadcastMeta(pane);
    }

    fn cmdPin(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        pane.pinned = getBool(obj, "pinned") orelse !pane.pinned;
        pane.seq +|= 1;
        self.workspace_dirty = true;

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"pinned\",\"session\":") catch return;
        proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;
        self.reply(client, out.items);
        self.broadcastMeta(pane);
    }

    fn cmdSignal(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const sig_name = getString(obj, "signal") orelse "INT";
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        if (!pane.pty.alive) {
            self.sendError(client, "session_exited");
            return;
        }
        const sig: std.c.SIG = if (std.mem.eql(u8, sig_name, "INT") or std.mem.eql(u8, sig_name, "SIGINT"))
            .INT
        else if (std.mem.eql(u8, sig_name, "TERM") or std.mem.eql(u8, sig_name, "SIGTERM"))
            .TERM
        else if (std.mem.eql(u8, sig_name, "HUP") or std.mem.eql(u8, sig_name, "SIGHUP"))
            .HUP
        else if (std.mem.eql(u8, sig_name, "TSTP") or std.mem.eql(u8, sig_name, "SIGTSTP"))
            .TSTP
        else if (std.mem.eql(u8, sig_name, "CONT") or std.mem.eql(u8, sig_name, "SIGCONT"))
            .CONT
        else {
            self.sendError(client, "unsupported_signal");
            return;
        };

        pane.pty.signalForeground(sig);
        self.reply(client, "{\"type\":\"signaled\"}\n");
    }

    fn cmdSearch(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const query = getString(obj, "query") orelse "";
        const limit: usize = clampDim(getInt(obj, "limit"), 50, 1, 200);
        const reverse = getBool(obj, "reverse") orelse true;
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };

        var search_res = pane.vt.searchLinesFullAlloc(self.allocator, query, limit, reverse) catch {
            self.sendError(client, "search_failed");
            return;
        };
        defer search_res.deinit(self.allocator);

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"search_results\",\"id\":") catch return;
        proto.appendJsonString(&out, self.allocator, pane.id) catch return;
        out.appendSlice(self.allocator, ",\"query\":") catch return;
        proto.appendJsonString(&out, self.allocator, query) catch return;
        var total_buf: [48]u8 = undefined;
        const total_str = std.fmt.bufPrint(&total_buf, ",\"total_matches\":{d},\"matches\":[", .{search_res.total_matches}) catch return;
        out.appendSlice(self.allocator, total_str) catch return;
        var num_buf: [32]u8 = undefined;
        for (search_res.matches.items, 0..) |m, i| {
            if (i > 0) out.append(self.allocator, ',') catch return;
            const prefix = std.fmt.bufPrint(&num_buf, "{{\"line\":{d},\"text\":", .{m.line}) catch return;
            out.appendSlice(self.allocator, prefix) catch return;
            proto.appendJsonString(&out, self.allocator, m.text) catch return;
            out.append(self.allocator, '}') catch return;
        }
        out.appendSlice(self.allocator, "]}\n") catch return;
        self.reply(client, out.items);
    }

    fn cmdClear(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        const hard_reset = getBool(obj, "reset") orelse false;
        if (hard_reset) {
            pane.vt.fullReset();
        } else {
            pane.vt.clearScrollback();
        }
        pane.seq +|= 1;
        pane.dirty_frame = true;
        pane.has_frame_hash = .{ false, false, false, false };
        pane.prev_line_hashes[0].clearRetainingCapacity();
        pane.prev_line_hashes[1].clearRetainingCapacity();
        pane.prev_runs_hashes.clearRetainingCapacity();
        self.reply(client, "{\"type\":\"cleared\"}\n");
        self.broadcastMeta(pane);
    }

    fn cmdScrollback(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        const total = pane.vt.totalRows();
        const raw_offset = getInt(obj, "offset") orelse 0;
        const offset: usize = if (raw_offset < 0) 0 else @min(@as(usize, @intCast(raw_offset)), total);
        const limit: usize = clampDim(getInt(obj, "limit"), 120, 1, 500);

        var rows = pane.vt.formatRunsSliceAlloc(self.allocator, offset, limit) catch {
            self.sendError(client, "format_failed");
            return;
        };
        defer {
            for (rows.items) |r| self.allocator.free(r);
            rows.deinit(self.allocator);
        }

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"scrollback\",\"id\":") catch return;
        proto.appendJsonString(&out, self.allocator, pane.id) catch return;
        var hbuf: [96]u8 = undefined;
        const head = std.fmt.bufPrint(&hbuf, ",\"format\":\"runs\",\"offset\":{d},\"total_rows\":{d},\"lines\":[", .{ offset, total }) catch return;
        out.appendSlice(self.allocator, head) catch return;
        for (rows.items, 0..) |r, idx| {
            if (idx > 0) out.append(self.allocator, ',') catch return;
            out.appendSlice(self.allocator, r) catch return;
        }
        out.appendSlice(self.allocator, "]}\n") catch return;
        self.reply(client, out.items);
    }

    fn cmdSetMeta(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const id = getString(obj, "id") orelse {
            self.sendError(client, "missing_id");
            return;
        };
        const pane = self.findPane(id) orelse {
            self.sendError(client, "session_not_found");
            return;
        };
        if (getString(obj, "group")) |g| {
            if (pane.group) |old| self.allocator.free(old);
            pane.group = if (g.len > 0) self.allocator.dupe(u8, g[0..@min(g.len, 128)]) catch null else null;
        }
        if (getString(obj, "tab_id")) |t| {
            if (pane.tab_id) |old| self.allocator.free(old);
            pane.tab_id = if (t.len > 0) self.allocator.dupe(u8, t[0..@min(t.len, 128)]) catch null else null;
        }
        if (getString(obj, "restart_cmd")) |r| {
            if (pane.restart_cmd) |old| self.allocator.free(old);
            pane.restart_cmd = if (r.len > 0) self.allocator.dupe(u8, r) catch null else null;
        }
        pane.seq +|= 1;
        self.workspace_dirty = true;

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"meta_updated\",\"session\":") catch return;
        proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;
        self.reply(client, out.items);
        self.broadcastMeta(pane);
    }

    fn cmdUiPrompt(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        if (self.pending_prompts.items.len >= 32) {
            self.sendError(client, "too_many_prompts");
            return;
        }
        const kind = getString(obj, "kind") orelse "input";
        const title = getString(obj, "title") orelse "Den";
        const placeholder = getString(obj, "placeholder") orelse "";
        const default_val = getString(obj, "default_value") orelse "";
        const confirm_label = getString(obj, "confirm_label") orelse "Submit";
        const session_id = getString(obj, "session_id") orelse "";

        var id_buf: [32]u8 = undefined;
        const pid_str = std.fmt.bufPrint(&id_buf, "p{d}", .{self.next_prompt_id}) catch return;
        self.next_prompt_id += 1;
        const pid_copy = self.allocator.dupe(u8, pid_str) catch {
            self.sendError(client, "out_of_memory");
            return;
        };

        self.pending_prompts.append(self.allocator, .{
            .id = pid_copy,
            .requester = client,
            .req_id = self.active_req_id,
            .created_ms = monotonicMs(),
        }) catch {
            self.allocator.free(pid_copy);
            self.sendError(client, "out_of_memory");
            return;
        };

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"ui_prompt\",\"prompt_id\":") catch return;
        proto.appendJsonString(&out, self.allocator, pid_copy) catch return;
        out.appendSlice(self.allocator, ",\"kind\":") catch return;
        proto.appendJsonString(&out, self.allocator, kind) catch return;
        out.appendSlice(self.allocator, ",\"title\":") catch return;
        proto.appendJsonString(&out, self.allocator, title) catch return;
        out.appendSlice(self.allocator, ",\"placeholder\":") catch return;
        proto.appendJsonString(&out, self.allocator, placeholder) catch return;
        out.appendSlice(self.allocator, ",\"default_value\":") catch return;
        proto.appendJsonString(&out, self.allocator, default_val) catch return;
        out.appendSlice(self.allocator, ",\"confirm_label\":") catch return;
        proto.appendJsonString(&out, self.allocator, confirm_label) catch return;
        out.appendSlice(self.allocator, ",\"session_id\":") catch return;
        proto.appendJsonString(&out, self.allocator, session_id) catch return;
        out.appendSlice(self.allocator, ",\"items\":[") catch return;
        if (obj.get("items")) |items_val| {
            if (items_val == .array) {
                var emitted: usize = 0;
                for (items_val.array.items) |item| {
                    if (emitted >= 200) break;
                    if (item == .string) {
                        if (emitted > 0) out.append(self.allocator, ',') catch return;
                        out.appendSlice(self.allocator, "{\"id\":") catch return;
                        proto.appendJsonString(&out, self.allocator, item.string) catch return;
                        out.appendSlice(self.allocator, ",\"label\":") catch return;
                        proto.appendJsonString(&out, self.allocator, item.string) catch return;
                        out.append(self.allocator, '}') catch return;
                        emitted += 1;
                    } else if (item == .object) {
                        const iobj = item.object;
                        const label = getString(iobj, "label") orelse continue;
                        const iid = getString(iobj, "id") orelse label;
                        const detail = getString(iobj, "detail") orelse "";
                        if (emitted > 0) out.append(self.allocator, ',') catch return;
                        out.appendSlice(self.allocator, "{\"id\":") catch return;
                        proto.appendJsonString(&out, self.allocator, iid) catch return;
                        out.appendSlice(self.allocator, ",\"label\":") catch return;
                        proto.appendJsonString(&out, self.allocator, label) catch return;
                        if (detail.len > 0) {
                            out.appendSlice(self.allocator, ",\"detail\":") catch return;
                            proto.appendJsonString(&out, self.allocator, detail) catch return;
                        }
                        out.append(self.allocator, '}') catch return;
                        emitted += 1;
                    }
                }
            }
        }
        out.appendSlice(self.allocator, "]}\n") catch return;

        var recipients: usize = 0;
        for (self.clients.items) |other| {
            if (other != client and other.authenticated and other.wants_events) {
                other.enqueue(self.allocator, out.items);
                recipients += 1;
            }
        }
        if (recipients == 0) {
            // No connected UI client — cancel immediately so CLI callers don't hang.
            const last = self.pending_prompts.pop().?;
            self.allocator.free(last.id);
            self.sendError(client, "no_ui_client");
        }
    }

    fn cmdUiReply(self: *Server, client: *Client, obj: std.json.ObjectMap) void {
        const prompt_id = getString(obj, "prompt_id") orelse {
            self.sendError(client, "missing_prompt_id");
            return;
        };
        const cancelled = getBool(obj, "cancelled") orelse false;
        const value = getString(obj, "value") orelse "";
        const item_id = getString(obj, "item_id") orelse "";

        for (self.pending_prompts.items, 0..) |pp, idx| {
            if (std.mem.eql(u8, pp.id, prompt_id)) {
                var out = std.ArrayList(u8).empty;
                defer out.deinit(self.allocator);
                out.appendSlice(self.allocator, "{\"type\":\"ui_reply\",\"prompt_id\":") catch return;
                proto.appendJsonString(&out, self.allocator, prompt_id) catch return;
                out.appendSlice(self.allocator, if (cancelled) ",\"cancelled\":true" else ",\"cancelled\":false") catch return;
                out.appendSlice(self.allocator, ",\"value\":") catch return;
                proto.appendJsonString(&out, self.allocator, value) catch return;
                out.appendSlice(self.allocator, ",\"item_id\":") catch return;
                proto.appendJsonString(&out, self.allocator, item_id) catch return;
                out.appendSlice(self.allocator, "}\n") catch return;
                pp.requester.enqueueWithReqId(self.allocator, out.items, pp.req_id);
                self.allocator.free(pp.id);
                _ = self.pending_prompts.swapRemove(idx);
                self.reply(client, "{\"type\":\"ui_reply_ok\"}\n");
                return;
            }
        }
        self.sendError(client, "prompt_not_found");
    }

    fn sendSessionList(self: *Server, client: *Client) void {
        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"sessions\",\"sessions\":[") catch return;
        for (self.panes.items, 0..) |pane, i| {
            if (i > 0) out.append(self.allocator, ',') catch return;
            proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch return;
        }
        out.appendSlice(self.allocator, "]}\n") catch return;
        self.reply(client, out.items);
    }

    fn sendSnapshotToClient(
        self: *Server,
        client: *Client,
        pane: *const Pane,
        fmt: SnapshotFormat,
        unwrap: bool,
        event_type: []const u8,
    ) void {
        const max_lines: usize = if (std.mem.eql(u8, event_type, "frame") and fmt != .vt) live_frame_tail_lines else 0;
        const payload = self.buildSnapshotFrameAlloc(pane, fmt, unwrap, event_type, max_lines) catch {
            self.sendError(client, "format_failed");
            return;
        };
        defer self.allocator.free(payload);
        client.enqueue(self.allocator, payload);
    }

    fn broadcastRawOutput(self: *Server, pane: *const Pane, data: []const u8) void {
        var has_vt_sub = false;
        for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
        self.pending_prompts.deinit(self.allocator);
        for (self.clients.items) |c| {
            if (c.findSub(pane.id)) |sub| {
                if (sub.format == .vt) {
                    has_vt_sub = true;
                    break;
                }
            }
        }
        if (!has_vt_sub) return;

        const b64 = proto.encodeBase64Alloc(self.allocator, data) catch return;
        defer self.allocator.free(b64);

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"output\",\"id\":") catch return;
        proto.appendJsonString(&out, self.allocator, pane.id) catch return;
        var seq_buf: [32]u8 = undefined;
        const seq_str = std.fmt.bufPrint(&seq_buf, ",\"seq\":{d},\"data\":\"", .{pane.seq}) catch return;
        out.appendSlice(self.allocator, seq_str) catch return;
        out.appendSlice(self.allocator, b64) catch return;
        out.appendSlice(self.allocator, "\"}\n") catch return;

        for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
        self.pending_prompts.deinit(self.allocator);
        for (self.clients.items) |c| {
            if (c.findSub(pane.id)) |sub| {
                if (sub.format == .vt) c.enqueue(self.allocator, out.items);
            }
        }
    }

    fn sendRunsSnapshotToClient(self: *Server, client: *Client, pane: *Pane) void {
        var rows = pane.vt.formatRunsViewportAlloc(self.allocator) catch {
            self.sendError(client, "format_failed");
            return;
        };
        defer {
            for (rows.items) |r| self.allocator.free(r);
            rows.deinit(self.allocator);
        }

        pane.prev_runs_hashes.clearRetainingCapacity();
        for (rows.items) |r| {
            pane.prev_runs_hashes.append(self.allocator, std.hash.Wyhash.hash(0, r)) catch break;
        }

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"snapshot\",\"id\":") catch return;
        proto.appendJsonString(&out, self.allocator, pane.id) catch return;
        var sbuf: [64]u8 = undefined;
        const head = std.fmt.bufPrint(&sbuf, ",\"format\":\"runs\",\"seq\":{d},\"lines\":[", .{pane.seq}) catch return;
        out.appendSlice(self.allocator, head) catch return;
        for (rows.items, 0..) |r, i| {
            if (i > 0) out.append(self.allocator, ',') catch return;
            out.appendSlice(self.allocator, r) catch return;
        }
        out.appendSlice(self.allocator, "],\"session\":") catch return;
        proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;
        client.enqueue(self.allocator, out.items);
    }

    fn sendDiffSnapshotToClient(self: *Server, client: *Client, pane: *Pane, unwrap: bool) void {
        var lines = pane.vt.formatHtmlLinesAlloc(self.allocator, unwrap, live_frame_tail_lines) catch {
            self.sendError(client, "format_failed");
            return;
        };
        defer {
            for (lines.items) |l| self.allocator.free(l);
            lines.deinit(self.allocator);
        }

        const ui: usize = if (unwrap) 1 else 0;
        pane.prev_line_hashes[ui].clearRetainingCapacity();
        for (lines.items) |l| {
            pane.prev_line_hashes[ui].append(self.allocator, std.hash.Wyhash.hash(0, l)) catch break;
        }

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"snapshot\",\"id\":") catch return;
        proto.appendJsonString(&out, self.allocator, pane.id) catch return;
        var sbuf: [48]u8 = undefined;
        const head = std.fmt.bufPrint(&sbuf, ",\"format\":\"html\",\"seq\":{d},\"lines\":[", .{pane.seq}) catch return;
        out.appendSlice(self.allocator, head) catch return;
        for (lines.items, 0..) |l, i| {
            if (i > 0) out.append(self.allocator, ',') catch return;
            proto.appendJsonString(&out, self.allocator, l) catch return;
        }
        out.appendSlice(self.allocator, "],\"session\":") catch return;
        proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;
        client.enqueue(self.allocator, out.items);
    }

    fn broadcastRenderedFrames(self: *Server, pane: *Pane) void {
        // 0. Native O(viewport_rows) structured `runs` diff/patch broadcasting
        //    (feeds CraftMacTerminalView, CraftIOSTerminalView, and Web Canvas at 60-120 FPS).
        var any_runs_sub = false;
        for (self.clients.items) |c| {
            if (c.findSub(pane.id)) |sub| {
                if (sub.format == .runs) {
                    any_runs_sub = true;
                    break;
                }
            }
        }
        if (any_runs_sub) {
            if (pane.vt.formatRunsViewportAlloc(self.allocator)) |rows_val| {
                var rows = rows_val;
                defer {
                    for (rows.items) |r| self.allocator.free(r);
                    rows.deinit(self.allocator);
                }

                var new_hashes = std.ArrayList(u64).empty;
                defer new_hashes.deinit(self.allocator);
                var changed_idxs = std.ArrayList(usize).empty;
                defer changed_idxs.deinit(self.allocator);

                const prev = pane.prev_runs_hashes.items;
                for (rows.items, 0..) |r, idx| {
                    const h = std.hash.Wyhash.hash(0, r);
                    new_hashes.append(self.allocator, h) catch break;
                    if (idx >= prev.len or prev[idx] != h) {
                        changed_idxs.append(self.allocator, idx) catch break;
                    }
                }

                const cursor_changed = true; // Cursor can move even when row glyphs are unchanged
                if (changed_idxs.items.len > 0 or rows.items.len != prev.len or cursor_changed) {
                    pane.prev_runs_hashes.clearRetainingCapacity();
                    pane.prev_runs_hashes.appendSlice(self.allocator, new_hashes.items) catch {};
                    self.frames_sent +|= 1;

                    var out = std.ArrayList(u8).empty;
                    defer out.deinit(self.allocator);
                    out.appendSlice(self.allocator, "{\"type\":\"patch\",\"id\":") catch {};
                    proto.appendJsonString(&out, self.allocator, pane.id) catch {};
                    var sbuf: [80]u8 = undefined;
                    const head = std.fmt.bufPrint(&sbuf, ",\"format\":\"runs\",\"seq\":{d},\"total\":{d},\"patches\":[", .{ pane.seq, rows.items.len }) catch "";
                    out.appendSlice(self.allocator, head) catch {};
                    var ibuf: [24]u8 = undefined;
                    for (changed_idxs.items, 0..) |row_idx, pi| {
                        if (pi > 0) out.append(self.allocator, ',') catch {};
                        const prefix = std.fmt.bufPrint(&ibuf, "[{d},", .{row_idx}) catch "";
                        out.appendSlice(self.allocator, prefix) catch {};
                        out.appendSlice(self.allocator, rows.items[row_idx]) catch {};
                        out.append(self.allocator, ']') catch {};
                    }
                    out.appendSlice(self.allocator, "],\"session\":") catch {};
                    proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch {};
                    out.appendSlice(self.allocator, "}\n") catch {};

                    for (self.clients.items) |c| {
                        if (c.findSub(pane.id)) |sub| {
                            if (sub.format == .runs) c.enqueue(self.allocator, out.items);
                        }
                    }
                } else {
                    self.frames_deduped +|= 1;
                }
            } else |_| {}
        }

        // 1. Row-level HTML diff / patch broadcasting for `diff: true` subscribers
        //    (preserves DOM text selection on unchanged rows & cuts bandwidth 5-10x!).
        for ([_]bool{ false, true }, 0..) |unwrap, ui| {
            var any_diff_sub = false;
            for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
            self.pending_prompts.deinit(self.allocator);
            for (self.clients.items) |c| {
                if (c.findSub(pane.id)) |sub| {
                    if (sub.format == .html and sub.diff and sub.unwrap == unwrap) {
                        any_diff_sub = true;
                        break;
                    }
                }
            }
            if (!any_diff_sub) continue;

            var lines = pane.vt.formatHtmlLinesAlloc(self.allocator, unwrap, live_frame_tail_lines) catch continue;
            defer {
                for (lines.items) |l| self.allocator.free(l);
                lines.deinit(self.allocator);
            }

            var new_hashes = std.ArrayList(u64).empty;
            defer new_hashes.deinit(self.allocator);
            var changed_idxs = std.ArrayList(usize).empty;
            defer changed_idxs.deinit(self.allocator);

            const prev = pane.prev_line_hashes[ui].items;
            for (lines.items, 0..) |l, idx| {
                const h = std.hash.Wyhash.hash(0, l);
                new_hashes.append(self.allocator, h) catch break;
                if (idx >= prev.len or prev[idx] != h) {
                    changed_idxs.append(self.allocator, idx) catch break;
                }
            }

            if (changed_idxs.items.len == 0 and lines.items.len == prev.len) {
                self.frames_deduped +|= 1;
                continue;
            }

            pane.prev_line_hashes[ui].clearRetainingCapacity();
            pane.prev_line_hashes[ui].appendSlice(self.allocator, new_hashes.items) catch {};
            self.frames_sent +|= 1;

            var out = std.ArrayList(u8).empty;
            defer out.deinit(self.allocator);
            out.appendSlice(self.allocator, "{\"type\":\"patch\",\"id\":") catch continue;
            proto.appendJsonString(&out, self.allocator, pane.id) catch continue;
            var sbuf: [64]u8 = undefined;
            const head = std.fmt.bufPrint(&sbuf, ",\"seq\":{d},\"total\":{d},\"patches\":[", .{ pane.seq, lines.items.len }) catch continue;
            out.appendSlice(self.allocator, head) catch continue;
            var ibuf: [24]u8 = undefined;
            for (changed_idxs.items, 0..) |row_idx, pi| {
                if (pi > 0) out.append(self.allocator, ',') catch continue;
                const prefix = std.fmt.bufPrint(&ibuf, "[{d},", .{row_idx}) catch continue;
                out.appendSlice(self.allocator, prefix) catch continue;
                proto.appendJsonString(&out, self.allocator, lines.items[row_idx]) catch continue;
                out.append(self.allocator, ']') catch continue;
            }
            out.appendSlice(self.allocator, "],\"session\":") catch continue;
            proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch continue;
            out.appendSlice(self.allocator, "}\n") catch continue;

            for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
            self.pending_prompts.deinit(self.allocator);
            for (self.clients.items) |c| {
                if (c.findSub(pane.id)) |sub| {
                    if (sub.format == .html and sub.diff and sub.unwrap == unwrap) {
                        c.enqueue(self.allocator, out.items);
                    }
                }
            }
        }

        // 2. Full-frame broadcasting for non-diff HTML/plain subscribers (backwards-compatible)
        const Variant = struct { fmt: SnapshotFormat, unwrap: bool };
        const variants = [_]Variant{
            .{ .fmt = .html, .unwrap = false },
            .{ .fmt = .html, .unwrap = true },
            .{ .fmt = .plain, .unwrap = false },
            .{ .fmt = .plain, .unwrap = true },
        };

        for (variants, 0..) |v, vi| {
            var any_sub = false;
            for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
            self.pending_prompts.deinit(self.allocator);
            for (self.clients.items) |c| {
                if (c.findSub(pane.id)) |sub| {
                    if (sub.format == v.fmt and sub.unwrap == v.unwrap and !sub.diff) {
                        any_sub = true;
                        break;
                    }
                }
            }
            if (!any_sub) continue;

            const vt_fmt: vt_mod.Format = switch (v.fmt) {
                .vt => .vt,
                .html => .html,
                .plain, .runs => .plain,
            };
            const extra: vt_mod.TerminalFormatter.Extra = switch (v.fmt) {
                .vt => .all,
                .html => .styles,
                .plain, .runs => .none,
            };
            const rendered = pane.vt.formatTailAlloc(self.allocator, vt_fmt, extra, v.unwrap, live_frame_tail_lines) catch continue;
            defer self.allocator.free(rendered);

            const hash = std.hash.Wyhash.hash(0, rendered);
            if (pane.has_frame_hash[vi] and pane.last_frame_hashes[vi] == hash) {
                self.frames_deduped +|= 1;
                continue;
            }
            pane.has_frame_hash[vi] = true;
            pane.last_frame_hashes[vi] = hash;
            self.frames_sent +|= 1;

            const payload = self.wrapRenderedFrameAlloc(pane, v.fmt, rendered, "frame") catch continue;
            defer self.allocator.free(payload);

            for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
            self.pending_prompts.deinit(self.allocator);
            for (self.clients.items) |c| {
                if (c.findSub(pane.id)) |sub| {
                    if (sub.format == v.fmt and sub.unwrap == v.unwrap and !sub.diff) {
                        c.enqueue(self.allocator, payload);
                    }
                }
            }
        }
    }

    fn buildSnapshotFrameAlloc(
        self: *Server,
        pane: *const Pane,
        fmt: SnapshotFormat,
        unwrap: bool,
        event_type: []const u8,
        max_lines: usize,
    ) ![]u8 {
        const vt_fmt: vt_mod.Format = switch (fmt) {
            .vt => .vt,
            .html => .html,
            .plain, .runs => .plain,
        };
        const extra: vt_mod.TerminalFormatter.Extra = switch (fmt) {
            .vt => .all,
            .html => .styles,
            .plain, .runs => .none,
        };

        const rendered = try pane.vt.formatTailAlloc(self.allocator, vt_fmt, extra, unwrap, max_lines);
        defer self.allocator.free(rendered);
        return self.wrapRenderedFrameAlloc(pane, fmt, rendered, event_type);
    }

    fn wrapRenderedFrameAlloc(
        self: *Server,
        pane: *const Pane,
        fmt: SnapshotFormat,
        rendered: []const u8,
        event_type: []const u8,
    ) ![]u8 {
        const b64 = try proto.encodeBase64Alloc(self.allocator, rendered);
        defer self.allocator.free(b64);

        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(self.allocator);

        try out.appendSlice(self.allocator, "{\"type\":");
        try proto.appendJsonString(&out, self.allocator, event_type);
        try out.appendSlice(self.allocator, ",\"id\":");
        try proto.appendJsonString(&out, self.allocator, pane.id);
        try out.appendSlice(self.allocator, ",\"format\":");
        try proto.appendJsonString(&out, self.allocator, fmt.asSlice());

        var seq_buf: [32]u8 = undefined;
        const seq_str = try std.fmt.bufPrint(&seq_buf, ",\"seq\":{d},\"data\":\"", .{pane.seq});
        try out.appendSlice(self.allocator, seq_str);
        try out.appendSlice(self.allocator, b64);
        try out.appendSlice(self.allocator, "\",\"session\":");
        try proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id)));
        try out.appendSlice(self.allocator, "}\n");

        return out.toOwnedSlice(self.allocator);
    }

    fn broadcastBell(self: *Server, pane: *const Pane) void {
        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"bell\",\"id\":") catch return;
        proto.appendJsonString(&out, self.allocator, pane.id) catch return;
        var buf: [32]u8 = undefined;
        const cnt = std.fmt.bufPrint(&buf, ",\"count\":{d}}}\n", .{pane.vt.bell_count}) catch return;
        out.appendSlice(self.allocator, cnt) catch return;

        for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
        self.pending_prompts.deinit(self.allocator);
        for (self.clients.items) |c| {
            if (c.authenticated and (c.wants_events or c.findSub(pane.id) != null)) {
                c.enqueue(self.allocator, out.items);
            }
        }
    }

    fn broadcastNotification(self: *Server, pane: *const Pane, title: []const u8, body: []const u8) void {
        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"notification\",\"id\":") catch return;
        proto.appendJsonString(&out, self.allocator, pane.id) catch return;
        out.appendSlice(self.allocator, ",\"title\":") catch return;
        proto.appendJsonString(&out, self.allocator, title) catch return;
        out.appendSlice(self.allocator, ",\"body\":") catch return;
        proto.appendJsonString(&out, self.allocator, body) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;

        for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
        self.pending_prompts.deinit(self.allocator);
        for (self.clients.items) |c| {
            if (c.authenticated and (c.wants_events or c.findSub(pane.id) != null)) {
                c.enqueue(self.allocator, out.items);
            }
        }
    }

    fn broadcastClipboard(self: *Server, pane: *const Pane, text: []const u8) void {
        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"clipboard\",\"id\":") catch return;
        proto.appendJsonString(&out, self.allocator, pane.id) catch return;
        out.appendSlice(self.allocator, ",\"text\":") catch return;
        proto.appendJsonString(&out, self.allocator, text) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;

        for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
        self.pending_prompts.deinit(self.allocator);
        for (self.clients.items) |c| {
            if (c.authenticated and c.findSub(pane.id) != null) {
                c.enqueue(self.allocator, out.items);
            }
        }
    }

    fn broadcastMeta(self: *Server, pane: *const Pane) void {
        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"meta\",\"id\":") catch return;
        proto.appendJsonString(&out, self.allocator, pane.id) catch return;
        out.appendSlice(self.allocator, ",\"session\":") catch return;
        proto.appendSessionMetaJson(&out, self.allocator, pane.meta(self.countClients(pane.id))) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;

        for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
        self.pending_prompts.deinit(self.allocator);
        for (self.clients.items) |c| {
            if (c.authenticated) c.enqueue(self.allocator, out.items);
        }
    }

    fn broadcastExit(self: *Server, pane: *const Pane) void {
        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"exit\",\"id\":") catch return;
        proto.appendJsonString(&out, self.allocator, pane.id) catch return;
        var buf: [32]u8 = undefined;
        const code_str = std.fmt.bufPrint(&buf, ",\"exit_code\":{d}}}\n", .{pane.pty.exit_code orelse 0}) catch return;
        out.appendSlice(self.allocator, code_str) catch return;

        for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
        self.pending_prompts.deinit(self.allocator);
        for (self.clients.items) |c| {
            if (c.authenticated) c.enqueue(self.allocator, out.items);
        }
    }

    fn sendError(self: *Server, client: *Client, msg: []const u8) void {
        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"type\":\"error\",\"message\":") catch return;
        proto.appendJsonString(&out, self.allocator, msg) catch return;
        out.appendSlice(self.allocator, "}\n") catch return;
        self.reply(client, out.items);
    }

    fn findPane(self: *Server, id: []const u8) ?*Pane {
        for (self.panes.items) |p| {
            if (std.mem.eql(u8, p.id, id) or std.mem.eql(u8, p.name, id)) return p;
        }
        return null;
    }

    fn countClients(self: *const Server, id: []const u8) usize {
        var count: usize = 0;
        for (self.pending_prompts.items) |pp| self.allocator.free(pp.id);
        self.pending_prompts.deinit(self.allocator);
        for (self.clients.items) |c| {
            if (!c.closed and c.findSub(id) != null) count += 1;
        }
        return count;
    }
};

fn installSignals() void {
    var sa_stop: posix.Sigaction = .{
        .handler = .{ .handler = handleSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.INT, &sa_stop, null);
    posix.sigaction(.TERM, &sa_stop, null);

    var sa_ign: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.PIPE, &sa_ign, null);
}

fn setNonBlockingCloexec(fd: posix.fd_t) void {
    _ = fcntl(fd, F_SETFD_C, FD_CLOEXEC_C);
    const fl = fcntl(fd, F_GETFL_C);
    if (fl >= 0) _ = fcntl(fd, F_SETFL_C, fl | O_NONBLOCK_C);
}

fn formatDuplicateName(buf: *[144]u8, src_name: []const u8, fallback: []const u8) []const u8 {
    // Turn "Claude Code" -> "Claude Code (2)" and "Claude Code (2)" -> "Claude Code (3)"
    if (src_name.len >= 5 and src_name[src_name.len - 1] == ')') {
        if (std.mem.lastIndexOf(u8, src_name, " (")) |open_idx| {
            const num_slice = src_name[open_idx + 2 .. src_name.len - 1];
            if (std.fmt.parseInt(u32, num_slice, 10)) |n| {
                const base = src_name[0..@min(open_idx, 120)];
                return std.fmt.bufPrint(buf, "{s} ({d})", .{ base, n + 1 }) catch fallback;
            } else |_| {}
        }
    }
    return std.fmt.bufPrint(buf, "{s} (2)", .{src_name[0..@min(src_name.len, 120)]}) catch fallback;
}

fn resolveMaxScrollbackBytes() usize {
    if (std.c.getenv("DEN_MAX_SCROLLBACK_MB")) |p| {
        const mb = std.fmt.parseInt(usize, std.mem.span(p), 10) catch 2;
        const clamped: usize = @max(@as(usize, 1), @min(@as(usize, 16), mb));
        return clamped * 1024 * 1024;
    }
    return 2 * 1024 * 1024;
}

fn bindUnixSocket(allocator: std.mem.Allocator, path: []const u8) !posix.fd_t {
    if (std.fs.path.dirname(path)) |dir| {
        const dir_z = try allocator.dupeSentinel(u8, dir, 0);
        defer allocator.free(dir_z);
        _ = mkdir(dir_z.ptr, 0o700);
        _ = chmod(dir_z.ptr, 0o700);
    }

    var addr: std.c.sockaddr.un = std.mem.zeroes(std.c.sockaddr.un);
    addr.family = std.c.AF.UNIX;
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);

    // Probe existing socket first so a second `dend` NEVER clobbers a live daemon!
    const probe = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (probe >= 0) {
        const alive = std.c.connect(probe, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) == 0;
        _ = std.c.close(probe);
        if (alive) return error.DaemonAlreadyRunning;
    }

    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    _ = unlink(path_z.ptr);

    const sock = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (sock < 0) return error.SocketCreateFailed;
    errdefer _ = std.c.close(sock);

    if (std.c.bind(sock, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) {
        return error.BindFailed;
    }
    _ = chmod(path_z.ptr, 0o600);

    if (std.c.listen(sock, 32) != 0) return error.ListenFailed;
    setNonBlockingCloexec(sock);
    return sock;
}

fn bindTcpSocket(ip: [4]u8, port: u16) !posix.fd_t {
    const sock = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
    if (sock < 0) return error.SocketCreateFailed;
    errdefer _ = std.c.close(sock);

    const one: c_int = 1;
    _ = std.c.setsockopt(sock, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, @ptrCast(&one), @sizeOf(c_int));

    var addr: std.c.sockaddr.in = std.mem.zeroes(std.c.sockaddr.in);
    if (@hasField(std.c.sockaddr.in, "len")) addr.len = @sizeOf(std.c.sockaddr.in);
    addr.family = std.c.AF.INET;
    addr.port = std.mem.nativeToBig(u16, port);
    addr.addr = @bitCast(ip);

    if (std.c.bind(sock, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)) != 0) return error.BindFailed;
    if (std.c.listen(sock, 32) != 0) return error.ListenFailed;
    setNonBlockingCloexec(sock);
    return sock;
}

fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn clampDim(val: ?i64, default_val: u16, min_v: u16, max_v: u16) u16 {
    const n = val orelse return default_val;
    if (n < min_v) return min_v;
    if (n > max_v) return max_v;
    return @intCast(n);
}
