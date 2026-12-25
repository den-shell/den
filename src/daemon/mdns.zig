//! Native Bonjour / mDNS service advertisement (`_den._tcp`) for zero-config
//! LAN discovery by Craft iOS / macOS clients.
//!
//! On macOS, calls `DNSServiceRegister` directly from `libSystem` (zero
//! subprocesses, zero extra link libraries). On other OSes, degrades cleanly
//! to a no-op stub.

const std = @import("std");
const builtin = @import("builtin");

pub const MdnsAdvertiser = struct {
    ref: ?*anyopaque = null,

    const DNSServiceRef = ?*anyopaque;
    extern "c" fn DNSServiceRegister(
        sdRef: *DNSServiceRef,
        flags: u32,
        interfaceIndex: u32,
        name: ?[*:0]const u8,
        regtype: [*:0]const u8,
        domain: ?[*:0]const u8,
        host: ?[*:0]const u8,
        port: u16,
        txtLen: u16,
        txtRecord: ?[*]const u8,
        callBack: ?*const anyopaque,
        context: ?*anyopaque,
    ) i32;
    extern "c" fn DNSServiceRefDeallocate(sdRef: *anyopaque) void;

    /// Advertise `_den._tcp` on `port` with compact TXT metadata (`version=den-vt-1.1`).
    pub fn start(alloc: std.mem.Allocator, service_name: ?[]const u8, port: u16) MdnsAdvertiser {
        if (comptime builtin.os.tag != .macos) return .{};
        if (port == 0) return .{};

        const name_z: ?[:0]u8 = if (service_name) |n|
            (if (n.len > 0) alloc.dupeSentinel(u8, n, 0) catch null else null)
        else
            null;
        defer if (name_z) |nz| alloc.free(nz);

        // DNS TXT format: length-prefixed `key=value` entries.
        const txt_entry = "version=den-vt-1.1";
        var txt_buf: [1 + txt_entry.len]u8 = undefined;
        txt_buf[0] = @intCast(txt_entry.len);
        @memcpy(txt_buf[1..], txt_entry);

        var sd_ref: DNSServiceRef = null;
        const net_port = std.mem.nativeToBig(u16, port);
        const rc = DNSServiceRegister(
            &sd_ref,
            0,
            0,
            if (name_z) |nz| nz.ptr else null,
            "_den._tcp",
            null,
            null,
            net_port,
            @intCast(txt_buf.len),
            &txt_buf,
            null,
            null,
        );
        if (rc != 0 or sd_ref == null) return .{};
        return .{ .ref = sd_ref };
    }

    pub fn isActive(self: *const MdnsAdvertiser) bool {
        return self.ref != null;
    }

    pub fn stop(self: *MdnsAdvertiser) void {
        if (comptime builtin.os.tag != .macos) return;
        if (self.ref) |r| {
            DNSServiceRefDeallocate(r);
            self.ref = null;
        }
    }
};
