//! Printf Builtin Implementation
//!
//! This module implements the printf builtin command with full format string support.
//! Output is formatted into an in-memory buffer before writing to stdout or assigning
//! to a variable (`-v`), avoiding STDOUT pipe deadlocks, truncation, and platform gaps.

const std = @import("std");
const builtin = @import("builtin");
const IO = @import("../utils/io.zig").IO;
const types = @import("../types/mod.zig");

const Shell = @import("../shell.zig").Shell;

/// Upper bound on printf width/precision padding to prevent integer overflow or
/// pathological OOM from format specifiers like `%99999999999999999999s`.
const MAX_PRINTF_WIDTH: usize = 1_000_000;

fn isValidIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

fn isRestrictedVar(name: []const u8) bool {
    return std.mem.eql(u8, name, "PATH") or
        std.mem.eql(u8, name, "SHELL") or
        std.mem.eql(u8, name, "ENV") or
        std.mem.eql(u8, name, "BASH_ENV");
}

fn appendPadding(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ch: u8, count: usize) !void {
    if (count == 0) return;
    try out.appendNTimes(allocator, ch, count);
}

fn parseWidthOrPrecDigits(format: []const u8, j: *usize) usize {
    var val: usize = 0;
    while (j.* < format.len and format[j.*] >= '0' and format[j.*] <= '9') {
        const d: usize = format[j.*] - '0';
        val = @min(val *| 10 +| d, MAX_PRINTF_WIDTH);
        j.* += 1;
    }
    return val;
}

/// Parse an integer argument with auto-detection of base.
/// Handles 0x/0X prefix for hex, 0 prefix for octal, and plain decimal.
/// Also handles character constants like 'A' or "A".
fn parseIntArg(comptime T: type, arg: []const u8) T {
    if (arg.len >= 2 and (arg[0] == '\'' or arg[0] == '"')) {
        return @as(T, arg[1]);
    }
    if (arg.len >= 2 and arg[0] == '0' and (arg[1] == 'x' or arg[1] == 'X')) {
        return std.fmt.parseInt(T, arg[2..], 16) catch 0;
    } else if (arg.len >= 2 and arg[0] == '0' and std.ascii.isDigit(arg[1])) {
        return std.fmt.parseInt(T, arg[1..], 8) catch 0;
    }
    return std.fmt.parseInt(T, arg, 10) catch 0;
}

