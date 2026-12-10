const std = @import("std");
const types = @import("../../types/mod.zig");
const Value = types.Value;
const IO = @import("../../utils/io.zig").IO;
const value_format = @import("../../types/value_format.zig");
const common = @import("common.zig");

/// Read stdin and try to parse as structured data (JSON), or split into lines
fn readStdinAsValue(allocator: std.mem.Allocator) !Value {
    const input = common.readAllStdin(allocator) catch return .nothing;
    defer allocator.free(input);
    const trimmed = std.mem.trim(u8, input, &std.ascii.whitespace);
    if (trimmed.len == 0) return .nothing;

    // Try JSON first
    if (std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{})) |parsed| {
        defer parsed.deinit();
        return jsonValueToValue(parsed.value, allocator);
    } else |_| {}

    // Fallback: split by newlines into a list of strings
    var items = std.ArrayList(Value).empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |line| {
        if (line.len > 0) {
            try items.append(allocator, .{ .string = try allocator.dupe(u8, line) });
        }
    }
    return .{ .list = .{ .items = try items.toOwnedSlice(allocator) } };
}

fn jsonValueToValue(jv: std.json.Value, allocator: std.mem.Allocator) !Value {
    return switch (jv) {
        .null => .nothing,
        .bool => |b| .{ .bool_val = b },
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array => |arr| blk: {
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
            // Track how many entries we've filled so errdefer can clean up on
            // partial failure.
            var filled: usize = 0;
            errdefer {
                for (keys[0..filled]) |k| allocator.free(k);
                for (values[0..filled]) |*v| v.deinit(allocator);
            }
            var it = obj.iterator();
            var i: usize = 0;
            while (it.next()) |entry| {
                keys[i] = try allocator.dupe(u8, entry.key_ptr.*);
                values[i] = try jsonValueToValue(entry.value_ptr.*, allocator);
                i += 1;
                filled = i;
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

fn outputValue(val: Value, allocator: std.mem.Allocator) !void {
    const output = try value_format.formatValue(val, allocator, .table);
    defer allocator.free(output);
    try IO.print("{s}\n", .{output});
}

// ============================================================================
// Selection commands
// ============================================================================

pub fn selectCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len == 0) {
        try IO.eprint("Usage: select <column1> [column2...]\n", .{});
        return 1;
    }
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .table) {
        var new_cols = std.ArrayList([]const u8).empty;
        errdefer {
            for (new_cols.items) |c| allocator.free(c);
            new_cols.deinit(allocator);
        }
        var col_indices = std.ArrayList(usize).empty;
        defer col_indices.deinit(allocator);

        for (command.args) |wanted| {
            for (val.table.columns, 0..) |col, ci| {
                if (std.mem.eql(u8, col, wanted)) {
                    const dup = try allocator.dupe(u8, col);
                    errdefer allocator.free(dup);
                    try new_cols.append(allocator, dup);
                    try col_indices.append(allocator, ci);
                    break;
                }
            }
        }

        var new_rows = std.ArrayList([]Value).empty;
        errdefer {
            for (new_rows.items) |row| {
                for (row) |*v| {
                    var mv = v.*;
                    mv.deinit(allocator);
                }
                allocator.free(row);
            }
            new_rows.deinit(allocator);
        }
        for (val.table.rows) |row| {
            const new_row = try allocator.alloc(Value, col_indices.items.len);
            errdefer allocator.free(new_row);
            var row_filled: usize = 0;
            errdefer for (new_row[0..row_filled]) |*v| {
                var mv = v.*;
                mv.deinit(allocator);
            };
            for (col_indices.items, 0..) |ci, ni| {
                new_row[ni] = if (ci < row.len) try row[ci].clone(allocator) else .nothing;
                row_filled = ni + 1;
            }
            try new_rows.append(allocator, new_row);
        }

        var result = Value{ .table = .{
            .columns = try new_cols.toOwnedSlice(allocator),
            .rows = try new_rows.toOwnedSlice(allocator),
        } };
        defer result.deinit(allocator);
        try outputValue(result, allocator);
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

pub fn getCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len == 0) {
        try IO.eprint("Usage: get <field>\n", .{});
        return 1;
    }
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    const field = command.args[0];
    if (val == .record) {
        if (val.record.get(field)) |found| {
            const s = try found.asString(allocator);
            defer allocator.free(s);
            try IO.print("{s}\n", .{s});
            return 0;
        }
    } else if (val == .list) {
        // Try numeric index
        if (std.fmt.parseInt(usize, field, 10)) |idx| {
            if (idx < val.list.items.len) {
                const s = try val.list.items[idx].asString(allocator);
                defer allocator.free(s);
                try IO.print("{s}\n", .{s});
                return 0;
            }
        } else |_| {}
    }
    try IO.eprint("Field not found: {s}\n", .{field});
    return 1;
}

pub fn firstCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    const n: usize = if (command.args.len > 0)
        std.fmt.parseInt(usize, command.args[0], 10) catch 1
    else
        1;

    if (val == .list) {
        const count = @min(n, val.list.items.len);
        if (count == 1 and val.list.items.len > 0) {
            const s = try val.list.items[0].asString(allocator);
            defer allocator.free(s);
            try IO.print("{s}\n", .{s});
        } else {
            for (val.list.items[0..count]) |item| {
                const s = try item.asString(allocator);
                defer allocator.free(s);
                try IO.print("{s}\n", .{s});
            }
        }
    } else if (val == .table) {
        const count = @min(n, val.table.rows.len);
        // Output table rows directly to avoid shallow-copy aliasing with val
        for (val.table.rows[0..count]) |row| {
            var first = true;
            for (row) |cell| {
                if (!first) try IO.print("\t", .{});
                first = false;
                const s = try cell.asString(allocator);
                defer allocator.free(s);
                try IO.print("{s}", .{s});
            }
            try IO.print("\n", .{});
        }
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

pub fn lastCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    const n: usize = if (command.args.len > 0)
        std.fmt.parseInt(usize, command.args[0], 10) catch 1
    else
        1;

    if (val == .list) {
        const count = @min(n, val.list.items.len);
        const start = val.list.items.len - count;
        for (val.list.items[start..]) |item| {
            const s = try item.asString(allocator);
            defer allocator.free(s);
            try IO.print("{s}\n", .{s});
        }
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

pub fn skipCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    const n: usize = if (command.args.len > 0)
        std.fmt.parseInt(usize, command.args[0], 10) catch 0
    else
        1;

    if (val == .list and n < val.list.items.len) {
        for (val.list.items[n..]) |item| {
            const s = try item.asString(allocator);
            defer allocator.free(s);
            try IO.print("{s}\n", .{s});
        }
    }
    return 0;
}

pub fn takeCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    return firstCmd(allocator, command);
}

// ============================================================================
// Aggregation commands
// ============================================================================

pub fn lengthCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    const count: usize = switch (val) {
        .list => |l| l.items.len,
        .table => |t| t.rows.len,
        .record => |r| r.keys.len,
        .string => |s| s.len,
        else => 1,
    };
    try IO.print("{d}\n", .{count});
    return 0;
}

