const std = @import("std");
const types = @import("../../types/mod.zig");
const IO = @import("../../utils/io.zig").IO;

const max_response_bytes: usize = 64 * 1024 * 1024;

/// HTTP client builtin: http <method> <url> [options]
///
/// Supported methods: get, post, put, delete, head
///
/// Options:
///   --body <data>           Request body (for POST/PUT)
///   --header <key:value>    Add a request header (can be repeated)
///   --content-type <type>   Set Content-Type header
///
/// Examples:
///   http get https://api.example.com/users
///   http post https://api.example.com/users --body '{"name":"den"}' --content-type application/json
///   http put https://api.example.com/users/1 --body '{"name":"updated"}' --header "Authorization:Bearer tok123"
///   http delete https://api.example.com/users/1
///   http head https://api.example.com/health
pub fn httpCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len == 0) {
        try printUsage();
        return 1;
    }

    // Parse subcommand (method)
    const method_str = command.args[0];
    const method = parseMethod(method_str) orelse {
        try IO.eprint("http: unknown method '{s}'\n", .{method_str});
        try IO.eprint("Supported methods: get, post, put, delete, head\n", .{});
        return 1;
    };

    if (command.args.len < 2) {
        try IO.eprint("http: missing URL\n", .{});
        try IO.eprint("Usage: http {s} <url> [options]\n", .{method_str});
        return 1;
    }

    const url = command.args[1];
    const uri = parseHttpUri(url) orelse {
        try IO.eprint("http: invalid or unsupported URL '{s}' (only http:// and https:// are allowed)\n", .{url});
        return 1;
    };

    // Parse optional flags
    var body: ?[]const u8 = null;
    var content_type: ?[]const u8 = null;
    var raw_headers = std.ArrayList([]const u8).empty;
    defer raw_headers.deinit(allocator);

    var i: usize = 2;
    while (i < command.args.len) : (i += 1) {
        if (std.mem.eql(u8, command.args[i], "--body") or std.mem.eql(u8, command.args[i], "-d")) {
            if (i + 1 < command.args.len) {
                body = command.args[i + 1];
                i += 1;
            } else {
                try IO.eprint("http: --body requires a value\n", .{});
                return 1;
            }
        } else if (std.mem.eql(u8, command.args[i], "--header") or std.mem.eql(u8, command.args[i], "-H")) {
            if (i + 1 < command.args.len) {
                try raw_headers.append(allocator, command.args[i + 1]);
                i += 1;
            } else {
                try IO.eprint("http: --header requires a value (key:value)\n", .{});
                return 1;
            }
        } else if (std.mem.eql(u8, command.args[i], "--content-type")) {
            if (i + 1 < command.args.len) {
                content_type = command.args[i + 1];
                i += 1;
            } else {
                try IO.eprint("http: --content-type requires a value\n", .{});
                return 1;
            }
        } else {
            try IO.eprint("http: unknown option '{s}'\n", .{command.args[i]});
            return 1;
        }
    }

    // Validate: POST/PUT should have a body (warn if not)
    if ((method == .post or method == .put) and body == null) {
        try IO.eprint("http: warning: {s} request without --body\n", .{method_str});
    }

    // Parse and validate custom headers into std.http.Header slices (in-process,
    // never passed on a subprocess argv).
    var extra_headers = std.ArrayList(std.http.Header).empty;
    defer extra_headers.deinit(allocator);

    if (content_type) |ct| {
        if (hasCrlf(ct)) {
            try IO.eprint("http: invalid Content-Type header value\n", .{});
            return 1;
        }
        try extra_headers.append(allocator, .{ .name = "Content-Type", .value = ct });
    }

    for (raw_headers.items) |header| {
        const colon_pos = std.mem.indexOfScalar(u8, header, ':') orelse {
            try IO.eprint("http: invalid header format '{s}' (expected key:value)\n", .{header});
            return 1;
        };
        const name = std.mem.trim(u8, header[0..colon_pos], &std.ascii.whitespace);
        const val = std.mem.trim(u8, header[colon_pos + 1 ..], &std.ascii.whitespace);
        if (name.len == 0 or hasCrlf(name) or hasCrlf(val)) {
            try IO.eprint("http: invalid header '{s}'\n", .{header});
            return 1;
        }
        try extra_headers.append(allocator, .{ .name = name, .value = val });
    }

    var threaded_io = std.Io.Threaded.init(std.heap.c_allocator, .{
        .async_limit = .nothing,
        .concurrent_limit = .nothing,
        .environ = std.Options.debug_threaded_io.?.environ.process_environ,
    });
    defer threaded_io.deinit();

    var client: std.http.Client = .{
        .allocator = allocator,
        .io = threaded_io.io(),
    };
    defer client.deinit();

    // Perform request with explicit redirect handling so redirect targets are
    // also restricted to http:// and https:// (preventing protocol smuggling).
    var current_uri = uri;
    var current_url_owned: ?[]u8 = null;
    defer if (current_url_owned) |u| allocator.free(u);

    const max_redirects: usize = 5;
    var redirects: usize = 0;

    while (true) {
        var req = client.request(method.toStdMethod(), current_uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .{ .override = "den-http" },
            },
            .extra_headers = extra_headers.items,
            .keep_alive = false,
        }) catch |err| {
            try IO.eprint("http: request failed: {s}\n", .{@errorName(err)});
            return 1;
        };
        defer req.deinit();

        if (body) |payload| {
            req.transfer_encoding = .{ .content_length = payload.len };
            var req_body = req.sendBodyUnflushed(&.{}) catch |err| {
                try IO.eprint("http: failed to send request body: {s}\n", .{@errorName(err)});
                return 1;
            };
            req_body.writer.writeAll(payload) catch |err| {
                try IO.eprint("http: failed to write request body: {s}\n", .{@errorName(err)});
                return 1;
            };
            req_body.end() catch |err| {
                try IO.eprint("http: failed to finalize request: {s}\n", .{@errorName(err)});
                return 1;
            };
            if (req.connection) |conn| {
                conn.flush() catch |err| {
                    try IO.eprint("http: failed to flush request: {s}\n", .{@errorName(err)});
                    return 1;
                };
            }
        } else {
            req.sendBodiless() catch |err| {
                try IO.eprint("http: failed to send request: {s}\n", .{@errorName(err)});
                return 1;
            };
        }

        var response = req.receiveHead(&.{}) catch |err| {
            try IO.eprint("http: failed to read response headers: {s}\n", .{@errorName(err)});
            return 1;
        };

        // Follow redirects only for bodiless GET/HEAD requests, validating target scheme
        if (response.head.location) |loc| {
            const status_code = @intFromEnum(response.head.status);
            if (status_code >= 300 and status_code < 400 and body == null and redirects < max_redirects) {
                const next_url = resolveRedirectUrl(allocator, current_uri, loc) catch {
                    try IO.eprint("http: invalid redirect location '{s}'\n", .{loc});
                    return 1;
                };
                errdefer allocator.free(next_url);
                const next_uri = parseHttpUri(next_url) orelse {
                    allocator.free(next_url);
                    try IO.eprint("http: blocked redirect to unsupported scheme '{s}'\n", .{loc});
                    return 1;
                };
                if (current_url_owned) |old| allocator.free(old);
                current_url_owned = next_url;
                current_uri = next_uri;
                redirects += 1;
                continue;
            }
        }

        // Write status line and response headers
        const version_str = switch (response.head.version) {
            .@"HTTP/1.0" => "HTTP/1.0",
            .@"HTTP/1.1" => "HTTP/1.1",
        };
        try IO.print("{s} {d} {s}\n", .{
            version_str,
            @intFromEnum(response.head.status),
            response.head.reason,
        });
        var hdr_iter = response.head.iterateHeaders();
        while (hdr_iter.next()) |hdr| {
            try IO.print("{s}: {s}\n", .{ hdr.name, hdr.value });
        }
        try IO.print("\n", .{});

        if (method != .head) {
            const decompress_buffer: []u8 = switch (response.head.content_encoding) {
                .identity => &.{},
                .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
                .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
                .compress => {
                    try IO.eprint("http: unsupported content-encoding\n", .{});
                    return 1;
                },
            };
            defer if (decompress_buffer.len > 0) allocator.free(decompress_buffer);

            var transfer_buffer: [4096]u8 = undefined;
            var decompress: std.http.Decompress = undefined;
            const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);

            var chunk: [8192]u8 = undefined;
            var total_bytes: usize = 0;
            var last_byte: u8 = '\n';
            while (true) {
                const n = reader.readSliceShort(&chunk) catch |err| {
                    try IO.eprint("http: error reading response body: {s}\n", .{@errorName(err)});
                    return 1;
                };
                if (n == 0) break;
                total_bytes += n;
                if (total_bytes > max_response_bytes) {
                    try IO.eprint("http: response body exceeds {d} byte limit\n", .{max_response_bytes});
                    return 1;
                }
                try IO.writeBytes(chunk[0..n]);
                last_byte = chunk[n - 1];
            }
            if (total_bytes > 0 and last_byte != '\n') {
                try IO.print("\n", .{});
            }
        }

        const code = @intFromEnum(response.head.status);
        return if (code >= 400) 1 else 0;
    }
}

