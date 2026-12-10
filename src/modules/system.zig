const std = @import("std");
const posix = std.posix;
const types = @import("types.zig");
const builtin = @import("builtin");

const ModuleInfo = types.ModuleInfo;

fn readPipeBounded(allocator: std.mem.Allocator, pipe: std.Io.File, max_bytes: usize) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var read_buf: [4096]u8 = undefined;
    while (out.items.len < max_bytes) {
        const want = @min(read_buf.len, max_bytes - out.items.len);
        const n = pipe.readStreaming(std.Options.debug_io, &.{read_buf[0..want]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => break,
        };
        if (n == 0) break;
        try out.appendSlice(allocator, read_buf[0..n]);
    }
    return try out.toOwnedSlice(allocator);
}

fn termExitedZero(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn getenv(key: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(key) orelse return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(value)));
}

fn getEnvOwned(allocator: std.mem.Allocator, key: [*:0]const u8) ?[]u8 {
    const value = getenv(key) orelse return null;
    return allocator.dupe(u8, value) catch null;
}

/// Get battery status on macOS
fn getMacOSBattery(allocator: std.mem.Allocator) !?types.BatteryInfo {
    var child = std.process.spawn(std.Options.debug_io, .{
        .argv = &[_][]const u8{ "/usr/bin/pmset", "-g", "batt" },
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;
    var waited = false;
    defer if (!waited) {
        _ = child.wait(std.Options.debug_io) catch {};
    };

    const output = if (child.stdout) |stdout_pipe|
        readPipeBounded(allocator, stdout_pipe, 4096) catch return null
    else
        return null;
    defer allocator.free(output);

    const status = child.wait(std.Options.debug_io) catch return null;
    waited = true;
    if (!termExitedZero(status)) return null;

    // Parse output like: "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1234567) 95%; discharging; 5:23 remaining present: true"
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        // Look for percentage
        if (std.mem.indexOf(u8, line, "%")) |pct_pos| {
            // Find start of percentage number
            var start = pct_pos;
            while (start > 0 and std.ascii.isDigit(line[start - 1])) : (start -= 1) {}

            const pct_str = line[start..pct_pos];
            const percentage = std.fmt.parseInt(u8, pct_str, 10) catch continue;

            // Determine charging status
            const is_charging = std.mem.indexOf(u8, line, "charging") != null and
                std.mem.indexOf(u8, line, "discharging") == null;

            return types.BatteryInfo{
                .percentage = percentage,
                .is_charging = is_charging,
            };
        }
    }

    return null;
}

/// Get battery status on Linux
fn getLinuxBattery(allocator: std.mem.Allocator) !?types.BatteryInfo {
    // Try /sys/class/power_supply/BAT0/
    const capacity_path = "/sys/class/power_supply/BAT0/capacity";
    const status_path = "/sys/class/power_supply/BAT0/status";

    const capacity_file = std.Io.Dir.openFileAbsolute(std.Options.debug_io, capacity_path, .{}) catch return null;
    defer capacity_file.close(std.Options.debug_io);

    var buf: [16]u8 = undefined;
    var capacity_size: usize = 0;
    while (capacity_size < buf.len) {
        const n = capacity_file.readStreaming(std.Options.debug_io, &.{buf[capacity_size..]}) catch break;
        if (n == 0) break;
        capacity_size += n;
    }
    const capacity_str = std.mem.trim(u8, buf[0..capacity_size], &std.ascii.whitespace);
    const percentage = std.fmt.parseInt(u8, capacity_str, 10) catch return null;

    const status_file = std.Io.Dir.openFileAbsolute(std.Options.debug_io, status_path, .{}) catch return null;
    defer status_file.close(std.Options.debug_io);

    var status_size: usize = 0;
    while (status_size < buf.len) {
        const n = status_file.readStreaming(std.Options.debug_io, &.{buf[status_size..]}) catch break;
        if (n == 0) break;
        status_size += n;
    }
    const status_str = std.mem.trim(u8, buf[0..status_size], &std.ascii.whitespace);
    const is_charging = std.mem.eql(u8, status_str, "Charging");

    _ = allocator;
    return types.BatteryInfo{
        .percentage = percentage,
        .is_charging = is_charging,
    };
}

/// Get battery status on Windows using WMIC
fn getWindowsBattery(allocator: std.mem.Allocator) !?types.BatteryInfo {
    // Use WMIC to get battery information
    // wmic path Win32_Battery get EstimatedChargeRemaining,BatteryStatus
    var child = std.process.spawn(std.Options.debug_io, .{
        .argv = &[_][]const u8{
            "wmic",
            "path",
            "Win32_Battery",
            "get",
            "EstimatedChargeRemaining,BatteryStatus",
            "/format:csv",
        },
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;
    var waited = false;
    defer if (!waited) {
        _ = child.wait(std.Options.debug_io) catch {};
    };

    const output = if (child.stdout) |stdout_pipe|
        readPipeBounded(allocator, stdout_pipe, 4096) catch return null
    else
        return null;
    defer allocator.free(output);

    const status = child.wait(std.Options.debug_io) catch return null;
    waited = true;
    if (!termExitedZero(status)) return null;

    // Parse CSV output: Node,BatteryStatus,EstimatedChargeRemaining
    // BatteryStatus: 1=Discharging, 2=AC Power, 3-9=Charging variants
    var lines = std.mem.splitScalar(u8, output, '\n');
    _ = lines.next(); // Skip header line
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (trimmed.len == 0) continue;

        var parts = std.mem.splitScalar(u8, trimmed, ',');
        _ = parts.next(); // Skip Node
        const battery_status_str = parts.next() orelse continue;
        const charge_str = parts.next() orelse continue;

        const percentage = std.fmt.parseInt(u8, std.mem.trim(u8, charge_str, &std.ascii.whitespace), 10) catch continue;
        const battery_status = std.fmt.parseInt(u8, std.mem.trim(u8, battery_status_str, &std.ascii.whitespace), 10) catch continue;

        // BatteryStatus: 1=Discharging, 2=On AC (full), 3-9 are various charging states
        const is_charging = battery_status >= 2;

        return types.BatteryInfo{
            .percentage = percentage,
            .is_charging = is_charging,
        };
    }

    return null;
}

/// Detect battery module
pub fn detectBattery(allocator: std.mem.Allocator, _: []const u8) !?ModuleInfo {
    const battery = switch (builtin.os.tag) {
        .macos => try getMacOSBattery(allocator),
        .linux => try getLinuxBattery(allocator),
        .windows => try getWindowsBattery(allocator),
        else => null,
    } orelse return null;

    var info = ModuleInfo.init("battery");
    info.version = try std.fmt.allocPrint(allocator, "{d}%", .{battery.percentage});

    // Icon based on percentage and charging status
    if (battery.is_charging) {
        info.icon = "🔌";
    } else if (battery.percentage >= 80) {
        info.icon = "🔋";
    } else if (battery.percentage >= 50) {
        info.icon = "🔋";
    } else if (battery.percentage >= 20) {
        info.icon = "🪫";
    } else {
        info.icon = "🪫";
    }

    info.color = if (battery.percentage < 20) "#ff0000" else if (battery.percentage < 50) "#ffaa00" else "#00ff00";

    return info;
}

/// Get memory usage on Windows using WMIC
fn getWindowsMemoryUsage(allocator: std.mem.Allocator) !?types.MemoryInfo {
    // Use WMIC to get memory information
    // wmic OS get FreePhysicalMemory,TotalVisibleMemorySize /format:csv
    var child = std.process.spawn(std.Options.debug_io, .{
        .argv = &[_][]const u8{
            "wmic",
            "OS",
            "get",
            "FreePhysicalMemory,TotalVisibleMemorySize",
            "/format:csv",
        },
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;
    var waited = false;
    defer if (!waited) {
        _ = child.wait(std.Options.debug_io) catch {};
    };

    const output = if (child.stdout) |stdout_pipe|
        readPipeBounded(allocator, stdout_pipe, 4096) catch return null
    else
        return null;
    defer allocator.free(output);

    const status = child.wait(std.Options.debug_io) catch return null;
    waited = true;
    if (!termExitedZero(status)) return null;

    // Parse CSV output: Node,FreePhysicalMemory,TotalVisibleMemorySize
    // Values are in KB
    var lines = std.mem.splitScalar(u8, output, '\n');
    _ = lines.next(); // Skip header line
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (trimmed.len == 0) continue;

        var parts = std.mem.splitScalar(u8, trimmed, ',');
        _ = parts.next(); // Skip Node
        const free_str = parts.next() orelse continue;
        const total_str = parts.next() orelse continue;

        const free_kb = std.fmt.parseInt(u64, std.mem.trim(u8, free_str, &std.ascii.whitespace), 10) catch continue;
        const total_kb = std.fmt.parseInt(u64, std.mem.trim(u8, total_str, &std.ascii.whitespace), 10) catch continue;

        if (total_kb == 0) continue;

        const total_bytes = total_kb *| 1024;
        const free_bytes = free_kb *| 1024;
        const used_bytes = total_bytes -| free_bytes;
        const percentage = @as(u8, @intCast(@min((@as(u128, used_bytes) * 100) / total_bytes, 100)));

        return types.MemoryInfo{
            .used_bytes = used_bytes,
            .total_bytes = total_bytes,
            .percentage = percentage,
        };
    }

    return null;
}

/// Get memory usage
fn getMemoryUsage(allocator: std.mem.Allocator) !?types.MemoryInfo {
    switch (builtin.os.tag) {
        .macos => {
            var child = std.process.spawn(std.Options.debug_io, .{
                .argv = &[_][]const u8{"/usr/bin/vm_stat"},
                .stdout = .pipe,
                .stderr = .ignore,
            }) catch return null;
            var waited = false;
            defer if (!waited) {
                _ = child.wait(std.Options.debug_io) catch {};
            };

            const output = if (child.stdout) |stdout_pipe|
                readPipeBounded(allocator, stdout_pipe, 8192) catch return null
            else
                return null;
            defer allocator.free(output);

            const status = child.wait(std.Options.debug_io) catch return null;
            waited = true;
            if (!termExitedZero(status)) return null;

            // Parse vm_stat header dynamically for page size (16384 on Apple Silicon, 4096 on Intel)
            var page_size: u64 = 4096;
            var free_pages: u64 = 0;
            var active_pages: u64 = 0;
            var inactive_pages: u64 = 0;
            var wired_pages: u64 = 0;

            var lines = std.mem.splitScalar(u8, output, '\n');
            while (lines.next()) |line| {
                if (std.mem.indexOf(u8, line, "page size of ")) |ps_pos| {
                    const after = line[ps_pos + "page size of ".len ..];
                    const end = std.mem.indexOfAny(u8, after, " \t") orelse after.len;
                    if (std.fmt.parseInt(u64, after[0..end], 10)) |parsed_ps| {
                        if (parsed_ps > 0) page_size = parsed_ps;
                    } else |_| {}
                } else if (std.mem.indexOf(u8, line, "Pages free:")) |_| {
                    if (std.mem.lastIndexOfScalar(u8, line, ' ')) |space_pos| {
                        const num_str = std.mem.trim(u8, line[space_pos + 1 ..], " .\t\r\n");
                        free_pages = std.fmt.parseInt(u64, num_str, 10) catch continue;
                    }
                } else if (std.mem.indexOf(u8, line, "Pages active:")) |_| {
                    if (std.mem.lastIndexOfScalar(u8, line, ' ')) |space_pos| {
                        const num_str = std.mem.trim(u8, line[space_pos + 1 ..], " .\t\r\n");
                        active_pages = std.fmt.parseInt(u64, num_str, 10) catch continue;
                    }
                } else if (std.mem.indexOf(u8, line, "Pages inactive:")) |_| {
                    if (std.mem.lastIndexOfScalar(u8, line, ' ')) |space_pos| {
                        const num_str = std.mem.trim(u8, line[space_pos + 1 ..], " .\t\r\n");
                        inactive_pages = std.fmt.parseInt(u64, num_str, 10) catch continue;
                    }
                } else if (std.mem.indexOf(u8, line, "Pages wired down:")) |_| {
                    if (std.mem.lastIndexOfScalar(u8, line, ' ')) |space_pos| {
                        const num_str = std.mem.trim(u8, line[space_pos + 1 ..], " .\t\r\n");
                        wired_pages = std.fmt.parseInt(u64, num_str, 10) catch continue;
                    }
                }
            }

            const total_pages = free_pages +| active_pages +| inactive_pages +| wired_pages;
            if (total_pages == 0) return null;

            const used_bytes = (active_pages +| inactive_pages +| wired_pages) *| page_size;
            const total_bytes = total_pages *| page_size;
            const percentage = @as(u8, @intCast(@min((@as(u128, used_bytes) * 100) / total_bytes, 100)));

            return types.MemoryInfo{
                .used_bytes = used_bytes,
                .total_bytes = total_bytes,
                .percentage = percentage,
            };
        },
        .linux => {
            const file = std.Io.Dir.openFileAbsolute(std.Options.debug_io, "/proc/meminfo", .{}) catch return null;
            defer file.close(std.Options.debug_io);

            // Read file manually
            var content_buf = std.ArrayList(u8).empty;
            defer content_buf.deinit(allocator);
            var read_buf: [4096]u8 = undefined;
            while (true) {
                const n = posix.read(file.handle, &read_buf) catch break;
                if (n == 0) break;
                content_buf.appendSlice(allocator, read_buf[0..n]) catch break;
                if (content_buf.items.len >= 8192) break;
            }
            const content = content_buf.items;

            var mem_total: u64 = 0;
            var mem_available: u64 = 0;

            var lines = std.mem.splitScalar(u8, content, '\n');
            while (lines.next()) |line| {
                if (std.mem.startsWith(u8, line, "MemTotal:")) {
                    var parts = std.mem.tokenizeAny(u8, line, " \t");
                    _ = parts.next(); // Skip "MemTotal:"
                    if (parts.next()) |val| {
                        mem_total = std.fmt.parseInt(u64, val, 10) catch continue;
                        mem_total *= 1024; // Convert KB to bytes
                    }
                } else if (std.mem.startsWith(u8, line, "MemAvailable:")) {
                    var parts = std.mem.tokenizeAny(u8, line, " \t");
                    _ = parts.next(); // Skip "MemAvailable:"
                    if (parts.next()) |val| {
                        mem_available = std.fmt.parseInt(u64, val, 10) catch continue;
                        mem_available *= 1024; // Convert KB to bytes
                    }
                }
            }

            if (mem_total == 0) return null;

            const used_bytes = mem_total -| mem_available;
            const percentage = @as(u8, @intCast(@min((@as(u128, used_bytes) * 100) / mem_total, 100)));

            return types.MemoryInfo{
                .used_bytes = used_bytes,
                .total_bytes = mem_total,
                .percentage = percentage,
            };
        },
        .windows => return getWindowsMemoryUsage(allocator),
        else => return null,
    }
}

/// Detect memory module
pub fn detectMemory(allocator: std.mem.Allocator, _: []const u8) !?ModuleInfo {
    const memory = try getMemoryUsage(allocator) orelse return null;

    var info = ModuleInfo.init("memory");

    // Format as GB or MB
    const used_gb = memory.used_bytes / (1024 * 1024 * 1024);
    const total_gb = memory.total_bytes / (1024 * 1024 * 1024);

    if (total_gb > 0) {
        info.version = try std.fmt.allocPrint(allocator, "{d}/{d}GB", .{ used_gb, total_gb });
    } else {
        const used_mb = memory.used_bytes / (1024 * 1024);
        const total_mb = memory.total_bytes / (1024 * 1024);
        info.version = try std.fmt.allocPrint(allocator, "{d}/{d}MB", .{ used_mb, total_mb });
    }

    info.icon = "🧠";
    info.color = if (memory.percentage > 90) "#ff0000" else if (memory.percentage > 70) "#ffaa00" else "#00ff00";

    return info;
}

/// Detect OS module
pub fn detectOS(allocator: std.mem.Allocator, _: []const u8) !?ModuleInfo {
    var info = ModuleInfo.init("os");

    const os_name = switch (builtin.os.tag) {
        .macos => "macOS",
        .linux => "Linux",
        .windows => "Windows",
        .freebsd => "FreeBSD",
        .openbsd => "OpenBSD",
        .netbsd => "NetBSD",
        else => "Unknown",
    };

    info.version = try allocator.dupe(u8, os_name);

    info.icon = switch (builtin.os.tag) {
        .macos => "",
        .linux => "🐧",
        .windows => "🪟",
        .freebsd, .openbsd, .netbsd => "😈",
        else => "💻",
    };

    return info;
}

/// Detect time module (real wall-clock local time, not monotonic system uptime)
pub fn detectTime(allocator: std.mem.Allocator, _: []const u8) !?ModuleInfo {
    var info = ModuleInfo.init("time");

    var hours: u32 = 0;
    var minutes: u32 = 0;
    var seconds: u32 = 0;

    if (comptime builtin.os.tag == .windows) {
        const timestamp = std.Io.Clock.real.now(std.Options.debug_io).toSeconds();
        const seconds_in_day = @mod(timestamp, 86400);
        hours = @intCast(@divFloor(seconds_in_day, 3600));
        minutes = @intCast(@divFloor(@mod(seconds_in_day, 3600), 60));
        seconds = @intCast(@mod(seconds_in_day, 60));
    } else {
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(.REALTIME, &ts) != 0) return null;
        const Tm = extern struct {
            tm_sec: c_int,
            tm_min: c_int,
            tm_hour: c_int,
            tm_mday: c_int,
            tm_mon: c_int,
            tm_year: c_int,
            tm_wday: c_int,
            tm_yday: c_int,
            tm_isdst: c_int,
            tm_gmtoff: c_long,
            tm_zone: ?[*:0]const u8,
        };
        const c_localtime_r = struct {
            extern "c" fn localtime_r(timer: *const std.c.time_t, result: *Tm) ?*Tm;
        }.localtime_r;
        var t: std.c.time_t = @intCast(ts.sec);
        var tm: Tm = undefined;
        if (c_localtime_r(&t, &tm) != null) {
            hours = @intCast(@max(0, tm.tm_hour));
            minutes = @intCast(@max(0, tm.tm_min));
            seconds = @intCast(@max(0, tm.tm_sec));
        } else {
            const seconds_in_day = @mod(ts.sec, 86400);
            hours = @intCast(@divFloor(seconds_in_day, 3600));
            minutes = @intCast(@divFloor(@mod(seconds_in_day, 3600), 60));
            seconds = @intCast(@mod(seconds_in_day, 60));
        }
    }

    info.version = try std.fmt.allocPrint(allocator, "{d:0>2}:{d:0>2}:{d:0>2}", .{ hours, minutes, seconds });
    info.icon = "🕐";

    return info;
}

/// Detect Nix shell
pub fn detectNixShell(allocator: std.mem.Allocator, _: []const u8) !?ModuleInfo {
    // Check for IN_NIX_SHELL environment variable
    const in_nix_shell = getEnvOwned(allocator, "IN_NIX_SHELL") orelse return null;
    defer allocator.free(in_nix_shell);

    var info = ModuleInfo.init("nix");

    if (std.mem.eql(u8, in_nix_shell, "pure")) {
        info.version = try allocator.dupe(u8, "pure");
    } else if (std.mem.eql(u8, in_nix_shell, "impure")) {
        info.version = try allocator.dupe(u8, "impure");
    } else {
        info.version = try allocator.dupe(u8, "nix-shell");
    }

    info.icon = "❄️";
    info.color = "#5277c3";

    return info;
}

/// Detect Docker context
pub fn detectDocker(allocator: std.mem.Allocator, _: []const u8) !?ModuleInfo {
    // Check for DOCKER_CONTEXT or use docker context show
    if (getEnvOwned(allocator, "DOCKER_CONTEXT")) |context| {
        var info = ModuleInfo.init("docker");
        info.version = context;
        info.icon = "🐳";
        info.color = "#2496ed";
        return info;
    } else {
        var child = std.process.spawn(std.Options.debug_io, .{
            .argv = &[_][]const u8{ "docker", "context", "show" },
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return null;
        var waited = false;
        defer if (!waited) {
            _ = child.wait(std.Options.debug_io) catch {};
        };

        const output = if (child.stdout) |stdout_pipe|
            readPipeBounded(allocator, stdout_pipe, 1024) catch return null
        else
            return null;
        defer allocator.free(output);

        const status = child.wait(std.Options.debug_io) catch return null;
        waited = true;
        if (!termExitedZero(status)) return null;

        const context = std.mem.trim(u8, output, &std.ascii.whitespace);
        if (context.len == 0 or std.mem.eql(u8, context, "default")) return null;

        var info = ModuleInfo.init("docker");
        info.version = try allocator.dupe(u8, context);
        info.icon = "🐳";
        info.color = "#2496ed";
        return info;
    }
}

/// Detect Kubernetes context
pub fn detectKubernetes(allocator: std.mem.Allocator, _: []const u8) !?ModuleInfo {
    var child = std.process.spawn(std.Options.debug_io, .{
        .argv = &[_][]const u8{ "kubectl", "config", "current-context" },
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;
    var waited = false;
    defer if (!waited) {
        _ = child.wait(std.Options.debug_io) catch {};
    };

    const output = if (child.stdout) |stdout_pipe|
        readPipeBounded(allocator, stdout_pipe, 1024) catch return null
    else
        return null;
    defer allocator.free(output);

    const status = child.wait(std.Options.debug_io) catch return null;
    waited = true;
    if (!termExitedZero(status)) return null;

    const context = std.mem.trim(u8, output, &std.ascii.whitespace);
    if (context.len == 0) return null;

    var info = ModuleInfo.init("kubernetes");
    info.version = try allocator.dupe(u8, context);
    info.icon = "☸️";
    info.color = "#326ce5";

    return info;
}
