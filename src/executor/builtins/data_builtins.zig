const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types/mod.zig");
const Value = types.Value;
const IO = @import("../../utils/io.zig").IO;
const value_format = @import("../../types/value_format.zig");
const common = @import("common.zig");

/// Output a parsed Value: formatted colored table when writing to an interactive
/// terminal, or canonical JSON when piped/redirected so `from <fmt> | to <fmt>`
/// pipelines round-trip losslessly without ANSI escape codes or box borders.
fn outputStructuredValue(allocator: std.mem.Allocator, val: Value) !void {
    const is_tty = if (comptime builtin.os.tag == .windows)
        false
    else
        (std.c.isatty(std.posix.STDOUT_FILENO) == 1);

    if (is_tty) {
        const output = try value_format.formatValue(val, allocator, .table);
        defer allocator.free(output);
        try IO.print("{s}\n", .{output});
    } else {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try serializeJson(allocator, &out, val);
        try out.append(allocator, '\n');
        try IO.print("{s}", .{out.items});
    }
}

// ============================================================================
// JSON: from json / to json
// ============================================================================

pub fn fromJson(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    const input = if (command.args.len > 0)
        try allocator.dupe(u8, command.args[0])
    else
        try common.readAllStdin(allocator);
    defer allocator.free(input);

    var val = jsonToValue(input, allocator) catch {
        try IO.eprint("Error: invalid JSON input\n", .{});
        return 1;
    };
    defer val.deinit(allocator);

    try outputStructuredValue(allocator, val);
    return 0;
}

/// Parse structured stdin text (JSON, CSV, TOML, or YAML) into a `Value`.
fn parseAnyStructured(input: []const u8, allocator: std.mem.Allocator) !Value {
    const trimmed = std.mem.trim(u8, input, &std.ascii.whitespace);
    if (trimmed.len == 0) return .nothing;
    if (trimmed[0] == '{' or trimmed[0] == '[') {
        if (jsonToValue(trimmed, allocator)) |v| return v else |_| {}
    }
    if (std.mem.indexOfScalar(u8, trimmed, '\n') != null and std.mem.indexOfScalar(u8, trimmed, ',') != null) {
        if (csvToValue(trimmed, allocator)) |v| return v else |_| {}
    }
    if (std.mem.indexOfScalar(u8, trimmed, '=') != null) {
        if (tomlToValue(trimmed, allocator)) |v| return v else |_| {}
    }
    if (std.mem.indexOfScalar(u8, trimmed, ':') != null) {
        if (yamlToValue(trimmed, allocator)) |v| return v else |_| {}
    }
    // Fall back to line list
    var items = std.ArrayList(Value).empty;
    errdefer {
        for (items.items) |*it| it.deinit(allocator);
        items.deinit(allocator);
    }
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    while (it.next()) |line| {
        const s = try allocator.dupe(u8, std.mem.trimEnd(u8, line, "\r"));
        errdefer allocator.free(s);
        try items.append(allocator, .{ .string = s });
    }
    return .{ .list = .{ .items = try items.toOwnedSlice(allocator) } };
}

fn appendJsonEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0c => try out.appendSlice(allocator, "\\f"),
            else => {
                if (c < 0x20) {
                    var ubuf: [6]u8 = undefined;
                    const ustr = std.fmt.bufPrint(&ubuf, "\\u{x:0>4}", .{c}) catch "\\u0000";
                    try out.appendSlice(allocator, ustr);
                } else {
                    try out.append(allocator, c);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

fn serializeJson(allocator: std.mem.Allocator, out: *std.ArrayList(u8), val: Value) std.mem.Allocator.Error!void {
    switch (val) {
        .nothing => try out.appendSlice(allocator, "null"),
        .bool_val => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .int => |i| {
            var buf: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{i}) catch "0";
            try out.appendSlice(allocator, s);
        },
        .float => |f| {
            if (!std.math.isFinite(f)) {
                try out.appendSlice(allocator, "null");
            } else {
                var buf: [64]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "{d}", .{f}) catch "0";
                try out.appendSlice(allocator, s);
            }
        },
        .string => |s| try appendJsonEscaped(allocator, out, s),
        .list => |l| {
            try out.append(allocator, '[');
            for (l.items, 0..) |item, idx| {
                if (idx > 0) try out.append(allocator, ',');
                try serializeJson(allocator, out, item);
            }
            try out.append(allocator, ']');
        },
        .record => |r| {
            try out.append(allocator, '{');
            for (r.keys, 0..) |key, idx| {
                if (idx > 0) try out.append(allocator, ',');
                try appendJsonEscaped(allocator, out, key);
                try out.append(allocator, ':');
                try serializeJson(allocator, out, r.values[idx]);
            }
            try out.append(allocator, '}');
        },
        .table => |t| {
            try out.append(allocator, '[');
            for (t.rows, 0..) |row, ri| {
                if (ri > 0) try out.append(allocator, ',');
                try out.append(allocator, '{');
                for (t.columns, 0..) |col, ci| {
                    if (ci > 0) try out.append(allocator, ',');
                    try appendJsonEscaped(allocator, out, col);
                    try out.append(allocator, ':');
                    const cell: Value = if (ci < row.len) row[ci] else .nothing;
                    try serializeJson(allocator, out, cell);
                }
                try out.append(allocator, '}');
            }
            try out.append(allocator, ']');
        },
        else => {
            const s = try val.asString(allocator);
            defer allocator.free(s);
            try appendJsonEscaped(allocator, out, s);
        },
    }
}