/// Format a printf invocation into `out` without touching STDOUT.
pub fn formatPrintf(
    allocator: std.mem.Allocator,
    format: []const u8,
    args: []const []const u8,
    out: *std.ArrayList(u8),
) !void {
    var arg_idx: usize = 0;

    // Bash/POSIX: reuse format string while arguments remain and at least one
    // argument was consumed during the pass.
    while (true) {
        const start_arg_idx = arg_idx;
        var stop_early = false;

        var i: usize = 0;
        while (i < format.len) {
            if (format[i] == '%' and i + 1 < format.len) {
                var j = i + 1;
                var left_justify = false;
                var zero_pad = false;
                var force_sign = false;
                var space_sign = false;
                var width: usize = 0;
                var precision: usize = 6;
                var has_precision = false;

                // Parse flags
                while (j < format.len) {
                    if (format[j] == '-') {
                        left_justify = true;
                        j += 1;
                    } else if (format[j] == '0') {
                        zero_pad = true;
                        j += 1;
                    } else if (format[j] == '+') {
                        force_sign = true;
                        j += 1;
                    } else if (format[j] == ' ') {
                        space_sign = true;
                        j += 1;
                    } else if (format[j] == '#') {
                        j += 1;
                    } else {
                        break;
                    }
                }
                const sign_prefix: u8 = if (force_sign) '+' else if (space_sign) ' ' else 0;

                // Parse width - support * (take from next argument)
                if (j < format.len and format[j] == '*') {
                    if (arg_idx < args.len) {
                        const w = std.fmt.parseInt(i64, args[arg_idx], 10) catch 0;
                        if (w < 0) {
                            left_justify = true;
                            const abs_w: u64 = @abs(w);
                            width = @min(std.math.cast(usize, abs_w) orelse MAX_PRINTF_WIDTH, MAX_PRINTF_WIDTH);
                        } else {
                            width = @min(std.math.cast(usize, w) orelse MAX_PRINTF_WIDTH, MAX_PRINTF_WIDTH);
                        }
                        arg_idx += 1;
                    }
                    j += 1;
                } else {
                    width = parseWidthOrPrecDigits(format, &j);
                }

                // Parse precision - support .* (take from next argument)
                if (j < format.len and format[j] == '.') {
                    j += 1;
                    precision = 0;
                    has_precision = true;
                    if (j < format.len and format[j] == '*') {
                        if (arg_idx < args.len) {
                            const p = std.fmt.parseInt(i64, args[arg_idx], 10) catch 0;
                            if (p < 0) {
                                has_precision = false;
                                precision = 6;
                            } else {
                                precision = @min(std.math.cast(usize, p) orelse MAX_PRINTF_WIDTH, MAX_PRINTF_WIDTH);
                            }
                            arg_idx += 1;
                        }
                        j += 1;
                    } else {
                        precision = parseWidthOrPrecDigits(format, &j);
                    }
                }

                if (j >= format.len) {
                    try out.append(allocator, format[i]);
                    i += 1;
                    continue;
                }

                const spec = format[j];
                if (spec == 's') {
                    var str: []const u8 = if (arg_idx < args.len) blk: {
                        const a = args[arg_idx];
                        arg_idx += 1;
                        break :blk a;
                    } else "";
                    if (has_precision and str.len > precision) {
                        str = str[0..precision];
                    }
                    if (width > str.len) {
                        const pad = width - str.len;
                        if (left_justify) {
                            try out.appendSlice(allocator, str);
                            try appendPadding(out, allocator, ' ', pad);
                        } else {
                            try appendPadding(out, allocator, ' ', pad);
                            try out.appendSlice(allocator, str);
                        }
                    } else {
                        try out.appendSlice(allocator, str);
                    }
                    i = j + 1;
                } else if (spec == 'd' or spec == 'i') {
                    const num: i64 = if (arg_idx < args.len) blk: {
                        const a = args[arg_idx];
                        arg_idx += 1;
                        break :blk parseIntArg(i64, a);
                    } else 0;
                    try formatInt(allocator, out, num, width, zero_pad, left_justify, sign_prefix, if (has_precision) precision else null);
                    i = j + 1;
                } else if (spec == 'u') {
                    const num: u64 = if (arg_idx < args.len) blk: {
                        const a = args[arg_idx];
                        arg_idx += 1;
                        break :blk parseIntArg(u64, a);
                    } else 0;
                    try formatUint(allocator, out, num, width, zero_pad, left_justify, 10, false);
                    i = j + 1;
                } else if (spec == 'x') {
                    const num: u64 = if (arg_idx < args.len) blk: {
                        const a = args[arg_idx];
                        arg_idx += 1;
                        break :blk parseIntArg(u64, a);
                    } else 0;
                    try formatUint(allocator, out, num, width, zero_pad, left_justify, 16, false);
                    i = j + 1;
                } else if (spec == 'X') {
                    const num: u64 = if (arg_idx < args.len) blk: {
                        const a = args[arg_idx];
                        arg_idx += 1;
                        break :blk parseIntArg(u64, a);
                    } else 0;
                    try formatUint(allocator, out, num, width, zero_pad, left_justify, 16, true);
                    i = j + 1;
                } else if (spec == 'o') {
                    const num: u64 = if (arg_idx < args.len) blk: {
                        const a = args[arg_idx];
                        arg_idx += 1;
                        break :blk parseIntArg(u64, a);
                    } else 0;
                    try formatUint(allocator, out, num, width, zero_pad, left_justify, 8, false);
                    i = j + 1;
                } else if (spec == 'c') {
                    if (arg_idx < args.len) {
                        const arg = args[arg_idx];
                        arg_idx += 1;
                        if (arg.len > 0) {
                            try out.append(allocator, arg[0]);
                        }
                    }
                    i = j + 1;
                } else if (spec == 'f' or spec == 'F') {
                    const num: f64 = if (arg_idx < args.len) blk: {
                        const a = args[arg_idx];
                        arg_idx += 1;
                        break :blk std.fmt.parseFloat(f64, a) catch 0.0;
                    } else 0.0;
                    try formatFloat(allocator, out, num, width, precision, left_justify, sign_prefix);
                    i = j + 1;
                } else if (spec == 'e' or spec == 'E') {
                    const num: f64 = if (arg_idx < args.len) blk: {
                        const a = args[arg_idx];
                        arg_idx += 1;
                        break :blk std.fmt.parseFloat(f64, a) catch 0.0;
                    } else 0.0;
                    try formatScientific(allocator, out, num, width, precision, left_justify, spec == 'E');
                    i = j + 1;
                } else if (spec == 'g' or spec == 'G') {
                    const num: f64 = if (arg_idx < args.len) blk: {
                        const a = args[arg_idx];
                        arg_idx += 1;
                        break :blk std.fmt.parseFloat(f64, a) catch 0.0;
                    } else 0.0;
                    const abs_num = @abs(num);
                    const eff_prec = @min(precision, 15);
                    if (std.math.isFinite(abs_num) and abs_num != 0 and
                        (abs_num < 0.0001 or abs_num >= std.math.pow(f64, 10.0, @floatFromInt(eff_prec))))
                    {
                        try formatScientific(allocator, out, num, width, if (eff_prec > 0) eff_prec - 1 else 0, left_justify, spec == 'G');
                    } else {
                        try formatFloat(allocator, out, num, width, precision, left_justify, sign_prefix);
                    }
                    i = j + 1;
                } else if (spec == '%') {
                    try out.append(allocator, '%');
                    i = j + 1;
                } else if (spec == 'b') {
                    if (arg_idx < args.len) {
                        const arg = args[arg_idx];
                        arg_idx += 1;
                        if (try formatWithEscapes(allocator, out, arg)) {
                            stop_early = true;
                            break;
                        }
                    }
                    i = j + 1;
                } else if (spec == 'q') {
                    const arg: []const u8 = if (arg_idx < args.len) blk: {
                        const a = args[arg_idx];
                        arg_idx += 1;
                        break :blk a;
                    } else "";
                    try out.append(allocator, '\'');
                    for (arg) |ch| {
                        if (ch == '\'') {
                            try out.appendSlice(allocator, "'\\''");
                        } else {
                            try out.append(allocator, ch);
                        }
                    }
                    try out.append(allocator, '\'');
                    i = j + 1;
                } else {
                    try out.append(allocator, format[i]);
                    i += 1;
                }
            } else if (format[i] == '\\' and i + 1 < format.len) {
                const esc = format[i + 1];
                switch (esc) {
                    'n' => try out.append(allocator, '\n'),
                    't' => try out.append(allocator, '\t'),
                    'r' => try out.append(allocator, '\r'),
                    '\\' => try out.append(allocator, '\\'),
                    'a' => try out.append(allocator, 0x07),
                    'b' => try out.append(allocator, 0x08),
                    'f' => try out.append(allocator, 0x0c),
                    'v' => try out.append(allocator, 0x0b),
                    'e' => try out.append(allocator, 0x1b),
                    '0'...'7' => {
                        // Octal escape \0NNN or \NNN (up to 3 digits after optional leading 0)
                        var val: u16 = 0;
                        var k: usize = if (esc == '0') i + 2 else i + 1;
                        var count: usize = 0;
                        while (k < format.len and count < 3) : (k += 1) {
                            if (format[k] >= '0' and format[k] <= '7') {
                                val = val * 8 + (format[k] - '0');
                                count += 1;
                            } else break;
                        }
                        try out.append(allocator, @truncate(val));
                        i = k;
                        continue;
                    },
                    'x' => {
                        var hex_val: u16 = 0;
                        var hex_count: usize = 0;
                        var k: usize = i + 2;
                        while (k < format.len and hex_count < 2) : (k += 1) {
                            const digit = hexDigit(format[k]) orelse break;
                            hex_val = hex_val * 16 + digit;
                            hex_count += 1;
                        }
                        if (hex_count > 0) {
                            try out.append(allocator, @truncate(hex_val));
                            i = k;
                            continue;
                        } else {
                            try out.append(allocator, format[i]);
                            i += 1;
                            continue;
                        }
                    },
                    'u' => {
                        var codepoint: u32 = 0;
                        var hex_count: usize = 0;
                        var k: usize = i + 2;
                        while (k < format.len and hex_count < 4) : (k += 1) {
                            const digit = hexDigit(format[k]) orelse break;
                            codepoint = codepoint * 16 + digit;
                            hex_count += 1;
                        }
                        if (hex_count > 0) {
                            try appendUtf8Codepoint(allocator, out, codepoint);
                            i = k;
                            continue;
                        } else {
                            try out.append(allocator, format[i]);
                            i += 1;
                            continue;
                        }
                    },
                    'U' => {
                        var codepoint: u32 = 0;
                        var hex_count: usize = 0;
                        var overflowed = false;
                        var k: usize = i + 2;
                        while (k < format.len and hex_count < 8) : (k += 1) {
                            const digit = hexDigit(format[k]) orelse break;
                            const new_cp = codepoint *| 16 +| digit;
                            if (new_cp > 0x10FFFF) {
                                overflowed = true;
                            } else {
                                codepoint = new_cp;
                            }
                            hex_count += 1;
                        }
                        if (hex_count > 0) {
                            if (overflowed) {
                                try out.appendSlice(allocator, "\xEF\xBF\xBD");
                            } else {
                                try appendUtf8Codepoint(allocator, out, codepoint);
                            }
                            i = k;
                            continue;
                        } else {
                            try out.append(allocator, format[i]);
                            i += 1;
                            continue;
                        }
                    },
                    else => {
                        try out.append(allocator, format[i]);
                        i += 1;
                        continue;
                    },
                }
                i += 2;
            } else {
                try out.append(allocator, format[i]);
                i += 1;
            }
        }

        if (stop_early or arg_idx == start_arg_idx or arg_idx >= args.len) break;
    }
}

