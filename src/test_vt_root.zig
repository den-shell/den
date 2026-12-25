//! src-rooted aggregator for the `libghostty-vt` virtual-terminal test suite.
//! Rooting here keeps module paths under `src/` so imports into
//! `src/utils/terminal/line_editor.zig` and `src/prompt/renderer.zig` share a
//! single module graph cleanly.

test {
    _ = @import("vt/test_vt_editor.zig");
    _ = @import("daemon/protocol.zig");
}