pub fn flattenCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .list) {
        var flat = std.ArrayList(Value).empty;
        defer flat.deinit(allocator);
        for (val.list.items) |item| {
            if (item == .list) {
                for (item.list.items) |inner| {
                    try flat.append(allocator, try inner.clone(allocator));
                }
            } else {
                try flat.append(allocator, try item.clone(allocator));
            }
        }
        var result = Value{ .list = .{ .items = try flat.toOwnedSlice(allocator) } };
        defer result.deinit(allocator);
        try outputValue(result, allocator);
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

pub fn uniqCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .list) {
        var seen = std.StringHashMap(void).init(allocator);
        defer {
            var kit = seen.keyIterator();
            while (kit.next()) |key| allocator.free(key.*);
            seen.deinit();
        }
        var result = std.ArrayList(Value).empty;
        defer result.deinit(allocator);
        for (val.list.items) |item| {
            const s = try item.asString(allocator);
            if (!seen.contains(s)) {
                try seen.put(s, {});
                try result.append(allocator, try item.clone(allocator));
            } else {
                allocator.free(s);
            }
        }
        var res_val = Value{ .list = .{ .items = try result.toOwnedSlice(allocator) } };
        defer res_val.deinit(allocator);
        try outputValue(res_val, allocator);
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

pub fn reverseCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .list) {
        std.mem.reverse(Value, val.list.items);
        try outputValue(val, allocator);
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

pub fn sortByCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .list) {
        std.mem.sort(Value, val.list.items, {}, struct {
            fn lessThan(_: void, a: Value, b: Value) bool {
                return a.compare(b) == .lt;
            }
        }.lessThan);
        try outputValue(val, allocator);
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

pub fn transposeCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .record) {
        // Record -> Table with key/value columns
        const columns = try allocator.alloc([]const u8, 2);
        columns[0] = try allocator.dupe(u8, "key");
        columns[1] = try allocator.dupe(u8, "value");

        const rows = try allocator.alloc([]Value, val.record.keys.len);
        for (val.record.keys, 0..) |key, i| {
            const row = try allocator.alloc(Value, 2);
            row[0] = .{ .string = try allocator.dupe(u8, key) };
            row[1] = try val.record.values[i].clone(allocator);
            rows[i] = row;
        }
        var result = Value{ .table = .{ .columns = columns, .rows = rows } };
        defer result.deinit(allocator);
        try outputValue(result, allocator);
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

// ============================================================================
// Combination commands
// ============================================================================

pub fn enumerateCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .list) {
        var result = std.ArrayList(Value).empty;
        defer result.deinit(allocator);
        for (val.list.items, 0..) |item, i| {
            const keys = try allocator.alloc([]const u8, 2);
            keys[0] = try allocator.dupe(u8, "index");
            keys[1] = try allocator.dupe(u8, "item");
            const values = try allocator.alloc(Value, 2);
            values[0] = .{ .int = @intCast(i) };
            values[1] = try item.clone(allocator);
            try result.append(allocator, .{ .record = .{ .keys = keys, .values = values } });
        }
        var res_val = Value{ .list = .{ .items = try result.toOwnedSlice(allocator) } };
        defer res_val.deinit(allocator);
        try outputValue(res_val, allocator);
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

pub fn wrapCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    const col_name = if (command.args.len > 0) command.args[0] else "value";
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    const keys = try allocator.alloc([]const u8, 1);
    keys[0] = try allocator.dupe(u8, col_name);
    const values = try allocator.alloc(Value, 1);
    values[0] = try val.clone(allocator);
    var result = Value{ .record = .{ .keys = keys, .values = values } };
    defer result.deinit(allocator);
    try outputValue(result, allocator);
    return 0;
}

