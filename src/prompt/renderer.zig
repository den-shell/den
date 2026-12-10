const std = @import("std");
const zunic = @import("zunic");
const types = @import("types.zig");
const placeholders_mod = @import("placeholders.zig");
const zsh = @import("../compat/zsh.zig");

const PromptContext = types.PromptContext;
const PromptTemplate = types.PromptTemplate;
const Segment = types.Segment;
const Alignment = types.Alignment;
const SegmentStyle = types.SegmentStyle;
const PlaceholderRegistry = placeholders_mod.PlaceholderRegistry;

/// Prompt renderer
pub const PromptRenderer = struct {
    allocator: std.mem.Allocator,
    registry: PlaceholderRegistry,
    template: PromptTemplate,
    simple_mode: bool,
    transient_mode: bool,
    /// Expand zsh `%`-style prompt escapes (configurable, off by default).
    zsh_escapes: bool = false,

    pub fn init(allocator: std.mem.Allocator, template: PromptTemplate) !PromptRenderer {
        var registry = PlaceholderRegistry.init(allocator);
        try registry.registerStandard();

        return .{
            .allocator = allocator,
            .registry = registry,
            .template = template,
            .simple_mode = false,
            .transient_mode = false,
        };
    }

    pub fn deinit(self: *PromptRenderer) void {
        self.template.deinit(self.allocator);
        self.registry.deinit();
    }

    /// Set simple mode (for non-TTY or NO_COLOR)
    pub fn setSimpleMode(self: *PromptRenderer, enabled: bool) void {
        self.simple_mode = enabled;
    }

    /// Set transient mode
    pub fn setTransientMode(self: *PromptRenderer, enabled: bool) void {
        self.transient_mode = enabled;
    }

    /// Render a minimal transient prompt (used to replace the full prompt after command execution)
    /// If a transient_format is configured, it renders that template; otherwise returns a simple "❯ ".
    pub fn renderTransient(self: *PromptRenderer, ctx: *const PromptContext) ![]const u8 {
        if (self.template.transient_format) |transient_fmt| {
            return try self.expandTemplate(transient_fmt, ctx);
        }
        // Default minimal transient prompt
        return try self.allocator.dupe(u8, "\x1b[32m❯\x1b[0m ");
    }

    /// Render the complete prompt
    pub fn render(self: *PromptRenderer, ctx: *const PromptContext, terminal_width: usize) ![]const u8 {
        // Choose format based on mode
        const format = if (self.transient_mode and self.template.transient_format != null)
            self.template.transient_format.?
        else
            self.template.left_format;

        // Parse and expand left prompt
        const left = try self.expandTemplate(format, ctx);
        defer self.allocator.free(left);

        // If we have a right prompt and enough space, render it
        if (self.template.right_format) |right_format| {
            const right = try self.expandTemplate(right_format, ctx);
            defer self.allocator.free(right);

            return try self.renderWithRight(left, right, terminal_width);
        }

        return try self.allocator.dupe(u8, left);
    }

    /// Expand template string with placeholders.
    /// Zsh `%`-style escapes are expanded ONLY on literal template segments
    /// (outside `{...}` placeholders) so `%` inside directory or git branch
    /// names can never inject zsh prompt escapes.
    fn expandTemplate(self: *PromptRenderer, template_str: []const u8, ctx: *const PromptContext) ![]const u8 {
        var result: std.array_list.Managed(u8) = .init(self.allocator);
        defer result.deinit();

        var i: usize = 0;
        var lit_start: usize = 0;
        while (i < template_str.len) {
            if (template_str[i] == '{') {
                // Find closing brace
                const start = i + 1;
                var end = start;
                while (end < template_str.len and template_str[end] != '}') : (end += 1) {}

                if (end < template_str.len) {
                    // Flush preceding literal segment (expanding zsh escapes if enabled)
                    if (i > lit_start) {
                        try self.appendLiteralSegment(&result, template_str[lit_start..i], ctx);
                    }
                    const placeholder_name = template_str[start..end];

                    // Expand placeholder verbatim (no zsh %-expansion on runtime values)
                    if (try self.registry.expand(placeholder_name, ctx)) |value| {
                        defer self.allocator.free(value);
                        try result.appendSlice(value);
                    } else if (ctx.getCustom(placeholder_name)) |custom_value| {
                        try result.appendSlice(custom_value);
                    }

                    i = end + 1;
                    lit_start = i;
                } else {
                    // No closing brace, treat as part of literal segment
                    i += 1;
                }
            } else {
                i += 1;
            }
        }

        if (lit_start < template_str.len) {
            try self.appendLiteralSegment(&result, template_str[lit_start..], ctx);
        }

        return try result.toOwnedSlice();
    }

    fn appendLiteralSegment(
        self: *PromptRenderer,
        result: *std.array_list.Managed(u8),
        segment: []const u8,
        ctx: *const PromptContext,
    ) !void {
        if (self.zsh_escapes and std.mem.indexOfScalar(u8, segment, '%') != null) {
            const expanded = try zsh.expandPromptEscapes(self.allocator, segment, ctx);
            defer self.allocator.free(expanded);
            try result.appendSlice(expanded);
        } else {
            try result.appendSlice(segment);
        }
    }

    /// Render left and right prompts with proper spacing
    fn renderWithRight(self: *PromptRenderer, left: []const u8, right: []const u8, terminal_width: usize) ![]const u8 {
        // Calculate visible widths (without ANSI codes)
        const left_width = visibleWidth(left);
        const right_width = visibleWidth(right);

        // Calculate spacing needed
        const total_width = left_width + right_width;

        if (total_width >= terminal_width) {
            // Not enough space, just return left
            return try self.allocator.dupe(u8, left);
        }

        const spaces_needed = terminal_width - total_width;

        // Build result with spacing
        var result: std.array_list.Managed(u8) = .init(self.allocator);
        defer result.deinit();

        try result.appendSlice(left);

        // Add spaces
        var i: usize = 0;
        while (i < spaces_needed) : (i += 1) {
            try result.append(' ');
        }

        try result.appendSlice(right);

        return try result.toOwnedSlice();
    }

    /// Register a custom placeholder
    pub fn registerPlaceholder(self: *PromptRenderer, name: []const u8, expander: placeholders_mod.ExpanderFn) !void {
        try self.registry.register(name, expander);
    }
};

