//! Lightweight client for `dend` (the persistent PTY + `libghostty-vt` daemon).
//!
//! Imports ONLY `std` + `protocol.zig` + `terminal/mode.zig` — ZERO dependency
//! on `libghostty-vt`, so the `den` shell binary stays lean (~1.9 MB).

const std = @import("std");
const posix = std.posix;
const builtin = @import("builtin");
const proto = @import("../daemon/protocol.zig");
const terminal_mode = @import("../utils/terminal/mode.zig");
const networking = @import("../executor/networking.zig");

extern "c" fn setsid() std.c.pid_t;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn open(path: [*:0]const u8, oflag: c_int, ...) c_int;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;

var winch_received: std.atomic.Value(bool) = .init(false);

fn handleWinch(_: std.c.SIG) callconv(.c) void {
    winch_received.store(true, .release);
}

fn writeFd(fd: posix.fd_t, data: []const u8) !void {
    var written: usize = 0;
    while (written < data.len) {
        const n = std.c.write(fd, data[written..].ptr, data.len - written);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        written += @intCast(n);
    }
}

fn connectUnix(path: []const u8) !posix.fd_t {
    if (comptime builtin.os.tag == .windows) return error.UnsupportedPlatform;
    const sock = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (sock < 0) return error.SocketCreateFailed;
    errdefer _ = std.c.close(sock);

    var addr: std.c.sockaddr.un = std.mem.zeroes(std.c.sockaddr.un);
    addr.family = std.c.AF.UNIX;
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);

    if (std.c.connect(sock, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) {
        return error.ConnectionFailed;
    }
    return sock;
}

fn readLine(alloc: std.mem.Allocator, fd: posix.fd_t, pending: *std.ArrayList(u8)) !?[]u8 {
    var tmp: [4096]u8 = undefined;
    while (true) {
        if (std.mem.indexOfScalar(u8, pending.items, '\n')) |nl| {
            const line = try alloc.dupe(u8, std.mem.trim(u8, pending.items[0..nl], "\r"));
            const rem = pending.items.len - (nl + 1);
            if (rem > 0) std.mem.copyForwards(u8, pending.items[0..rem], pending.items[nl + 1 ..]);
            pending.items.len = rem;
            return line;
        }
        const n = std.c.read(fd, &tmp, tmp.len);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) return null;
        try pending.appendSlice(alloc, tmp[0..@intCast(n)]);
        if (pending.items.len > proto.max_line_bytes) return error.LineTooLong;
    }
}

fn authenticateIfNeeded(alloc: std.mem.Allocator, fd: posix.fd_t, pending: *std.ArrayList(u8)) !void {
    const tok_ptr = std.c.getenv("DEN_SERVE_TOKEN") orelse return;
    const token = std.mem.span(tok_ptr);
    if (token.len == 0) return;

    var req = std.ArrayList(u8).empty;
    defer req.deinit(alloc);
    try req.appendSlice(alloc, "{\"op\":\"auth\",\"token\":");
    try proto.appendJsonString(&req, alloc, token);
    try req.appendSlice(alloc, "}\n");
    try writeFd(fd, req.items);

    const resp = (try readLine(alloc, fd, pending)) orelse return error.AuthFailed;
    defer alloc.free(resp);
    if (std.mem.indexOf(u8, resp, "\"auth_ok\"") == null) return error.AuthFailed;
}

fn connectDefault(alloc: std.mem.Allocator, remote: ?[]const u8) !posix.fd_t {
    if (remote) |spec| {
        var host: []const u8 = "127.0.0.1";
        var port: u16 = 7878;
        if (std.mem.lastIndexOfScalar(u8, spec, ':')) |colon| {
            if (colon > 0) host = spec[0..colon];
            const p = spec[colon + 1 ..];
            if (p.len > 0) port = try std.fmt.parseInt(u16, p, 10);
        } else if (spec.len > 0) {
            host = spec;
        }
        return networking.connectToAddress(host, port, true) orelse return error.ConnectionFailed;
    }

    const sock_path = try proto.defaultSocketPathAlloc(alloc);
    defer alloc.free(sock_path);
    return connectUnix(sock_path) catch |err| {
        if (err != error.ConnectionFailed) return err;
        // Auto-start sibling `dend` in the background (just like tmux/rex)
        if (tryAutoStartDaemon(alloc, sock_path)) {
            var attempt: usize = 0;
            while (attempt < 30) : (attempt += 1) {
                if (connectUnix(sock_path)) |fd| return fd else |_| {}
                var dummy = [_]posix.pollfd{};
                _ = posix.poll(&dummy, 50) catch {};
            }
        }
        return err;
    };
}

