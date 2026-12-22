//! Native, optional Pantry integration for Den.
//!
//! When enabled (`pantry.enabled: true` in `den.jsonc`, `--pantry`, `DEN_PANTRY=1`,
//! or `pantry-env on`), Den automatically discovers Pantry-managed projects on
//! startup and directory changes, activates their isolated `PATH`, dynamic-linker
//! library paths (`DYLD_LIBRARY_PATH` / `LD_LIBRARY_PATH`), and project `env`
//! variables, and optionally auto-installs missing dependencies (and starts
//! configured Pantry services) via the `pantry` CLI.
//!
//! Design properties:
//! - **Optional & zero-cost when off**: when disabled, every hook exits on a
//!   single boolean check with zero allocations and zero syscalls.
//! - **Zero forks outside projects**: dependency-file discovery and
//!   `autoActivate` gating run natively in Zig; `cd` into `/tmp` or `~` never
//!   spawns a subprocess.
//! - **Surgical PATH / env edits**: only entries prepended by Pantry are
//!   removed on deactivation, preserving mid-session user `PATH` edits and
//!   restoring overwritten environment variables to their prior values.
//! - **Routing discipline**: non-Pantry projects (plain `package.json`,
//!   `Cargo.toml`, `go.mod`, etc.) are never auto-installed; only projects
//!   confirmed by `pantry shell:route` run `pantry install`.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types/mod.zig");
const IO = @import("../utils/io.zig").IO;
const spawn = @import("../utils/spawn.zig");
const executor_mod = @import("../executor/mod.zig");

const Shell = @import("../shell.zig").Shell;
const PantryConfig = types.PantryConfig;

const path_sep: u8 = if (builtin.os.tag == .windows) ';' else ':';
const max_walk_depth: usize = 16;
const max_report_cache_entries: usize = 8;

/// Dependency file names in Pantry's exact priority order (`deps/detector.zig`).
pub const dep_file_names = [_][]const u8{
    "pantry.json",
    "pantry.jsonc",
    "pantry.yaml",
    "pantry.yml",
    "deps.yaml",
    "deps.yml",
    "dependencies.yaml",
    "dependencies.yml",
    "pkgx.yaml",
    "pkgx.yml",
    "config/deps.ts",
    ".config/deps.ts",
    "pantry.config.ts",
    ".config/pantry.ts",
    "pantry.config.js",
    "package.json",
    "package.jsonc",
    "zig.json",
    "Cargo.toml",
    "pyproject.toml",
    "requirements.txt",
    "Gemfile",
    "go.mod",
    "deno.json",
    "composer.json",
};

/// Top-level keys that make `pantry.json` / `pantry.jsonc` a dependency manifest
/// rather than a settings-only file (matching Pantry's `detector.zig`).
const pantry_manifest_dep_keys = [_][]const u8{
    "dependencies",
    "devDependencies",
    "peerDependencies",
    "system",
    "composer",
    "workspaces",
    "env",
    "services",
};

pub const DiscoveredProject = struct {
    project_root: []u8,
    dep_file: []u8,

    pub fn deinit(self: *DiscoveredProject, allocator: std.mem.Allocator) void {
        allocator.free(self.project_root);
        allocator.free(self.dep_file);
    }
};

pub const SavedEnvVar = struct {
    key: []u8,
    previous: ?[]u8,

    pub fn deinit(self: *SavedEnvVar, allocator: std.mem.Allocator) void {
        allocator.free(self.key);
        if (self.previous) |prev| allocator.free(prev);
    }
};

const FileStamp = struct {
    mtime: i128 = 0,
    size: u64 = 0,
    exists: bool = false,
};

const JsonEnvVar = struct {
    key: []const u8 = "",
    value: []const u8 = "",
};

const JsonEnvReport = struct {
    ok: bool = true,
    root: []const u8 = "",
    env: []const u8 = "",
    path: []const []const u8 = &.{},
    library_path_variable: []const u8 = "",
    library_path: []const []const u8 = &.{},
    dependencies: []const []const u8 = &.{},
    env_vars: []const JsonEnvVar = &.{},
    @"error": ?[]const u8 = null,
};

/// In-memory owned copy of a successful `pantry env --json` report for zero-fork
/// hot switching between recently visited projects.
const CachedReport = struct {
    project_root: []u8,
    dep_file: []u8,
    dep_stamp: FileStamp,
    lock_stamp: FileStamp,
    bin_dir_mtime: i128,
    env: []u8,
    path: [][]const u8,
    library_path_variable: []u8,
    library_path: [][]const u8,
    dependencies: [][]const u8,
    env_vars: []JsonEnvVar,
    last_used_seq: u64,

    fn dupeStringSlice(allocator: std.mem.Allocator, src: []const []const u8) ![][]const u8 {
        var out = try allocator.alloc([]const u8, src.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |s| allocator.free(@constCast(s));
            allocator.free(out);
        }
        for (src, 0..) |s, i| {
            out[i] = try allocator.dupe(u8, s);
            filled = i + 1;
        }
        return out;
    }

    fn freeStringSlice(allocator: std.mem.Allocator, items: [][]const u8) void {
        for (items) |s| allocator.free(@constCast(s));
        allocator.free(items);
    }

    fn fromReport(
        allocator: std.mem.Allocator,
        project_root: []const u8,
        dep_file: []const u8,
        dep_stamp: FileStamp,
        lock_stamp: FileStamp,
        bin_dir_mtime: i128,
        rep: JsonEnvReport,
        seq: u64,
    ) !CachedReport {
        const root_copy = try allocator.dupe(u8, project_root);
        errdefer allocator.free(root_copy);
        const dep_copy = try allocator.dupe(u8, dep_file);
        errdefer allocator.free(dep_copy);
        const env_copy = try allocator.dupe(u8, rep.env);
        errdefer allocator.free(env_copy);
        const path_copy = try dupeStringSlice(allocator, rep.path);
        errdefer freeStringSlice(allocator, path_copy);
        const lib_var_copy = try allocator.dupe(u8, rep.library_path_variable);
        errdefer allocator.free(lib_var_copy);
        const lib_path_copy = try dupeStringSlice(allocator, rep.library_path);
        errdefer freeStringSlice(allocator, lib_path_copy);
        const deps_copy = try dupeStringSlice(allocator, rep.dependencies);
        errdefer freeStringSlice(allocator, deps_copy);

        var env_vars_copy = try allocator.alloc(JsonEnvVar, rep.env_vars.len);
        var ev_filled: usize = 0;
        errdefer {
            for (env_vars_copy[0..ev_filled]) |ev| {
                allocator.free(@constCast(ev.key));
                allocator.free(@constCast(ev.value));
            }
            allocator.free(env_vars_copy);
        }
        for (rep.env_vars, 0..) |ev, i| {
            const k = try allocator.dupe(u8, ev.key);
            errdefer allocator.free(k);
            const v = try allocator.dupe(u8, ev.value);
            env_vars_copy[i] = .{ .key = k, .value = v };
            ev_filled = i + 1;
        }

        return .{
            .project_root = root_copy,
            .dep_file = dep_copy,
            .dep_stamp = dep_stamp,
            .lock_stamp = lock_stamp,
            .bin_dir_mtime = bin_dir_mtime,
            .env = env_copy,
            .path = path_copy,
            .library_path_variable = lib_var_copy,
            .library_path = lib_path_copy,
            .dependencies = deps_copy,
            .env_vars = env_vars_copy,
            .last_used_seq = seq,
        };
    }

    fn deinit(self: *CachedReport, allocator: std.mem.Allocator) void {
        allocator.free(self.project_root);
        allocator.free(self.dep_file);
        allocator.free(self.env);
        freeStringSlice(allocator, self.path);
        allocator.free(self.library_path_variable);
        freeStringSlice(allocator, self.library_path);
        freeStringSlice(allocator, self.dependencies);
        for (self.env_vars) |ev| {
            allocator.free(@constCast(ev.key));
            allocator.free(@constCast(ev.value));
        }
        allocator.free(self.env_vars);
    }

    fn toReport(self: *const CachedReport) JsonEnvReport {
        return .{
            .ok = true,
            .root = self.project_root,
            .env = self.env,
            .path = self.path,
            .library_path_variable = self.library_path_variable,
            .library_path = self.library_path,
            .dependencies = self.dependencies,
            .env_vars = self.env_vars,
            .@"error" = null,
        };
    }
};