pub fn columnsCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .table) {
        for (val.table.columns) |col| {
            try IO.print("{s}\n", .{col});
        }
    } else if (val == .record) {
        for (val.record.keys) |key| {
            try IO.print("{s}\n", .{key});
        }
    }
    return 0;
}

pub fn valuesCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .record) {
        for (val.record.values) |v| {
            const s = try v.asString(allocator);
            defer allocator.free(s);
            try IO.print("{s}\n", .{s});
        }
    }
    return 0;
}

pub fn headersCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    return columnsCmd(allocator, command);
}

pub fn compactCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    _ = command;
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .list) {
        var result = std.ArrayList(Value).empty;
        defer result.deinit(allocator);
        for (val.list.items) |item| {
            if (item != .nothing) {
                try result.append(allocator, try item.clone(allocator));
            }
        }
        var res_val = Value{ .list = .{ .items = try result.toOwnedSlice(allocator) } };
        defer res_val.deinit(allocator);
        try outputValue(res_val, allocator);
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

pub fn whereCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    // Simple where: where field op value
    if (command.args.len < 3) {
        try IO.eprint("Usage: where <field> <op> <value>\n  Operators: ==, !=, >, <, >=, <=, =~\n", .{});
        return 1;
    }
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    const field = command.args[0];
    const op = command.args[1];
    const expected = command.args[2];

    if (val == .list) {
        var result = std.ArrayList(Value).empty;
        defer result.deinit(allocator);
        for (val.list.items) |item| {
            if (item == .record) {
                if (item.record.get(field)) |field_val| {
                    const field_str = try field_val.asString(allocator);
                    defer allocator.free(field_str);
                    if (matchesCondition(field_str, op, expected)) {
                        try result.append(allocator, try item.clone(allocator));
                    }
                }
            } else {
                const s = try item.asString(allocator);
                defer allocator.free(s);
                if (matchesCondition(s, op, expected)) {
                    try result.append(allocator, try item.clone(allocator));
                }
            }
        }
        var res_val = Value{ .list = .{ .items = try result.toOwnedSlice(allocator) } };
        defer res_val.deinit(allocator);
        try outputValue(res_val, allocator);
    } else if (val == .table) {
        // Find column index
        var col_idx: ?usize = null;
        for (val.table.columns, 0..) |col, ci| {
            if (std.mem.eql(u8, col, field)) {
                col_idx = ci;
                break;
            }
        }
        if (col_idx == null) {
            try IO.eprint("Column not found: {s}\n", .{field});
            return 1;
        }
        var new_rows = std.ArrayList([]Value).empty;
        defer new_rows.deinit(allocator);
        for (val.table.rows) |row| {
            if (col_idx.? < row.len) {
                const cell_str = try row[col_idx.?].asString(allocator);
                defer allocator.free(cell_str);
                if (matchesCondition(cell_str, op, expected)) {
                    const new_row = try allocator.alloc(Value, row.len);
                    for (row, 0..) |cell, ci| {
                        new_row[ci] = try cell.clone(allocator);
                    }
                    try new_rows.append(allocator, new_row);
                }
            }
        }
        const cols = try allocator.alloc([]const u8, val.table.columns.len);
        for (val.table.columns, 0..) |col, ci| {
            cols[ci] = try allocator.dupe(u8, col);
        }
        var result = Value{ .table = .{ .columns = cols, .rows = try new_rows.toOwnedSlice(allocator) } };
        defer result.deinit(allocator);
        try outputValue(result, allocator);
    }
    return 0;
}