pub fn toJson(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    const input = try common.readAllStdin(allocator);
    defer allocator.free(input);

    var val = try parseAnyStructured(input, allocator);
    defer val.deinit(allocator);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try serializeJson(allocator, &out, val);
    try out.append(allocator, '\n');
    try IO.print("{s}", .{out.items});
    return 0;
}

fn jsonToValue(input: []const u8, allocator: std.mem.Allocator) !Value {
    const trimmed = std.mem.trim(u8, input, &std.ascii.whitespace);
    if (trimmed.len == 0) return .nothing;

    // Try to parse as JSON
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{});
    defer parsed.deinit();
    return jsonValueToValue(parsed.value, allocator);
}

fn jsonValueToValue(jv: std.json.Value, allocator: std.mem.Allocator) std.mem.Allocator.Error!Value {
    return switch (jv) {
        .null => .nothing,
        .bool => |b| .{ .bool_val = b },
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array => |arr| blk: {
            // Check if array of objects (table)
            var all_objects = arr.items.len > 0;
            for (arr.items) |item| {
                if (item != .object) {
                    all_objects = false;
                    break;
                }
            }
            if (all_objects) {
                break :blk try jsonArrayToTable(arr.items, allocator);
            }
            const items = try allocator.alloc(Value, arr.items.len);
            var filled: usize = 0;
            errdefer {
                for (items[0..filled]) |*v| v.deinit(allocator);
                allocator.free(items);
            }
            for (arr.items, 0..) |item, i| {
                items[i] = try jsonValueToValue(item, allocator);
                filled = i + 1;
            }
            break :blk .{ .list = .{ .items = items } };
        },
        .object => |obj| blk: {
            const keys = try allocator.alloc([]const u8, obj.count());
            errdefer allocator.free(keys);
            const values = try allocator.alloc(Value, obj.count());
            errdefer allocator.free(values);
            var keys_filled: usize = 0;
            errdefer for (keys[0..keys_filled]) |k| allocator.free(k);
            var values_filled: usize = 0;
            errdefer for (values[0..values_filled]) |*v| v.deinit(allocator);
            var it = obj.iterator();
            var i: usize = 0;
            while (it.next()) |entry| {
                keys[i] = try allocator.dupe(u8, entry.key_ptr.*);
                keys_filled = i + 1;
                values[i] = try jsonValueToValue(entry.value_ptr.*, allocator);
                values_filled = i + 1;
                i += 1;
            }
            break :blk .{ .record = .{ .keys = keys, .values = values } };
        },
        .number_string => |s| blk: {
            if (std.fmt.parseInt(i64, s, 10)) |i| {
                break :blk .{ .int = i };
            } else |_| {
                if (std.fmt.parseFloat(f64, s)) |f| {
                    break :blk .{ .float = f };
                } else |_| {
                    break :blk .{ .string = try allocator.dupe(u8, s) };
                }
            }
        },
    };
}

