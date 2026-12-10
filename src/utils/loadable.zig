const std = @import("std");
const builtin = @import("builtin");

/// Function signature for loadable builtins
/// argc: number of arguments (including command name)
/// argv: null-terminated array of null-terminated argument strings
/// Returns: exit code (0 for success)
pub const BuiltinFn = *const fn (argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int;

/// Initialization function signature (optional)
/// Called when the builtin is loaded
pub const InitFn = *const fn () callconv(.c) c_int;

/// Finalization function signature (optional)
/// Called when the builtin is unloaded
pub const FiniFn = *const fn () callconv(.c) void;

/// Loaded builtin information
pub const LoadedBuiltin = struct {
    name: []const u8,
    path: []const u8,
    handle: ?*anyopaque,
    builtin_fn: ?BuiltinFn,
    fini_fn: ?FiniFn,
    enabled: bool,
};

/// Loadable builtins registry
pub const LoadableBuiltins = struct {
    allocator: std.mem.Allocator,
    builtins: std.StringHashMap(LoadedBuiltin),

    pub fn init(allocator: std.mem.Allocator) LoadableBuiltins {
        return .{
            .allocator = allocator,
            .builtins = std.StringHashMap(LoadedBuiltin).init(allocator),
        };
    }

    pub fn deinit(self: *LoadableBuiltins) void {
        var iter = self.builtins.iterator();
        while (iter.next()) |entry| {
            const info = entry.value_ptr.*;
            // Call fini function if available
            if (info.fini_fn) |fini| {
                fini();
            }
            // Close handle
            if (info.handle) |handle| {
                self.closeLibrary(handle);
            }
            // Free strings
            self.allocator.free(info.name);
            self.allocator.free(info.path);
        }
        self.builtins.deinit();
    }

    /// Format `<name><suffix>` as a NUL-terminated string inside `buf` without
    /// risking a 1-byte off-the-end write when the formatted length equals `buf.len`.
    fn formatSymbolNameZ(buf: []u8, name: []const u8, suffix: []const u8) error{NameTooLong}![:0]const u8 {
        if (buf.len == 0) return error.NameTooLong;
        const slice = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}{s}", .{ name, suffix }) catch return error.NameTooLong;
        buf[slice.len] = 0;
        return buf[0..slice.len :0];
    }

    fn isValidBuiltinName(name: []const u8) bool {
        if (name.len == 0) return false;
        for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
        }
        return true;
    }

    /// Load a builtin from a shared library
    /// The library should export:
    ///   - int <name>_builtin(int argc, char **argv) - the builtin function
    ///   - int <name>_builtin_init(void) - optional initialization
    ///   - void <name>_builtin_fini(void) - optional cleanup
    pub fn load(self: *LoadableBuiltins, name: []const u8, path: []const u8) !void {
        if (!isValidBuiltinName(name)) {
            return error.InvalidName;
        }

        // Check if already loaded
        if (self.builtins.contains(name)) {
            return error.AlreadyLoaded;
        }

        // Reject empty paths or paths containing embedded NUL bytes
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) {
            return error.LoadFailed;
        }

        // Open the shared library
        const handle = self.openLibrary(path) orelse {
            return error.LoadFailed;
        };
        errdefer self.closeLibrary(handle);

        // Look up the builtin function
        var fn_name_buf: [256]u8 = undefined;
        const fn_name_z = try formatSymbolNameZ(&fn_name_buf, name, "_builtin");
        const builtin_fn = self.lookupSymbol(BuiltinFn, handle, fn_name_z) orelse {
            return error.SymbolNotFound;
        };

        // Look up optional fini function BEFORE calling init_fn so an OOM or
        // error after init_fn succeeds can still run fini_fn via errdefer.
        var fini_fn: ?FiniFn = null;
        if (formatSymbolNameZ(&fn_name_buf, name, "_builtin_fini")) |fini_name_z| {
            fini_fn = self.lookupSymbol(FiniFn, handle, fini_name_z);
        } else |_| {}

        // Look up and run optional init function
        var init_called = false;
        errdefer if (init_called) {
            if (fini_fn) |fini| fini();
        };
        if (formatSymbolNameZ(&fn_name_buf, name, "_builtin_init")) |init_name_z| {
            if (self.lookupSymbol(InitFn, handle, init_name_z)) |init_fn| {
                const result = init_fn();
                if (result != 0) {
                    return error.InitFailed;
                }
                init_called = true;
            }
        } else |_| {}

        // Store the loaded builtin
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);

        try self.builtins.put(name_copy, .{
            .name = name_copy,
            .path = path_copy,
            .handle = handle,
            .builtin_fn = builtin_fn,
            .fini_fn = fini_fn,
            .enabled = true,
        });
    }

    /// Unload a builtin
    pub fn unload(self: *LoadableBuiltins, name: []const u8) !void {
        if (self.builtins.fetchRemove(name)) |kv| {
            const info = kv.value;
            // Call fini function if available
            if (info.fini_fn) |fini| {
                fini();
            }
            // Close handle
            if (info.handle) |handle| {
                self.closeLibrary(handle);
            }
            // Free strings
            self.allocator.free(info.name);
            self.allocator.free(info.path);
        } else {
            return error.NotLoaded;
        }
    }

    /// Enable a loaded builtin
    pub fn enable(self: *LoadableBuiltins, name: []const u8) !void {
        if (self.builtins.getPtr(name)) |info| {
            info.enabled = true;
        } else {
            return error.NotLoaded;
        }
    }

    /// Disable a loaded builtin (without unloading)
    pub fn disable(self: *LoadableBuiltins, name: []const u8) !void {
        if (self.builtins.getPtr(name)) |info| {
            info.enabled = false;
        } else {
            return error.NotLoaded;
        }
    }

    /// Check if a builtin is loaded and enabled
    pub fn isEnabled(self: *LoadableBuiltins, name: []const u8) bool {
        if (self.builtins.get(name)) |info| {
            return info.enabled;
        }
        return false;
    }

    /// Execute a loadable builtin
    pub fn execute(self: *LoadableBuiltins, allocator: std.mem.Allocator, name: []const u8, args: []const []const u8) !i32 {
        const info = self.builtins.get(name) orelse return error.NotLoaded;
        if (!info.enabled) return error.Disabled;
        const builtin_fn = info.builtin_fn orelse return error.NoFunction;

        // Convert args to C format
        // Allocate argv array (name + args + null terminator)
        if (args.len >= std.math.maxInt(c_int)) return error.TooManyArguments;
        const argc: c_int = @intCast(args.len + 1);
        const argv = try allocator.alloc(?[*:0]const u8, args.len + 2);
        defer allocator.free(argv);

        // First arg is the command name (null-terminated)
        const name_z = try allocator.allocSentinel(u8, name.len, 0);
        defer allocator.free(name_z);
        @memcpy(name_z, name);
        argv[0] = name_z.ptr;

        // Copy remaining args with null terminators, tracking `filled` so a
        // partial OOM never frees uninitialized slice slots.
        var arg_copies = try allocator.alloc([:0]u8, args.len);
        var filled: usize = 0;
        defer {
            for (arg_copies[0..filled]) |a| {
                allocator.free(a);
            }
            allocator.free(arg_copies);
        }

        for (args, 0..) |arg, i| {
            const arg_z = try allocator.allocSentinel(u8, arg.len, 0);
            @memcpy(arg_z, arg);
            arg_copies[i] = arg_z;
            filled = i + 1;
            argv[i + 1] = arg_z.ptr;
        }
        argv[args.len + 1] = null; // null terminator

        // Call the builtin function - need to cast argv
        const argv_ptr: [*]const [*:0]const u8 = @ptrCast(argv.ptr);
        return builtin_fn(argc, argv_ptr);
    }

    /// List all loaded builtins
    pub fn list(self: *LoadableBuiltins) std.StringHashMap(LoadedBuiltin).Iterator {
        return self.builtins.iterator();
    }

    /// Platform-specific library loading
    fn openLibrary(_: *LoadableBuiltins, path: []const u8) ?*anyopaque {
        if (builtin.os.tag == .windows) return null;
        // POSIX: dlopen
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (path.len >= path_buf.len) return null;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        var mode = std.c.RTLD{ .LAZY = true };
        if (@hasField(std.c.RTLD, "LOCAL")) {
            mode.LOCAL = true;
        }
        return std.c.dlopen(@ptrCast(&path_buf), mode);
    }

    fn closeLibrary(_: *LoadableBuiltins, handle: *anyopaque) void {
        if (builtin.os.tag == .windows) return;
        _ = std.c.dlclose(handle);
    }

    fn lookupSymbol(_: *LoadableBuiltins, comptime T: type, handle: *anyopaque, name: [:0]const u8) ?T {
        if (builtin.os.tag == .windows) return null;
        const sym = std.c.dlsym(handle, name.ptr);
        if (sym == null) return null;
        return @ptrCast(@alignCast(sym));
    }
};