pub const PantryManager = struct {
    allocator: std.mem.Allocator,
    enabled: bool = false,
    auto_install: bool = true,
    auto_activate: bool = true,
    mode: PantryConfig.AutoActivateMode = .optout,
    global_bin: bool = true,
    quiet: bool = false,
    configured_binary: ?[]const u8 = null,

    // Active project state
    active_project: ?[]u8 = null,
    active_env_dir: ?[]u8 = null,
    active_dep_file: ?[]u8 = null,
    active_dep_mtime: i128 = 0,
    active_dep_size: u64 = 0,
    active_lock_mtime: i128 = 0,
    active_bin_dir_mtime: i128 = 0,
    active_deps: std.ArrayList([]u8) = .empty,

    // Exact PATH / library-path / env-var mutations we applied (for surgical teardown)
    added_path_entries: std.ArrayList([]u8) = .empty,
    added_lib_var: ?[]u8 = null,
    added_lib_entries: std.ArrayList([]u8) = .empty,
    saved_env_vars: std.ArrayList(SavedEnvVar) = .empty,

    // In-memory LRU report cache (zero-fork hot project switching)
    report_cache: std.ArrayList(CachedReport) = .empty,
    report_cache_seq: u64 = 0,

    // Caching & safety guards
    last_checked_cwd: ?[]u8 = null,
    last_checked_cwd_mtime: i128 = 0,
    failed_install_key: ?[]u8 = null,
    global_bin_prepended: bool = false,
    missing_binary_warned: bool = false,
    in_sync: bool = false,

    pub fn init(allocator: std.mem.Allocator, cfg: PantryConfig, cli_override: ?bool, env: *const std.StringHashMap([]const u8)) PantryManager {
        var enabled = cfg.enabled;

        // Environment variable override (`DEN_PANTRY=1|true|0|false`)
        if (env.get("DEN_PANTRY")) |val| {
            if (parseBoolEnv(val)) |parsed| {
                enabled = parsed;
            }
        }

        // CLI flag (`--pantry` / `--no-pantry`) takes highest precedence
        if (cli_override) |forced| {
            enabled = forced;
        }

        return .{
            .allocator = allocator,
            .enabled = enabled,
            .auto_install = cfg.auto_install,
            .auto_activate = cfg.auto_activate,
            .mode = cfg.mode,
            .global_bin = cfg.global_bin,
            .quiet = cfg.quiet,
            .configured_binary = cfg.binary,
        };
    }

    pub fn deinit(self: *PantryManager) void {
        self.clearActiveMetadata();
        self.active_deps.deinit(self.allocator);
        self.added_path_entries.deinit(self.allocator);
        self.added_lib_entries.deinit(self.allocator);
        self.saved_env_vars.deinit(self.allocator);
        self.clearReportCache();
        self.report_cache.deinit(self.allocator);
        if (self.last_checked_cwd) |p| {
            self.allocator.free(p);
            self.last_checked_cwd = null;
        }
        if (self.failed_install_key) |k| {
            self.allocator.free(k);
            self.failed_install_key = null;
        }
    }

    /// Update configuration values after a config hot-reload.
    pub fn applyConfig(self: *PantryManager, shell: *Shell, cfg: PantryConfig) void {
        const was_enabled = self.enabled;
        self.auto_install = cfg.auto_install;
        self.auto_activate = cfg.auto_activate;
        self.mode = cfg.mode;
        self.global_bin = cfg.global_bin;
        self.quiet = cfg.quiet;
        self.configured_binary = cfg.binary;

        // Re-evaluate enabled unless DEN_PANTRY overrides it
        var next_enabled = cfg.enabled;
        if (shell.environment.get("DEN_PANTRY")) |val| {
            if (parseBoolEnv(val)) |parsed| next_enabled = parsed;
        }
        self.enabled = next_enabled;

        if (was_enabled and !self.enabled) {
            self.deactivate(shell);
        } else if (!was_enabled and self.enabled) {
            self.onStartup(shell);
        }
    }

    /// Run once at shell startup (after startup scripts so user PATH / PANTRY_* are set).
    pub fn onStartup(self: *PantryManager, shell: *Shell) void {
        if (!self.enabled) return;
        if (self.global_bin) {
            self.ensureGlobalBinOnPath(shell);
        }
        if (self.auto_activate) {
            self.syncDirectory(shell, false, true);
        }
    }

    /// Called whenever the shell's working directory changes (`cd`, `pushd`, `popd`,
    /// `bookmark`, or prompt-time `dir_hooks` catch-all).
    pub fn onDirectoryChange(self: *PantryManager, shell: *Shell) void {
        if (!self.enabled or !self.auto_activate or self.in_sync) return;
        self.syncDirectory(shell, false, true);
    }

    /// Lightweight interactive pre-prompt freshness check (`precmd`).
    /// Detects in-place manifest/lock/bin edits (e.g. `pantry add` or editing `deps.yaml`)
    /// or newly initialized manifests (`pantry init`) without leaving the directory.
    /// Zero forks and 1-3 `stat` calls when nothing changed; zero work when disabled.
    pub fn onBeforePrompt(self: *PantryManager, shell: *Shell) void {
        if (!self.enabled or !self.auto_activate or self.in_sync) return;

        if (self.active_project != null) {
            if (self.isActiveStateStillFresh()) return;
            self.clearLastCheckedCwd();
            self.syncDirectory(shell, false, true);
            return;
        }

        // Not currently in an active project: check if CWD's directory mtime changed
        // (e.g. user ran `pantry init` or created `deps.yaml` here).
        var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = std.process.currentPath(std.Options.debug_io, &cwd_buf) catch return;
        const cwd = cwd_buf[0..len];
        const dir_mtime = statDirPath(cwd).mtime;

        if (self.last_checked_cwd) |last| {
            if (std.mem.eql(u8, last, cwd) and dir_mtime == self.last_checked_cwd_mtime) {
                return;
            }
        }
        self.clearLastCheckedCwd();
        self.syncDirectory(shell, false, true);
    }

    /// Enable Pantry integration in the live session and immediately sync CWD.
    pub fn enableSession(self: *PantryManager, shell: *Shell) void {
        self.enabled = true;
        if (self.global_bin) {
            self.ensureGlobalBinOnPath(shell);
        }
        self.clearFailedInstallMemo();
        self.clearLastCheckedCwd();
        self.syncDirectory(shell, false, true);
    }

    /// Disable Pantry integration in the live session and cleanly deactivate any project.
    pub fn disableSession(self: *PantryManager, shell: *Shell) void {
        self.deactivate(shell);
        self.enabled = false;
        self.clearLastCheckedCwd();
    }

    /// Explicitly activate a directory (bypassing `autoActivate: false` / `optin` gates).
    pub fn activateDir(self: *PantryManager, shell: *Shell, dir_opt: ?[]const u8, allow_install: bool) bool {
        if (self.global_bin) {
            self.ensureGlobalBinOnPath(shell);
        }
        self.clearFailedInstallMemo();
        self.clearLastCheckedCwd();
        return self.syncTargetDirectory(shell, dir_opt, true, allow_install);
    }

    /// Force a full re-evaluation of the current working directory.
    pub fn reload(self: *PantryManager, shell: *Shell) bool {
        self.deactivate(shell);
        self.clearReportCache();
        self.clearFailedInstallMemo();
        self.clearLastCheckedCwd();
        if (self.global_bin) {
            self.ensureGlobalBinOnPath(shell);
        }
        return self.syncTargetDirectory(shell, null, true, true);
    }

    /// Deactivate the currently active Pantry project environment, surgically
    /// removing only entries added by Pantry and restoring overwritten env vars.
    pub fn deactivate(self: *PantryManager, shell: *Shell) void {
        const had_active = self.active_project != null or
            self.added_path_entries.items.len > 0 or
            self.added_lib_entries.items.len > 0 or
            self.saved_env_vars.items.len > 0;
        if (!had_active) return;

        // 1. Remove only the PATH entries Pantry added
        if (self.added_path_entries.items.len > 0) {
            self.removeEntriesFromEnvList(shell, "PATH", self.added_path_entries.items);
        }

        // 2. Remove only the dynamic-linker library path entries Pantry added
        if (self.added_lib_var) |lib_var| {
            if (self.added_lib_entries.items.len > 0) {
                self.removeEntriesFromEnvList(shell, lib_var, self.added_lib_entries.items);
            }
        }

        // 3. Restore or unset project env vars
        for (self.saved_env_vars.items) |saved| {
            if (saved.previous) |prev| {
                setShellEnv(shell, saved.key, prev);
            } else {
                unsetShellEnv(shell, saved.key);
            }
        }

        // 4. Unset Pantry tracking env vars
        unsetShellEnv(shell, "PANTRY_CURRENT_PROJECT");
        unsetShellEnv(shell, "PANTRY_ENV_DIR");
        unsetShellEnv(shell, "PANTRY_ENV_BIN_PATH");
        unsetShellEnv(shell, "PANTRY_BIN_PATH");
        unsetShellEnv(shell, "PANTRY_DEP_FILE");

        // 5. Clear cached command resolution so stale binaries aren't invoked
        clearShellCommandCache(shell);

        self.clearActiveMetadata();
    }

    /// Resolve the `pantry` executable path (config override -> PANTRY_BIN -> PATH -> global bin).
    /// Caller owns the returned slice.
    pub fn findPantryBinary(self: *const PantryManager, shell: *Shell) ?[]u8 {
        if (self.configured_binary) |bin| {
            if (bin.len > 0 and isExecutableFile(bin)) {
                return self.allocator.dupe(u8, bin) catch null;
            }
        }

        if (shell.environment.get("PANTRY_BIN")) |env_bin| {
            if (env_bin.len > 0 and isExecutableFile(env_bin)) {
                return self.allocator.dupe(u8, env_bin) catch null;
            }
        }

        const exe_name = if (comptime builtin.os.tag == .windows) "pantry.exe" else "pantry";

        if (shell.environment.get("PATH")) |path_env| {
            var it = std.mem.splitScalar(u8, path_env, path_sep);
            while (it.next()) |dir| {
                if (dir.len == 0) continue;
                const cand = std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ dir, exe_name }) catch continue;
                if (isExecutableFile(cand)) return cand;
                self.allocator.free(cand);
            }
        }

        if (getHomeDir(shell)) |home| {
            if (home.len > 0) {
                const global_cand = std.fmt.allocPrint(self.allocator, "{s}/.local/share/pantry/global/bin/{s}", .{ home, exe_name }) catch null;
                if (global_cand) |cand| {
                    if (isExecutableFile(cand)) return cand;
                    self.allocator.free(cand);
                }
            }
        }

        return null;
    }

    // =========================================================================
    // Core Synchronization
    // =========================================================================

    fn syncDirectory(self: *PantryManager, shell: *Shell, explicit: bool, allow_install: bool) void {
        _ = self.syncTargetDirectory(shell, null, explicit, allow_install);
    }

    fn syncTargetDirectory(self: *PantryManager, shell: *Shell, target_dir_opt: ?[]const u8, explicit: bool, allow_install: bool) bool {
        if (self.in_sync) return false;
        self.in_sync = true;
        defer self.in_sync = false;

        var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd: []const u8 = if (target_dir_opt) |dir|
            dir
        else blk: {
            const len = std.process.currentPath(std.Options.debug_io, &cwd_buf) catch return false;
            break :blk cwd_buf[0..len];
        };

        // Fast path 1: identical directory as last check and state is still fresh
        if (!explicit) {
            if (self.last_checked_cwd) |last| {
                if (std.mem.eql(u8, last, cwd)) {
                    if (self.active_project == null) return false;
                    if (self.isActiveStateStillFresh()) return true;
                }
            }
        }

        // Fast path 2: still inside the currently active project and manifest unchanged
        if (!explicit) {
            if (self.active_project) |proj| {
                if (isInsideProject(cwd, proj) and self.isActiveStateStillFresh()) {
                    self.setLastCheckedCwd(cwd);
                    return true;
                }
            }
        }

        self.setLastCheckedCwd(cwd);

        // Native dependency file discovery (zero forks!)
        var discovered = discoverProject(self.allocator, cwd) orelse {
            self.deactivate(shell);
            return false;
        };
        defer discovered.deinit(self.allocator);

        const dep_stamp = statFilePath(discovered.dep_file);
        const lock_stamp = statProjectLock(self.allocator, discovered.project_root);
        const bin_dir_mtime = statProjectBinDir(self.allocator, discovered.project_root).mtime;

        // If this is the exact same project + unchanged manifest as already active, keep it.
        if (!explicit) {
            if (self.active_project) |proj| {
                if (std.mem.eql(u8, proj, discovered.project_root) and self.isActiveStateStillFresh()) {
                    return true;
                }
            }
        }

        // Opt-out / opt-in gate (native zero-fork check; bypassed only by explicit activation)
        const effective_mode = self.effectiveMode(shell);
        if (!explicit and !depFileAutoActivates(self.allocator, discovered.dep_file, effective_mode)) {
            self.deactivate(shell);
            return false;
        }

        // Fast path 3: in-memory LRU report cache hit (zero forks on hot A <-> B switching!)
        if (!explicit) {
            if (self.lookupCachedReport(discovered.project_root, discovered.dep_file, dep_stamp, lock_stamp, bin_dir_mtime)) |cached| {
                const cached_rep = cached.toReport();
                self.applyReport(shell, cached_rep, cached.project_root, cached.dep_file, dep_stamp, lock_stamp, bin_dir_mtime);
                return true;
            }
        }

        // Locate pantry binary
        const pantry_bin = self.findPantryBinary(shell) orelse {
            if (!self.missing_binary_warned and !self.isQuiet(shell)) {
                IO.eprint("den: pantry: 'pantry' binary not found in PATH; install Pantry or set pantry.binary in den.jsonc\n", .{}) catch {};
                self.missing_binary_warned = true;
            }
            self.deactivate(shell);
            return false;
        };
        defer self.allocator.free(pantry_bin);

        // Query Pantry's structured JSON environment report (fast-path, no install yet)
        var report_json = self.queryEnvJson(pantry_bin, discovered.project_root);
        var parsed_report = if (report_json) |raw|
            std.json.parseFromSlice(JsonEnvReport, self.allocator, raw, .{ .ignore_unknown_fields = true }) catch null
        else
            null;
        defer {
            if (parsed_report) |*p| p.deinit();
            if (report_json) |raw| self.allocator.free(raw);
        }

        const effective_auto_install = allow_install and self.isAutoInstallEnabled(shell);

        const needs_install: bool = blk: {
            if (parsed_report == null) break :blk true;
            const rep = parsed_report.?.value;
            if (!rep.ok) break :blk true;
            if (rep.dependencies.len > 0 and !hasAnyExistingProjectDir(rep.root, rep.env, rep.path)) break :blk true;
            if (projectHasAutoStartServices(self.allocator, discovered.dep_file) and !projectPantryDirExists(self.allocator, discovered.project_root)) {
                break :blk true;
            }
            break :blk false;
        };

        if (needs_install and effective_auto_install) {
            const memo_key = std.fmt.allocPrint(
                self.allocator,
                "{s}|{d}|{d}|{d}",
                .{ discovered.dep_file, dep_stamp.mtime, dep_stamp.size, lock_stamp.mtime },
            ) catch null;
            defer if (memo_key) |k| self.allocator.free(k);

            const already_memoized = if (!explicit and memo_key != null and self.failed_install_key != null)
                std.mem.eql(u8, memo_key.?, self.failed_install_key.?)
            else
                false;

            if (!already_memoized) {
                // Respect Pantry's routing rule (#204): only auto-install Pantry-managed projects
                if (self.checkPantryRoute(pantry_bin, discovered.project_root)) {
                    const proj_name = std.fs.path.basename(discovered.project_root);
                    if (!self.isQuiet(shell)) {
                        IO.eprint("\x1b[36m\xe2\x9a\xa1 pantry\x1b[0m installing dependencies for \x1b[1m{s}\x1b[0m\n", .{proj_name}) catch {};
                    }
                    const install_code = self.runPantryInstall(pantry_bin, discovered.project_root);
                    if (install_code == 0) {
                        self.clearFailedInstallMemo();
                        // Re-query JSON report after successful install
                        if (parsed_report) |*p| {
                            p.deinit();
                            parsed_report = null;
                        }
                        if (report_json) |raw| {
                            self.allocator.free(raw);
                            report_json = null;
                        }
                        report_json = self.queryEnvJson(pantry_bin, discovered.project_root);
                        parsed_report = if (report_json) |raw|
                            std.json.parseFromSlice(JsonEnvReport, self.allocator, raw, .{ .ignore_unknown_fields = true }) catch null
                        else
                            null;
                    } else {
                        if (memo_key) |k| self.setFailedInstallMemo(k);
                        if (!self.isQuiet(shell)) {
                            IO.eprint("\x1b[31mpantry:\x1b[0m setup of {s} failed (exit {d}) — re-run `pantry install` to retry\n", .{ proj_name, install_code }) catch {};
                        }
                    }
                } else {
                    // Non-Pantry project (e.g. plain package.json / Cargo.toml): remember so we don't ask again
                    if (memo_key) |k| self.setFailedInstallMemo(k);
                }
            }
        }

        const rep = if (parsed_report) |p| p.value else {
            self.deactivate(shell);
            return false;
        };

        const effective_root = if (rep.root.len > 0) rep.root else discovered.project_root;
        const has_activatable = hasAnyExistingProjectDir(effective_root, rep.env, rep.path) or
            rep.library_path.len > 0 or
            (rep.ok and rep.env_vars.len > 0);

        if (!has_activatable) {
            self.deactivate(shell);
            return false;
        }

        // Re-stat manifest in case `pantry install` updated `pantry.lock` or `pantry/.bin`
        const final_dep_stamp = statFilePath(discovered.dep_file);
        const final_lock_stamp = statProjectLock(self.allocator, effective_root);
        const final_bin_mtime = statProjectBinDir(self.allocator, effective_root).mtime;

        if (rep.ok) {
            self.storeCachedReport(effective_root, discovered.dep_file, final_dep_stamp, final_lock_stamp, final_bin_mtime, rep);
        }

        self.applyReport(shell, rep, effective_root, discovered.dep_file, final_dep_stamp, final_lock_stamp, final_bin_mtime);
        return true;
    }

    fn applyReport(
        self: *PantryManager,
        shell: *Shell,
        rep: JsonEnvReport,
        project_root: []const u8,
        dep_file: []const u8,
        dep_stamp: FileStamp,
        lock_stamp: FileStamp,
        bin_dir_mtime: i128,
    ) void {
        // Deactivate previous project first so old paths/vars never leak into the new project
        self.deactivate(shell);

        // Determine canonical global bin dir so we never treat it as a project-owned
        // entry to strip on deactivation (which would remove `pantry` itself from PATH).
        const global_bin_dir = self.globalBinDirPath(shell);
        defer if (global_bin_dir) |g| self.allocator.free(g);

        // 1. Collect project-scoped existing PATH directories (in exact precedence order)
        var project_paths: std.ArrayList([]u8) = .empty;
        errdefer {
            for (project_paths.items) |p| self.allocator.free(p);
            project_paths.deinit(self.allocator);
        }

        for (rep.path) |dir| {
            if (dir.len == 0) continue;
            if (!pathIsDirectory(dir)) continue;
            if (global_bin_dir) |g| {
                if (std.mem.eql(u8, dir, g)) continue;
            }
            if (containsSlice(project_paths.items, dir)) continue;
            const duped = self.allocator.dupe(u8, dir) catch continue;
            project_paths.append(self.allocator, duped) catch {
                self.allocator.free(duped);
                continue;
            };
        }

        // Prepend project paths to PATH (highest precedence first)
        if (project_paths.items.len > 0) {
            self.prependEntriesToEnvList(shell, "PATH", project_paths.items);
            self.added_path_entries = project_paths;
            project_paths = .empty;
        } else {
            project_paths.deinit(self.allocator);
        }

        // 2. Prepend dynamic-linker library directories (DYLD_LIBRARY_PATH / LD_LIBRARY_PATH)
        if (rep.library_path_variable.len > 0 and rep.library_path.len > 0) {
            var lib_paths: std.ArrayList([]u8) = .empty;
            for (rep.library_path) |dir| {
                if (dir.len == 0) continue;
                if (!pathIsDirectory(dir)) continue;
                if (containsSlice(lib_paths.items, dir)) continue;
                const duped = self.allocator.dupe(u8, dir) catch continue;
                lib_paths.append(self.allocator, duped) catch {
                    self.allocator.free(duped);
                    continue;
                };
            }
            if (lib_paths.items.len > 0) {
                self.prependEntriesToEnvList(shell, rep.library_path_variable, lib_paths.items);
                self.added_lib_var = self.allocator.dupe(u8, rep.library_path_variable) catch null;
                self.added_lib_entries = lib_paths;
            } else {
                lib_paths.deinit(self.allocator);
            }
        }

        // 3. Apply project-declared env_vars, saving prior values for clean restoration
        for (rep.env_vars) |ev| {
            if (!isValidEnvName(ev.key)) continue;
            // Never let a project's `env:` clobber Den's internal PATH/HOME/PANTRY tracking
            if (std.mem.eql(u8, ev.key, "PATH") or std.mem.eql(u8, ev.key, "HOME")) continue;

            const key_owned = self.allocator.dupe(u8, ev.key) catch continue;
            const prev_owned: ?[]u8 = if (shell.environment.get(ev.key)) |prev|
                self.allocator.dupe(u8, prev) catch null
            else
                null;
            self.saved_env_vars.append(self.allocator, .{
                .key = key_owned,
                .previous = prev_owned,
            }) catch {
                self.allocator.free(key_owned);
                if (prev_owned) |p| self.allocator.free(p);
                continue;
            };
            setShellEnv(shell, ev.key, ev.value);
        }

        // 4. Export standard Pantry environment tracking variables
        setShellEnv(shell, "PANTRY_CURRENT_PROJECT", project_root);
        if (rep.env.len > 0) {
            setShellEnv(shell, "PANTRY_ENV_DIR", rep.env);
            const env_bin = std.fmt.allocPrint(self.allocator, "{s}/bin", .{rep.env}) catch null;
            if (env_bin) |eb| {
                defer self.allocator.free(eb);
                if (pathIsDirectory(eb)) {
                    setShellEnv(shell, "PANTRY_ENV_BIN_PATH", eb);
                }
            }
        }
        const local_bin = std.fmt.allocPrint(self.allocator, "{s}/pantry/.bin", .{project_root}) catch null;
        if (local_bin) |lb| {
            defer self.allocator.free(lb);
            if (pathIsDirectory(lb)) {
                setShellEnv(shell, "PANTRY_BIN_PATH", lb);
            }
        }
        setShellEnv(shell, "PANTRY_DEP_FILE", dep_file);

        // 5. Record active metadata
        self.active_project = self.allocator.dupe(u8, project_root) catch null;
        self.active_env_dir = if (rep.env.len > 0) (self.allocator.dupe(u8, rep.env) catch null) else null;
        self.active_dep_file = self.allocator.dupe(u8, dep_file) catch null;
        self.active_dep_mtime = dep_stamp.mtime;
        self.active_dep_size = dep_stamp.size;
        self.active_lock_mtime = lock_stamp.mtime;
        self.active_bin_dir_mtime = bin_dir_mtime;

        for (rep.dependencies) |dep| {
            const duped = self.allocator.dupe(u8, dep) catch continue;
            self.active_deps.append(self.allocator, duped) catch {
                self.allocator.free(duped);
                continue;
            };
        }

        // 6. Flush command path cache so newly activated binaries win immediately
        clearShellCommandCache(shell);

        // 7. Print concise activation notice to stderr (never stdout)
        if (!self.isQuiet(shell)) {
            const proj_name = std.fs.path.basename(project_root);
            IO.eprint("\x1b[36m\xe2\x9a\xa1 pantry\x1b[0m env activated \xe2\x86\x92 \x1b[1m{s}\x1b[0m\n", .{proj_name}) catch {};
            if (self.active_deps.items.len > 0) {
                var summary = std.ArrayList(u8).empty;
                defer summary.deinit(self.allocator);
                summary.appendSlice(self.allocator, "\x1b[2m  ") catch {};
                for (self.active_deps.items, 0..) |d, i| {
                    if (i > 0) summary.appendSlice(self.allocator, " \xc2\xb7 ") catch {};
                    summary.appendSlice(self.allocator, d) catch {};
                }
                summary.appendSlice(self.allocator, "\x1b[0m\n") catch {};
                IO.eprint("{s}", .{summary.items}) catch {};
            }
        }
    }

    // =========================================================================
    // Subprocess Bridge to Pantry CLI
    // =========================================================================

    fn queryEnvJson(self: *PantryManager, pantry_bin: []const u8, project_root: []const u8) ?[]u8 {
        const res = spawn.captureOutput(self.allocator, .{
            .argv = &.{ pantry_bin, "env", "--json", "--no-install", "--dir", project_root },
            .stderr_ignore = true,
        }) catch return null;
        if (res.stdout.len == 0) {
            res.deinit(self.allocator);
            return null;
        }
        return @constCast(res.stdout);
    }

    fn checkPantryRoute(self: *PantryManager, pantry_bin: []const u8, project_root: []const u8) bool {
        const code = spawn.spawnAndWait(self.allocator, .{
            .argv = &.{ pantry_bin, "shell:route", project_root },
            .stdout_ignore = true,
            .stderr_ignore = true,
        }) catch return false;
        return code == 0;
    }

    fn runPantryInstall(self: *PantryManager, pantry_bin: []const u8, project_root: []const u8) i32 {
        // Stream live install progress to stderr so interactive users see progress
        // while stdout of `den --pantry -c '...'` stays uncorrupted (on POSIX & Windows).
        return spawn.spawnAndWait(self.allocator, .{
            .argv = &.{ pantry_bin, "install" },
            .cwd = project_root,
            .stdout_to_stderr = true,
        }) catch 1;
    }

    // =========================================================================
    // In-memory LRU Report Cache
    // =========================================================================

    fn lookupCachedReport(
        self: *PantryManager,
        project_root: []const u8,
        dep_file: []const u8,
        dep_stamp: FileStamp,
        lock_stamp: FileStamp,
        bin_dir_mtime: i128,
    ) ?*CachedReport {
        for (self.report_cache.items) |*entry| {
            if (!std.mem.eql(u8, entry.project_root, project_root)) continue;
            if (!std.mem.eql(u8, entry.dep_file, dep_file)) continue;
            if (entry.dep_stamp.exists != dep_stamp.exists or
                entry.dep_stamp.mtime != dep_stamp.mtime or
                entry.dep_stamp.size != dep_stamp.size) continue;
            if (entry.lock_stamp.exists != lock_stamp.exists or
                entry.lock_stamp.mtime != lock_stamp.mtime) continue;
            if (entry.bin_dir_mtime != bin_dir_mtime) continue;

            // Verify all cached project-local dirs still exist on disk
            var all_exist = true;
            for (entry.path) |dir| {
                if (dir.len > 0 and isInsideProject(dir, project_root) and !pathIsDirectory(dir)) {
                    all_exist = false;
                    break;
                }
            }
            if (!all_exist) continue;

            self.report_cache_seq += 1;
            entry.last_used_seq = self.report_cache_seq;
            return entry;
        }
        return null;
    }

    fn storeCachedReport(
        self: *PantryManager,
        project_root: []const u8,
        dep_file: []const u8,
        dep_stamp: FileStamp,
        lock_stamp: FileStamp,
        bin_dir_mtime: i128,
        rep: JsonEnvReport,
    ) void {
        self.report_cache_seq += 1;
        const fresh = CachedReport.fromReport(
            self.allocator,
            project_root,
            dep_file,
            dep_stamp,
            lock_stamp,
            bin_dir_mtime,
            rep,
            self.report_cache_seq,
        ) catch return;

        // Replace existing entry for the same project_root if present
        for (self.report_cache.items) |*entry| {
            if (std.mem.eql(u8, entry.project_root, project_root)) {
                entry.deinit(self.allocator);
                entry.* = fresh;
                return;
            }
        }

        // Evict least-recently-used entry if at capacity
        if (self.report_cache.items.len >= max_report_cache_entries) {
            var oldest_idx: usize = 0;
            var oldest_seq = self.report_cache.items[0].last_used_seq;
            for (self.report_cache.items[1..], 1..) |entry, i| {
                if (entry.last_used_seq < oldest_seq) {
                    oldest_seq = entry.last_used_seq;
                    oldest_idx = i;
                }
            }
            self.report_cache.items[oldest_idx].deinit(self.allocator);
            self.report_cache.items[oldest_idx] = fresh;
            return;
        }

        self.report_cache.append(self.allocator, fresh) catch {
            var tmp = fresh;
            tmp.deinit(self.allocator);
        };
    }

    fn clearReportCache(self: *PantryManager) void {
        for (self.report_cache.items) |*entry| {
            entry.deinit(self.allocator);
        }
        self.report_cache.clearRetainingCapacity();
    }

    // =========================================================================
    // Helpers
    // =========================================================================

    fn ensureGlobalBinOnPath(self: *PantryManager, shell: *Shell) void {
        const global_bin = self.globalBinDirPath(shell) orelse return;
        defer self.allocator.free(global_bin);
        if (!pathIsDirectory(global_bin)) return;

        // Only prepend if not already present in PATH (preserves user PATH ordering)
        if (shell.environment.get("PATH")) |cur_path| {
            if (pathListContains(cur_path, global_bin)) {
                self.global_bin_prepended = true;
                return;
            }
        }
        const entries = [_][]const u8{global_bin};
        self.prependEntriesToEnvList(shell, "PATH", &entries);
        self.global_bin_prepended = true;
    }

    fn globalBinDirPath(self: *const PantryManager, shell: *Shell) ?[]u8 {
        const home = getHomeDir(shell) orelse return null;
        if (home.len == 0) return null;
        return std.fmt.allocPrint(self.allocator, "{s}/.local/share/pantry/global/bin", .{home}) catch null;
    }

    fn isActiveStateStillFresh(self: *const PantryManager) bool {
        const proj = self.active_project orelse return false;
        const dep_file = self.active_dep_file orelse return false;

        const dep_stamp = statFilePath(dep_file);
        if (!dep_stamp.exists) return false;
        if (dep_stamp.mtime != self.active_dep_mtime or dep_stamp.size != self.active_dep_size) return false;

        const lock_stamp = statProjectLock(self.allocator, proj);
        if (lock_stamp.mtime != self.active_lock_mtime) return false;

        const bin_mtime = statProjectBinDir(self.allocator, proj).mtime;
        if (bin_mtime != self.active_bin_dir_mtime) return false;

        // Ensure all previously added bin dirs still exist (catches `rm -rf pantry`)
        for (self.added_path_entries.items) |dir| {
            if (!pathIsDirectory(dir)) return false;
        }
        return true;
    }

    fn isQuiet(self: *const PantryManager, shell: *Shell) bool {
        if (self.quiet) return true;
        if (shell.environment.get("PANTRY_QUIET")) |q| {
            if (std.mem.eql(u8, q, "1") or std.ascii.eqlIgnoreCase(q, "true")) return true;
        }
        return false;
    }

    fn isAutoInstallEnabled(self: *const PantryManager, shell: *Shell) bool {
        if (!self.auto_install) return false;
        if (shell.environment.get("PANTRY_NO_AUTO_INSTALL")) |v| {
            if (v.len > 0 and !std.mem.eql(u8, v, "0") and !std.ascii.eqlIgnoreCase(v, "false")) return false;
        }
        return true;
    }

    fn effectiveMode(self: *const PantryManager, shell: *Shell) PantryConfig.AutoActivateMode {
        if (shell.environment.get("PANTRY_AUTOCD")) |m| {
            if (std.mem.eql(u8, m, "optin")) return .optin;
            if (std.mem.eql(u8, m, "optout")) return .optout;
        }
        return self.mode;
    }

    fn clearActiveMetadata(self: *PantryManager) void {
        if (self.active_project) |p| {
            self.allocator.free(p);
            self.active_project = null;
        }
        if (self.active_env_dir) |p| {
            self.allocator.free(p);
            self.active_env_dir = null;
        }
        if (self.active_dep_file) |p| {
            self.allocator.free(p);
            self.active_dep_file = null;
        }
        self.active_dep_mtime = 0;
        self.active_dep_size = 0;
        self.active_lock_mtime = 0;
        self.active_bin_dir_mtime = 0;

        for (self.active_deps.items) |d| self.allocator.free(d);
        self.active_deps.clearRetainingCapacity();

        for (self.added_path_entries.items) |p| self.allocator.free(p);
        self.added_path_entries.clearRetainingCapacity();

        if (self.added_lib_var) |v| {
            self.allocator.free(v);
            self.added_lib_var = null;
        }
        for (self.added_lib_entries.items) |p| self.allocator.free(p);
        self.added_lib_entries.clearRetainingCapacity();

        for (self.saved_env_vars.items) |*s| s.deinit(self.allocator);
        self.saved_env_vars.clearRetainingCapacity();
    }

    fn setLastCheckedCwd(self: *PantryManager, cwd: []const u8) void {
        const owned = self.allocator.dupe(u8, cwd) catch return;
        if (self.last_checked_cwd) |old| self.allocator.free(old);
        self.last_checked_cwd = owned;
        self.last_checked_cwd_mtime = statDirPath(cwd).mtime;
    }

    fn clearLastCheckedCwd(self: *PantryManager) void {
        if (self.last_checked_cwd) |old| {
            self.allocator.free(old);
            self.last_checked_cwd = null;
        }
        self.last_checked_cwd_mtime = 0;
    }

    fn setFailedInstallMemo(self: *PantryManager, key: []const u8) void {
        const owned = self.allocator.dupe(u8, key) catch return;
        if (self.failed_install_key) |old| self.allocator.free(old);
        self.failed_install_key = owned;
    }

    fn clearFailedInstallMemo(self: *PantryManager) void {
        if (self.failed_install_key) |old| {
            self.allocator.free(old);
            self.failed_install_key = null;
        }
    }

    /// Prepend `entries` (in order, deduplicated) to a colon-separated env var (`PATH`, `DYLD_LIBRARY_PATH`, etc.).
    fn prependEntriesToEnvList(self: *PantryManager, shell: *Shell, var_name: []const u8, entries: []const []const u8) void {
        const existing = shell.environment.get(var_name) orelse "";
        const next_val = prependPathEntries(self.allocator, existing, entries) catch return;
        defer self.allocator.free(next_val);
        setShellEnv(shell, var_name, next_val);
    }

    /// Remove exact `entries` from a colon-separated env var, unsetting if empty (for non-PATH vars).
    fn removeEntriesFromEnvList(self: *PantryManager, shell: *Shell, var_name: []const u8, entries: []const []const u8) void {
        const existing = shell.environment.get(var_name) orelse return;
        const next_val = removePathEntries(self.allocator, existing, entries) catch return;
        defer self.allocator.free(next_val);
        if (next_val.len == 0 and !std.mem.eql(u8, var_name, "PATH")) {
            unsetShellEnv(shell, var_name);
        } else {
            setShellEnv(shell, var_name, next_val);
        }
    }
};

