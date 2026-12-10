//! Distributed shell sessions.
//!
//! `den --serve [addr]` listens on a TCP socket and runs a Den shell session
//! for each authenticated client over the connection. `den --connect addr`
//! attaches the local terminal to a remote session.
//!
//! SECURITY: Every connection must authenticate with a shared token
//! (`AUTH <token>\n`). Set `DEN_SERVE_TOKEN` on both server and client, or let
//! `--serve` generate a random 256-bit per-run token. It binds to 127.0.0.1 by
//! default and refuses non-loopback binds unless `DEN_ALLOW_REMOTE=1` is set.

const std = @import("std");
const builtin = @import("builtin");
const networking = @import("../executor/networking.zig");

pub const default_host = "127.0.0.1";
pub const default_port: u16 = 7878;
pub const max_concurrent_sessions: usize = 32;

pub const Address = struct {
    host: []const u8,
    port: u16,
    ip: [4]u8,
};

/// Parse "host:port", "host", or ":port" into an Address (IPv4 only).
pub fn parseAddress(spec: []const u8) ?Address {
    var host: []const u8 = default_host;
    var port: u16 = default_port;

    if (spec.len > 0) {
        if (std.mem.lastIndexOfScalar(u8, spec, ':')) |colon| {
            if (colon > 0) host = spec[0..colon];
            const port_str = spec[colon + 1 ..];
            if (port_str.len > 0) {
                port = std.fmt.parseInt(u16, port_str, 10) catch return null;
            }
        } else {
            host = spec;
        }
    }

    const ip = networking.parseIPv4(host) orelse return null;
    return .{ .host = host, .port = port, .ip = ip };
}

/// Is the given IPv4 address a loopback address (127.0.0.0/8)?
pub fn isLoopback(ip: [4]u8) bool {
    return ip[0] == 127;
}

/// Generate a 256-bit cryptographically random hex token (64 hex chars).
pub fn generateToken(out: *[64]u8) void {
    var raw: [32]u8 = undefined;
    std.Options.debug_io.random(&raw);
    const hex = "0123456789abcdef";
    for (raw, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
}

/// Read the authentication handshake (`AUTH <token>\n`) from `conn` with a
/// 5-second timeout and verify it in constant time against `expected_token`.
pub fn verifyClientToken(conn: std.posix.socket_t, expected_token: []const u8) bool {
    if (comptime builtin.os.tag == .windows) return false;
    if (expected_token.len == 0) return false;

    var line_buf: [512]u8 = undefined;
    var len: usize = 0;

    while (len < line_buf.len) {
        var fds = [_]std.posix.pollfd{
            .{ .fd = conn, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const ready = std.posix.poll(&fds, 5000) catch |err| {
            if (err == error.Interrupted) continue;
            return false;
        };
        if (ready == 0) return false; // auth timeout
        if (fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL | std.posix.POLL.HUP) != 0 and
            fds[0].revents & std.posix.POLL.IN == 0)
        {
            return false;
        }

        var ch: [1]u8 = undefined;
        const n = std.c.read(conn, &ch, 1);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return false;
        }
        if (n == 0) return false;
        if (ch[0] == '\n') break;
        if (ch[0] == '\r') continue;
        line_buf[len] = ch[0];
        len += 1;
    }

    const prefix = "AUTH ";
    if (len < prefix.len) return false;
    if (!std.mem.eql(u8, line_buf[0..prefix.len], prefix)) return false;
    const provided = line_buf[prefix.len..len];

    // Constant-time comparison to avoid timing side channels.
    if (provided.len != expected_token.len) return false;
    var diff: u8 = 0;
    for (provided, expected_token) |a, b| {
        diff |= a ^ b;
    }
    return diff == 0;
}

/// Create, bind, and listen on a TCP socket. Returns the listening fd.
pub fn bindListen(ip: [4]u8, port: u16) !std.posix.socket_t {
    if (comptime builtin.os.tag == .windows) {
        return error.UnsupportedPlatform;
    }

    const sock = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
    if (sock < 0) return error.SocketCreateFailed;
    errdefer _ = std.c.close(sock);

    // Allow quick rebinding after restart.
    const one: c_int = 1;
    _ = std.c.setsockopt(sock, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, @ptrCast(&one), @sizeOf(c_int));

    var addr: std.c.sockaddr.in = std.mem.zeroes(std.c.sockaddr.in);
    if (@hasField(std.c.sockaddr.in, "len")) {
        addr.len = @sizeOf(std.c.sockaddr.in);
    }
    addr.family = std.c.AF.INET;
    addr.port = std.mem.nativeToBig(u16, port);
    addr.addr = @bitCast(ip);

    if (std.c.bind(sock, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)) != 0) {
        return error.BindFailed;
    }
    if (std.c.listen(sock, 8) != 0) {
        return error.ListenFailed;
    }
    return sock;
}