fn matchesCondition(actual: []const u8, op: []const u8, expected: []const u8) bool {
    if (std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "=")) {
        return std.mem.eql(u8, actual, expected);
    } else if (std.mem.eql(u8, op, "!=")) {
        return !std.mem.eql(u8, actual, expected);
    } else if (std.mem.eql(u8, op, "=~")) {
        return std.mem.indexOf(u8, actual, expected) != null;
    } else if (std.mem.eql(u8, op, ">") or std.mem.eql(u8, op, "<") or
        std.mem.eql(u8, op, ">=") or std.mem.eql(u8, op, "<="))
    {
        // Try numeric comparison
        const a_num = std.fmt.parseFloat(f64, actual) catch {
            // String comparison
            const cmp = std.mem.order(u8, actual, expected);
            return switch (cmp) {
                .lt => std.mem.eql(u8, op, "<") or std.mem.eql(u8, op, "<="),
                .gt => std.mem.eql(u8, op, ">") or std.mem.eql(u8, op, ">="),
                .eq => std.mem.eql(u8, op, ">=") or std.mem.eql(u8, op, "<="),
            };
        };
        const b_num = std.fmt.parseFloat(f64, expected) catch return false;
        if (std.mem.eql(u8, op, ">")) return a_num > b_num;
        if (std.mem.eql(u8, op, "<")) return a_num < b_num;
        if (std.mem.eql(u8, op, ">=")) return a_num >= b_num;
        if (std.mem.eql(u8, op, "<=")) return a_num <= b_num;
    }
    return false;
}

pub fn findCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len == 0) {
        try IO.eprint("Usage: find <pattern>\n", .{});
        return 1;
    }
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);
    const pattern = command.args[0];

    if (val == .list) {
        var result = std.ArrayList(Value).empty;
        defer result.deinit(allocator);
        for (val.list.items) |item| {
            const s = try item.asString(allocator);
            defer allocator.free(s);
            if (std.mem.indexOf(u8, s, pattern) != null) {
                try result.append(allocator, try item.clone(allocator));
            }
        }
        var res_val = Value{ .list = .{ .items = try result.toOwnedSlice(allocator) } };
        defer res_val.deinit(allocator);
        try outputValue(res_val, allocator);
    }
    return 0;
}