/// Parse URL and restrict strictly to http:// or https:// schemes.
pub fn parseHttpUri(url: []const u8) ?std.Uri {
    const uri = std.Uri.parse(url) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        return null;
    }
    if (uri.host == null) return null;
    return uri;
}

fn resolveRedirectUrl(allocator: std.mem.Allocator, base: std.Uri, location: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, location, "://") != null) {
        return allocator.dupe(u8, location);
    }
    const host = base.host orelse return error.InvalidRedirect;
    const raw_host = switch (host) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    const needs_brackets = std.mem.indexOfScalar(u8, raw_host, ':') != null and
        !(raw_host.len >= 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']');
    if (base.port) |p| {
        if (needs_brackets) {
            return std.fmt.allocPrint(allocator, "{s}://[{s}]:{d}{s}{s}", .{
                base.scheme,
                raw_host,
                p,
                if (std.mem.startsWith(u8, location, "/")) "" else "/",
                location,
            });
        }
        return std.fmt.allocPrint(allocator, "{s}://{s}:{d}{s}{s}", .{
            base.scheme,
            raw_host,
            p,
            if (std.mem.startsWith(u8, location, "/")) "" else "/",
            location,
        });
    }
    if (needs_brackets) {
        return std.fmt.allocPrint(allocator, "{s}://[{s}]{s}{s}", .{
            base.scheme,
            raw_host,
            if (std.mem.startsWith(u8, location, "/")) "" else "/",
            location,
        });
    }
    return std.fmt.allocPrint(allocator, "{s}://{s}{s}{s}", .{
        base.scheme,
        raw_host,
        if (std.mem.startsWith(u8, location, "/")) "" else "/",
        location,
    });
}