/// Calculate visible terminal column width of string (skipping CSI and OSC
/// escape sequences — both BEL and ESC `\` terminators — and measuring UTF-8
/// graphemes via `zunic` so wide symbols/emoji align right prompts accurately).
pub fn visibleWidth(text: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;

    while (i < text.len) {
        if (text[i] == '\x1b' and i + 1 < text.len) {
            if (text[i + 1] == '[') {
                // CSI SGR sequence: ESC [ <digits/;> m (truncated sequences stop
                // before non-parameter bytes so stray "\x1b[1abc" still measures "abc").
                i += 2;
                while (i < text.len and (std.ascii.isDigit(text[i]) or text[i] == ';')) : (i += 1) {}
                if (i < text.len and text[i] == 'm') i += 1;
                continue;
            } else if (text[i + 1] == ']') {
                // OSC sequence terminated by BEL (0x07) or ST (ESC \)
                i += 2;
                while (i < text.len) {
                    if (text[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (text[i] == '\x1b' and i + 1 < text.len and text[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
                continue;
            }
        }

        // Measure the next visible run up to the next ESC byte using zunic
        const run_start = i;
        while (i < text.len and text[i] != '\x1b') : (i += 1) {}
        if (i == run_start) {
            // Bare trailing ESC byte
            i += 1;
            continue;
        }
        var clusters = zunic.text(text[run_start..i]).graphemes().measured().iterator();
        while (clusters.next()) |span| {
            width += @as(usize, span.columns);
        }
    }

    return width;
}

// ============================================================================
// Tests
// ============================================================================

test "visibleWidth plain text" {
    try std.testing.expectEqual(@as(usize, 5), visibleWidth("hello"));
    try std.testing.expectEqual(@as(usize, 0), visibleWidth(""));
    try std.testing.expectEqual(@as(usize, 1), visibleWidth("x"));
}

test "visibleWidth with ANSI codes" {
    // Bold red text "hi" = ESC[1;31m hi ESC[0m
    try std.testing.expectEqual(@as(usize, 2), visibleWidth("\x1b[1;31mhi\x1b[0m"));
    // Just an escape code, no visible text
    try std.testing.expectEqual(@as(usize, 0), visibleWidth("\x1b[0m"));
    // Multiple escape codes around single char
    try std.testing.expectEqual(@as(usize, 1), visibleWidth("\x1b[32mx\x1b[0m"));
}

test "visibleWidth truncated escape sequence" {
    // Escape sequence missing the closing 'm' — this is the bounds check fix
    // "\x1b[31" has no 'm', the old code would increment past the end
    try std.testing.expectEqual(@as(usize, 0), visibleWidth("\x1b[31"));
    // Escape at very end of string
    try std.testing.expectEqual(@as(usize, 0), visibleWidth("\x1b["));
    // Escape followed by text but no m
    try std.testing.expectEqual(@as(usize, 3), visibleWidth("\x1b[1abc"));
}

test "visibleWidth mixed content" {
    // "hello " + colored "world" + " end"
    const text = "hello \x1b[34mworld\x1b[0m end";
    try std.testing.expectEqual(@as(usize, 15), visibleWidth(text));
}

/// Parse prompt segments from rendered text
pub fn parseSegments(allocator: std.mem.Allocator, text: []const u8) ![]Segment {
    var segments = std.array_list.Managed(Segment).init(allocator);
    defer segments.deinit();

    // For now, treat the entire text as a single left-aligned segment
    const style = SegmentStyle.initDefault();
    const segment = try Segment.init(allocator, text, style, .left);
    try segments.append(segment);

    return try segments.toOwnedSlice();
}
