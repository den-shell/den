/// Whether a CSI parameter/intermediate run has reached its final byte.
fn csiFinished(rest: []const u8) bool {
    for (rest) |b| {
        if (b >= 0x40 and b <= 0x7E) return true;
    }
    return false;
}

/// Escape sequence parser for arrow keys, function keys, etc.
pub const EscapeSequence = enum {
    up_arrow,
    down_arrow,
    left_arrow,
    right_arrow,
    ctrl_left, // Ctrl+Left arrow (word back)
    ctrl_right, // Ctrl+Right arrow (word forward)
    alt_b, // Alt+B (word back)
    alt_f, // Alt+F (word forward)
    alt_d, // Alt+D (delete word forward)
    alt_backspace, // Alt/Option+Backspace (delete word backward)
    modified_delete, // Ctrl/Alt/Option+Delete (delete word forward)
    home,
    end_key,
    delete,
    page_up,
    page_down,
    back_tab, // Shift+Tab (ESC[Z) — reverse completion cycling
    paste_start, // ESC[200~ (bracketed paste begin)
    paste_end, // ESC[201~ (bracketed paste end)
    unknown,

    /// Parse escape sequence from input
    /// Returns null if not a complete sequence yet
    pub fn parse(bytes: []const u8) ?EscapeSequence {
        if (bytes.len < 2) return null;

        // Check for CSI sequence (ESC [)
        if (bytes[0] == 0x1B and bytes[1] == '[') {
            if (bytes.len < 3) return null;

            // Single character sequences
            switch (bytes[2]) {
                'A' => return .up_arrow,
                'B' => return .down_arrow,
                'C' => return .right_arrow,
                'D' => return .left_arrow,
                'H' => return .home,
                'F' => return .end_key,
                'Z' => return .back_tab,
                else => {},
            }

            // Numeric-parameter sequences: ESC[<digits>~ (delete, paste, ...) and
            // ESC[1;5C/D (ctrl arrows). bytes[2] is the first parameter digit.
            // Return null while the parameter is still arriving so multi-digit
            // codes like 200/201 (bracketed paste) are never truncated to .unknown.
            if (bytes[2] >= '0' and bytes[2] <= '9') {
                var idx: usize = 2;
                while (idx < bytes.len and bytes[idx] >= '0' and bytes[idx] <= '9') : (idx += 1) {}
                if (idx >= bytes.len) return null; // still reading digits

                // ESC[<num>~
                if (bytes[idx] == '~') {
                    var num: u32 = 0;
                    for (bytes[2..idx]) |d| num = num *| 10 +| (d - '0');
                    return switch (num) {
                        1 => .home,
                        3 => .delete,
                        4 => .end_key,
                        5 => .page_up,
                        6 => .page_down,
                        200 => .paste_start,
                        201 => .paste_end,
                        else => .unknown,
                    };
                }

                // Modified keys, such as ESC[1;3D (Alt+Left),
                // ESC[1;5C (Ctrl+Right), and ESC[3;5~ (Ctrl+Delete).
                if (bytes[idx] == ';') {
                    var modifier_end = idx + 1;
                    while (modifier_end < bytes.len and bytes[modifier_end] >= '0' and bytes[modifier_end] <= '9') : (modifier_end += 1) {}
                    // Still reading the modifier (the editor parses after every
                    // byte, so `ESC[1;` must wait for its `5C`).
                    if (modifier_end >= bytes.len) return null;
                    if (modifier_end == idx + 1) return if (csiFinished(bytes[idx + 1 ..])) .unknown else null;

                    var modifier: u32 = 0;
                    for (bytes[idx + 1 .. modifier_end]) |d| modifier = modifier *| 10 +| (d - '0');

                    var num: u32 = 0;
                    for (bytes[2..idx]) |d| num = num *| 10 +| (d - '0');

                    return switch (bytes[modifier_end]) {
                        'C' => if (num == 1 and modifier == 3) .alt_f else if (num == 1 and modifier == 5) .ctrl_right else .unknown,
                        'D' => if (num == 1 and modifier == 3) .alt_b else if (num == 1 and modifier == 5) .ctrl_left else .unknown,
                        '~' => if (num == 3 and (modifier == 3 or modifier == 5)) .modified_delete else .unknown,
                        // Multi-parameter CSI sequences like ESC[1;5;123u have another `;`
                        // or intermediate byte before the final byte (0x40..0x7E); keep
                        // waiting until csiFinished so trailing bytes never leak as text.
                        else => if (csiFinished(bytes[modifier_end..])) .unknown else null,
                    };
                }

                // Some other parameterised sequence (a cursor position
                // report, ...): not a key, but it is not over until its final
                // byte, and none of it may be taken as typed text.
                return if (csiFinished(bytes[2..])) .unknown else null;
            }

            // Private-parameter sequences such as ESC[?1;2c (a terminal's
            // device-attributes reply): likewise consumed up to the final byte.
            return if (csiFinished(bytes[2..])) .unknown else null;
        }

        // SS3 sequences are emitted by some terminals for cursor and home/end
        // keys, especially while application cursor mode is active.
        if (bytes[0] == 0x1B and bytes[1] == 'O') {
            if (bytes.len < 3) return null;
            return switch (bytes[2]) {
                'A' => .up_arrow,
                'B' => .down_arrow,
                'C' => .right_arrow,
                'D' => .left_arrow,
                'H' => .home,
                'F' => .end_key,
                else => .unknown,
            };
        }

        // Alt+key sequences (ESC followed by character)
        if (bytes[0] == 0x1B and bytes.len >= 2 and bytes[1] != '[') {
            switch (bytes[1]) {
                'b', 'B' => return .alt_b, // Alt+B (word back)
                'f', 'F' => return .alt_f, // Alt+F (word forward)
                'd', 'D' => return .alt_d, // Alt+D (delete word forward)
                0x08, 0x7F => return .alt_backspace, // Alt/Option+Backspace
                else => return .unknown,
            }
        }

        return .unknown;
    }
};

