//! Crash-resilient workspace snapshot persistence (`~/.local/state/den/workspace.json`).
//!
//! Writes atomically via `<path>.tmp` + `rename()` with `0600` permissions so
//! a reboot or power loss never leaves a corrupt workspace file, allowing
//! `dend --restore` / `den session restore` to recreate your full Rex Studio.

const std = @import("std");
const proto = @import("protocol.zig");
const pty_mod = @import("pty.zig");

extern "c" fn mkdir(path: [*:0]const u8, mode: std.c.mode_t) c_int;
extern "c" fn chmod(path: [*:0]const u8, mode: std.c.mode_t) c_int;
extern "c" fn open(path: [*:0]const u8, oflag: c_int, ...) c_int;
extern "c" fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int;
extern "c" fn unlink(path: [*:0]const u8) c_int;

const O_WRONLY_CREAT_TRUNC: c_int = switch (@import("builtin").os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => 0x0001 | 0x0200 | 0x0400,
    .linux => 0x0001 | 0x0040 | 0x0200,
    else => 0x0001 | 0x0040 | 0x0200,
};

pub const SavedEnv = struct {
    key: []u8,
    value: []u8,
};

pub const SavedPane = struct {
    name: []u8,
    cwd: ?[]u8 = null,
    cmd: ?[]u8 = null,
    shell: ?[]u8 = null,
    group: ?[]u8 = null,
    tab_id: ?[]u8 = null,
    restart_cmd: ?[]u8 = null,
    cols: u16 = 120,
    rows: u16 = 36,
    pinned: bool = false,
    env: std.ArrayList(SavedEnv) = .empty,

    pub fn deinit(self: *SavedPane, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
        if (self.cwd) |c| alloc.free(c);
        if (self.cmd) |c| alloc.free(c);
        if (self.shell) |s| alloc.free(s);
        if (self.group) |g| alloc.free(g);
        if (self.tab_id) |t| alloc.free(t);
        if (self.restart_cmd) |r| alloc.free(r);
        for (self.env.items) |e| {
            alloc.free(e.key);
            alloc.free(e.value);
        }
        self.env.deinit(alloc);
    }
};

pub const PaneSnapshotView = struct {
    name: []const u8,
    cwd: []const u8,
    cmd: ?[]const u8,
    shell: ?[]const u8,
    group: ?[]const u8 = null,
    tab_id: ?[]const u8 = null,
    restart_cmd: ?[]const u8 = null,
    cols: u16,
    rows: u16,
    pinned: bool,
    env: []const pty_mod.PtyProcess.EnvPair,
};

pub fn defaultWorkspacePathAlloc(alloc: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("DEN_WORKSPACE_FILE")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return alloc.dupe(u8, s);
    }
    if (std.c.getenv("XDG_STATE_HOME")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return std.fmt.allocPrint(alloc, "{s}/den/workspace.json", .{s});
    }
    if (std.c.getenv("HOME")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return std.fmt.allocPrint(alloc, "{s}/.local/state/den/workspace.json", .{s});
    }
    const uid = std.c.getuid();
    return std.fmt.allocPrint(alloc, "/tmp/den-{d}/workspace.json", .{uid});
}

fn ensureParentDirs(alloc: std.mem.Allocator, path: []const u8) void {
    var i: usize = 1;
    while (i < path.len) : (i += 1) {
        if (path[i] == '/') {
            const sub_z = alloc.dupeSentinel(u8, path[0..i], 0) catch return;
            defer alloc.free(sub_z);
            _ = mkdir(sub_z.ptr, 0o700);
        }
    }
}