fn hasCrlf(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "\r\n") != null;
}

/// Supported HTTP methods
const HttpMethod = enum {
    get,
    post,
    put,
    delete,
    head,

    fn toStdMethod(self: HttpMethod) std.http.Method {
        return switch (self) {
            .get => .GET,
            .post => .POST,
            .put => .PUT,
            .delete => .DELETE,
            .head => .HEAD,
        };
    }
};

/// Parse method string to HttpMethod enum
fn parseMethod(s: []const u8) ?HttpMethod {
    // Case-insensitive comparison
    if (std.ascii.eqlIgnoreCase(s, "get")) return .get;
    if (std.ascii.eqlIgnoreCase(s, "post")) return .post;
    if (std.ascii.eqlIgnoreCase(s, "put")) return .put;
    if (std.ascii.eqlIgnoreCase(s, "delete")) return .delete;
    if (std.ascii.eqlIgnoreCase(s, "head")) return .head;
    return null;
}

/// Print usage information
fn printUsage() !void {
    try IO.print(
        \\Usage: http <method> <url> [options]
        \\
        \\Methods:
        \\  get       Send a GET request
        \\  post      Send a POST request
        \\  put       Send a PUT request
        \\  delete    Send a DELETE request
        \\  head      Send a HEAD request
        \\
        \\Options:
        \\  --body, -d <data>           Request body (for POST/PUT)
        \\  --header, -H <key:value>    Add a request header (repeatable)
        \\  --content-type <type>       Set the Content-Type header
        \\
        \\Examples:
        \\  http get https://api.example.com/users
        \\  http post https://api.example.com/users --body '{{"name":"den"}}' --content-type application/json
        \\  http delete https://api.example.com/users/1
        \\  http head https://api.example.com/health
        \\  http get https://example.com --header "Authorization:Bearer token123"
        \\
    , .{});
}