fn hexDigit(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn appendUtf8Codepoint(allocator: std.mem.Allocator, out: *std.ArrayList(u8), codepoint: u32) !void {
    if (codepoint > 0x10FFFF) {
        try out.appendSlice(allocator, "\xEF\xBF\xBD");
        return;
    }
    var utf8_buf: [4]u8 = undefined;
    const utf8_len = std.unicode.utf8Encode(@intCast(codepoint), &utf8_buf) catch {
        try out.appendSlice(allocator, "\xEF\xBF\xBD");
        return;
    };
    try out.appendSlice(allocator, utf8_buf[0..utf8_len]);
}

/// Builtin: printf - formatted output with full format string support
pub fn builtinPrintf(shell: *Shell, cmd: *types.ParsedCommand) !void {
    if (cmd.args.len == 0) {
        shell.last_exit_code = 1;
        return;
    }

    // Parse options: -v varname and --
    var var_name: ?[]const u8 = null;
    var format_idx: usize = 0;
    if (std.mem.eql(u8, cmd.args[0], "-v")) {
        if (cmd.args.len < 3) {
            try IO.eprint("den: printf: -v requires a variable name and format string\n", .{});
            shell.last_exit_code = 1;
            return;
        }
        var_name = cmd.args[1];
        format_idx = 2;
    }
    if (format_idx < cmd.args.len and std.mem.eql(u8, cmd.args[format_idx], "--")) {
        format_idx += 1;
        if (format_idx >= cmd.args.len) {
            try IO.eprint("den: printf: missing format string\n", .{});
            shell.last_exit_code = 1;
            return;
        }
    }

    if (var_name) |vname| {
        if (!isValidIdentifier(vname)) {
            try IO.eprint("den: printf: `{s}': not a valid identifier\n", .{vname});
            shell.last_exit_code = 1;
            return;
        }
        if (shell.option_restricted and isRestrictedVar(vname)) {
            try IO.eprint("den: {s}: readonly variable (restricted shell)\n", .{vname});
            shell.last_exit_code = 1;
            return;
        }
    }

    const format = cmd.args[format_idx];
    const fmt_args = if (format_idx + 1 < cmd.args.len) cmd.args[format_idx + 1 ..] else &[_][]const u8{};

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(shell.allocator);

    try formatPrintf(shell.allocator, format, fmt_args, &out);

    if (var_name) |vname| {
        // Assign output (including empty string) respecting readonly/immutable/nameref
        shell.setVariableValue(vname, out.items) catch |err| {
            if (err == error.ReadonlyVariable) {
                shell.last_exit_code = 1;
                return;
            }
            return err;
        };
        shell.last_exit_code = 0;
        return;
    }

    if (out.items.len > 0) {
        if (comptime builtin.is_test) {
            try IO.print("{s}", .{out.items});
        } else {
            try IO.writeBytes(out.items);
        }
    }
    shell.last_exit_code = 0;
}

fn formatInt(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    num: i64,
    width: usize,
    zero_pad: bool,
    left_justify: bool,
    sign_prefix: u8,
    precision: ?usize,
) !void {
    var buf: [32]u8 = undefined;
    const raw = std.fmt.bufPrint(&buf, "{d}", .{num}) catch return;
    var sign: u8 = 0;
    var digits: []const u8 = raw;
    if (num < 0) {
        sign = '-';
        digits = raw[1..];
    } else if (sign_prefix != 0) {
        sign = sign_prefix;
    }

    var extra_zeros: usize = 0;
    var use_zero_pad = zero_pad;
    if (precision) |prec| {
        use_zero_pad = false;
        if (prec == 0 and num == 0) {
            digits = "";
        } else if (digits.len < prec) {
            extra_zeros = prec - digits.len;
        }
    }

    const total_len = digits.len + extra_zeros + @as(usize, if (sign != 0) 1 else 0);
    if (width > total_len) {
        const pad = width - total_len;
        if (left_justify) {
            if (sign != 0) try out.append(allocator, sign);
            try appendPadding(out, allocator, '0', extra_zeros);
            try out.appendSlice(allocator, digits);
            try appendPadding(out, allocator, ' ', pad);
        } else if (use_zero_pad) {
            if (sign != 0) try out.append(allocator, sign);
            try appendPadding(out, allocator, '0', pad + extra_zeros);
            try out.appendSlice(allocator, digits);
        } else {
            try appendPadding(out, allocator, ' ', pad);
            if (sign != 0) try out.append(allocator, sign);
            try appendPadding(out, allocator, '0', extra_zeros);
            try out.appendSlice(allocator, digits);
        }
    } else {
        if (sign != 0) try out.append(allocator, sign);
        try appendPadding(out, allocator, '0', extra_zeros);
        try out.appendSlice(allocator, digits);
    }
}

fn formatUint(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    num: u64,
    width: usize,
    zero_pad: bool,
    left_justify: bool,
    base: u8,
    uppercase: bool,
) !void {
    var buf: [32]u8 = undefined;
    const str = if (base == 16)
        if (uppercase)
            std.fmt.bufPrint(&buf, "{X}", .{num}) catch return
        else
            std.fmt.bufPrint(&buf, "{x}", .{num}) catch return
    else if (base == 8)
        std.fmt.bufPrint(&buf, "{o}", .{num}) catch return
    else
        std.fmt.bufPrint(&buf, "{d}", .{num}) catch return;

    if (width > str.len) {
        const pad = width - str.len;
        const pad_char: u8 = if (zero_pad and !left_justify) '0' else ' ';
        if (left_justify) {
            try out.appendSlice(allocator, str);
            try appendPadding(out, allocator, ' ', pad);
        } else {
            try appendPadding(out, allocator, pad_char, pad);
            try out.appendSlice(allocator, str);
        }
    } else {
        try out.appendSlice(allocator, str);
    }
}

fn formatFloat(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    num: f64,
    width: usize,
    precision: usize,
    left_justify: bool,
    sign_prefix: u8,
) !void {
    var buf: [512]u8 = undefined;
    const raw = switch (precision) {
        0 => std.fmt.bufPrint(&buf, "{d:.0}", .{num}) catch return,
        1 => std.fmt.bufPrint(&buf, "{d:.1}", .{num}) catch return,
        2 => std.fmt.bufPrint(&buf, "{d:.2}", .{num}) catch return,
        3 => std.fmt.bufPrint(&buf, "{d:.3}", .{num}) catch return,
        4 => std.fmt.bufPrint(&buf, "{d:.4}", .{num}) catch return,
        5 => std.fmt.bufPrint(&buf, "{d:.5}", .{num}) catch return,
        else => std.fmt.bufPrint(&buf, "{d:.6}", .{num}) catch return,
    };

    var sign: u8 = 0;
    var digits: []const u8 = raw;
    if (raw.len > 0 and raw[0] == '-') {
        sign = '-';
        digits = raw[1..];
    } else if (sign_prefix != 0) {
        sign = sign_prefix;
    }
    const total_len = digits.len + @as(usize, if (sign != 0) 1 else 0);
    if (width > total_len) {
        const pad = width - total_len;
        if (left_justify) {
            if (sign != 0) try out.append(allocator, sign);
            try out.appendSlice(allocator, digits);
            try appendPadding(out, allocator, ' ', pad);
        } else {
            try appendPadding(out, allocator, ' ', pad);
            if (sign != 0) try out.append(allocator, sign);
            try out.appendSlice(allocator, digits);
        }
    } else {
        if (sign != 0) try out.append(allocator, sign);
        try out.appendSlice(allocator, digits);
    }
}

fn formatScientific(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    num: f64,
    width: usize,
    precision: usize,
    left_justify: bool,
    uppercase: bool,
) !void {
    var buf: [128]u8 = undefined;
    const abs_num = @abs(num);
    var exp_val: i32 = 0;
    var mantissa = abs_num;

    if (abs_num != 0.0 and std.math.isFinite(abs_num)) {
        const log_v = @floor(std.math.log10(abs_num));
        if (std.math.isFinite(log_v) and log_v >= -400.0 and log_v <= 400.0) {
            exp_val = @intFromFloat(log_v);
            mantissa = abs_num / std.math.pow(f64, 10.0, @floatFromInt(exp_val));
            if (mantissa >= 10.0) {
                mantissa /= 10.0;
                exp_val += 1;
            } else if (mantissa < 1.0 and mantissa > 0.0) {
                mantissa *= 10.0;
                exp_val -= 1;
            }
        }
    }

    if (num < 0) mantissa = -mantissa;

    const mant_str = switch (precision) {
        0 => std.fmt.bufPrint(&buf, "{d:.0}", .{mantissa}) catch return,
        1 => std.fmt.bufPrint(&buf, "{d:.1}", .{mantissa}) catch return,
        2 => std.fmt.bufPrint(&buf, "{d:.2}", .{mantissa}) catch return,
        3 => std.fmt.bufPrint(&buf, "{d:.3}", .{mantissa}) catch return,
        4 => std.fmt.bufPrint(&buf, "{d:.4}", .{mantissa}) catch return,
        5 => std.fmt.bufPrint(&buf, "{d:.5}", .{mantissa}) catch return,
        else => std.fmt.bufPrint(&buf, "{d:.6}", .{mantissa}) catch return,
    };

    var exp_buf: [16]u8 = undefined;
    const e_char: u8 = if (uppercase) 'E' else 'e';
    const exp_str = if (exp_val >= 0)
        std.fmt.bufPrint(&exp_buf, "{c}+{d:0>2}", .{ e_char, @as(u32, @intCast(exp_val)) }) catch return
    else
        std.fmt.bufPrint(&exp_buf, "{c}-{d:0>2}", .{ e_char, @as(u32, @abs(exp_val)) }) catch return;

    var full_buf: [160]u8 = undefined;
    const full = std.fmt.bufPrint(&full_buf, "{s}{s}", .{ mant_str, exp_str }) catch return;

    if (width > full.len) {
        const pad = width - full.len;
        if (left_justify) {
            try out.appendSlice(allocator, full);
            try appendPadding(out, allocator, ' ', pad);
        } else {
            try appendPadding(out, allocator, ' ', pad);
            try out.appendSlice(allocator, full);
        }
    } else {
        try out.appendSlice(allocator, full);
    }
}

/// Format %b escape sequences; returns true if `\c` requested early termination.
fn formatWithEscapes(allocator: std.mem.Allocator, out: *std.ArrayList(u8), str: []const u8) !bool {
    var i: usize = 0;
    while (i < str.len) {
        if (str[i] == '\\' and i + 1 < str.len) {
            switch (str[i + 1]) {
                'n' => try out.append(allocator, '\n'),
                't' => try out.append(allocator, '\t'),
                'r' => try out.append(allocator, '\r'),
                '\\' => try out.append(allocator, '\\'),
                'a' => try out.append(allocator, 0x07),
                'b' => try out.append(allocator, 0x08),
                'f' => try out.append(allocator, 0x0c),
                'v' => try out.append(allocator, 0x0b),
                'e' => try out.append(allocator, 0x1b),
                'c' => return true,
                '0' => {
                    var val: u16 = 0;
                    var k: usize = i + 2;
                    var count: usize = 0;
                    while (k < str.len and count < 3) : (k += 1) {
                        if (str[k] >= '0' and str[k] <= '7') {
                            val = val * 8 + (str[k] - '0');
                            count += 1;
                        } else break;
                    }
                    try out.append(allocator, @truncate(val));
                    i = k;
                    continue;
                },
                'x' => {
                    var val: u16 = 0;
                    var k: usize = i + 2;
                    var count: usize = 0;
                    while (k < str.len and count < 2) : (k += 1) {
                        const digit = hexDigit(str[k]) orelse break;
                        val = val * 16 + digit;
                        count += 1;
                    }
                    if (count > 0) {
                        try out.append(allocator, @truncate(val));
                        i = k;
                        continue;
                    } else {
                        try out.append(allocator, str[i]);
                        i += 1;
                        continue;
                    }
                },
                else => {
                    try out.append(allocator, str[i]);
                    i += 1;
                    continue;
                },
            }
            i += 2;
        } else {
            try out.append(allocator, str[i]);
            i += 1;
        }
    }
    return false;
}

/// Public formatting helpers kept for API compatibility
pub fn printfInt(num: i64, width: usize, zero_pad: bool, left_justify: bool, sign_prefix: u8, precision: ?usize) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.heap.page_allocator);
    try formatInt(std.heap.page_allocator, &out, num, width, zero_pad, left_justify, sign_prefix, precision);
    try IO.print("{s}", .{out.items});
}

pub fn printfUint(num: u64, width: usize, zero_pad: bool, left_justify: bool, base: u8, uppercase: bool) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.heap.page_allocator);
    try formatUint(std.heap.page_allocator, &out, num, width, zero_pad, left_justify, base, uppercase);
    try IO.print("{s}", .{out.items});
}

pub fn printfFloat(num: f64, width: usize, precision: usize, left_justify: bool, sign_prefix: u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.heap.page_allocator);
    try formatFloat(std.heap.page_allocator, &out, num, width, precision, left_justify, sign_prefix);
    try IO.print("{s}", .{out.items});
}

pub fn printfScientific(num: f64, width: usize, precision: usize, left_justify: bool, uppercase: bool) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.heap.page_allocator);
    try formatScientific(std.heap.page_allocator, &out, num, width, precision, left_justify, uppercase);
    try IO.print("{s}", .{out.items});
}

pub fn printWithEscapes(str: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.heap.page_allocator);
    _ = try formatWithEscapes(std.heap.page_allocator, &out, str);
    try IO.print("{s}", .{out.items});
}