test "EscapeSequence.parse recognizes arrows and back-tab" {
    const std = @import("std");
    try std.testing.expectEqual(EscapeSequence.up_arrow, EscapeSequence.parse("\x1b[A").?);
    try std.testing.expectEqual(EscapeSequence.down_arrow, EscapeSequence.parse("\x1b[B").?);
    try std.testing.expectEqual(EscapeSequence.back_tab, EscapeSequence.parse("\x1b[Z").?);
    try std.testing.expectEqual(EscapeSequence.ctrl_right, EscapeSequence.parse("\x1b[1;5C").?);
    try std.testing.expectEqual(EscapeSequence.alt_b, EscapeSequence.parse("\x1b[1;3D").?);
    try std.testing.expectEqual(EscapeSequence.alt_f, EscapeSequence.parse("\x1b[1;3C").?);
    try std.testing.expectEqual(EscapeSequence.modified_delete, EscapeSequence.parse("\x1b[3;5~").?);
    try std.testing.expectEqual(EscapeSequence.alt_backspace, EscapeSequence.parse("\x1b\x08").?);
    try std.testing.expectEqual(EscapeSequence.alt_backspace, EscapeSequence.parse("\x1b\x7f").?);
    try std.testing.expectEqual(EscapeSequence.home, EscapeSequence.parse("\x1bOH").?);
    // Incomplete sequences return null until fully read.
    try std.testing.expectEqual(@as(?EscapeSequence, null), EscapeSequence.parse("\x1b["));
    // Replies from the terminal are consumed whole, never cut short.
    try std.testing.expectEqual(@as(?EscapeSequence, null), EscapeSequence.parse("\x1b[?1;2"));
    try std.testing.expectEqual(EscapeSequence.unknown, EscapeSequence.parse("\x1b[?1;2c").?);
    try std.testing.expectEqual(@as(?EscapeSequence, null), EscapeSequence.parse("\x1b[12;4"));
    try std.testing.expectEqual(EscapeSequence.unknown, EscapeSequence.parse("\x1b[12;40R").?);
    // Parsed a byte at a time, as the editor does, Ctrl+Right is still one key.
    const ctrl_right = "\x1b[1;5C";
    for (2..ctrl_right.len) |n| {
        try std.testing.expectEqual(@as(?EscapeSequence, null), EscapeSequence.parse(ctrl_right[0..n]));
    }
    try std.testing.expectEqual(EscapeSequence.ctrl_right, EscapeSequence.parse(ctrl_right).?);

    // Multi-parameter CSI sequences (e.g. kitty keyboard protocol) must wait for
    // the final byte instead of returning .unknown on the second semicolon.
    const multi_param = "\x1b[1;5;123u";
    for (2..multi_param.len) |n| {
        try std.testing.expectEqual(@as(?EscapeSequence, null), EscapeSequence.parse(multi_param[0..n]));
    }
    try std.testing.expectEqual(EscapeSequence.unknown, EscapeSequence.parse(multi_param).?);

    // Extremely long numeric parameters must not panic with integer overflow.
    try std.testing.expectEqual(EscapeSequence.unknown, EscapeSequence.parse("\x1b[999999999999999~").?);
    try std.testing.expectEqual(EscapeSequence.unknown, EscapeSequence.parse("\x1b[999999999999999;999999999999999C").?);
}