fn jsonArrayToTable(items: []const std.json.Value, allocator: std.mem.Allocator) std.mem.Allocator.Error!Value {
    // Collect all unique keys across all objects
    var key_set: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer key_set.deinit(allocator);
    for (items) |item| {
        if (item == .object) {
            var it = item.object.iterator();
            while (it.next()) |entry| {
                try key_set.put(allocator, entry.key_ptr.*, {});
            }
        }
    }

    const columns = try allocator.alloc([]const u8, key_set.count());
    errdefer allocator.free(columns);
    var cols_filled: usize = 0;
    errdefer for (columns[0..cols_filled]) |col| allocator.free(col);
    var kit = key_set.iterator();
    var ci: usize = 0;
    while (kit.next()) |entry| {
        columns[ci] = try allocator.dupe(u8, entry.key_ptr.*);
        cols_filled = ci + 1;
        ci += 1;
    }

    const rows = try allocator.alloc([]Value, items.len);
    errdefer allocator.free(rows);
    var rows_filled: usize = 0;
    errdefer for (rows[0..rows_filled]) |row| {
        for (row) |*v| v.deinit(allocator);
        allocator.free(row);
    };
    for (items, 0..) |item, ri| {
        const row = try allocator.alloc(Value, columns.len);
        errdefer allocator.free(row);
        var row_filled: usize = 0;
        errdefer for (row[0..row_filled]) |*v| v.deinit(allocator);
        for (columns, 0..) |col, cj| {
            if (item == .object) {
                if (item.object.get(col)) |val| {
                    row[cj] = try jsonValueToValue(val, allocator);
                } else {
                    row[cj] = .nothing;
                }
            } else {
                row[cj] = .nothing;
            }
            row_filled = cj + 1;
        }
        rows[ri] = row;
        rows_filled = ri + 1;
    }

    return .{ .table = .{ .columns = columns, .rows = rows } };
}

// ============================================================================
// CSV: from csv / to csv
// ============================================================================

pub fn fromCsv(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    const input = if (command.args.len > 0)
        try allocator.dupe(u8, command.args[0])
    else
        try common.readAllStdin(allocator);
    defer allocator.free(input);

    var val = csvToValue(input, allocator) catch {
        try IO.eprint("Error: invalid CSV input\n", .{});
        return 1;
    };
    defer val.deinit(allocator);

    try outputStructuredValue(allocator, val);
    return 0;
}

fn appendCsvField(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    const needs_quote = std.mem.indexOfAny(u8, s, ",\"\n\r") != null;
    if (!needs_quote) {
        try out.appendSlice(allocator, s);
        return;
    }
    try out.append(allocator, '"');
    for (s) |c| {
        if (c == '"') try out.append(allocator, '"');
        try out.append(allocator, c);
    }
    try out.append(allocator, '"');
}

pub fn toCsv(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    const input = try common.readAllStdin(allocator);
    defer allocator.free(input);

    var val = try parseAnyStructured(input, allocator);
    defer val.deinit(allocator);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    switch (val) {
        .table => |t| {
            for (t.columns, 0..) |col, ci| {
                if (ci > 0) try out.append(allocator, ',');
                try appendCsvField(allocator, &out, col);
            }
            try out.append(allocator, '\n');
            for (t.rows) |row| {
                for (t.columns, 0..) |_, ci| {
                    if (ci > 0) try out.append(allocator, ',');
                    const cell: Value = if (ci < row.len) row[ci] else .nothing;
                    const s = try cell.asString(allocator);
                    defer allocator.free(s);
                    try appendCsvField(allocator, &out, s);
                }
                try out.append(allocator, '\n');
            }
        },
        .record => |r| {
            for (r.keys, 0..) |k, ki| {
                if (ki > 0) try out.append(allocator, ',');
                try appendCsvField(allocator, &out, k);
            }
            try out.append(allocator, '\n');
            for (r.values, 0..) |v, vi| {
                if (vi > 0) try out.append(allocator, ',');
                const s = try v.asString(allocator);
                defer allocator.free(s);
                try appendCsvField(allocator, &out, s);
            }
            try out.append(allocator, '\n');
        },
        .list => |l| {
            for (l.items) |item| {
                const s = try item.asString(allocator);
                defer allocator.free(s);
                try appendCsvField(allocator, &out, s);
                try out.append(allocator, '\n');
            }
        },
        else => {
            const s = try val.asString(allocator);
            defer allocator.free(s);
            try appendCsvField(allocator, &out, s);
            try out.append(allocator, '\n');
        },
    }

    try IO.print("{s}", .{out.items});
    return 0;
}