// =============================================================================
// Pure / Testable Utility Functions
// =============================================================================

pub fn parseBoolEnv(raw: []const u8) ?bool {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (std.mem.eql(u8, trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "yes") or
        std.ascii.eqlIgnoreCase(trimmed, "on"))
    {
        return true;
    }
    if (std.mem.eql(u8, trimmed, "0") or
        std.ascii.eqlIgnoreCase(trimmed, "false") or
        std.ascii.eqlIgnoreCase(trimmed, "no") or
        std.ascii.eqlIgnoreCase(trimmed, "off"))
    {
        return false;
    }
    return null;
}

/// True if `cwd` is `project_root` or a subdirectory beneath it.
/// Distinguishes `/srv/app` from `/srv/app2` and handles POSIX `/` and Windows `C:\`.
pub fn isInsideProject(cwd: []const u8, project_root: []const u8) bool {
    if (project_root.len == 0) return false;
    if (std.mem.eql(u8, cwd, project_root)) return true;
    if (std.mem.eql(u8, project_root, "/")) return cwd.len > 0 and cwd[0] == '/';
    if (project_root.len == 3 and project_root[1] == ':' and (project_root[2] == '\\' or project_root[2] == '/')) {
        return cwd.len >= 3 and
            std.ascii.toLower(cwd[0]) == std.ascii.toLower(project_root[0]) and
            cwd[1] == ':' and (cwd[2] == '\\' or cwd[2] == '/');
    }
    return cwd.len > project_root.len and
        std.mem.startsWith(u8, cwd, project_root) and
        (cwd[project_root.len] == '/' or cwd[project_root.len] == '\\');
}

