//! AI-assisted command completion.
//!
//! Given a natural-language description, ask an OpenAI-compatible or Anthropic
//! endpoint for the corresponding shell command over in-process HTTPS using
//! `std.http.Client` (no external `curl`, no API key in process argv, and no
//! temporary files on disk).
//!
//! All network failures degrade gracefully to `null` so the shell never blocks
//! or errors when offline or unconfigured.

const std = @import("std");
const AiConfig = @import("../types/config.zig").AiConfig;

const max_response_bytes: usize = 1024 * 1024;

/// JSON-escape `s` into `out`.
pub fn escapeJson(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            0x08 => try buf.appendSlice(allocator, "\\b"),
            0x0c => try buf.appendSlice(allocator, "\\f"),
            else => {
                if (c < 0x20) {
                    try buf.print(allocator, "\\u{x:0>4}", .{c});
                } else {
                    try buf.append(allocator, c);
                }
            },
        }
    }
    return buf.toOwnedSlice(allocator);
}

const system_prompt =
    "You are a command-line assistant for the Den shell on a POSIX system. " ++
    "Translate the user's request into a single shell command. " ++
    "Respond with ONLY the command, no explanation, no markdown, no backticks.";

/// Build an OpenAI-compatible chat-completions request body.
pub fn buildRequestBody(
    allocator: std.mem.Allocator,
    model: []const u8,
    user_prompt: []const u8,
    max_tokens: u32,
) ![]u8 {
    const esc_user = try escapeJson(allocator, user_prompt);
    defer allocator.free(esc_user);
    const esc_sys = try escapeJson(allocator, system_prompt);
    defer allocator.free(esc_sys);
    const esc_model = try escapeJson(allocator, model);
    defer allocator.free(esc_model);

    return std.fmt.allocPrint(allocator,
        \\{{"model":"{s}","max_tokens":{d},"temperature":0.2,"messages":[{{"role":"system","content":"{s}"}},{{"role":"user","content":"{s}"}}]}}
    , .{ esc_model, max_tokens, esc_sys, esc_user });
}

/// Extract `choices[0].message.content` (OpenAI) or `content[0].text`
/// (Anthropic) from a JSON response. Returns null if neither shape matches.
pub fn extractContent(allocator: std.mem.Allocator, response: []const u8) !?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch return null;
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return null;

    // OpenAI: { choices: [ { message: { content: "..." } } ] }
    if (root.object.get("choices")) |choices| {
        if (choices == .array and choices.array.items.len > 0) {
            const first = choices.array.items[0];
            if (first == .object) {
                if (first.object.get("message")) |msg| {
                    if (msg == .object) {
                        if (msg.object.get("content")) |content| {
                            if (content == .string) return try cleanup(allocator, content.string);
                        }
                    }
                }
            }
        }
    }

    // Anthropic: { content: [ { type: "text", text: "..." } ] }
    if (root.object.get("content")) |content| {
        if (content == .array and content.array.items.len > 0) {
            const first = content.array.items[0];
            if (first == .object) {
                if (first.object.get("text")) |t| {
                    if (t == .string) return try cleanup(allocator, t.string);
                }
            }
        }
    }

    return null;
}

/// Trim whitespace and strip a ```...``` markdown fence if the model added one.
fn cleanup(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, s, "```")) {
        // Drop the opening fence line.
        if (std.mem.indexOfScalar(u8, s, '\n')) |nl| s = s[nl + 1 ..];
        if (std.mem.endsWith(u8, s, "```")) s = s[0 .. s.len - 3];
        s = std.mem.trim(u8, s, " \t\r\n");
    }
    return allocator.dupe(u8, s);
}

/// Validate that the AI endpoint uses HTTPS, or plaintext HTTP strictly to
/// loopback (`localhost`, `127.0.0.1`, `[::1]`) for local inference servers.
pub fn isAllowedEndpoint(endpoint: []const u8) bool {
    const uri = std.Uri.parse(endpoint) catch return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        return uri.host != null;
    }
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        const host = uri.host orelse return false;
        const raw_host = switch (host) {
            .raw => |s| s,
            .percent_encoded => |s| s,
        };
        return std.ascii.eqlIgnoreCase(raw_host, "localhost") or
            std.mem.eql(u8, raw_host, "127.0.0.1") or
            std.mem.eql(u8, raw_host, "::1") or
            std.mem.eql(u8, raw_host, "[::1]");
    }
    return false;
}

/// Detect whether the endpoint targets the Anthropic Messages API so we only
/// send the matching provider authentication header.
pub fn isAnthropicEndpoint(endpoint: []const u8) bool {
    const uri = std.Uri.parse(endpoint) catch return false;
    if (uri.host) |host| {
        const raw_host = switch (host) {
            .raw => |s| s,
            .percent_encoded => |s| s,
        };
        if (std.ascii.endsWithIgnoreCase(raw_host, "anthropic.com")) return true;
    }
    const raw_path = switch (uri.path) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    return std.mem.endsWith(u8, raw_path, "/messages");
}