fn csvToValue(input: []const u8, allocator: std.mem.Allocator) !Value {
    var lines_iter = std.mem.splitScalar(u8, input, '\n');

    // Parse header
    const header_line = lines_iter.first();
    var header_fields = std.ArrayList([]const u8).empty;
    errdefer {
        for (header_fields.items) |f| allocator.free(f);
        header_fields.deinit(allocator);
    }
    try parseCsvLine(allocator, header_line, &header_fields);

    if (header_fields.items.len == 0) {
        header_fields.deinit(allocator);
        return .nothing;
    }

    const columns = try allocator.alloc([]const u8, header_fields.items.len);
    errdefer allocator.free(columns);
    for (header_fields.items, 0..) |field, i| {
        columns[i] = field;
    }
    // Ownership of header field strings has moved to `columns`.
    header_fields.deinit(allocator);
    errdefer for (columns) |c| allocator.free(c);

    // Parse data rows
    var rows_list = std.ArrayList([]Value).empty;
    errdefer {
        for (rows_list.items) |row| {
            for (row) |*v| {
                var mv = v.*;
                mv.deinit(allocator);
            }
            allocator.free(row);
        }
        rows_list.deinit(allocator);
    }

    while (lines_iter.next()) |line| {
        if (std.mem.trim(u8, line, &std.ascii.whitespace).len == 0) continue;
        var fields = std.ArrayList([]const u8).empty;
        errdefer {
            for (fields.items) |f| allocator.free(f);
            fields.deinit(allocator);
        }
        try parseCsvLine(allocator, line, &fields);

        const row = try allocator.alloc(Value, columns.len);
        errdefer allocator.free(row);
        var row_filled: usize = 0;
        errdefer for (row[0..row_filled]) |*v| {
            var mv = v.*;
            mv.deinit(allocator);
        };
        for (0..columns.len) |ci| {
            if (ci < fields.items.len) {
                row[ci] = .{ .string = fields.items[ci] };
            } else {
                row[ci] = .{ .string = try allocator.dupe(u8, "") };
            }
            row_filled = ci + 1;
        }
        // Field strings moved to row; only free the backing array for fields.
        fields.deinit(allocator);
        try rows_list.append(allocator, row);
    }

    const rows = try rows_list.toOwnedSlice(allocator);
    return .{ .table = .{ .columns = columns, .rows = rows } };
}

fn parseCsvLine(allocator: std.mem.Allocator, line: []const u8, fields: *std.ArrayList([]const u8)) !void {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == '"') {
            // Quoted field
            i += 1;
            var field = std.ArrayList(u8).empty;
            errdefer field.deinit(allocator);
            while (i < line.len) {
                if (line[i] == '"') {
                    if (i + 1 < line.len and line[i + 1] == '"') {
                        try field.append(allocator, '"');
                        i += 2;
                    } else {
                        i += 1;
                        break;
                    }
                } else {
                    try field.append(allocator, line[i]);
                    i += 1;
                }
            }
            try fields.append(allocator, try field.toOwnedSlice(allocator));
            if (i < line.len and line[i] == ',') i += 1;
        } else {
            // Unquoted field
            const start = i;
            while (i < line.len and line[i] != ',') i += 1;
            try fields.append(allocator, try allocator.dupe(u8, line[start..i]));
            if (i < line.len and line[i] == ',') i += 1;
        }
    }
}

// ============================================================================
// TOML: from toml / to toml
// ============================================================================

pub fn fromToml(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    const input = if (command.args.len > 0)
        try allocator.dupe(u8, command.args[0])
    else
        try common.readAllStdin(allocator);
    defer allocator.free(input);

    var val = tomlToValue(input, allocator) catch {
        try IO.eprint("Error: invalid TOML input\n", .{});
        return 1;
    };
    defer val.deinit(allocator);

    try outputStructuredValue(allocator, val);
    return 0;
}

fn serializeTomlScalar(allocator: std.mem.Allocator, out: *std.ArrayList(u8), val: Value) std.mem.Allocator.Error!void {
    switch (val) {
        .string => |s| try appendJsonEscaped(allocator, out, s),
        .int => |i| {
            var buf: [32]u8 = undefined;
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{i}) catch "0");
        },
        .float => |f| {
            var buf: [64]u8 = undefined;
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{f}) catch "0.0");
        },
        .bool_val => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .list => |l| {
            try out.append(allocator, '[');
            for (l.items, 0..) |it, idx| {
                if (idx > 0) try out.appendSlice(allocator, ", ");
                try serializeTomlScalar(allocator, out, it);
            }
            try out.append(allocator, ']');
        },
        else => {
            const s = try val.asString(allocator);
            defer allocator.free(s);
            try appendJsonEscaped(allocator, out, s);
        },
    }
}