fn tryAutoStartDaemon(alloc: std.mem.Allocator, sock_path: []const u8) bool {
    if (comptime builtin.os.tag == .windows) return false;
    const sock_z = alloc.dupeSentinel(u8, sock_path, 0) catch return false;
    defer alloc.free(sock_z);

    // Prefer sibling `dend` next to running `den`, otherwise search PATH for `dend`.
    const dend_path_z: [:0]u8 = blk: {
        var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (std.process.executablePath(std.Options.debug_io, &exe_buf)) |exe_len| {
            const exe_path = exe_buf[0..exe_len];
            if (std.mem.lastIndexOfScalar(u8, exe_path, '/')) |slash| {
                const dir = exe_path[0..slash];
                if (alloc.allocSentinel(u8, dir.len + 5, 0)) |candidate| {
                    @memcpy(candidate[0..dir.len], dir);
                    @memcpy(candidate[dir.len..], "/dend");
                    if (access(candidate.ptr, 1) == 0) break :blk candidate;
                    alloc.free(candidate);
                } else |_| {}
            }
        } else |_| {}
        break :blk alloc.dupeSentinel(u8, "dend", 0) catch return false;
    };
    defer alloc.free(dend_path_z);

    const pid = std.c.fork();
    if (pid < 0) return false;
    if (pid == 0) {
        _ = setsid();
        const devnull = open("/dev/null", 2);
        if (devnull >= 0) {
            _ = std.c.dup2(devnull, 0);
            _ = std.c.dup2(devnull, 1);
            _ = std.c.dup2(devnull, 2);
            if (devnull > 2) _ = std.c.close(devnull);
        }
        var argv = [_:null]?[*:0]const u8{ dend_path_z.ptr, "--socket", sock_z.ptr, null };
        _ = execvp(dend_path_z.ptr, &argv);
        std.c._exit(127);
    }
    return true;
}

fn getLocalTermSize() struct { cols: u16, rows: u16 } {
    if (comptime builtin.os.tag == .windows) return .{ .cols = 120, .rows = 36 };
    var ws: posix.winsize = undefined;
    if (posix.system.ioctl(posix.STDOUT_FILENO, posix.T.IOCGWINSZ, @intFromPtr(&ws)) == 0 and ws.col > 0 and ws.row > 0) {
        return .{ .cols = ws.col, .rows = ws.row };
    }
    return .{ .cols = 120, .rows = 36 };
}