/// Atomically serialize all panes to `path` (`0600` permissions).
pub fn saveWorkspace(alloc: std.mem.Allocator, path: []const u8, panes: []const PaneSnapshotView) !void {
    ensureParentDirs(alloc, path);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);

    try out.appendSlice(alloc, "{\"version\":1,\"sessions\":[");
    var num_buf: [64]u8 = undefined;
    for (panes, 0..) |p, idx| {
        if (idx > 0) try out.append(alloc, ',');
        try out.appendSlice(alloc, "{\"name\":");
        try proto.appendJsonString(&out, alloc, p.name);
        if (p.cwd.len > 0) {
            try out.appendSlice(alloc, ",\"cwd\":");
            try proto.appendJsonString(&out, alloc, p.cwd);
        }
        if (p.cmd) |c| {
            if (c.len > 0) {
                try out.appendSlice(alloc, ",\"cmd\":");
                try proto.appendJsonString(&out, alloc, c);
            }
        }
        if (p.shell) |s| {
            if (s.len > 0) {
                try out.appendSlice(alloc, ",\"shell\":");
                try proto.appendJsonString(&out, alloc, s);
            }
        }
        if (p.group) |g| {
            if (g.len > 0) {
                try out.appendSlice(alloc, ",\"group\":");
                try proto.appendJsonString(&out, alloc, g);
            }
        }
        if (p.tab_id) |t| {
            if (t.len > 0) {
                try out.appendSlice(alloc, ",\"tab_id\":");
                try proto.appendJsonString(&out, alloc, t);
            }
        }
        if (p.restart_cmd) |r| {
            if (r.len > 0) {
                try out.appendSlice(alloc, ",\"restart_cmd\":");
                try proto.appendJsonString(&out, alloc, r);
            }
        }
        const dims = try std.fmt.bufPrint(&num_buf, ",\"cols\":{d},\"rows\":{d},\"pinned\":{s}", .{
            p.cols,
            p.rows,
            if (p.pinned) "true" else "false",
        });
        try out.appendSlice(alloc, dims);
        if (p.env.len > 0) {
            try out.appendSlice(alloc, ",\"env\":{");
            for (p.env, 0..) |e, ei| {
                if (ei > 0) try out.append(alloc, ',');
                try proto.appendJsonString(&out, alloc, e.key);
                try out.append(alloc, ':');
                try proto.appendJsonString(&out, alloc, e.value);
            }
            try out.append(alloc, '}');
        }
        try out.append(alloc, '}');
    }
    try out.appendSlice(alloc, "]}\n");

    const tmp_path = try std.fmt.allocPrint(alloc, "{s}.tmp", .{path});
    defer alloc.free(tmp_path);
    const tmp_z = try alloc.dupeSentinel(u8, tmp_path, 0);
    defer alloc.free(tmp_z);
    const dst_z = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(dst_z);

    const fd = open(tmp_z.ptr, O_WRONLY_CREAT_TRUNC, @as(c_uint, 0o600));
    if (fd < 0) return error.OpenFailed;
    errdefer {
        _ = std.c.close(fd);
        _ = unlink(tmp_z.ptr);
    }

    var written: usize = 0;
    while (written < out.items.len) {
        const n = std.c.write(fd, out.items[written..].ptr, out.items.len - written);
        if (n <= 0) return error.WriteFailed;
        written += @intCast(n);
    }
    _ = std.c.close(fd);
    _ = chmod(tmp_z.ptr, 0o600);
    if (rename(tmp_z.ptr, dst_z.ptr) != 0) {
        _ = unlink(tmp_z.ptr);
        return error.RenameFailed;
    }
}

/// Load saved workspace panes from `path`. Returns an empty list if file does not exist.
pub fn loadWorkspaceAlloc(alloc: std.mem.Allocator, path: []const u8) !std.ArrayList(SavedPane) {
    var result = std.ArrayList(SavedPane).empty;
    errdefer {
        for (result.items) |*p| p.deinit(alloc);
        result.deinit(alloc);
    }

    const path_z = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(path_z);

    const fd = open(path_z.ptr, 0);
    if (fd < 0) return result;
    defer _ = std.c.close(fd);

    var raw = std.ArrayList(u8).empty;
    defer raw.deinit(alloc);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &chunk, chunk.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try raw.appendSlice(alloc, chunk[0..@intCast(n)]);
        if (raw.items.len > 2 * 1024 * 1024) return error.FileTooLarge;
    }
    if (raw.items.len == 0) return result;

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw.items, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return result;

    const sessions_val = parsed.value.object.get("sessions") orelse return result;
    if (sessions_val != .array) return result;

    for (sessions_val.array.items) |item| {
        if (item != .object) continue;
        const obj = item.object;
        const name_val = obj.get("name") orelse continue;
        if (name_val != .string or name_val.string.len == 0) continue;

        var sp = SavedPane{
            .name = try alloc.dupe(u8, name_val.string[0..@min(name_val.string.len, 128)]),
        };
        errdefer sp.deinit(alloc);

        if (obj.get("cwd")) |v| {
            if (v == .string and v.string.len > 0) sp.cwd = try alloc.dupe(u8, v.string);
        }
        if (obj.get("cmd")) |v| {
            if (v == .string and v.string.len > 0) sp.cmd = try alloc.dupe(u8, v.string);
        }
        if (obj.get("shell")) |v| {
            if (v == .string and v.string.len > 0) sp.shell = try alloc.dupe(u8, v.string);
        }
        if (obj.get("group")) |v| {
            if (v == .string and v.string.len > 0) sp.group = try alloc.dupe(u8, v.string[0..@min(v.string.len, 128)]);
        }
        if (obj.get("tab_id")) |v| {
            if (v == .string and v.string.len > 0) sp.tab_id = try alloc.dupe(u8, v.string[0..@min(v.string.len, 128)]);
        }
        if (obj.get("restart_cmd")) |v| {
            if (v == .string and v.string.len > 0) sp.restart_cmd = try alloc.dupe(u8, v.string);
        }
        if (obj.get("cols")) |v| {
            if (v == .integer and v.integer >= 20 and v.integer <= 500) sp.cols = @intCast(v.integer);
        }
        if (obj.get("rows")) |v| {
            if (v == .integer and v.integer >= 5 and v.integer <= 200) sp.rows = @intCast(v.integer);
        }
        if (obj.get("pinned")) |v| {
            if (v == .bool) sp.pinned = v.bool;
        }
        if (obj.get("env")) |ev| {
            if (ev == .object) {
                var it = ev.object.iterator();
                while (it.next()) |entry| {
                    if (sp.env.items.len >= 32) break;
                    if (entry.value_ptr.* == .string) {
                        const k = try alloc.dupe(u8, entry.key_ptr.*);
                        errdefer alloc.free(k);
                        const val = try alloc.dupe(u8, entry.value_ptr.*.string);
                        try sp.env.append(alloc, .{ .key = k, .value = val });
                    }
                }
            }
        }
        try result.append(alloc, sp);
        if (result.items.len >= 64) break;
    }

    return result;
}