pub fn toToml(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    const input = try common.readAllStdin(allocator);
    defer allocator.free(input);

    var val = try parseAnyStructured(input, allocator);
    defer val.deinit(allocator);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    switch (val) {
        .record => |r| {
            for (r.keys, 0..) |k, idx| {
                try out.appendSlice(allocator, k);
                try out.appendSlice(allocator, " = ");
                try serializeTomlScalar(allocator, &out, r.values[idx]);
                try out.append(allocator, '\n');
            }
        },
        .table => |t| {
            for (t.rows) |row| {
                try out.appendSlice(allocator, "[[rows]]\n");
                for (t.columns, 0..) |col, ci| {
                    const cell: Value = if (ci < row.len) row[ci] else .nothing;
                    try out.appendSlice(allocator, col);
                    try out.appendSlice(allocator, " = ");
                    try serializeTomlScalar(allocator, &out, cell);
                    try out.append(allocator, '\n');
                }
                try out.append(allocator, '\n');
            }
        },
        else => {
            try out.appendSlice(allocator, "value = ");
            try serializeTomlScalar(allocator, &out, val);
            try out.append(allocator, '\n');
        },
    }

    try IO.print("{s}", .{out.items});
    return 0;
}

fn tomlToValue(input: []const u8, allocator: std.mem.Allocator) !Value {
    // Simple TOML parser: key = value, [section], arrays, basic types
    var keys = std.ArrayList([]const u8).empty;
    errdefer {
        for (keys.items) |k| allocator.free(k);
        keys.deinit(allocator);
    }
    var values = std.ArrayList(Value).empty;
    errdefer {
        for (values.items) |*v| v.deinit(allocator);
        values.deinit(allocator);
    }

    var current_section: ?[]const u8 = null;
    var lines_iter = std.mem.splitScalar(u8, input, '\n');
    while (lines_iter.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, &std.ascii.whitespace);
        if (line.len == 0 or line[0] == '#') continue;

        if (line[0] == '[' and line[line.len - 1] == ']') {
            current_section = line[1 .. line.len - 1];
            continue;
        }

        if (std.mem.indexOf(u8, line, "=")) |eq_pos| {
            const key_raw = std.mem.trim(u8, line[0..eq_pos], &std.ascii.whitespace);
            const val_raw = std.mem.trim(u8, line[eq_pos + 1 ..], &std.ascii.whitespace);

            const full_key = if (current_section) |sec|
                try std.fmt.allocPrint(allocator, "{s}.{s}", .{ sec, key_raw })
            else
                try allocator.dupe(u8, key_raw);
            errdefer allocator.free(full_key);

            var parsed_val = try parseTomlValue(val_raw, allocator);
            errdefer parsed_val.deinit(allocator);

            try keys.append(allocator, full_key);
            try values.append(allocator, parsed_val);
        }
    }

    const k = try keys.toOwnedSlice(allocator);
    errdefer {
        for (k) |key| allocator.free(key);
        allocator.free(k);
    }
    const v = try values.toOwnedSlice(allocator);
    return .{ .record = .{ .keys = k, .values = v } };
}

fn parseTomlValue(raw: []const u8, allocator: std.mem.Allocator) !Value {
    if (raw.len == 0) return .nothing;
    // String (quoted)
    if ((raw[0] == '"' and raw.len > 1 and raw[raw.len - 1] == '"') or
        (raw[0] == '\'' and raw.len > 1 and raw[raw.len - 1] == '\''))
    {
        return .{ .string = try allocator.dupe(u8, raw[1 .. raw.len - 1]) };
    }
    // Boolean
    if (std.mem.eql(u8, raw, "true")) return .{ .bool_val = true };
    if (std.mem.eql(u8, raw, "false")) return .{ .bool_val = false };
    // Integer
    if (std.fmt.parseInt(i64, raw, 10)) |i| return .{ .int = i } else |_| {}
    // Float
    if (std.fmt.parseFloat(f64, raw)) |f| return .{ .float = f } else |_| {}
    // Array
    if (raw[0] == '[' and raw[raw.len - 1] == ']') {
        const inner = raw[1 .. raw.len - 1];
        var items = std.ArrayList(Value).empty;
        errdefer {
            for (items.items) |*it| it.deinit(allocator);
            items.deinit(allocator);
        }
        var it = std.mem.splitScalar(u8, inner, ',');
        while (it.next()) |item| {
            const trimmed = std.mem.trim(u8, item, &std.ascii.whitespace);
            if (trimmed.len > 0) {
                var elem = try parseTomlValue(trimmed, allocator);
                errdefer elem.deinit(allocator);
                try items.append(allocator, elem);
            }
        }
        return .{ .list = .{ .items = try items.toOwnedSlice(allocator) } };
    }
    // Default: string
    return .{ .string = try allocator.dupe(u8, raw) };
}