/// Prepend `entries` to `existing` (a `:`-separated list), keeping `entries` first
/// in their given order and removing duplicates without disturbing other entries.
pub fn prependPathEntries(allocator: std.mem.Allocator, existing: []const u8, entries: []const []const u8) ![]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);

    for (entries) |e| {
        if (e.len == 0) continue;
        if (!containsConstSlice(parts.items, e)) {
            try parts.append(allocator, e);
        }
    }
    var it = std.mem.splitScalar(u8, existing, path_sep);
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        if (!containsConstSlice(parts.items, seg)) {
            try parts.append(allocator, seg);
        }
    }
    return try std.mem.join(allocator, &.{path_sep}, parts.items);
}

/// Remove every exact occurrence of any item in `to_remove` from `existing`.
pub fn removePathEntries(allocator: std.mem.Allocator, existing: []const u8, to_remove: []const []const u8) ![]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);

    var it = std.mem.splitScalar(u8, existing, path_sep);
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        if (containsConstSlice(to_remove, seg)) continue;
        try parts.append(allocator, seg);
    }
    return try std.mem.join(allocator, &.{path_sep}, parts.items);
}

pub fn pathListContains(list: []const u8, target: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, path_sep);
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, target)) return true;
    }
    return false;
}

/// Walk up from `start_dir` (bounded to `max_walk_depth`) to locate the nearest
/// Pantry / project dependency file and its owning project root.
pub fn discoverProject(allocator: std.mem.Allocator, start_dir: []const u8) ?DiscoveredProject {
    var current = allocator.dupe(u8, start_dir) catch return null;
    defer allocator.free(current);

    var depth: usize = 0;
    while (depth < max_walk_depth) : (depth += 1) {
        var settings_only_fallback: ?[]u8 = null;
        defer if (settings_only_fallback) |f| allocator.free(f);

        for (dep_file_names) |fname| {
            const candidate = std.fmt.allocPrint(allocator, "{s}/{s}", .{ current, fname }) catch continue;
            if (!isRegularFile(candidate)) {
                allocator.free(candidate);
                continue;
            }

            // Mirror Pantry's detector: a settings-only pantry.json(c) yields to a sibling deps file.
            if ((std.mem.eql(u8, fname, "pantry.json") or std.mem.eql(u8, fname, "pantry.jsonc")) and
                !pantryManifestHasDepsOrServices(allocator, candidate))
            {
                if (settings_only_fallback == null) {
                    settings_only_fallback = candidate;
                } else {
                    allocator.free(candidate);
                }
                continue;
            }

            const root_owned = allocator.dupe(u8, current) catch {
                allocator.free(candidate);
                return null;
            };
            return .{
                .project_root = root_owned,
                .dep_file = candidate,
            };
        }

        if (settings_only_fallback) |fallback| {
            settings_only_fallback = null;
            const root_owned = allocator.dupe(u8, current) catch {
                allocator.free(fallback);
                return null;
            };
            return .{
                .project_root = root_owned,
                .dep_file = fallback,
            };
        }

        const parent = std.fs.path.dirname(current) orelse break;
        if (std.mem.eql(u8, parent, current)) break;
        const next = allocator.dupe(u8, parent) catch break;
        allocator.free(current);
        current = next;
    }

    return null;
}

