const std = @import("std");
const terminal_mode = @import("mode.zig");
const posix = std.posix;
const builtin = @import("builtin");

/// Windows console mode flags and APIs
pub const windows = if (builtin.os.tag == .windows) struct {
    pub const ENABLE_VIRTUAL_TERMINAL_INPUT: u32 = 0x0200;
    pub const ENABLE_VIRTUAL_TERMINAL_PROCESSING: u32 = 0x0004;
    pub const ENABLE_PROCESSED_OUTPUT: u32 = 0x0001;
    pub const ENABLE_WRAP_AT_EOL_OUTPUT: u32 = 0x0002;
    pub const ENABLE_LINE_INPUT: u32 = 0x0002;
    pub const ENABLE_ECHO_INPUT: u32 = 0x0004;
    pub const ENABLE_PROCESSED_INPUT: u32 = 0x0001;

    // Windows API functions not in std.os.windows.kernel32
    pub extern "kernel32" fn GetNumberOfConsoleInputEvents(
        hConsoleInput: std.os.windows.HANDLE,
        lpcNumberOfEvents: *u32,
    ) callconv(.winapi) std.os.windows.BOOL;
} else struct {};

/// Async-signal-safe saved terminal state so signals/crashes can restore raw
/// mode and disable bracketed paste without allocating or taking locks.
var saved_termios_active: std.atomic.Value(bool) = .init(false);
var saved_bracketed_paste: std.atomic.Value(bool) = .init(false);
var saved_termios: if (builtin.os.tag == .windows) u32 else std.posix.termios = undefined;

/// Record whether bracketed paste mode (`ESC[?2004h`) is currently active so
/// emergency restoration knows to emit `ESC[?2004l`.
pub fn setBracketedPasteActive(active: bool) void {
    saved_bracketed_paste.store(active, .release);
}

/// Async-signal-safe terminal restoration for fatal signals, `SIGTERM`, and
/// `SIGHUP`: disables bracketed paste and restores saved `termios`.
pub fn restoreEmergencyTerminalState() void {
    if (comptime builtin.os.tag == .windows) return;
    if (saved_bracketed_paste.swap(false, .acq_rel)) {
        _ = std.c.write(posix.STDOUT_FILENO, "\x1b[?2004l", 8);
    }
    if (saved_termios_active.swap(false, .acq_rel)) {
        terminal_mode.set(posix.STDIN_FILENO, .NOW, saved_termios) catch {};
    }
}