pub fn rejectCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len == 0) {
        try IO.eprint("Usage: reject <column1> [column2...]\n", .{});
        return 1;
    }
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .table) {
        var keep_indices = std.ArrayList(usize).empty;
        defer keep_indices.deinit(allocator);
        var new_cols = std.ArrayList([]const u8).empty;
        errdefer {
            for (new_cols.items) |c| allocator.free(c);
            new_cols.deinit(allocator);
        }

        for (val.table.columns, 0..) |col, ci| {
            var rejected = false;
            for (command.args) |reject_col| {
                if (std.mem.eql(u8, col, reject_col)) {
                    rejected = true;
                    break;
                }
            }
            if (!rejected) {
                try keep_indices.append(allocator, ci);
                const dup = try allocator.dupe(u8, col);
                errdefer allocator.free(dup);
                try new_cols.append(allocator, dup);
            }
        }

        var new_rows = std.ArrayList([]Value).empty;
        errdefer {
            for (new_rows.items) |row| {
                for (row) |*v| {
                    var mv = v.*;
                    mv.deinit(allocator);
                }
                allocator.free(row);
            }
            new_rows.deinit(allocator);
        }
        for (val.table.rows) |row| {
            const new_row = try allocator.alloc(Value, keep_indices.items.len);
            errdefer allocator.free(new_row);
            var row_filled: usize = 0;
            errdefer for (new_row[0..row_filled]) |*v| {
                var mv = v.*;
                mv.deinit(allocator);
            };
            for (keep_indices.items, 0..) |ci, ni| {
                new_row[ni] = if (ci < row.len) try row[ci].clone(allocator) else .nothing;
                row_filled = ni + 1;
            }
            try new_rows.append(allocator, new_row);
        }

        var result = Value{ .table = .{
            .columns = try new_cols.toOwnedSlice(allocator),
            .rows = try new_rows.toOwnedSlice(allocator),
        } };
        defer result.deinit(allocator);
        try outputValue(result, allocator);
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

pub fn renameCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len < 2) {
        try IO.eprint("Usage: rename <old_name> <new_name>\n", .{});
        return 1;
    }
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    const old_name = command.args[0];
    const new_name = command.args[1];

    if (val == .table) {
        const new_cols = try allocator.alloc([]const u8, val.table.columns.len);
        for (val.table.columns, 0..) |col, ci| {
            if (std.mem.eql(u8, col, old_name)) {
                new_cols[ci] = try allocator.dupe(u8, new_name);
            } else {
                new_cols[ci] = try allocator.dupe(u8, col);
            }
        }
        // Clone rows
        const new_rows = try allocator.alloc([]Value, val.table.rows.len);
        for (val.table.rows, 0..) |row, ri| {
            const new_row = try allocator.alloc(Value, row.len);
            for (row, 0..) |cell, ci| {
                new_row[ci] = try cell.clone(allocator);
            }
            new_rows[ri] = new_row;
        }
        var result = Value{ .table = .{ .columns = new_cols, .rows = new_rows } };
        defer result.deinit(allocator);
        try outputValue(result, allocator);
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

pub fn groupByCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len == 0) {
        try IO.eprint("Usage: group-by <column>\n", .{});
        return 1;
    }
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);
    const group_col = command.args[0];

    if (val == .list) {
        var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(Value)) = .empty;
        defer {
            var it = groups.iterator();
            while (it.next()) |entry| {
                if (entry.key_ptr.*.len > 0) allocator.free(entry.key_ptr.*);
                entry.value_ptr.deinit(allocator);
            }
            groups.deinit(allocator);
        }

        for (val.list.items) |item| {
            var key: []const u8 = "";
            var key_allocated = false;
            if (item == .record) {
                if (item.record.get(group_col)) |fv| {
                    key = try fv.asString(allocator);
                    key_allocated = true;
                }
            }
            const gop = try groups.getOrPut(allocator, key);
            if (!gop.found_existing) {
                gop.value_ptr.* = std.ArrayList(Value).empty;
            } else if (key_allocated) {
                // Key already exists in map; free the duplicate
                allocator.free(key);
            }
            try gop.value_ptr.append(allocator, try item.clone(allocator));
        }

        // Build result record
        var keys = std.ArrayList([]const u8).empty;
        defer keys.deinit(allocator);
        var values_list = std.ArrayList(Value).empty;
        defer values_list.deinit(allocator);
        var it = groups.iterator();
        while (it.next()) |entry| {
            try keys.append(allocator, try allocator.dupe(u8, entry.key_ptr.*));
            try values_list.append(allocator, .{ .list = .{ .items = try entry.value_ptr.toOwnedSlice(allocator) } });
        }

        var result = Value{ .record = .{
            .keys = try keys.toOwnedSlice(allocator),
            .values = try values_list.toOwnedSlice(allocator),
        } };
        defer result.deinit(allocator);
        try outputValue(result, allocator);
    }
    return 0;
}