/// Evaluate `autoActivate: true|false` in a dependency file against the active mode.
/// Exact parity with Pantry's `ShellCommands.depFileAutoActivates`.
pub fn depFileAutoActivates(allocator: std.mem.Allocator, dep_file: []const u8, mode: PantryConfig.AutoActivateMode) bool {
    const optin = mode == .optin;
    const content = readFileUpTo(allocator, dep_file, 1024 * 1024) orelse return !optin;
    defer allocator.free(content);

    return contentAutoActivates(content, mode);
}

pub fn contentAutoActivates(content: []const u8, mode: PantryConfig.AutoActivateMode) bool {
    const optin = mode == .optin;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        var s = std.mem.trimStart(u8, raw, " \t");
        if (s.len > 0 and s[0] == '"') s = s[1..];
        if (!std.ascii.startsWithIgnoreCase(s, "autoactivate")) continue;
        s = s["autoactivate".len..];
        if (s.len > 0 and s[0] == '"') s = s[1..];
        s = std.mem.trimStart(u8, s, " \t");
        if (s.len == 0 or s[0] != ':') continue;
        s = std.mem.trimStart(u8, s[1..], " \t");
        if (s.len > 0 and s[0] == '"') s = s[1..];
        if (optin) {
            if (std.ascii.startsWithIgnoreCase(s, "true")) return true;
        } else {
            if (std.ascii.startsWithIgnoreCase(s, "false")) return false;
        }
    }
    return !optin;
}