/// Accept a single incoming connection. Returns the connected fd.
pub fn acceptConn(listener: std.posix.socket_t) !std.posix.socket_t {
    if (comptime builtin.os.tag == .windows) {
        return error.UnsupportedPlatform;
    }

    const conn = std.c.accept(listener, null, null);
    if (conn < 0) return error.AcceptFailed;
    return conn;
}

/// Connect the local terminal to a remote session: authenticate with
/// `DEN_SERVE_TOKEN` (if set), then pump stdin -> socket and socket -> stdout.
pub fn runClient(host: []const u8, port: u16) !void {
    if (comptime builtin.os.tag == .windows) {
        return error.UnsupportedPlatform;
    }

    const sock = networking.connectToAddress(host, port, true) orelse return error.ConnectionFailed;
    defer _ = std.c.close(sock);

    if (std.c.getenv("DEN_SERVE_TOKEN")) |tok_ptr| {
        const token = std.mem.span(tok_ptr);
        if (token.len > 0) {
            try writeAll(sock, "AUTH ");
            try writeAll(sock, token);
            try writeAll(sock, "\n");
        }
    }

    const stdin_fd: std.posix.fd_t = 0;
    const stdout_fd: std.posix.fd_t = 1;

    var fds = [_]std.posix.pollfd{
        .{ .fd = stdin_fd, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = sock, .events = std.posix.POLL.IN, .revents = 0 },
    };

    var buf: [4096]u8 = undefined;
    while (true) {
        _ = std.posix.poll(&fds, -1) catch |err| {
            if (err == error.Interrupted) continue;
            break;
        };

        // Socket error or invalid FD: terminate instead of spinning at 100% CPU.
        if (fds[1].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) break;

        // Stdin error/invalid FD: stop polling stdin.
        if (fds[0].fd >= 0 and fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
            _ = std.c.shutdown(sock, 1);
            fds[0].fd = -1;
        }

        // Data from the terminal -> remote.
        if (fds[0].fd >= 0 and fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP) != 0) {
            const n = readRetryIntr(stdin_fd, &buf) catch 0;
            if (n == 0) {
                // Local EOF: stop sending but keep reading remote output.
                _ = std.c.shutdown(sock, 1);
                fds[0].fd = -1;
            } else {
                writeAll(sock, buf[0..n]) catch break;
            }
        }

        // Data from remote -> terminal.
        if (fds[1].revents & (std.posix.POLL.IN | std.posix.POLL.HUP) != 0) {
            const n = readRetryIntr(sock, &buf) catch 0;
            if (n == 0) break; // remote closed
            writeAll(stdout_fd, buf[0..n]) catch break;
        }
    }
}

fn readRetryIntr(fd: std.posix.fd_t, buf: []u8) !usize {
    while (true) {
        const n = std.c.read(fd, buf.ptr, buf.len);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return error.ReadFailed;
        }
        return @intCast(n);
    }
}

pub fn writeAll(fd: std.posix.fd_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        written += @intCast(n);
    }
}

const testing = std.testing;

test "parseAddress variants" {
    const a = parseAddress("127.0.0.1:9000").?;
    try testing.expectEqual(@as(u16, 9000), a.port);
    try testing.expectEqualStrings("127.0.0.1", a.host);

    const b = parseAddress("").?;
    try testing.expectEqual(default_port, b.port);
    try testing.expectEqualStrings(default_host, b.host);

    const c = parseAddress(":1234").?;
    try testing.expectEqual(@as(u16, 1234), c.port);

    try testing.expect(parseAddress("not-an-ip:1") == null);
}

test "isLoopback" {
    try testing.expect(isLoopback(.{ 127, 0, 0, 1 }));
    try testing.expect(!isLoopback(.{ 192, 168, 1, 1 }));
}