pub fn appendCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len == 0) {
        try IO.eprint("Usage: append <value>\n", .{});
        return 1;
    }
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .list) {
        var items = std.ArrayList(Value).empty;
        defer items.deinit(allocator);
        for (val.list.items) |item| {
            try items.append(allocator, try item.clone(allocator));
        }
        for (command.args) |arg| {
            try items.append(allocator, .{ .string = try allocator.dupe(u8, arg) });
        }
        var result = Value{ .list = .{ .items = try items.toOwnedSlice(allocator) } };
        defer result.deinit(allocator);
        try outputValue(result, allocator);
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

pub fn prependCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len == 0) {
        try IO.eprint("Usage: prepend <value>\n", .{});
        return 1;
    }
    var val = try readStdinAsValue(allocator);
    defer val.deinit(allocator);

    if (val == .list) {
        var items = std.ArrayList(Value).empty;
        defer items.deinit(allocator);
        for (command.args) |arg| {
            try items.append(allocator, .{ .string = try allocator.dupe(u8, arg) });
        }
        for (val.list.items) |item| {
            try items.append(allocator, try item.clone(allocator));
        }
        var result = Value{ .list = .{ .items = try items.toOwnedSlice(allocator) } };
        defer result.deinit(allocator);
        try outputValue(result, allocator);
    } else {
        try outputValue(val, allocator);
    }
    return 0;
}