/// Entry point for `den session <subcommand> [args...]`.
pub fn runCli(alloc: std.mem.Allocator, args: []const []const u8) !u8 {
    if (comptime builtin.os.tag == .windows) {
        _ = std.c.write(2, "den session: Unix/macOS only\n", 29);
        return 1;
    }

    if (args.len == 0 or std.mem.eql(u8, args[0], "help") or std.mem.eql(u8, args[0], "--help")) {
        const help =
            \\den session — Persistent PTY + libghostty-vt session manager
            \\
            \\Subcommands:
            \\  den session ls [--json] [--remote host:port]
            \\  den session new [name] [--cmd <cmd>] [--cwd <dir>] [--env K=V] [--attach]
            \\  den session attach <id|name> [--remote host:port]
            \\  den session send <id|name> <text> [--enter] [--paste]
            \\  den session capture <id|name> [--format plain|vt|html] [--unwrap]
            \\  den session search <id|name> <query>
            \\  den session rename <id|name> <new-name>
            \\  den session key <id|name> <key> [--ctrl] [--alt] [--shift]
            \\  den session duplicate <id|name> [new-name]
            \\  den session pin <id|name> [--unpin]
            \\  den session wait <id|name> [--timeout <sec>]
            \\  den session restart <id|name>
            \\  den session signal <id|name> <INT|TERM|HUP|TSTP|CONT>
            \\  den session health
            \\  den session save
            \\  den session restore
            \\  den session prune
            \\  den session kill <id|name>
            \\
            \\Detach from an attached session without killing it: press Ctrl+] then d.
            \\Start the daemon with: dend [--listen 127.0.0.1:7878]
            \\
        ;
        try writeFd(1, help);
        return 0;
    }

    const sub = args[0];
    const rest = args[1..];
    var remote: ?[]const u8 = null;
    for (rest, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--remote") and i + 1 < rest.len) remote = rest[i + 1];
    }

    const fd = connectDefault(alloc, remote) catch {
        try writeFd(2, "den session: could not connect to dend (start it with `dend` or `zig build dend`)\n");
        return 1;
    };
    defer _ = std.c.close(fd);

    var pending = std.ArrayList(u8).empty;
    defer pending.deinit(alloc);

    if (remote != null or std.c.getenv("DEN_SERVE_TOKEN") != null) {
        authenticateIfNeeded(alloc, fd, &pending) catch {
            try writeFd(2, "den session: authentication failed (check DEN_SERVE_TOKEN)\n");
            return 1;
        };
    }

    if (std.mem.eql(u8, sub, "ls") or std.mem.eql(u8, sub, "list")) {
        var json_mode = false;
        for (rest) |a| {
            if (std.mem.eql(u8, a, "--json")) json_mode = true;
        }
        try writeFd(fd, "{\"op\":\"list\"}\n");
        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        if (json_mode) {
            try writeFd(1, line);
            try writeFd(1, "\n");
            return 0;
        }
        try printSessionTable(alloc, line);
        return 0;
    }

    if (std.mem.eql(u8, sub, "new") or std.mem.eql(u8, sub, "create")) {
        var name: ?[]const u8 = null;
        var cmd: ?[]const u8 = null;
        var cwd: ?[]const u8 = null;
        var do_attach = false;
        var env_list = std.ArrayList([]const u8).empty;
        defer env_list.deinit(alloc);
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "--cmd") and i + 1 < rest.len) {
                i += 1;
                cmd = rest[i];
            } else if (std.mem.eql(u8, a, "--cwd") and i + 1 < rest.len) {
                i += 1;
                cwd = rest[i];
            } else if ((std.mem.eql(u8, a, "--env") or std.mem.eql(u8, a, "-e")) and i + 1 < rest.len) {
                i += 1;
                try env_list.append(alloc, rest[i]);
            } else if (std.mem.eql(u8, a, "--remote") and i + 1 < rest.len) {
                i += 1;
            } else if (std.mem.eql(u8, a, "--attach") or std.mem.eql(u8, a, "-a")) {
                do_attach = true;
            } else if (!std.mem.startsWith(u8, a, "-") and name == null) {
                name = a;
            }
        }

        const sz = getLocalTermSize();
        var req = std.ArrayList(u8).empty;
        defer req.deinit(alloc);
        var buf: [128]u8 = undefined;
        try req.appendSlice(alloc, try std.fmt.bufPrint(&buf, "{{\"op\":\"create\",\"cols\":{d},\"rows\":{d}", .{ sz.cols, sz.rows }));
        if (name) |n| {
            try req.appendSlice(alloc, ",\"name\":");
            try proto.appendJsonString(&req, alloc, n);
        }
        if (cmd) |c| {
            try req.appendSlice(alloc, ",\"cmd\":");
            try proto.appendJsonString(&req, alloc, c);
        }
        if (cwd) |d| {
            try req.appendSlice(alloc, ",\"cwd\":");
            try proto.appendJsonString(&req, alloc, d);
        }
        if (env_list.items.len > 0) {
            try req.appendSlice(alloc, ",\"env\":{");
            var emitted: usize = 0;
            for (env_list.items) |kv| {
                if (std.mem.indexOfScalar(u8, kv, '=')) |eq| {
                    if (eq == 0) continue;
                    if (emitted > 0) try req.append(alloc, ',');
                    try proto.appendJsonString(&req, alloc, kv[0..eq]);
                    try req.append(alloc, ':');
                    try proto.appendJsonString(&req, alloc, kv[eq + 1 ..]);
                    emitted += 1;
                }
            }
            try req.append(alloc, '}');
        }
        try req.appendSlice(alloc, "}\n");
        try writeFd(fd, req.items);

        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);

        if (!do_attach) {
            try writeFd(1, line);
            try writeFd(1, "\n");
            return 0;
        }

        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const sess = parsed.value.object.get("session") orelse return 1;
        const id = sess.object.get("id").?.string;
        return attachLoop(alloc, fd, &pending, id);
    }

    if (std.mem.eql(u8, sub, "attach")) {
        if (rest.len == 0) {
            try writeFd(2, "den session attach: missing session id or name\n");
            return 1;
        }
        return attachLoop(alloc, fd, &pending, rest[0]);
    }

    if (std.mem.eql(u8, sub, "send")) {
        if (rest.len < 2) {
            try writeFd(2, "den session send: expected <id> <text>\n");
            return 1;
        }
        const id = rest[0];
        var send_enter = false;
        var is_paste = false;
        var text = std.ArrayList(u8).empty;
        defer text.deinit(alloc);
        var i: usize = 1;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "--enter")) {
                send_enter = true;
            } else if (std.mem.eql(u8, a, "--paste")) {
                is_paste = true;
            } else if (std.mem.eql(u8, a, "--remote") and i + 1 < rest.len) {
                i += 1;
            } else {
                if (text.items.len > 0) try text.append(alloc, ' ');
                try text.appendSlice(alloc, a);
            }
        }
        if (send_enter) try text.append(alloc, '\r');

        const b64 = try proto.encodeBase64Alloc(alloc, text.items);
        defer alloc.free(b64);

        var req = std.ArrayList(u8).empty;
        defer req.deinit(alloc);
        try req.appendSlice(alloc, "{\"op\":\"input\",\"id\":");
        try proto.appendJsonString(&req, alloc, id);
        try req.appendSlice(alloc, ",\"data\":\"");
        try req.appendSlice(alloc, b64);
        if (is_paste) {
            try req.appendSlice(alloc, "\",\"paste\":true}\n");
        } else {
            try req.appendSlice(alloc, "\"}\n");
        }
        try writeFd(fd, req.items);
        return 0;
    }

    if (std.mem.eql(u8, sub, "capture")) {
        if (rest.len == 0) {
            try writeFd(2, "den session capture: missing session id\n");
            return 1;
        }
        const id = rest[0];
        var fmt: []const u8 = "plain";
        var unwrap = false;
        var i: usize = 1;
        while (i < rest.len) : (i += 1) {
            if (std.mem.eql(u8, rest[i], "--format") and i + 1 < rest.len) {
                i += 1;
                fmt = rest[i];
            } else if (std.mem.eql(u8, rest[i], "--unwrap")) {
                unwrap = true;
            }
        }
        var req = std.ArrayList(u8).empty;
        defer req.deinit(alloc);
        try req.appendSlice(alloc, "{\"op\":\"snapshot\",\"id\":");
        try proto.appendJsonString(&req, alloc, id);
        try req.appendSlice(alloc, ",\"format\":");
        try proto.appendJsonString(&req, alloc, fmt);
        try req.appendSlice(alloc, if (unwrap) ",\"unwrap\":true}\n" else ",\"unwrap\":false}\n");
        try writeFd(fd, req.items);

        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        if (parsed.value.object.get("data")) |d| {
            const decoded = try proto.decodeBase64Alloc(alloc, d.string);
            defer alloc.free(decoded);
            try writeFd(1, decoded);
            if (decoded.len == 0 or decoded[decoded.len - 1] != '\n') try writeFd(1, "\n");
            return 0;
        }
        try writeFd(2, line);
        try writeFd(2, "\n");
        return 1;
    }

    if (std.mem.eql(u8, sub, "rename")) {
        if (rest.len < 2) {
            try writeFd(2, "den session rename: expected <id> <new-name>\n");
            return 1;
        }
        var req = std.ArrayList(u8).empty;
        defer req.deinit(alloc);
        try req.appendSlice(alloc, "{\"op\":\"rename\",\"id\":");
        try proto.appendJsonString(&req, alloc, rest[0]);
        try req.appendSlice(alloc, ",\"name\":");
        try proto.appendJsonString(&req, alloc, rest[1]);
        try req.appendSlice(alloc, "}\n");
        try writeFd(fd, req.items);
        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        try writeFd(1, line);
        try writeFd(1, "\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "signal")) {
        if (rest.len < 1) {
            try writeFd(2, "den session signal: expected <id> [INT|TERM|HUP|TSTP|CONT]\n");
            return 1;
        }
        const sig = if (rest.len >= 2) rest[1] else "INT";
        var req = std.ArrayList(u8).empty;
        defer req.deinit(alloc);
        try req.appendSlice(alloc, "{\"op\":\"signal\",\"id\":");
        try proto.appendJsonString(&req, alloc, rest[0]);
        try req.appendSlice(alloc, ",\"signal\":");
        try proto.appendJsonString(&req, alloc, sig);
        try req.appendSlice(alloc, "}\n");
        try writeFd(fd, req.items);
        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        try writeFd(1, line);
        try writeFd(1, "\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "search")) {
        if (rest.len < 2) {
            try writeFd(2, "den session search: expected <id> <query>\n");
            return 1;
        }
        var req = std.ArrayList(u8).empty;
        defer req.deinit(alloc);
        try req.appendSlice(alloc, "{\"op\":\"search\",\"id\":");
        try proto.appendJsonString(&req, alloc, rest[0]);
        try req.appendSlice(alloc, ",\"query\":");
        try proto.appendJsonString(&req, alloc, rest[1]);
        try req.appendSlice(alloc, "}\n");
        try writeFd(fd, req.items);
        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        try writeFd(1, line);
        try writeFd(1, "\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "key")) {
        if (rest.len < 2) {
            try writeFd(2, "den session key: expected <id> <key> [--ctrl] [--alt] [--shift]\n");
            return 1;
        }
        var ctrl = false;
        var alt = false;
        var shift = false;
        for (rest[2..]) |flag| {
            if (std.mem.eql(u8, flag, "--ctrl")) ctrl = true;
            if (std.mem.eql(u8, flag, "--alt")) alt = true;
            if (std.mem.eql(u8, flag, "--shift")) shift = true;
        }
        var req = std.ArrayList(u8).empty;
        defer req.deinit(alloc);
        try req.appendSlice(alloc, "{\"op\":\"key\",\"id\":");
        try proto.appendJsonString(&req, alloc, rest[0]);
        try req.appendSlice(alloc, ",\"key\":");
        try proto.appendJsonString(&req, alloc, rest[1]);
        try req.appendSlice(alloc, if (ctrl) ",\"ctrl\":true" else ",\"ctrl\":false");
        try req.appendSlice(alloc, if (alt) ",\"alt\":true" else ",\"alt\":false");
        try req.appendSlice(alloc, if (shift) ",\"shift\":true}\n" else ",\"shift\":false}\n");
        try writeFd(fd, req.items);
        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        try writeFd(1, line);
        try writeFd(1, "\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "duplicate") or std.mem.eql(u8, sub, "dup")) {
        if (rest.len == 0) {
            try writeFd(2, "den session duplicate: missing session id\n");
            return 1;
        }
        var req = std.ArrayList(u8).empty;
        defer req.deinit(alloc);
        try req.appendSlice(alloc, "{\"op\":\"duplicate\",\"id\":");
        try proto.appendJsonString(&req, alloc, rest[0]);
        if (rest.len >= 2 and !std.mem.startsWith(u8, rest[1], "-")) {
            try req.appendSlice(alloc, ",\"name\":");
            try proto.appendJsonString(&req, alloc, rest[1]);
        }
        try req.appendSlice(alloc, "}\n");
        try writeFd(fd, req.items);
        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        try writeFd(1, line);
        try writeFd(1, "\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "pin")) {
        if (rest.len == 0) {
            try writeFd(2, "den session pin: missing session id\n");
            return 1;
        }
        var unpin = false;
        for (rest[1..]) |a| {
            if (std.mem.eql(u8, a, "--unpin")) unpin = true;
        }
        var req = std.ArrayList(u8).empty;
        defer req.deinit(alloc);
        try req.appendSlice(alloc, "{\"op\":\"pin\",\"id\":");
        try proto.appendJsonString(&req, alloc, rest[0]);
        try req.appendSlice(alloc, if (unpin) ",\"pinned\":false}\n" else ",\"pinned\":true}\n");
        try writeFd(fd, req.items);
        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        try writeFd(1, line);
        try writeFd(1, "\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "wait")) {
        if (rest.len == 0) {
            try writeFd(2, "den session wait: missing session id\n");
            return 1;
        }
        const id = rest[0];
        var timeout_sec: i64 = 0;
        var wi: usize = 1;
        while (wi < rest.len) : (wi += 1) {
            if (std.mem.eql(u8, rest[wi], "--timeout") and wi + 1 < rest.len) {
                wi += 1;
                timeout_sec = std.fmt.parseInt(i64, rest[wi], 10) catch 0;
            }
        }
        try writeFd(fd, "{\"op\":\"subscribe_events\"}\n");
        var elapsed_ms: i64 = 0;
        while (true) {
            var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
            const ready = posix.poll(&pfd, 250) catch 0;
            if (ready == 0) {
                elapsed_ms += 250;
                if (timeout_sec > 0 and elapsed_ms >= timeout_sec * 1000) return 124;
                continue;
            }
            const line = (try readLine(alloc, fd, &pending)) orelse return 1;
            defer alloc.free(line);
            var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const obj = parsed.value.object;
            const ev = (obj.get("type") orelse continue).string;
            if (std.mem.eql(u8, ev, "exit")) {
                if (obj.get("id")) |eid| {
                    if (std.mem.eql(u8, eid.string, id)) {
                        const code: i64 = if (obj.get("exit_code")) |ec| ec.integer else 0;
                        return @intCast(@max(0, @min(255, code)));
                    }
                }
            } else if (std.mem.eql(u8, ev, "sessions")) {
                if (obj.get("sessions")) |list| {
                    var found = false;
                    for (list.array.items) |item| {
                        const sid_v = item.object.get("id") orelse continue;
                        const name_v = item.object.get("name") orelse continue;
                        if (std.mem.eql(u8, sid_v.string, id) or std.mem.eql(u8, name_v.string, id)) {
                            found = true;
                            if (!(item.object.get("alive").?.bool)) {
                                const code: i64 = if (item.object.get("exit_code")) |ec| (if (ec == .integer) ec.integer else 0) else 0;
                                return @intCast(@max(0, @min(255, code)));
                            }
                        }
                    }
                    if (!found) return 1;
                }
            }
        }
    }

    if (std.mem.eql(u8, sub, "ui-input") or std.mem.eql(u8, sub, "ui-pick")) {
        const is_pick = std.mem.eql(u8, sub, "ui-pick");
        var title: []const u8 = if (is_pick) "Choose an item" else "Input";
        var placeholder: []const u8 = "";
        var default_val: []const u8 = "";
        var confirm_label: []const u8 = "Submit";
        var items = std.ArrayList([]const u8).empty;
        defer items.deinit(alloc);

        var ui_i: usize = 0;
        while (ui_i < rest.len) : (ui_i += 1) {
            const a = rest[ui_i];
            if (std.mem.eql(u8, a, "--title") and ui_i + 1 < rest.len) {
                ui_i += 1;
                title = rest[ui_i];
            } else if (std.mem.eql(u8, a, "--placeholder") and ui_i + 1 < rest.len) {
                ui_i += 1;
                placeholder = rest[ui_i];
            } else if (std.mem.eql(u8, a, "--default") and ui_i + 1 < rest.len) {
                ui_i += 1;
                default_val = rest[ui_i];
            } else if (std.mem.eql(u8, a, "--confirm") and ui_i + 1 < rest.len) {
                ui_i += 1;
                confirm_label = rest[ui_i];
            } else if (std.mem.eql(u8, a, "--remote") and ui_i + 1 < rest.len) {
                ui_i += 1;
            } else if (!std.mem.startsWith(u8, a, "-")) {
                try items.append(alloc, a);
            }
        }

        var req = std.ArrayList(u8).empty;
        defer req.deinit(alloc);
        try req.appendSlice(alloc, "{\"op\":\"ui_prompt\",\"kind\":");
        try proto.appendJsonString(&req, alloc, if (is_pick) "pick" else "input");
        try req.appendSlice(alloc, ",\"title\":");
        try proto.appendJsonString(&req, alloc, title);
        try req.appendSlice(alloc, ",\"placeholder\":");
        try proto.appendJsonString(&req, alloc, placeholder);
        try req.appendSlice(alloc, ",\"default_value\":");
        try proto.appendJsonString(&req, alloc, default_val);
        try req.appendSlice(alloc, ",\"confirm_label\":");
        try proto.appendJsonString(&req, alloc, confirm_label);
        if (std.c.getenv("DEN_SESSION_ID")) |sid| {
            try req.appendSlice(alloc, ",\"session_id\":");
            try proto.appendJsonString(&req, alloc, std.mem.span(sid));
        }
        try req.appendSlice(alloc, ",\"items\":[");
        for (items.items, 0..) |it, idx| {
            if (idx > 0) try req.append(alloc, ',');
            try proto.appendJsonString(&req, alloc, it);
        }
        try req.appendSlice(alloc, "]}\n");
        try writeFd(fd, req.items);

        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch {
            try writeFd(2, "den session: invalid ui_reply\n");
            return 1;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return 1;
        const obj = parsed.value.object;
        if (obj.get("type")) |t| {
            if (t == .string and std.mem.eql(u8, t.string, "error")) {
                if (obj.get("message")) |m| {
                    if (m == .string) {
                        try writeFd(2, "den session: ");
                        try writeFd(2, m.string);
                        try writeFd(2, "\n");
                    }
                }
                return 1;
            }
        }
        if (obj.get("cancelled")) |c| {
            if (c == .bool and c.bool) return 130;
        }
        const out_val = if (is_pick)
            (if (obj.get("item_id")) |v| (if (v == .string and v.string.len > 0) v.string else "") else "")
        else
            (if (obj.get("value")) |v| (if (v == .string) v.string else "") else "");
        try writeFd(1, out_val);
        try writeFd(1, "\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "health")) {
        try writeFd(fd, "{\"op\":\"health\"}\n");
        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        try writeFd(1, line);
        try writeFd(1, "\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "save")) {
        try writeFd(fd, "{\"op\":\"save_workspace\"}\n");
        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        try writeFd(1, line);
        try writeFd(1, "\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "restore")) {
        try writeFd(fd, "{\"op\":\"restore_workspace\"}\n");
        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        try writeFd(1, line);
        try writeFd(1, "\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "prune")) {
        try writeFd(fd, "{\"op\":\"prune\"}\n");
        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        try writeFd(1, line);
        try writeFd(1, "\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "restart")) {
        if (rest.len == 0) {
            try writeFd(2, "den session restart: missing session id\n");
            return 1;
        }
        var req = std.ArrayList(u8).empty;
        defer req.deinit(alloc);
        try req.appendSlice(alloc, "{\"op\":\"restart\",\"id\":");
        try proto.appendJsonString(&req, alloc, rest[0]);
        try req.appendSlice(alloc, "}\n");
        try writeFd(fd, req.items);
        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        try writeFd(1, line);
        try writeFd(1, "\n");
        return 0;
    }

    if (std.mem.eql(u8, sub, "kill")) {
        if (rest.len == 0) {
            try writeFd(2, "den session kill: missing session id\n");
            return 1;
        }
        var req = std.ArrayList(u8).empty;
        defer req.deinit(alloc);
        try req.appendSlice(alloc, "{\"op\":\"kill\",\"id\":");
        try proto.appendJsonString(&req, alloc, rest[0]);
        try req.appendSlice(alloc, "}\n");
        try writeFd(fd, req.items);

        const line = (try readLine(alloc, fd, &pending)) orelse return 1;
        defer alloc.free(line);
        try writeFd(1, line);
        try writeFd(1, "\n");
        return 0;
    }

    try writeFd(2, "den session: unknown subcommand (run `den session help`)\n");
    return 1;
}

fn printSessionTable(alloc: std.mem.Allocator, json_line: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_line, .{});
    defer parsed.deinit();
    const list_val = parsed.value.object.get("sessions") orelse return;
    if (list_val != .array or list_val.array.items.len == 0) {
        try writeFd(1, "No active sessions. Start one with: den session new\n");
        return;
    }
    try writeFd(1, "ID   NAME             SIZE     CLIENTS  STATUS    CWD / TITLE\n");
    var row_buf: [512]u8 = undefined;
    for (list_val.array.items) |item| {
        const obj = item.object;
        const id = obj.get("id").?.string;
        const name = obj.get("name").?.string;
        const cols: u64 = @intCast(@max(0, obj.get("cols").?.integer));
        const rows: u64 = @intCast(@max(0, obj.get("rows").?.integer));
        const clients: u64 = @intCast(@max(0, obj.get("clients").?.integer));
        const agent_state = obj.get("agent_state").?.string;
        const alive = obj.get("alive").?.bool;
        const cwd = obj.get("cwd").?.string;
        const title = obj.get("title").?.string;
        const status = if (!alive) "exited" else if (!std.mem.eql(u8, agent_state, "none")) agent_state else "active";
        const label = if (title.len > 0) title else cwd;
        const line = std.fmt.bufPrint(&row_buf, "{s:<4} {s:<16} {d}x{d:<5} {d:<8} {s:<9} {s}\n", .{
            id, name, cols, rows, clients, status, label,
        }) catch continue;
        try writeFd(1, line);
    }
}

fn attachLoop(alloc: std.mem.Allocator, sock_fd: posix.fd_t, pending: *std.ArrayList(u8), id: []const u8) !u8 {
    const sz = getLocalTermSize();

    // Send attach request asking for a VT snapshot + live VT stream.
    var req = std.ArrayList(u8).empty;
    defer req.deinit(alloc);
    var buf: [128]u8 = undefined;
    try req.appendSlice(alloc, "{\"op\":\"attach\",\"id\":");
    try proto.appendJsonString(&req, alloc, id);
    try req.appendSlice(alloc, try std.fmt.bufPrint(&buf, ",\"format\":\"vt\",\"cols\":{d},\"rows\":{d},\"resize\":true}}\n", .{ sz.cols, sz.rows }));
    try writeFd(sock_fd, req.items);

    // Put local TTY into raw mode (if stdin is a TTY).
    var saved_termios: ?posix.termios = null;
    if (std.c.isatty(posix.STDIN_FILENO) != 0) {
        if (terminal_mode.get(posix.STDIN_FILENO)) |orig| {
            saved_termios = orig;
            var raw = orig;
            raw.lflag.ICANON = false;
            raw.lflag.ECHO = false;
            raw.lflag.ISIG = false;
            raw.lflag.IEXTEN = false;
            raw.iflag.IXON = false;
            raw.iflag.ICRNL = false;
            raw.oflag.OPOST = false;
            raw.cc[@backingInt(posix.V.MIN)] = 1;
            raw.cc[@backingInt(posix.V.TIME)] = 0;
            terminal_mode.set(posix.STDIN_FILENO, .NOW, raw) catch {};
        } else |_| {}
    }
    defer if (saved_termios) |orig| {
        terminal_mode.set(posix.STDIN_FILENO, .NOW, orig) catch {};
        // Reset alt screen / bracketed paste safety on detach.
        _ = std.c.write(1, "\x1b[?2004l\x1b[0m", 12);
    };

    var sa_winch: posix.Sigaction = .{
        .handler = .{ .handler = handleWinch },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.WINCH, &sa_winch, null);

    var fds = [_]posix.pollfd{
        .{ .fd = posix.STDIN_FILENO, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = sock_fd, .events = posix.POLL.IN, .revents = 0 },
    };

    var io_buf: [8192]u8 = undefined;
    var detach_prefix = false;

    while (true) {
        if (winch_received.swap(false, .acq_rel)) {
            const nsz = getLocalTermSize();
            var rreq = std.ArrayList(u8).empty;
            defer rreq.deinit(alloc);
            rreq.appendSlice(alloc, "{\"op\":\"resize\",\"id\":") catch {};
            proto.appendJsonString(&rreq, alloc, id) catch {};
            const dims = std.fmt.bufPrint(&buf, ",\"cols\":{d},\"rows\":{d}}}\n", .{ nsz.cols, nsz.rows }) catch "";
            rreq.appendSlice(alloc, dims) catch {};
            writeFd(sock_fd, rreq.items) catch break;
        }

        _ = posix.poll(&fds, 100) catch |err| {
            if (err == error.Interrupted) continue;
            break;
        };

        if ((fds[1].revents & (posix.POLL.ERR | posix.POLL.NVAL)) != 0) break;

        // Local keyboard -> daemon PTY
        if ((fds[0].revents & posix.POLL.IN) != 0) {
            const n = std.c.read(posix.STDIN_FILENO, &io_buf, io_buf.len);
            if (n <= 0) break;
            const bytes = io_buf[0..@intCast(n)];

            // Check detach sequence: Ctrl+] (0x1D) followed by 'd'
            if (bytes.len == 1 and bytes[0] == 0x1d and !detach_prefix) {
                detach_prefix = true;
                continue;
            }
            if (detach_prefix) {
                detach_prefix = false;
                if (bytes.len >= 1 and (bytes[0] == 'd' or bytes[0] == 'D')) {
                    // Clean detach without killing session!
                    break;
                }
                // Forward the held Ctrl+] byte if user pressed something else.
                try sendInputChunk(alloc, sock_fd, id, &[_]u8{0x1d});
            }
            try sendInputChunk(alloc, sock_fd, id, bytes);
        }

        // Daemon VT stream -> local stdout
        if ((fds[1].revents & (posix.POLL.IN | posix.POLL.HUP)) != 0) {
            const n = std.c.read(sock_fd, &io_buf, io_buf.len);
            if (n <= 0) break;
            try pending.appendSlice(alloc, io_buf[0..@intCast(n)]);

            while (std.mem.indexOfScalar(u8, pending.items, '\n')) |nl| {
                const line = pending.items[0..nl];
                const keep_going = handleAttachEvent(alloc, line);
                const rem = pending.items.len - (nl + 1);
                if (rem > 0) std.mem.copyForwards(u8, pending.items[0..rem], pending.items[nl + 1 ..]);
                pending.items.len = rem;
                if (!keep_going) return 0;
            }
        }
    }

    return 0;
}

fn sendInputChunk(alloc: std.mem.Allocator, sock_fd: posix.fd_t, id: []const u8, bytes: []const u8) !void {
    const b64 = try proto.encodeBase64Alloc(alloc, bytes);
    defer alloc.free(b64);
    var req = std.ArrayList(u8).empty;
    defer req.deinit(alloc);
    try req.appendSlice(alloc, "{\"op\":\"input\",\"id\":");
    try proto.appendJsonString(&req, alloc, id);
    try req.appendSlice(alloc, ",\"data\":\"");
    try req.appendSlice(alloc, b64);
    try req.appendSlice(alloc, "\"}\n");
    try writeFd(sock_fd, req.items);
}

fn handleAttachEvent(alloc: std.mem.Allocator, line: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch return true;
    defer parsed.deinit();
    if (parsed.value != .object) return true;
    const obj = parsed.value.object;
    const ev_type = (obj.get("type") orelse return true).string;

    if (std.mem.eql(u8, ev_type, "snapshot")) {
        if (obj.get("data")) |d| {
            const raw = proto.decodeBase64Alloc(alloc, d.string) catch return true;
            defer alloc.free(raw);
            // Clear screen + home before replaying Ghostty VT snapshot.
            writeFd(1, "\x1b[2J\x1b[H") catch {};
            writeFd(1, raw) catch {};
        }
    } else if (std.mem.eql(u8, ev_type, "output")) {
        if (obj.get("data")) |d| {
            const raw = proto.decodeBase64Alloc(alloc, d.string) catch return true;
            defer alloc.free(raw);
            writeFd(1, raw) catch {};
        }
    } else if (std.mem.eql(u8, ev_type, "exit")) {
        return false;
    } else if (std.mem.eql(u8, ev_type, "error")) {
        if (obj.get("message")) |m| {
            writeFd(2, "den session: ") catch {};
            writeFd(2, m.string) catch {};
            writeFd(2, "\n") catch {};
        }
        return false;
    }
    return true;
}
