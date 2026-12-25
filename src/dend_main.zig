//! Root entry point for `dend` (rooted under `src/` so `daemon/` and `vt/`
//! share a single Zig module path cleanly).

const daemon_main = @import("daemon/main.zig");

pub fn main(init: @import("std").process.Init) !void {
    return daemon_main.main(init);
}