fn pantryManifestHasDepsOrServices(allocator: std.mem.Allocator, path: []const u8) bool {
    const content = readFileUpTo(allocator, path, 1024 * 1024) orelse return true;
    defer allocator.free(content);
    for (pantry_manifest_dep_keys) |key| {
        const needle = std.fmt.allocPrint(allocator, "\"{s}\"", .{key}) catch continue;
        defer allocator.free(needle);
        if (std.mem.indexOf(u8, content, needle) != null) return true;
    }
    if (std.mem.indexOf(u8, content, "\"pantry\"") != null) return true;
    return false;
}

fn projectHasAutoStartServices(allocator: std.mem.Allocator, dep_file: []const u8) bool {
    const content = readFileUpTo(allocator, dep_file, 256 * 1024) orelse return false;
    defer allocator.free(content);
    return std.mem.indexOf(u8, content, "autoStart") != null;
}

fn projectPantryDirExists(allocator: std.mem.Allocator, project_root: []const u8) bool {
    const p = std.fmt.allocPrint(allocator, "{s}/pantry", .{project_root}) catch return false;
    defer allocator.free(p);
    return pathIsDirectory(p);
}

fn hasAnyExistingProjectDir(root: []const u8, env_dir: []const u8, path_entries: []const []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (root.len > 0) {
        if (std.fmt.bufPrint(&buf, "{s}/pantry/.bin", .{root})) |lb| {
            if (pathIsDirectory(lb)) return true;
        } else |_| {}
    }
    if (env_dir.len > 0) {
        if (std.fmt.bufPrint(&buf, "{s}/bin", .{env_dir})) |eb| {
            if (pathIsDirectory(eb)) return true;
        } else |_| {}
    }
    for (path_entries) |dir| {
        if (dir.len == 0) continue;
        // Count only project-local package dirs, not global fallback bin
        if (root.len > 0 and isInsideProject(dir, root) and pathIsDirectory(dir)) return true;
    }
    return false;
}