// ============================================================================
// YAML (subset): from yaml / to yaml
// ============================================================================

pub fn fromYaml(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    const input = if (command.args.len > 0)
        try allocator.dupe(u8, command.args[0])
    else
        try common.readAllStdin(allocator);
    defer allocator.free(input);

    var val = yamlToValue(input, allocator) catch {
        try IO.eprint("Error: invalid YAML input\n", .{});
        return 1;
    };
    defer val.deinit(allocator);

    try outputStructuredValue(allocator, val);
    return 0;
}

fn serializeYaml(allocator: std.mem.Allocator, out: *std.ArrayList(u8), val: Value, indent: usize) std.mem.Allocator.Error!void {
    switch (val) {
        .nothing => try out.appendSlice(allocator, "null\n"),
        .bool_val => |b| try out.appendSlice(allocator, if (b) "true\n" else "false\n"),
        .int => |i| {
            var buf: [32]u8 = undefined;
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}\n", .{i}) catch "0\n");
        },
        .float => |f| {
            var buf: [64]u8 = undefined;
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}\n", .{f}) catch "0\n");
        },
        .string => |s| {
            const needs_quote = s.len == 0 or std.mem.indexOfAny(u8, s, ":\n\r#\"'{}[]") != null;
            if (needs_quote) {
                try appendJsonEscaped(allocator, out, s);
            } else {
                try out.appendSlice(allocator, s);
            }
            try out.append(allocator, '\n');
        },
        .record => |r| {
            for (r.keys, 0..) |k, idx| {
                try out.appendNTimes(allocator, ' ', indent);
                try out.appendSlice(allocator, k);
                const v = r.values[idx];
                switch (v) {
                    .record, .list, .table => {
                        try out.appendSlice(allocator, ":\n");
                        try serializeYaml(allocator, out, v, indent + 2);
                    },
                    else => {
                        try out.appendSlice(allocator, ": ");
                        try serializeYaml(allocator, out, v, indent + 2);
                    },
                }
            }
        },
        .list => |l| {
            for (l.items) |item| {
                try out.appendNTimes(allocator, ' ', indent);
                try out.appendSlice(allocator, "- ");
                try serializeYaml(allocator, out, item, indent + 2);
            }
        },
        .table => |t| {
            for (t.rows) |row| {
                for (t.columns, 0..) |col, ci| {
                    try out.appendNTimes(allocator, ' ', indent);
                    if (ci == 0) {
                        try out.appendSlice(allocator, "- ");
                    } else {
                        try out.appendSlice(allocator, "  ");
                    }
                    try out.appendSlice(allocator, col);
                    try out.appendSlice(allocator, ": ");
                    const cell: Value = if (ci < row.len) row[ci] else .nothing;
                    try serializeYaml(allocator, out, cell, indent + 4);
                }
            }
        },
        else => {
            const s = try val.asString(allocator);
            defer allocator.free(s);
            try out.appendSlice(allocator, s);
            try out.append(allocator, '\n');
        },
    }
}

pub fn toYaml(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    const input = try common.readAllStdin(allocator);
    defer allocator.free(input);

    var val = try parseAnyStructured(input, allocator);
    defer val.deinit(allocator);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try serializeYaml(allocator, &out, val, 0);
    try IO.print("{s}", .{out.items});
    return 0;
}