/// Terminal mode management and raw input handling
pub const Terminal = struct {
    original_termios: if (builtin.os.tag == .windows) ?u32 else ?std.posix.termios = null,
    original_output_mode: if (builtin.os.tag == .windows) ?u32 else void = if (builtin.os.tag == .windows) null else {},
    is_raw: bool = false,
    /// Scripted input read instead of stdin, so tests can drive the line
    /// editor key by key (including pastes) without a terminal.
    script: ?[]const u8 = null,
    script_pos: usize = 0,

    /// In a `script`, a pause: no input is waiting at this point.
    pub const script_idle: u8 = 0xFF;

    /// Enable raw terminal mode (disable canonical mode, echo, etc.)
    pub fn enableRawMode(self: *Terminal) !void {
        if (self.script != null) {
            self.is_raw = true;
            return;
        }
        if (builtin.os.tag == .windows) {
            return self.enableRawModeWindows();
        }

        if (self.is_raw) return; // Already in raw mode

        // Get current terminal settings
        const stdin_fd = posix.STDIN_FILENO;
        const original = try terminal_mode.get(stdin_fd);
        self.original_termios = original;
        saved_termios = original;
        saved_termios_active.store(true, .release);

        var raw = original;

        // Disable canonical mode (line buffering)
        raw.lflag.ICANON = false;
        // Disable echo
        raw.lflag.ECHO = false;
        // Disable signal generation (Ctrl+C, Ctrl+Z)
        raw.lflag.ISIG = false;
        // Disable extended input processing
        raw.lflag.IEXTEN = false;

        // Disable input processing (Ctrl+S, Ctrl+Q)
        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        raw.iflag.BRKINT = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;

        // Disable output processing for raw mode
        raw.oflag.OPOST = false;

        // Set character size to 8 bits
        raw.cflag.CSIZE = .CS8;

        // Minimum number of characters for non-canonical read
        raw.cc[@backingInt(std.posix.V.MIN)] = 0;
        // Timeout in deciseconds for non-canonical read
        raw.cc[@backingInt(std.posix.V.TIME)] = 1;

        // Apply the settings. TCSANOW, not TCSAFLUSH: flushing discarded input
        // that was already queued - the rest of a multi-line paste from a
        // terminal without bracketed paste, or keys typed ahead while the last
        // command ran - so it never reached the editor.
        terminal_mode.set(stdin_fd, .NOW, raw) catch |err| {
            saved_termios_active.store(false, .release);
            return err;
        };
        self.is_raw = true;
    }

    /// Enable raw mode on Windows
    fn enableRawModeWindows(self: *Terminal) !void {
        if (builtin.os.tag != .windows) unreachable;

        if (self.is_raw) return;

        const stdin_handle = @import("windows_compat").GetStdHandle(@import("windows_compat").STD_INPUT_HANDLE) orelse return error.GetStdHandleFailed;
        const stdout_handle = @import("windows_compat").GetStdHandle(@import("windows_compat").STD_OUTPUT_HANDLE) orelse return error.GetStdHandleFailed;

        // Get current console modes
        var input_mode: u32 = undefined;
        if (@import("windows_compat").GetConsoleMode(stdin_handle, &input_mode) == 0) {
            return error.GetConsoleModeFailed;
        }
        self.original_termios = input_mode;

        var output_mode: u32 = undefined;
        if (@import("windows_compat").GetConsoleMode(stdout_handle, &output_mode) == 0) {
            return error.GetConsoleModeFailed;
        }
        self.original_output_mode = output_mode;

        // Disable line input and echo for raw mode
        var new_input_mode = input_mode;
        new_input_mode &= ~(@as(u32, windows.ENABLE_LINE_INPUT));
        new_input_mode &= ~(@as(u32, windows.ENABLE_ECHO_INPUT));
        new_input_mode &= ~(@as(u32, windows.ENABLE_PROCESSED_INPUT));
        new_input_mode |= windows.ENABLE_VIRTUAL_TERMINAL_INPUT;

        if (@import("windows_compat").SetConsoleMode(stdin_handle, new_input_mode) == 0) {
            return error.SetConsoleModeFailed;
        }

        // Enable virtual terminal processing for ANSI escape codes
        var new_output_mode = output_mode;
        new_output_mode |= windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING;
        new_output_mode |= windows.ENABLE_PROCESSED_OUTPUT;
        new_output_mode |= windows.ENABLE_WRAP_AT_EOL_OUTPUT;

        if (@import("windows_compat").SetConsoleMode(stdout_handle, new_output_mode) == 0) {
            return error.SetConsoleModeFailed;
        }

        self.is_raw = true;
    }

    /// Disable raw terminal mode (restore original settings)
    pub fn disableRawMode(self: *Terminal) !void {
        if (self.script != null) {
            self.is_raw = false;
            return;
        }
        if (!self.is_raw) return; // Already in normal mode
        if (self.original_termios == null) return;

        if (builtin.os.tag == .windows) {
            const stdin_handle = @import("windows_compat").GetStdHandle(@import("windows_compat").STD_INPUT_HANDLE) orelse return error.GetStdHandleFailed;
            const stdout_handle = @import("windows_compat").GetStdHandle(@import("windows_compat").STD_OUTPUT_HANDLE) orelse return error.GetStdHandleFailed;

            _ = @import("windows_compat").SetConsoleMode(stdin_handle, self.original_termios.?);
            if (self.original_output_mode) |output_mode| {
                _ = @import("windows_compat").SetConsoleMode(stdout_handle, output_mode);
            }
            self.is_raw = false;
            return;
        }

        const stdin_fd = posix.STDIN_FILENO;
        // TCSANOW keeps queued input for the next prompt (see enableRawMode).
        saved_termios_active.store(false, .release);
        try terminal_mode.set(stdin_fd, .NOW, self.original_termios.?);
        self.is_raw = false;
    }

    /// Read a single byte from stdin (non-blocking in raw mode)
    /// Returns null if no data available
    pub fn readByte(self: *Terminal) !?u8 {
        if (!self.is_raw) return error.NotInRawMode;

        if (self.script) |script| {
            if (self.script_pos >= script.len) return error.EndOfStream;
            self.script_pos += 1;
            const byte = script[self.script_pos - 1];
            // 0xFF never occurs in UTF-8 text: in a script it stands for a
            // moment with no input waiting (the user paused).
            return if (byte == script_idle) null else byte;
        }

        if (builtin.os.tag == .windows) {
            const stdin_handle = @import("windows_compat").GetStdHandle(@import("windows_compat").STD_INPUT_HANDLE) orelse return error.GetStdHandleFailed;

            // Check if input available
            var num_events: u32 = undefined;
            if (!windows.GetNumberOfConsoleInputEvents(stdin_handle, &num_events).toBool()) {
                return error.GetInputEventsFailed;
            }

            if (num_events == 0) return null;

            // Read one character
            var buf: [1]u8 = undefined;
            var bytes_read: u32 = undefined;
            if (@import("windows_compat").ReadFile(stdin_handle, &buf, 1, &bytes_read, null) == 0) {
                return error.ReadFailed;
            }

            if (bytes_read == 0) return null;
            return buf[0];
        }

        // Use poll() before read() so a 100ms timeout is clearly distinguished
        // from true EOF / PTY hangup (with VMIN=0, VTIME=1, bare read() returns
        // 0 in both cases, causing orphaned shells to spin forever on hangup).
        var fds = [_]posix.pollfd{.{
            .fd = posix.STDIN_FILENO,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        const ready = posix.poll(&fds, 100) catch |err| {
            if (err == error.Interrupted) return null;
            return err;
        };
        if (ready == 0) return null; // 100ms timeout, no input yet

        if ((fds[0].revents & (posix.POLL.ERR | posix.POLL.NVAL)) != 0) {
            return error.EndOfStream;
        }
        if ((fds[0].revents & posix.POLL.IN) != 0) {
            var buf: [1]u8 = undefined;
            const bytes_read = posix.read(posix.STDIN_FILENO, &buf) catch |err| {
                if (err == error.WouldBlock or err == error.Interrupted) return null;
                return err;
            };
            if (bytes_read == 0) return error.EndOfStream;
            return buf[0];
        }
        if ((fds[0].revents & posix.POLL.HUP) != 0) {
            return error.EndOfStream;
        }
        return null;
    }

    /// Whether another byte of input is already waiting to be read. Bytes
    /// arriving faster than anyone types are a paste or typed-ahead keys.
    pub fn hasPendingInput(self: *Terminal) bool {
        if (self.script) |script| return self.script_pos < script.len and script[self.script_pos] != script_idle;
        if (comptime builtin.os.tag == .windows) return false;
        var fds = [_]posix.pollfd{.{ .fd = posix.STDIN_FILENO, .events = posix.POLL.IN, .revents = 0 }};
        const n = posix.poll(&fds, 0) catch return false;
        return n > 0 and (fds[0].revents & posix.POLL.IN) != 0;
    }
};