fn isValidEnvName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

fn containsSlice(haystack: []const []u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn containsConstSlice(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn setShellEnv(shell: *Shell, key: []const u8, value: []const u8) void {
    const gop = shell.environment.getOrPut(key) catch return;
    const val_copy = shell.allocator.dupe(u8, value) catch return;
    if (gop.found_existing) {
        shell.allocator.free(gop.value_ptr.*);
        gop.value_ptr.* = val_copy;
    } else {
        const key_copy = shell.allocator.dupe(u8, key) catch {
            shell.allocator.free(val_copy);
            _ = shell.environment.remove(key);
            return;
        };
        gop.key_ptr.* = key_copy;
        gop.value_ptr.* = val_copy;
    }

    // Mirror into process environ so child processes spawned via posix_spawnp/execvp see it
    if (comptime builtin.os.tag == .windows) {
        const kz = shell.allocator.dupeSentinel(u8, key, 0) catch return;
        defer shell.allocator.free(kz);
        const vz = shell.allocator.dupeSentinel(u8, value, 0) catch return;
        defer shell.allocator.free(vz);
        _ = @import("windows_compat").SetEnvironmentVariableA(kz.ptr, vz.ptr);
    } else {
        const kz = shell.allocator.dupeSentinel(u8, key, 0) catch return;
        defer shell.allocator.free(kz);
        const vz = shell.allocator.dupeSentinel(u8, value, 0) catch return;
        defer shell.allocator.free(vz);
        _ = executor_mod.libc_env.setenv(kz.ptr, vz.ptr, 1);
    }
}

fn unsetShellEnv(shell: *Shell, key: []const u8) void {
    if (shell.environment.fetchRemove(key)) |removed| {
        shell.allocator.free(removed.key);
        shell.allocator.free(removed.value);
    }
    if (comptime builtin.os.tag == .windows) {
        const kz = shell.allocator.dupeSentinel(u8, key, 0) catch return;
        defer shell.allocator.free(kz);
        _ = @import("windows_compat").SetEnvironmentVariableA(kz.ptr, null);
    } else {
        const kz = shell.allocator.dupeSentinel(u8, key, 0) catch return;
        defer shell.allocator.free(kz);
        _ = executor_mod.libc_env.unsetenv(kz.ptr);
    }
}

fn clearShellCommandCache(shell: *Shell) void {
    var it = shell.command_cache.iterator();
    while (it.next()) |entry| {
        shell.allocator.free(entry.key_ptr.*);
        shell.allocator.free(entry.value_ptr.*);
    }
    shell.command_cache.clearRetainingCapacity();
}

fn isRegularFile(path: []const u8) bool {
    const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, path, .{}) catch return false;
    defer file.close(std.Options.debug_io);
    const st = file.stat(std.Options.debug_io) catch return false;
    return st.kind == .file;
}

fn pathIsDirectory(path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(std.Options.debug_io, path, .{}) catch return false;
    dir.close(std.Options.debug_io);
    return true;
}

fn isExecutableFile(path: []const u8) bool {
    if (comptime builtin.os.tag == .windows) {
        return isRegularFile(path);
    } else {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (path.len == 0 or path.len >= buf.len) return false;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        if (std.c.access(buf[0..path.len :0], std.posix.X_OK) != 0) return false;
        return isRegularFile(path);
    }
}

fn getHomeDir(shell: *const Shell) ?[]const u8 {
    if (shell.environment.get("HOME")) |h| {
        if (h.len > 0) return h;
    }
    if (comptime builtin.os.tag == .windows) {
        if (shell.environment.get("USERPROFILE")) |p| {
            if (p.len > 0) return p;
        }
    }
    return null;
}

fn statFilePath(path: []const u8) FileStamp {
    const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, path, .{}) catch return .{};
    defer file.close(std.Options.debug_io);
    const st = file.stat(std.Options.debug_io) catch return .{};
    return .{
        .mtime = st.mtime.nanoseconds,
        .size = st.size,
        .exists = true,
    };
}

fn statDirPath(path: []const u8) FileStamp {
    var dir = std.Io.Dir.cwd().openDir(std.Options.debug_io, path, .{}) catch return .{};
    defer dir.close(std.Options.debug_io);
    const st = dir.stat(std.Options.debug_io) catch return .{};
    return .{
        .mtime = st.mtime.nanoseconds,
        .size = st.size,
        .exists = true,
    };
}

fn statProjectLock(allocator: std.mem.Allocator, project_root: []const u8) FileStamp {
    const lock_path = std.fmt.allocPrint(allocator, "{s}/pantry.lock", .{project_root}) catch return .{};
    defer allocator.free(lock_path);
    return statFilePath(lock_path);
}

fn statProjectBinDir(allocator: std.mem.Allocator, project_root: []const u8) FileStamp {
    const bin_path = std.fmt.allocPrint(allocator, "{s}/pantry/.bin", .{project_root}) catch return .{};
    defer allocator.free(bin_path);
    return statDirPath(bin_path);
}