fn yamlToValue(input: []const u8, allocator: std.mem.Allocator) !Value {
    // Simple YAML subset: key: value, - list items
    var keys = std.ArrayList([]const u8).empty;
    errdefer {
        for (keys.items) |k| allocator.free(k);
        keys.deinit(allocator);
    }
    var values = std.ArrayList(Value).empty;
    errdefer {
        for (values.items) |*v| v.deinit(allocator);
        values.deinit(allocator);
    }

    var in_list = false;
    var list_key: ?[]const u8 = null;
    defer if (list_key) |lk| allocator.free(lk);
    var list_items = std.ArrayList(Value).empty;
    defer {
        for (list_items.items) |*it| it.deinit(allocator);
        list_items.deinit(allocator);
    }

    var lines_iter = std.mem.splitScalar(u8, input, '\n');
    while (lines_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, &std.ascii.whitespace);
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line, &std.ascii.whitespace), "---")) continue;

        // List item
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (trimmed.len > 1 and trimmed[0] == '-' and trimmed[1] == ' ') {
            in_list = true;
            const item_val = std.mem.trim(u8, trimmed[2..], &std.ascii.whitespace);
            var elem = try parseYamlScalar(item_val, allocator);
            errdefer elem.deinit(allocator);
            try list_items.append(allocator, elem);
            continue;
        }

        // Flush pending list
        if (in_list and list_key != null) {
            const lk = list_key.?;
            const owned_items = try list_items.toOwnedSlice(allocator);
            errdefer {
                for (owned_items) |*it| it.deinit(allocator);
                allocator.free(owned_items);
            }
            try keys.append(allocator, lk);
            list_key = null;
            try values.append(allocator, .{ .list = .{ .items = owned_items } });
            list_items = std.ArrayList(Value).empty;
            in_list = false;
        }

        // Key: value
        if (std.mem.indexOf(u8, line, ":")) |colon_pos| {
            const key = std.mem.trim(u8, line[0..colon_pos], &std.ascii.whitespace);
            const val_part = if (colon_pos + 1 < line.len) std.mem.trim(u8, line[colon_pos + 1 ..], &std.ascii.whitespace) else "";

            if (val_part.len == 0) {
                // Free any unconsumed previous list_key before overwriting (MEM-20)
                if (list_key) |prev_lk| {
                    allocator.free(prev_lk);
                    list_key = null;
                }
                list_key = try allocator.dupe(u8, key);
                continue;
            }
            const k_dup = try allocator.dupe(u8, key);
            errdefer allocator.free(k_dup);
            var v_parsed = try parseYamlScalar(val_part, allocator);
            errdefer v_parsed.deinit(allocator);
            try keys.append(allocator, k_dup);
            try values.append(allocator, v_parsed);
        }
    }

    // Flush pending list
    if (in_list and list_key != null) {
        const lk = list_key.?;
        const owned_items = try list_items.toOwnedSlice(allocator);
        errdefer {
            for (owned_items) |*it| it.deinit(allocator);
            allocator.free(owned_items);
        }
        try keys.append(allocator, lk);
        list_key = null;
        try values.append(allocator, .{ .list = .{ .items = owned_items } });
    }

    const k = try keys.toOwnedSlice(allocator);
    errdefer {
        for (k) |key| allocator.free(key);
        allocator.free(k);
    }
    const v = try values.toOwnedSlice(allocator);
    return .{ .record = .{ .keys = k, .values = v } };
}

fn parseYamlScalar(raw: []const u8, allocator: std.mem.Allocator) !Value {
    if (raw.len == 0) return .nothing;
    // Quoted string
    if ((raw[0] == '"' and raw.len > 1 and raw[raw.len - 1] == '"') or
        (raw[0] == '\'' and raw.len > 1 and raw[raw.len - 1] == '\''))
    {
        return .{ .string = try allocator.dupe(u8, raw[1 .. raw.len - 1]) };
    }
    if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "yes")) return .{ .bool_val = true };
    if (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "no")) return .{ .bool_val = false };
    if (std.mem.eql(u8, raw, "null") or std.mem.eql(u8, raw, "~")) return .nothing;
    if (std.fmt.parseInt(i64, raw, 10)) |i| return .{ .int = i } else |_| {}
    if (std.fmt.parseFloat(f64, raw)) |f| return .{ .float = f } else |_| {}
    return .{ .string = try allocator.dupe(u8, raw) };
}

// ============================================================================
// table / grid commands
// ============================================================================

pub fn tableCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    const input = try common.readAllStdin(allocator);
    defer allocator.free(input);
    // Try JSON first, then CSV
    if (jsonToValue(input, allocator)) |val_result| {
        var val = val_result;
        defer val.deinit(allocator);
        const output = try value_format.formatValue(val, allocator, .table);
        defer allocator.free(output);
        try IO.print("{s}\n", .{output});
        return 0;
    } else |_| {}
    // Fallback: pass through
    try IO.print("{s}", .{input});
    return 0;
}

pub fn gridCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    const input = try common.readAllStdin(allocator);
    defer allocator.free(input);
    // Split input into lines as list items
    var items = std.ArrayList(Value).empty;
    defer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        if (line.len > 0) {
            try items.append(allocator, .{ .string = try allocator.dupe(u8, line) });
        }
    }
    const val = Value{ .list = .{ .items = items.items } };
    const output = try value_format.formatValue(val, allocator, .grid);
    defer allocator.free(output);
    try IO.print("{s}", .{output});
    return 0;
}

// ============================================================================
// Dispatch: from / to subcommands
// ============================================================================