/// Ask the configured endpoint for a command. `api_key` is the resolved key
/// value (already looked up from the environment by the caller). Returns the
/// suggested command, or null on any error / when disabled / when no key.
pub fn suggest(
    allocator: std.mem.Allocator,
    cfg: AiConfig,
    api_key: ?[]const u8,
    prompt: []const u8,
) !?[]u8 {
    if (!cfg.enabled) return null;
    const key = api_key orelse return null;
    if (key.len == 0) return null;
    if (!isAllowedEndpoint(cfg.endpoint)) return null;

    const uri = std.Uri.parse(cfg.endpoint) catch return null;

    const body = try buildRequestBody(allocator, cfg.model, prompt, cfg.max_tokens);
    defer allocator.free(body);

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

    const is_anthropic = isAnthropicEndpoint(cfg.endpoint);
    var auth_header_buf: ?[]u8 = null;
    defer if (auth_header_buf) |b| allocator.free(b);

    var extra_headers_buf: [3]std.http.Header = undefined;
    var extra_len: usize = 0;
    extra_headers_buf[extra_len] = .{ .name = "Content-Type", .value = "application/json" };
    extra_len += 1;

    if (is_anthropic) {
        extra_headers_buf[extra_len] = .{ .name = "x-api-key", .value = key };
        extra_len += 1;
        extra_headers_buf[extra_len] = .{ .name = "anthropic-version", .value = "2023-06-01" };
        extra_len += 1;
    } else {
        auth_header_buf = try std.fmt.allocPrint(allocator, "Bearer {s}", .{key});
        extra_headers_buf[extra_len] = .{ .name = "Authorization", .value = auth_header_buf.? };
        extra_len += 1;
    }

    var req = client.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{
            .user_agent = .{ .override = "den-ai-completion" },
        },
        .extra_headers = extra_headers_buf[0..extra_len],
        .keep_alive = false,
    }) catch return null;
    defer req.deinit();

    req.transfer_encoding = .{ .content_length = body.len };
    var req_body = req.sendBodyUnflushed(&.{}) catch return null;
    req_body.writer.writeAll(body) catch return null;
    req_body.end() catch return null;
    if (req.connection) |conn| conn.flush() catch return null;

    var response = req.receiveHead(&.{}) catch return null;
    if (response.head.status != .ok) return null;

    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
        .compress => return null,
    };
    defer if (decompress_buffer.len > 0) allocator.free(decompress_buffer);

    var transfer_buffer: [4096]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);

    var resp_buf: std.ArrayList(u8) = .empty;
    defer resp_buf.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = reader.readSliceShort(&chunk) catch return null;
        if (n == 0) break;
        if (resp_buf.items.len + n > max_response_bytes) return null;
        try resp_buf.appendSlice(allocator, chunk[0..n]);
    }

    return extractContent(allocator, resp_buf.items);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "escapeJson handles quotes and control chars" {
    const out = try escapeJson(testing.allocator, "a\"b\\c\nd");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\\\"b\\\\c\\nd", out);
}

test "buildRequestBody embeds model and escaped prompt" {
    const body = try buildRequestBody(testing.allocator, "gpt-4o-mini", "list \"big\" files", 64);
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "\"model\":\"gpt-4o-mini\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "list \\\"big\\\" files") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"max_tokens\":64") != null);
}

test "extractContent parses OpenAI shape" {
    const resp =
        \\{"choices":[{"message":{"role":"assistant","content":"ls -la"}}]}
    ;
    const out = (try extractContent(testing.allocator, resp)).?;
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("ls -la", out);
}

test "extractContent parses Anthropic shape and strips fences" {
    const resp =
        \\{"content":[{"type":"text","text":"```\nfind . -name '*.zig'\n```"}]}
    ;
    const out = (try extractContent(testing.allocator, resp)).?;
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("find . -name '*.zig'", out);
}

test "extractContent returns null on junk" {
    try testing.expect((try extractContent(testing.allocator, "not json")) == null);
    try testing.expect((try extractContent(testing.allocator, "{}")) == null);
}

test "suggest returns null when disabled or keyless" {
    const cfg = AiConfig{ .enabled = false };
    try testing.expect((try suggest(testing.allocator, cfg, "key", "x")) == null);
    const cfg2 = AiConfig{ .enabled = true };
    try testing.expect((try suggest(testing.allocator, cfg2, null, "x")) == null);
    // Reject cleartext remote HTTP endpoints before making any network call
    const cfg_http = AiConfig{ .enabled = true, .endpoint = "http://evil.example.com/v1/chat/completions" };
    try testing.expect((try suggest(testing.allocator, cfg_http, "secret", "x")) == null);
}

test "isAllowedEndpoint enforces HTTPS except loopback" {
    try testing.expect(isAllowedEndpoint("https://api.openai.com/v1/chat/completions"));
    try testing.expect(isAllowedEndpoint("https://api.anthropic.com/v1/messages"));
    try testing.expect(isAllowedEndpoint("http://localhost:11434/v1/chat/completions"));
    try testing.expect(isAllowedEndpoint("http://127.0.0.1:8080/v1/chat/completions"));
    try testing.expect(isAllowedEndpoint("http://[::1]:8080/v1/chat/completions"));
    try testing.expect(!isAllowedEndpoint("http://api.openai.com/v1/chat/completions"));
    try testing.expect(!isAllowedEndpoint("file:///etc/passwd"));
    try testing.expect(!isAllowedEndpoint("-K /etc/passwd"));
}

test "isAnthropicEndpoint separates Anthropic and OpenAI headers" {
    try testing.expect(isAnthropicEndpoint("https://api.anthropic.com/v1/messages"));
    try testing.expect(isAnthropicEndpoint("http://localhost:8000/v1/messages"));
    try testing.expect(!isAnthropicEndpoint("https://api.openai.com/v1/chat/completions"));
}