fn readFileUpTo(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ?[]u8 {
    const file = std.Io.Dir.cwd().openFile(std.Options.debug_io, path, .{}) catch return null;
    defer file.close(std.Options.debug_io);
    return IO.readFileAlloc(allocator, file, max_bytes) catch null;
}

// =============================================================================
// Unit Tests
// =============================================================================

const testing = std.testing;

test "parseBoolEnv recognizes truthy, falsy, and invalid values" {
    try testing.expectEqual(@as(?bool, true), parseBoolEnv("1"));
    try testing.expectEqual(@as(?bool, true), parseBoolEnv("true"));
    try testing.expectEqual(@as(?bool, true), parseBoolEnv("YES"));
    try testing.expectEqual(@as(?bool, true), parseBoolEnv(" on "));
    try testing.expectEqual(@as(?bool, false), parseBoolEnv("0"));
    try testing.expectEqual(@as(?bool, false), parseBoolEnv("false"));
    try testing.expectEqual(@as(?bool, false), parseBoolEnv("NO"));
    try testing.expectEqual(@as(?bool, false), parseBoolEnv("off"));
    try testing.expectEqual(@as(?bool, null), parseBoolEnv("maybe"));
    try testing.expectEqual(@as(?bool, null), parseBoolEnv(""));
}

test "isInsideProject distinguishes subdirectories from sibling prefixes" {
    try testing.expect(isInsideProject("/srv/app", "/srv/app"));
    try testing.expect(isInsideProject("/srv/app/src/main", "/srv/app"));
    try testing.expect(!isInsideProject("/srv/app2", "/srv/app"));
    try testing.expect(!isInsideProject("/srv", "/srv/app"));
    try testing.expect(!isInsideProject("/srv/app", ""));
    // Windows drive roots and backslash separators
    try testing.expect(isInsideProject("C:\\work\\proj", "C:\\"));
    try testing.expect(isInsideProject("c:\\work\\proj", "C:\\"));
    try testing.expect(!isInsideProject("D:\\work", "C:\\"));
    try testing.expect(isInsideProject("C:\\app\\sub", "C:\\app"));
    try testing.expect(!isInsideProject("C:\\app2", "C:\\app"));
}

test "PantryManager LRU report cache hits, invalidates on stamp change, and evicts oldest" {
    const allocator = testing.allocator;
    var env = std.StringHashMap([]const u8).init(allocator);
    defer env.deinit();

    var pm = PantryManager.init(allocator, .{ .enabled = true }, null, &env);
    defer pm.deinit();

    const stamp1 = FileStamp{ .mtime = 100, .size = 42, .exists = true };
    const lock1 = FileStamp{ .mtime = 200, .size = 10, .exists = true };
    const rep = JsonEnvReport{
        .ok = true,
        .root = "/tmp/p0",
        .env = "/tmp/env0",
        .path = &.{},
        .library_path_variable = "DYLD_LIBRARY_PATH",
        .library_path = &.{},
        .dependencies = &.{"jq 1.7"},
        .env_vars = &.{.{ .key = "FOO", .value = "bar" }},
    };

    // Fill cache to capacity + 1 to exercise LRU eviction
    var i: usize = 0;
    while (i < max_report_cache_entries + 1) : (i += 1) {
        var root_buf: [32]u8 = undefined;
        var dep_buf: [48]u8 = undefined;
        const root = try std.fmt.bufPrint(&root_buf, "/tmp/p{d}", .{i});
        const dep = try std.fmt.bufPrint(&dep_buf, "/tmp/p{d}/deps.yaml", .{i});
        pm.storeCachedReport(root, dep, stamp1, lock1, 300, rep);
    }

    try testing.expectEqual(max_report_cache_entries, pm.report_cache.items.len);
    // p0 was evicted as least recently used
    try testing.expect(pm.lookupCachedReport("/tmp/p0", "/tmp/p0/deps.yaml", stamp1, lock1, 300) == null);
    // p1 hits with exact stamps
    const hit = pm.lookupCachedReport("/tmp/p1", "/tmp/p1/deps.yaml", stamp1, lock1, 300);
    try testing.expect(hit != null);
    try testing.expectEqualStrings("FOO", hit.?.env_vars[0].key);
    try testing.expectEqualStrings("bar", hit.?.env_vars[0].value);
    // Stale manifest mtime, lock mtime, or bin dir mtime misses
    try testing.expect(pm.lookupCachedReport("/tmp/p1", "/tmp/p1/deps.yaml", .{ .mtime = 101, .size = 42, .exists = true }, lock1, 300) == null);
    try testing.expect(pm.lookupCachedReport("/tmp/p1", "/tmp/p1/deps.yaml", stamp1, .{ .mtime = 201, .size = 10, .exists = true }, 300) == null);
    try testing.expect(pm.lookupCachedReport("/tmp/p1", "/tmp/p1/deps.yaml", stamp1, lock1, 301) == null);
}

test "prependPathEntries and removePathEntries preserve user PATH edits" {
    const allocator = testing.allocator;
    const base = "/custom/user/tools:/usr/local/bin:/usr/bin:/bin";
    const added = [_][]const u8{ "/proj/pantry/.bin", "/env/bin" };

    const activated = try prependPathEntries(allocator, base, &added);
    defer allocator.free(activated);
    try testing.expectEqualStrings("/proj/pantry/.bin:/env/bin:/custom/user/tools:/usr/local/bin:/usr/bin:/bin", activated);

    // Simulate user editing PATH mid-session
    const with_user_edit = try prependPathEntries(allocator, activated, &.{"/my/mid-session/bin"});
    defer allocator.free(with_user_edit);

    // Surgical removal strips ONLY Pantry's entries, keeping /my/mid-session/bin and /custom/user/tools
    const deactivated = try removePathEntries(allocator, with_user_edit, &added);
    defer allocator.free(deactivated);
    try testing.expectEqualStrings("/my/mid-session/bin:/custom/user/tools:/usr/local/bin:/usr/bin:/bin", deactivated);
}

test "contentAutoActivates respects optout and optin modes" {
    const normal = "dependencies:\n  jq: ^1.7\n";
    const opt_out = "autoActivate: false\ndependencies:\n  jq: ^1.7\n";
    const opt_in_yaml = "autoActivate: true\ndependencies:\n  jq: ^1.7\n";
    const opt_in_json = "{\n  \"autoActivate\": true,\n  \"dependencies\": {}\n}\n";

    try testing.expect(contentAutoActivates(normal, .optout));
    try testing.expect(!contentAutoActivates(opt_out, .optout));
    try testing.expect(contentAutoActivates(opt_in_yaml, .optout));

    try testing.expect(!contentAutoActivates(normal, .optin));
    try testing.expect(!contentAutoActivates(opt_out, .optin));
    try testing.expect(contentAutoActivates(opt_in_yaml, .optin));
    try testing.expect(contentAutoActivates(opt_in_json, .optin));
}

test "discoverProject finds deps.yaml from nested subdirs and skips settings-only pantry.json" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.Options.debug_io, "proj/src/nested");
    try tmp.dir.writeFile(std.Options.debug_io, .{ .sub_path = "proj/pantry.json", .data = "{\"native\": {\"target\": \"darwin\"}}\n" });
    try tmp.dir.writeFile(std.Options.debug_io, .{ .sub_path = "proj/deps.yaml", .data = "dependencies:\n  jq: ^1.7\n" });

    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPathFile(std.Options.debug_io, ".", &root_buf);
    const root = root_buf[0..root_len];

    const nested = try std.fmt.allocPrint(allocator, "{s}/proj/src/nested", .{root});
    defer allocator.free(nested);
    const expected_root = try std.fmt.allocPrint(allocator, "{s}/proj", .{root});
    defer allocator.free(expected_root);
    const expected_dep = try std.fmt.allocPrint(allocator, "{s}/proj/deps.yaml", .{root});
    defer allocator.free(expected_dep);

    var found = discoverProject(allocator, nested) orelse return error.TestUnexpectedResult;
    defer found.deinit(allocator);

    try testing.expectEqualStrings(expected_root, found.project_root);
    try testing.expectEqualStrings(expected_dep, found.dep_file);
}

test "PantryManager init respects config, DEN_PANTRY env, and CLI override precedence" {
    const allocator = testing.allocator;
    var env = std.StringHashMap([]const u8).init(allocator);
    defer env.deinit();

    // Default: disabled
    {
        var pm = PantryManager.init(allocator, .{}, null, &env);
        defer pm.deinit();
        try testing.expect(!pm.enabled);
    }

    // Config enabled
    {
        var pm = PantryManager.init(allocator, .{ .enabled = true }, null, &env);
        defer pm.deinit();
        try testing.expect(pm.enabled);
    }

    // DEN_PANTRY=1 enables when config is false
    try env.put("DEN_PANTRY", "1");
    {
        var pm = PantryManager.init(allocator, .{ .enabled = false }, null, &env);
        defer pm.deinit();
        try testing.expect(pm.enabled);
    }

    // CLI --no-pantry beats DEN_PANTRY=1 and config.enabled=true
    {
        var pm = PantryManager.init(allocator, .{ .enabled = true }, false, &env);
        defer pm.deinit();
        try testing.expect(!pm.enabled);
    }

    // CLI --pantry beats DEN_PANTRY=0 and config.enabled=false
    try env.put("DEN_PANTRY", "0");
    {
        var pm = PantryManager.init(allocator, .{ .enabled = false }, true, &env);
        defer pm.deinit();
        try testing.expect(pm.enabled);
    }
}
