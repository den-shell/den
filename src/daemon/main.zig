//! `dend` — Persistent PTY + `libghostty-vt` session multiplexer daemon for Den.
//!
//! Usage:
//!   dend [--socket <path>] [--listen <host:port>] [--shell <path>] [--no-unix]
//!
//! Environment:
//!   DEN_DAEMON_SOCK    Override default Unix socket path
//!   DEN_SERVE_TOKEN    Shared authentication token (auto-generated for TCP if unset)
//!   DEN_ALLOW_REMOTE=1 Required to bind TCP to a non-loopback address

const std = @import("std");
const server_mod = @import("server.zig");
const proto = @import("protocol.zig");

fn parseIPv4(s: []const u8) ?[4]u8 {
    if (std.mem.eql(u8, s, "localhost")) return .{ 127, 0, 0, 1 };
    var parts: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    var i: usize = 0;
    while (it.next()) |seg| {
        if (i >= 4) return null;
        parts[i] = std.fmt.parseInt(u8, seg, 10) catch return null;
        i += 1;
    }
    return if (i == 4) parts else null;
}

fn generateToken(out: *[64]u8) void {
    var raw: [32]u8 = undefined;
    std.Options.debug_io.random(&raw);
    const hex = "0123456789abcdef";
    for (raw, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
}

fn writeStderr(msg: []const u8) void {
    _ = std.c.write(2, msg.ptr, msg.len);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var args_it = try init.minimal.args.iterateAllocator(allocator);
    defer args_it.deinit();
    _ = args_it.next(); // argv[0]

    var unix_path: ?[]u8 = null;
    defer if (unix_path) |p| allocator.free(p);
    var disable_unix = false;

    var tcp_ip: ?[4]u8 = null;
    var tcp_port: u16 = 7878;
    var default_shell: ?[]const u8 = null;
    var idle_timeout_sec: i64 = 0;
    var workspace_path: ?[]u8 = null;
    defer if (workspace_path) |p| allocator.free(p);
    var restore_workspace = false;
    var advertise_mdns = false;
    var mdns_name: ?[]const u8 = null;

    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            writeStderr(
                \\dend — Den persistent PTY + libghostty-vt session daemon
                \\
                \\Usage:
                \\  dend [--socket <path>] [--listen <host:port>] [--shell <path>] [--idle-timeout <sec>] [--state-file <path>] [--restore] [--advertise [name]] [--no-unix] [--version]
                \\
            );
            return;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            writeStderr("dend den-vt-1.1\n");
            return;
        } else if (std.mem.eql(u8, arg, "--restore")) {
            restore_workspace = true;
        } else if (std.mem.eql(u8, arg, "--advertise")) {
            advertise_mdns = true;
        } else if (std.mem.eql(u8, arg, "--mdns-name")) {
            mdns_name = args_it.next() orelse return error.MissingArgument;
            advertise_mdns = true;
        } else if (std.mem.eql(u8, arg, "--state-file")) {
            const val = args_it.next() orelse return error.MissingArgument;
            if (workspace_path) |p| allocator.free(p);
            workspace_path = try allocator.dupe(u8, val);
        } else if (std.mem.eql(u8, arg, "--no-unix")) {
            disable_unix = true;
        } else if (std.mem.eql(u8, arg, "--socket")) {
            const val = args_it.next() orelse return error.MissingArgument;
            if (unix_path) |p| allocator.free(p);
            unix_path = try allocator.dupe(u8, val);
        } else if (std.mem.eql(u8, arg, "--shell")) {
            default_shell = args_it.next() orelse return error.MissingArgument;
        } else if (std.mem.eql(u8, arg, "--idle-timeout")) {
            const val = args_it.next() orelse return error.MissingArgument;
            idle_timeout_sec = std.fmt.parseInt(i64, val, 10) catch 0;
        } else if (std.mem.eql(u8, arg, "--listen")) {
            const spec = args_it.next() orelse return error.MissingArgument;
            var host: []const u8 = "127.0.0.1";
            if (std.mem.lastIndexOfScalar(u8, spec, ':')) |colon| {
                if (colon > 0) host = spec[0..colon];
                const port_str = spec[colon + 1 ..];
                if (port_str.len > 0) tcp_port = try std.fmt.parseInt(u16, port_str, 10);
            } else if (spec.len > 0) {
                host = spec;
            }
            const ip = parseIPv4(host) orelse {
                writeStderr("dend: invalid --listen address (expected IPv4 host:port)\n");
                std.process.exit(1);
            };
            if (ip[0] != 127) {
                const allow = std.c.getenv("DEN_ALLOW_REMOTE");
                if (allow == null or !std.mem.eql(u8, std.mem.span(allow.?), "1")) {
                    writeStderr("dend: refusing non-loopback bind without DEN_ALLOW_REMOTE=1\n");
                    std.process.exit(1);
                }
            }
            tcp_ip = ip;
        }
    }

    if (!disable_unix and unix_path == null) {
        unix_path = try proto.defaultSocketPathAlloc(allocator);
    }

    var generated_token: [64]u8 = undefined;
    var generated = false;
    const token: []const u8 = if (std.c.getenv("DEN_SERVE_TOKEN")) |p| blk: {
        const s = std.mem.span(p);
        if (s.len > 0) break :blk s;
        if (tcp_ip != null) {
            generateToken(&generated_token);
            generated = true;
            break :blk &generated_token;
        }
        break :blk "";
    } else if (tcp_ip != null) blk: {
        generateToken(&generated_token);
        generated = true;
        break :blk &generated_token;
    } else "";

    var srv = server_mod.Server.init(allocator, .{
        .unix_path = unix_path,
        .tcp_ip = tcp_ip,
        .tcp_port = tcp_port,
        .auth_token = token,
        .default_shell = default_shell,
        .idle_timeout_sec = @max(0, idle_timeout_sec),
        .workspace_path = workspace_path,
        .restore_workspace = restore_workspace,
        .advertise_mdns = advertise_mdns or (tcp_ip != null),
        .mdns_name = mdns_name,
    }) catch |err| {
        if (err == error.DaemonAlreadyRunning) {
            writeStderr("dend: daemon already running on this socket (refusing to clobber active sessions)\n");
            std.process.exit(1);
        }
        return err;
    };
    defer srv.deinit();

    var banner_buf: [512]u8 = undefined;
    if (unix_path) |p| {
        const msg = std.fmt.bufPrint(&banner_buf, "dend: listening on unix://{s}\n", .{p}) catch "";
        writeStderr(msg);
    }
    if (tcp_ip) |ip| {
        const msg = std.fmt.bufPrint(&banner_buf, "dend: listening on tcp://{d}.{d}.{d}.{d}:{d}\n", .{ ip[0], ip[1], ip[2], ip[3], tcp_port }) catch "";
        writeStderr(msg);
    }
    if (generated) {
        const msg = std.fmt.bufPrint(&banner_buf, "dend: generated token (export DEN_SERVE_TOKEN): {s}\n", .{token}) catch "";
        writeStderr(msg);
    }

    try srv.run();
}