/// generate - Produce a sequence from a stateful generator function.
/// Usage: generate <initial> <count> <expression>
/// The expression can use $prev for the previous value and $index for current index.
/// Example: generate 1 10 "expr $prev * 2" -> 1 2 4 8 16 32 64 128 256 512
pub fn generateCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len < 3) {
        try IO.eprint("Usage: generate <initial> <count> <expression>\n", .{});
        try IO.eprint("  Generates a sequence by applying <expression> iteratively\n", .{});
        try IO.eprint("  $prev = previous value, $index = current index\n", .{});
        try IO.eprint("  Example: generate 1 10 'expr $prev \\* 2'\n", .{});
        return 1;
    }

    const initial = command.args[0];
    const count = std.fmt.parseInt(usize, command.args[1], 10) catch {
        try IO.eprint("generate: invalid count: {s}\n", .{command.args[1]});
        return 1;
    };

    // Build the expression dynamically (no fixed stack truncation)
    var expr_list: std.ArrayListUnmanaged(u8) = .empty;
    defer expr_list.deinit(allocator);
    for (command.args[2..], 0..) |arg, idx| {
        if (idx > 0) try expr_list.append(allocator, ' ');
        try expr_list.appendSlice(allocator, arg);
    }
    const expr_template = expr_list.items;

    // Heap-allocate `prev` (fixes fixed 256-byte stack overflow on long initial/output values)
    var prev = try allocator.dupe(u8, initial);
    defer allocator.free(prev);

    const spawn = common.spawn;

    for (0..count) |i| {
        // Output current value
        try IO.print("{s}\n", .{prev});

        if (i + 1 >= count) break;

        // Pass `prev` and `index` via the child's environment rather than textual
        // splicing so untrusted output in `prev` can never inject shell syntax.
        var env_strings: std.ArrayListUnmanaged([:0]u8) = .empty;
        defer {
            for (env_strings.items) |s| allocator.free(s);
            env_strings.deinit(allocator);
        }
        var env_ptrs: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;
        defer env_ptrs.deinit(allocator);

        if (comptime @import("builtin").os.tag != .windows) {
            const c_environ = @extern(*[*:null]?[*:0]u8, .{ .name = "environ" });
            var ei: usize = 0;
            while (c_environ.*[ei]) |entry_ptr| : (ei += 1) {
                const entry = std.mem.span(entry_ptr);
                if (std.mem.startsWith(u8, entry, "prev=") or std.mem.startsWith(u8, entry, "index=")) continue;
                try env_ptrs.append(allocator, entry_ptr);
            }
        }
        const prev_kv = try std.fmt.allocPrintSentinel(allocator, "prev={s}", .{prev}, 0);
        try env_strings.append(allocator, prev_kv);
        try env_ptrs.append(allocator, prev_kv.ptr);

        const idx_kv = try std.fmt.allocPrintSentinel(allocator, "index={d}", .{i}, 0);
        try env_strings.append(allocator, idx_kv);
        try env_ptrs.append(allocator, idx_kv.ptr);
        try env_ptrs.append(allocator, null);

        const envp: [*:null]const ?[*:0]const u8 = @ptrCast(env_ptrs.items.ptr);
        const capture_result = spawn.captureOutput(allocator, .{
            .argv = &.{ spawn.getDefaultShell(), spawn.getShellFlag(), expr_template },
            .env = envp,
        }) catch continue;
        defer capture_result.deinit(allocator);

        const trimmed = std.mem.trimEnd(u8, capture_result.stdout, "\n\r");
        const next_prev = try allocator.dupe(u8, trimmed);
        allocator.free(prev);
        prev = next_prev;
    }
    return 0;
}