pub fn fromCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len == 0) {
        try IO.eprint("Usage: from <format> [input]\n  Formats: json, csv, toml, yaml\n", .{});
        return 1;
    }
    const format = command.args[0];
    // Shift args for subcommand
    var sub_cmd = command.*;
    sub_cmd.args = if (command.args.len > 1) command.args[1..] else &[_][]const u8{};

    if (std.mem.eql(u8, format, "json")) return fromJson(allocator, &sub_cmd);
    if (std.mem.eql(u8, format, "csv")) return fromCsv(allocator, &sub_cmd);
    if (std.mem.eql(u8, format, "toml")) return fromToml(allocator, &sub_cmd);
    if (std.mem.eql(u8, format, "yaml")) return fromYaml(allocator, &sub_cmd);

    try IO.eprint("Unknown format: {s}\nSupported: json, csv, toml, yaml\n", .{format});
    return 1;
}

pub fn toCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len == 0) {
        try IO.eprint("Usage: to <format>\n  Formats: json, csv, toml, yaml\n", .{});
        return 1;
    }
    const format = command.args[0];
    var sub_cmd = command.*;
    sub_cmd.args = if (command.args.len > 1) command.args[1..] else &[_][]const u8{};

    if (std.mem.eql(u8, format, "json")) return toJson(allocator, &sub_cmd);
    if (std.mem.eql(u8, format, "csv")) return toCsv(allocator, &sub_cmd);
    if (std.mem.eql(u8, format, "toml")) return toToml(allocator, &sub_cmd);
    if (std.mem.eql(u8, format, "yaml")) return toYaml(allocator, &sub_cmd);

    try IO.eprint("Unknown format: {s}\nSupported: json, csv, toml, yaml\n", .{format});
    return 1;
}

// ============================================================================
// Tests
// ============================================================================

test "parseCsvLine simple fields" {
    const allocator = std.testing.allocator;
    var fields: std.ArrayList([]const u8) = .empty;
    defer {
        for (fields.items) |item| allocator.free(item);
        fields.deinit(allocator);
    }

    try parseCsvLine(allocator, "a,b,c", &fields);
    try std.testing.expectEqual(@as(usize, 3), fields.items.len);
    try std.testing.expectEqualStrings("a", fields.items[0]);
    try std.testing.expectEqualStrings("b", fields.items[1]);
    try std.testing.expectEqualStrings("c", fields.items[2]);
}

test "parseCsvLine quoted fields" {
    const allocator = std.testing.allocator;
    var fields: std.ArrayList([]const u8) = .empty;
    defer {
        for (fields.items) |item| allocator.free(item);
        fields.deinit(allocator);
    }

    try parseCsvLine(allocator, "\"hello\",\"world\"", &fields);
    try std.testing.expectEqual(@as(usize, 2), fields.items.len);
    try std.testing.expectEqualStrings("hello", fields.items[0]);
    try std.testing.expectEqualStrings("world", fields.items[1]);
}

test "parseCsvLine escaped quotes" {
    const allocator = std.testing.allocator;
    var fields: std.ArrayList([]const u8) = .empty;
    defer {
        for (fields.items) |item| allocator.free(item);
        fields.deinit(allocator);
    }

    // "" inside quoted field is an escaped "
    try parseCsvLine(allocator, "\"say \"\"hi\"\"\"", &fields);
    try std.testing.expectEqual(@as(usize, 1), fields.items.len);
    try std.testing.expectEqualStrings("say \"hi\"", fields.items[0]);
}

test "parseCsvLine empty line" {
    const allocator = std.testing.allocator;
    var fields: std.ArrayList([]const u8) = .empty;
    defer {
        for (fields.items) |item| allocator.free(item);
        fields.deinit(allocator);
    }

    try parseCsvLine(allocator, "", &fields);
    // Empty line produces zero fields
    try std.testing.expectEqual(@as(usize, 0), fields.items.len);
}

test "parseCsvLine with commas in quoted" {
    const allocator = std.testing.allocator;
    var fields: std.ArrayList([]const u8) = .empty;
    defer {
        for (fields.items) |item| allocator.free(item);
        fields.deinit(allocator);
    }

    try parseCsvLine(allocator, "a,\"b,c\",d", &fields);
    try std.testing.expectEqual(@as(usize, 3), fields.items.len);
    try std.testing.expectEqualStrings("a", fields.items[0]);
    try std.testing.expectEqualStrings("b,c", fields.items[1]);
    try std.testing.expectEqualStrings("d", fields.items[2]);
}
