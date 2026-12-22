//! `pantry-env` builtin — inspect and control Den's native Pantry integration
//! without shadowing the external `pantry` CLI binary.
//!
//! Usage:
//!   pantry-env [status]          Show integration status and active project
//!   pantry-env on | enable       Enable Pantry auto-management for this session
//!   pantry-env off | disable     Deactivate and disable Pantry for this session
//!   pantry-env activate [dir]    Explicitly activate a project (--no-install skips install)
//!   pantry-env deactivate        Deactivate the currently active project
//!   pantry-env reload            Re-evaluate and reload the current project

const std = @import("std");
const IO = @import("../utils/io.zig").IO;
const types = @import("../types/mod.zig");

const Shell = @import("../shell.zig").Shell;

pub fn builtinPantryEnv(self: *Shell, cmd: *types.ParsedCommand) !void {
    if (cmd.args.len == 0 or std.mem.eql(u8, cmd.args[0], "status")) {
        try printStatus(self);
        self.last_exit_code = 0;
        return;
    }

    const sub = cmd.args[0];

    if (std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "help")) {
        try printUsage();
        self.last_exit_code = 0;
        return;
    }

    if (std.mem.eql(u8, sub, "on") or std.mem.eql(u8, sub, "enable")) {
        self.pantry.enableSession(self);
        self.last_exit_code = 0;
        return;
    }

    if (std.mem.eql(u8, sub, "off") or std.mem.eql(u8, sub, "disable")) {
        self.pantry.disableSession(self);
        self.last_exit_code = 0;
        return;
    }

    if (std.mem.eql(u8, sub, "deactivate")) {
        self.pantry.deactivate(self);
        self.last_exit_code = 0;
        return;
    }

    if (std.mem.eql(u8, sub, "reload")) {
        _ = self.pantry.reload(self);
        self.last_exit_code = 0;
        return;
    }

    if (std.mem.eql(u8, sub, "activate")) {
        var dir_opt: ?[]const u8 = null;
        var allow_install = true;
        for (cmd.args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "--no-install")) {
                allow_install = false;
            } else if (std.mem.eql(u8, arg, "--install")) {
                allow_install = true;
            } else if (arg.len > 0 and arg[0] != '-') {
                dir_opt = arg;
            } else {
                try IO.eprint("den: pantry-env activate: unknown option: {s}\n", .{arg});
                self.last_exit_code = 2;
                return;
            }
        }
        const ok = self.pantry.activateDir(self, dir_opt, allow_install);
        self.last_exit_code = if (ok) 0 else 1;
        return;
    }

    try IO.eprint("den: pantry-env: unknown subcommand '{s}'\n", .{sub});
    try printUsage();
    self.last_exit_code = 2;
}

fn printStatus(self: *Shell) !void {
    const pm = &self.pantry;
    const mode_str = switch (pm.mode) {
        .optout => "optout",
        .optin => "optin",
    };

    try IO.print("Pantry integration: {s}\n", .{if (pm.enabled) "enabled" else "disabled"});
    try IO.print("  auto_activate: {s}\n", .{if (pm.auto_activate) "true" else "false"});
    try IO.print("  auto_install:  {s}\n", .{if (pm.auto_install) "true" else "false"});
    try IO.print("  mode:          {s}\n", .{mode_str});

    const bin = pm.findPantryBinary(self);
    defer if (bin) |b| self.allocator.free(b);
    try IO.print("  binary:        {s}\n", .{bin orelse "(not found)"});

    if (pm.active_project) |proj| {
        try IO.print("  project:       {s}\n", .{proj});
        if (pm.active_env_dir) |env_dir| {
            try IO.print("  env:           {s}\n", .{env_dir});
        }
        if (pm.active_dep_file) |dep_file| {
            try IO.print("  manifest:      {s}\n", .{dep_file});
        }
        if (pm.added_path_entries.items.len > 0) {
            try IO.print("  path entries:  {d}\n", .{pm.added_path_entries.items.len});
        }
        if (pm.added_lib_var) |lib_var| {
            try IO.print("  {s}: {d} dir(s)\n", .{ lib_var, pm.added_lib_entries.items.len });
        }
        if (pm.active_deps.items.len > 0) {
            try IO.print("  dependencies:  ", .{});
            for (pm.active_deps.items, 0..) |dep, i| {
                if (i > 0) try IO.print(", ", .{});
                try IO.print("{s}", .{dep});
            }
            try IO.print("\n", .{});
        }
    } else {
        try IO.print("  project:       (none active)\n", .{});
    }
}

fn printUsage() !void {
    try IO.print(
        \\Usage: pantry-env [subcommand]
        \\
        \\Manage Den's optional Pantry integration for the current shell session.
        \\
        \\Subcommands:
        \\  status                       Show integration status and active project (default)
        \\  on | enable                  Enable Pantry integration and sync current directory
        \\  off | disable                Deactivate current project and disable Pantry
        \\  activate [dir] [--no-install] Activate a Pantry project explicitly
        \\  deactivate                   Deactivate the currently active Pantry project
        \\  reload                       Force re-evaluation of the current project
        \\
    , .{});
}