/// par-each - Execute a command for each input line in parallel (bounded concurrency).
/// Usage: <input> | par-each <command...>
/// Use {} as a placeholder for the input line, or it gets appended as a separate argv element.
pub fn parEachCmd(allocator: std.mem.Allocator, command: *types.ParsedCommand) !i32 {
    if (command.args.len == 0) {
        try IO.eprint("Usage: par-each <command...>\n", .{});
        try IO.eprint("  Execute <command> for each stdin line in parallel\n", .{});
        try IO.eprint("  Use {{}} as placeholder for the line value\n", .{});
        return 1;
    }

    const input = common.readAllStdin(allocator) catch |err| {
        try IO.eprint("par-each: failed to read stdin: {}\n", .{err});
        return 1;
    };
    defer allocator.free(input);

    // Collect non-empty lines
    var lines = std.ArrayList([]const u8).empty;
    defer lines.deinit(allocator);
    var line_iter = std.mem.splitScalar(u8, input, '\n');
    while (line_iter.next()) |line| {
        const clean = std.mem.trimEnd(u8, line, "\r");
        if (clean.len > 0) try lines.append(allocator, clean);
    }
    if (lines.items.len == 0) return 0;

    // Check whether any template arg contains `{}`
    var has_placeholder = false;
    for (command.args) |arg| {
        if (std.mem.indexOf(u8, arg, "{}") != null) {
            has_placeholder = true;
            break;
        }
    }

    const spawn = common.spawn;
    const max_workers: usize = 4;
    var active_pids: [max_workers]std.posix.pid_t = undefined;
    var active_count: usize = 0;
    var last_err_code: i32 = 0;

    const is_windows = @import("builtin").os.tag == .windows;

    for (lines.items) |line| {
        // Build direct argv without `/bin/sh -c` so lines with `;`, `|`, `$(...)`
        // can never cause command injection.
        var argv_owned: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (argv_owned.items) |s| allocator.free(s);
            argv_owned.deinit(allocator);
        }

        for (command.args) |arg| {
            if (has_placeholder and std.mem.indexOf(u8, arg, "{}") != null) {
                var replaced: std.ArrayListUnmanaged(u8) = .empty;
                errdefer replaced.deinit(allocator);
                var k: usize = 0;
                while (k < arg.len) {
                    if (k + 1 < arg.len and arg[k] == '{' and arg[k + 1] == '}') {
                        try replaced.appendSlice(allocator, line);
                        k += 2;
                    } else {
                        try replaced.append(allocator, arg[k]);
                        k += 1;
                    }
                }
                const owned = try replaced.toOwnedSlice(allocator);
                errdefer allocator.free(owned);
                try argv_owned.append(allocator, owned);
            } else {
                const owned = try allocator.dupe(u8, arg);
                errdefer allocator.free(owned);
                try argv_owned.append(allocator, owned);
            }
        }
        if (!has_placeholder) {
            const owned = try allocator.dupe(u8, line);
            errdefer allocator.free(owned);
            try argv_owned.append(allocator, owned);
        }

        if (is_windows) {
            const code = spawn.spawnAndWait(allocator, .{ .argv = argv_owned.items }) catch 1;
            if (code != 0) last_err_code = code;
        } else {
            // Bounded parallelism: wait for one slot when at max_workers
            if (active_count >= max_workers) {
                var st: c_int = 0;
                _ = std.c.waitpid(active_pids[0], &st, 0);
                const status_u32: u32 = @bitCast(st);
                if (std.c.W.IFEXITED(status_u32)) {
                    const ec: i32 = @intCast(std.c.W.EXITSTATUS(status_u32));
                    if (ec != 0) last_err_code = ec;
                }
                for (1..active_count) |idx| active_pids[idx - 1] = active_pids[idx];
                active_count -= 1;
            }
            if (spawn.spawnBackground(allocator, .{ .argv = argv_owned.items })) |pid| {
                active_pids[active_count] = pid;
                active_count += 1;
            } else |_| {
                last_err_code = 1;
            }
        }
    }

    if (!is_windows) {
        for (active_pids[0..active_count]) |pid| {
            var st: c_int = 0;
            _ = std.c.waitpid(pid, &st, 0);
            const status_u32: u32 = @bitCast(st);
            if (std.c.W.IFEXITED(status_u32)) {
                const ec: i32 = @intCast(std.c.W.EXITSTATUS(status_u32));
                if (ec != 0) last_err_code = ec;
            }
        }
    }

    return last_err_code;
}

// ============================================================================
// Tests
// ============================================================================

test "jsonValueToValue null" {
    const jv = std.json.Value{ .null = {} };
    var v = try jsonValueToValue(jv, std.testing.allocator);
    defer v.deinit(std.testing.allocator);
    try std.testing.expect(v == .nothing);
}

test "jsonValueToValue bool" {
    const jv = std.json.Value{ .bool = true };
    var v = try jsonValueToValue(jv, std.testing.allocator);
    defer v.deinit(std.testing.allocator);
    try std.testing.expect(v == .bool_val);
    try std.testing.expect(v.bool_val);
}

test "jsonValueToValue integer" {
    const jv = std.json.Value{ .integer = 42 };
    var v = try jsonValueToValue(jv, std.testing.allocator);
    defer v.deinit(std.testing.allocator);
    try std.testing.expect(v == .int);
    try std.testing.expectEqual(@as(i64, 42), v.int);
}

test "jsonValueToValue float" {
    const jv = std.json.Value{ .float = 3.14 };
    var v = try jsonValueToValue(jv, std.testing.allocator);
    defer v.deinit(std.testing.allocator);
    try std.testing.expect(v == .float);
    try std.testing.expectEqual(@as(f64, 3.14), v.float);
}

test "jsonValueToValue string" {
    const jv = std.json.Value{ .string = "hello" };
    var v = try jsonValueToValue(jv, std.testing.allocator);
    defer v.deinit(std.testing.allocator);
    try std.testing.expect(v == .string);
    try std.testing.expectEqualStrings("hello", v.string);
}