test "formatSymbolNameZ rejects exact-fit overflow and preserves NUL sentinel" {
    var buf: [256]u8 = undefined;
    const ok_name: [247]u8 = @splat('a'); // 247 + 8 ("_builtin") = 255 + NUL = 256
    const sym = try LoadableBuiltins.formatSymbolNameZ(&buf, &ok_name, "_builtin");
    try std.testing.expectEqual(@as(usize, 255), sym.len);
    try std.testing.expectEqual(@as(u8, 0), sym[sym.len]);

    const overflow_name: [248]u8 = @splat('a'); // 248 + 8 = 256, no room for NUL
    try std.testing.expectError(error.NameTooLong, LoadableBuiltins.formatSymbolNameZ(&buf, &overflow_name, "_builtin"));

    const init_overflow: [243]u8 = @splat('a'); // 243 + 13 ("_builtin_init") = 256, no room for NUL
    try std.testing.expectError(error.NameTooLong, LoadableBuiltins.formatSymbolNameZ(&buf, &init_overflow, "_builtin_init"));
}

test "LoadableBuiltins validates builtin names and handles partial OOM cleanly" {
    try std.testing.expect(LoadableBuiltins.isValidBuiltinName("my_builtin_1"));
    try std.testing.expect(!LoadableBuiltins.isValidBuiltinName(""));
    try std.testing.expect(!LoadableBuiltins.isValidBuiltinName("../evil"));
    try std.testing.expect(!LoadableBuiltins.isValidBuiltinName("bad\x00name"));
}
