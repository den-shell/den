const std = @import("std");
const builtin = @import("builtin");
const test_utils = @import("test_utils.zig");
const io = std.testing.io;

/// End-to-end tests for Den's native, optional Pantry integration.
///
/// Uses a fast, hermetic stub `pantry` binary inside an isolated TempDir so
/// every activation, deactivation, routing, auto-install, library-path,
/// project env-var, opt-in/opt-out, pushd/popd, and `pantry-env` contract runs
/// deterministically offline in `zig build test-all`.
const RunResult = struct {
    stdout: []u8,
    stderr: []u8,
    exit_code: u8,

    fn deinit(self: RunResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

fn runDen(
    allocator: std.mem.Allocator,
    extra_args: []const []const u8,
    command: []const u8,
    cwd: ?[]const u8,
    env_overrides: []const struct { k: []const u8, v: ?[]const u8 },
) !RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    const repo_cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(repo_cwd);
    const den_bin = try std.fs.path.join(allocator, &.{ repo_cwd, "zig-out", "bin", "den" });
    defer allocator.free(den_bin);
    try argv.append(allocator, den_bin);
    for (extra_args) |a| try argv.append(allocator, a);
    try argv.append(allocator, "-c");
    try argv.append(allocator, command);

    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();

    // Inherit base environment cleanly
    const c_environ = @extern(*[*:null]?[*:0]u8, .{ .name = "environ" });
    var i: usize = 0;
    while (c_environ.*[i]) |entry| : (i += 1) {
        const s = std.mem.span(@as([*:0]const u8, @ptrCast(entry)));
        if (std.mem.indexOfScalar(u8, s, '=')) |eq| {
            try env_map.put(s[0..eq], s[eq + 1 ..]);
        }
    }

    // Isolate from any parent Pantry/Den settings
    _ = env_map.swapRemove("DEN_PANTRY");
    _ = env_map.swapRemove("PANTRY_CURRENT_PROJECT");
    _ = env_map.swapRemove("PANTRY_ENV_DIR");
    _ = env_map.swapRemove("PANTRY_ENV_BIN_PATH");
    _ = env_map.swapRemove("PANTRY_BIN_PATH");
    _ = env_map.swapRemove("PANTRY_DEP_FILE");
    _ = env_map.swapRemove("PANTRY_NO_AUTO_INSTALL");
    _ = env_map.swapRemove("PANTRY_AUTOCD");
    _ = env_map.swapRemove("PANTRY_QUIET");
    _ = env_map.swapRemove("PANTRY_BIN");
    try env_map.put("DEN_NO_UPDATE_CHECK", "1");

    for (env_overrides) |ov| {
        if (ov.v) |val| {
            try env_map.put(ov.k, val);
        } else {
            _ = env_map.swapRemove(ov.k);
        }
    }

    const res = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .cwd = if (cwd) |d| .{ .path = d } else .inherit,
        .environ_map = &env_map,
    });

    const exit_code: u8 = switch (res.term) {
        .exited => |c| c,
        else => 1,
    };
    return .{
        .stdout = res.stdout,
        .stderr = res.stderr,
        .exit_code = exit_code,
    };
}

fn makeExecutable(path: []const u8) !void {
    if (comptime builtin.os.tag == .windows) return;
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    if (std.c.chmod(&buf, 0o755) != 0) return error.ChmodFailed;
}

fn writeFile(dir: []const u8, rel: []const u8, content: []const u8, exec: bool) !void {
    const allocator = std.testing.allocator;
    const full = try std.fs.path.join(allocator, &.{ dir, rel });
    defer allocator.free(full);
    if (std.fs.path.dirname(full)) |parent| {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    const f = try std.Io.Dir.cwd().createFile(io, full, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, content);
    if (exec) try makeExecutable(full);
}

fn readFileAlloc(allocator: std.mem.Allocator, dir: []const u8, rel: []const u8) ![]u8 {
    const full = try std.fs.path.join(allocator, &.{ dir, rel });
    defer allocator.free(full);
    const f = try std.Io.Dir.cwd().openFile(io, full, .{});
    defer f.close(io);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = f.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        try list.appendSlice(allocator, buf[0..n]);
    }
    return list.toOwnedSlice(allocator);
}

/// Write a realistic stub `pantry` executable that implements:
///   - `pantry env --json --no-install --dir <dir>`
///   - `pantry shell:route <dir>`
///   - `pantry install` (creates `pantry/.bin/cold-tool`, `pantry/lib`, optional failure)
///   - `pantry --version`
fn installStubPantry(root: []const u8) ![]u8 {
    const allocator = std.testing.allocator;
    const script =
        \\#!/bin/sh
        \\echo "$*" >> "$STUB_LOG"
        \\case "$1" in
        \\  --version)
        \\    echo "pantry 0.11.234 (stub)"
        \\    exit 0
        \\    ;;
        \\  shell:route)
        \\    d="$2"
        \\    if [ -f "$d/deps.yaml" ] || [ -f "$d/pantry.jsonc" ] || [ -f "$d/pantry.lock" ]; then
        \\      echo "pantry"
        \\      exit 0
        \\    fi
        \\    echo "project"
        \\    exit 1
        \\    ;;
        \\  install)
        \\    if [ -f "$PWD/.fail-install" ]; then
        \\      echo "simulated install failure" >&2
        \\      exit 1
        \\    fi
        \\    mkdir -p "$PWD/pantry/.bin"
        \\    cat > "$PWD/pantry/.bin/cold-tool" <<'EOF'
        \\#!/bin/sh
        \\echo "cold-tool-installed-ok"
        \\EOF
        \\    chmod +x "$PWD/pantry/.bin/cold-tool"
        \\    echo "installed cold-tool" >&2
        \\    exit 0
        \\    ;;
        \\  env)
        \\    dir="$PWD"
        \\    while [ $# -gt 0 ]; do
        \\      case "$1" in
        \\        --dir) dir="$2"; shift 2 ;;
        \\        --dir=*) dir="${1#--dir=}"; shift ;;
        \\        *) shift ;;
        \\      esac
        \\    done
        \\    lib_var="LD_LIBRARY_PATH"
        \\    [ "$(uname -s)" = "Darwin" ] && lib_var="DYLD_LIBRARY_PATH"
        \\    if [ -d "$dir/pantry/.bin" ]; then
        \\      lib_json="[]"
        \\      if [ -d "$dir/pantry/libs" ]; then
        \\        lib_json="[\"$dir/pantry/libs\"]"
        \\      fi
        \\      env_json="[]"
        \\      if [ -f "$dir/.stub-env.json" ]; then
        \\        env_json="$(cat "$dir/.stub-env.json")"
        \\      fi
        \\      printf '{"ok":true,"root":"%s","env":"%s/env","path":["%s/pantry/.bin"],"library_path_variable":"%s","library_path":%s,"dependencies":["demo-tool 1.0.0"],"env_vars":%s,"error":null}\n' "$dir" "$dir" "$dir" "$lib_var" "$lib_json" "$env_json"
        \\      exit 0
        \\    fi
        \\    if [ -f "$dir/deps.yaml" ] || [ -f "$dir/pantry.jsonc" ]; then
        \\      printf '{"ok":false,"root":"%s","env":"%s/env","path":[],"library_path_variable":"%s","library_path":[],"dependencies":["cold-tool 1.0.0"],"env_vars":[],"error":"not installed: cold-tool"}\n' "$dir" "$dir" "$lib_var"
        \\      exit 1
        \\    fi
        \\    printf '{"ok":true,"root":"%s","env":"","path":[],"library_path_variable":"%s","library_path":[],"dependencies":[],"env_vars":[],"error":null}\n' "$dir" "$lib_var"
        \\    exit 0
        \\    ;;
        \\esac
        \\exit 0
        \\
    ;
    try writeFile(root, "stub-bin/pantry", script, true);
    try writeFile(root, "stub.log", "", false);
    return try std.fs.path.join(allocator, &.{ root, "stub-bin/pantry" });
}

test "Pantry E2E: disabled by default (optional feature)" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var tmp = try test_utils.TempDir.init(allocator);
    defer tmp.deinit();

    const stub_pantry = try installStubPantry(tmp.path);
    defer allocator.free(stub_pantry);
    const stub_log = try std.fs.path.join(allocator, &.{ tmp.path, "stub.log" });
    defer allocator.free(stub_log);

    try writeFile(tmp.path, "proj/deps.yaml", "dependencies:\n  demo: 1.0.0\n", false);
    try writeFile(tmp.path, "proj/pantry/.bin/tool-a", "#!/bin/sh\necho from-a\n", true);

    const proj_dir = try std.fs.path.join(allocator, &.{ tmp.path, "proj" });
    defer allocator.free(proj_dir);
    const home_dir = try std.fs.path.join(allocator, &.{ tmp.path, "home" });
    defer allocator.free(home_dir);
    try std.Io.Dir.cwd().createDirPath(io, home_dir);

    const res = try runDen(
        allocator,
        &.{"--norc"},
        "echo proj=$PANTRY_CURRENT_PROJECT; pantry-env status",
        proj_dir,
        &.{
            .{ .k = "HOME", .v = home_dir },
            .{ .k = "PANTRY_BIN", .v = stub_pantry },
            .{ .k = "STUB_LOG", .v = stub_log },
        },
    );
    defer res.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 0), res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "proj=\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "Pantry integration: disabled") != null);

    // Zero calls to pantry stub when disabled
    const log = try readFileAlloc(allocator, tmp.path, "stub.log");
    defer allocator.free(log);
    try std.testing.expectEqual(@as(usize, 0), log.len);
}

test "Pantry E2E: --pantry activates, switches A -> B, respects sibling prefix, preserves user PATH, and restores env/libs" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var tmp = try test_utils.TempDir.init(allocator);
    defer tmp.deinit();

    const stub_pantry = try installStubPantry(tmp.path);
    defer allocator.free(stub_pantry);
    const stub_log = try std.fs.path.join(allocator, &.{ tmp.path, "stub.log" });
    defer allocator.free(stub_log);

    const home_dir = try std.fs.path.join(allocator, &.{ tmp.path, "home" });
    defer allocator.free(home_dir);
    try std.Io.Dir.cwd().createDirPath(io, home_dir);

    // Project A: has tool-a, shared lib dir, and custom env vars (one new, one overriding an existing var)
    try writeFile(tmp.path, "proj-a/deps.yaml", "dependencies:\n  demo-a: 1.0.0\n", false);
    try writeFile(tmp.path, "proj-a/pantry/.bin/tool-a", "#!/bin/sh\necho from-a\n", true);
    try writeFile(tmp.path, "proj-a/pantry/libs/.keep", "", false);
    try writeFile(tmp.path, "proj-a/src/deep/.keep", "", false);
    try writeFile(tmp.path, "proj-a/.stub-env.json", "[{\"key\":\"APP_ENV\",\"value\":\"proj-a-dev\"},{\"key\":\"USER_VAR\",\"value\":\"overridden-by-a\"}]", false);

    // Sibling prefix trap: proj-a2 (NOT inside proj-a)
    try writeFile(tmp.path, "proj-a2/.keep", "", false);

    // Project B: has tool-b
    try writeFile(tmp.path, "proj-b/deps.yaml", "dependencies:\n  demo-b: 1.0.0\n", false);
    try writeFile(tmp.path, "proj-b/pantry/.bin/tool-b", "#!/bin/sh\necho from-b\n", true);

    // Plain dir
    try writeFile(tmp.path, "plain/.keep", "", false);

    const real_root = try std.Io.Dir.cwd().realPathFileAlloc(io, tmp.path, allocator);
    defer allocator.free(real_root);

    const lib_var = if (comptime builtin.os.tag == .macos) "DYLD_LIBRARY_PATH" else "LD_LIBRARY_PATH";
    const script = try std.fmt.allocPrint(allocator,
        \\set -e
        \\export USER_VAR="original-user-val"
        \\export {1s}="/user/existing/lib"
        \\export PATH="/custom/user/tools:$PATH"
        \\# 1. Enter nested subdir of proj-a
        \\cd "{0s}/proj-a/src/deep"
        \\[ "$(tool-a)" = "from-a" ]
        \\[ "$PANTRY_CURRENT_PROJECT" = "{0s}/proj-a" ]
        \\[ "$APP_ENV" = "proj-a-dev" ]
        \\[ "$USER_VAR" = "overridden-by-a" ]
        \\case ":${1s}:" in *":{0s}/proj-a/pantry/libs:"*) ;; *) exit 11 ;; esac
        \\case ":${1s}:" in *":/user/existing/lib:"*) ;; *) exit 12 ;; esac
        \\# 2. Switch directly to proj-b
        \\cd "{0s}/proj-b"
        \\[ "$(tool-b)" = "from-b" ]
        \\[ "$PANTRY_CURRENT_PROJECT" = "{0s}/proj-b" ]
        \\[ -z "$APP_ENV" ]
        \\[ "$USER_VAR" = "original-user-val" ]
        \\case ":$PATH:" in *":{0s}/proj-a/pantry/.bin:"*) exit 13 ;; esac
        \\case ":$PATH:" in *":/custom/user/tools:"*) ;; *) exit 14 ;; esac
        \\case ":${1s}:" in *":{0s}/proj-a/pantry/libs:"*) exit 15 ;; esac
        \\case ":${1s}:" in *":/user/existing/lib:"*) ;; *) exit 16 ;; esac
        \\# 3. Enter proj-a, then move to sibling proj-a2 (prefix trap!)
        \\cd "{0s}/proj-a"
        \\[ "$PANTRY_CURRENT_PROJECT" = "{0s}/proj-a" ]
        \\cd "{0s}/proj-a2"
        \\[ -z "$PANTRY_CURRENT_PROJECT" ]
        \\case ":$PATH:" in *":{0s}/proj-a/pantry/.bin:"*) exit 17 ;; esac
        \\case ":$PATH:" in *":/custom/user/tools:"*) ;; *) exit 18 ;; esac
        \\# 4. pushd / popd lifecycle
        \\cd "{0s}/plain"
        \\pushd "{0s}/proj-b" >/dev/null
        \\[ "$(tool-b)" = "from-b" ]
        \\popd >/dev/null
        \\[ -z "$PANTRY_CURRENT_PROJECT" ]
        \\case ":$PATH:" in *":{0s}/proj-b/pantry/.bin:"*) exit 19 ;; esac
        \\echo "ALL_OK"
    , .{ real_root, lib_var });
    defer allocator.free(script);

    const res = try runDen(
        allocator,
        &.{ "--norc", "--pantry" },
        script,
        tmp.path,
        &.{
            .{ .k = "HOME", .v = home_dir },
            .{ .k = "PANTRY_BIN", .v = stub_pantry },
            .{ .k = "PANTRY_QUIET", .v = "1" },
            .{ .k = "STUB_LOG", .v = stub_log },
        },
    );
    defer res.deinit(allocator);

    if (res.exit_code != 0) {
        std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ res.stdout, res.stderr });
    }
    try std.testing.expectEqual(@as(u8, 0), res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "ALL_OK") != null);
}

test "Pantry E2E: auto-installs cold Pantry projects and never installs plain JS projects" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var tmp = try test_utils.TempDir.init(allocator);
    defer tmp.deinit();

    const stub_pantry = try installStubPantry(tmp.path);
    defer allocator.free(stub_pantry);
    const stub_log = try std.fs.path.join(allocator, &.{ tmp.path, "stub.log" });
    defer allocator.free(stub_log);

    const home_dir = try std.fs.path.join(allocator, &.{ tmp.path, "home" });
    defer allocator.free(home_dir);
    try std.Io.Dir.cwd().createDirPath(io, home_dir);

    try writeFile(tmp.path, "cold-pantry/deps.yaml", "dependencies:\n  cold-tool: 1.0.0\n", false);
    try writeFile(tmp.path, "js-only/package.json", "{\"name\":\"js-only\"}\n", false);
    try writeFile(tmp.path, "broken/deps.yaml", "dependencies:\n  broken: 1.0.0\n", false);
    try writeFile(tmp.path, "broken/.fail-install", "", false);
    try writeFile(tmp.path, "plain/.keep", "", false);

    const script = try std.fmt.allocPrint(allocator,
        \\set -e
        \\# Plain JS project must not run pantry install
        \\cd "{0s}/js-only"
        \\[ -z "$PANTRY_CURRENT_PROJECT" ]
        \\# Cold Pantry project auto-installs and immediately runs cold-tool (with clean stdout!)
        \\cd "{0s}/cold-pantry"
        \\out="$(cold-tool)"
        \\[ "$out" = "cold-tool-installed-ok" ]
        \\# Broken project attempts install once, then memoizes failure on re-entry
        \\cd "{0s}/broken"
        \\cd "{0s}/plain"
        \\cd "{0s}/broken"
        \\echo "AUTO_INSTALL_OK"
    , .{tmp.path});
    defer allocator.free(script);

    const res = try runDen(
        allocator,
        &.{ "--norc", "--pantry" },
        script,
        tmp.path,
        &.{
            .{ .k = "HOME", .v = home_dir },
            .{ .k = "PANTRY_BIN", .v = stub_pantry },
            .{ .k = "PANTRY_QUIET", .v = "1" },
            .{ .k = "STUB_LOG", .v = stub_log },
        },
    );
    defer res.deinit(allocator);

    if (res.exit_code != 0) {
        std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ res.stdout, res.stderr });
    }
    try std.testing.expectEqual(@as(u8, 0), res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "AUTO_INSTALL_OK") != null);

    // Verify stub log: exactly 2 `install` invocations (1 for cold-pantry, 1 memoized for broken, 0 for js-only)
    const log = try readFileAlloc(allocator, tmp.path, "stub.log");
    defer allocator.free(log);
    var install_count: usize = 0;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, "install")) install_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), install_count);
}

test "Pantry E2E: config file, autoActivate opt-out/opt-in, DEN_PANTRY, and pantry-env builtin" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var tmp = try test_utils.TempDir.init(allocator);
    defer tmp.deinit();

    const stub_pantry = try installStubPantry(tmp.path);
    defer allocator.free(stub_pantry);
    const stub_log = try std.fs.path.join(allocator, &.{ tmp.path, "stub.log" });
    defer allocator.free(stub_log);

    const home_dir = try std.fs.path.join(allocator, &.{ tmp.path, "home" });
    defer allocator.free(home_dir);
    try std.Io.Dir.cwd().createDirPath(io, home_dir);

    try writeFile(tmp.path, "optout-proj/deps.yaml", "autoActivate: false\ndependencies:\n  demo: 1.0.0\n", false);
    try writeFile(tmp.path, "optout-proj/pantry/.bin/optout-tool", "#!/bin/sh\necho optout-ok\n", true);

    try writeFile(tmp.path, "optin-proj/deps.yaml", "autoActivate: true\ndependencies:\n  demo: 1.0.0\n", false);
    try writeFile(tmp.path, "optin-proj/pantry/.bin/optin-tool", "#!/bin/sh\necho optin-ok\n", true);

    try writeFile(tmp.path, "normal-proj/deps.yaml", "dependencies:\n  demo: 1.0.0\n", false);
    try writeFile(tmp.path, "normal-proj/pantry/.bin/normal-tool", "#!/bin/sh\necho normal-ok\n", true);

    // Write den.jsonc enabling pantry in optin mode with explicit binary
    const cfg_content = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "pantry": {{
        \\    "enabled": true,
        \\    "mode": "optin",
        \\    "quiet": true,
        \\    "binary": "{s}"
        \\  }}
        \\}}
    , .{stub_pantry});
    defer allocator.free(cfg_content);
    try writeFile(tmp.path, "custom-den.jsonc", cfg_content, false);
    const cfg_path = try std.fs.path.join(allocator, &.{ tmp.path, "custom-den.jsonc" });
    defer allocator.free(cfg_path);

    const script = try std.fmt.allocPrint(allocator,
        \\set -e
        \\# In optin mode, normal-proj does NOT auto-activate
        \\cd "{0s}/normal-proj"
        \\[ -z "$PANTRY_CURRENT_PROJECT" ]
        \\# optin-proj with autoActivate: true DOES auto-activate
        \\cd "{0s}/optin-proj"
        \\[ "$(optin-tool)" = "optin-ok" ]
        \\# optout-proj does NOT auto-activate, but explicit `pantry-env activate` works!
        \\cd "{0s}/optout-proj"
        \\[ -z "$PANTRY_CURRENT_PROJECT" ]
        \\pantry-env activate
        \\[ "$(optout-tool)" = "optout-ok" ]
        \\# `pantry-env deactivate` cleans up
        \\pantry-env deactivate
        \\[ -z "$PANTRY_CURRENT_PROJECT" ]
        \\# `pantry-env off` disables integration
        \\pantry-env off
        \\cd "{0s}/optin-proj"
        \\[ -z "$PANTRY_CURRENT_PROJECT" ]
        \\# External `pantry` binary is NOT shadowed
        \\pantry --version | grep -q "pantry 0.11"
        \\echo "CONFIG_AND_BUILTIN_OK"
    , .{tmp.path});
    defer allocator.free(script);

    // Put stub-bin on PATH so `pantry --version` resolves to stub
    const stub_bin_dir = try std.fs.path.join(allocator, &.{ tmp.path, "stub-bin" });
    defer allocator.free(stub_bin_dir);
    const cur_path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin";
    const test_path = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ stub_bin_dir, cur_path });
    defer allocator.free(test_path);

    const res = try runDen(
        allocator,
        &.{ "--config", cfg_path },
        script,
        tmp.path,
        &.{
            .{ .k = "HOME", .v = home_dir },
            .{ .k = "PATH", .v = test_path },
            .{ .k = "STUB_LOG", .v = stub_log },
        },
    );
    defer res.deinit(allocator);

    if (res.exit_code != 0) {
        std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ res.stdout, res.stderr });
    }
    try std.testing.expectEqual(@as(u8, 0), res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "CONFIG_AND_BUILTIN_OK") != null);

    // Also verify --no-pantry overrides den.jsonc enabled: true
    const res_disabled = try runDen(
        allocator,
        &.{ "--config", cfg_path, "--no-pantry" },
        "pantry-env status",
        tmp.path,
        &.{
            .{ .k = "HOME", .v = home_dir },
            .{ .k = "STUB_LOG", .v = stub_log },
        },
    );
    defer res_disabled.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), res_disabled.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, res_disabled.stdout, "Pantry integration: disabled") != null);
}

test "Pantry E2E: LRU cache avoids re-forking on hot project switches and invalidates on manifest edit" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var tmp = try test_utils.TempDir.init(allocator);
    defer tmp.deinit();

    const stub_pantry = try installStubPantry(tmp.path);
    defer allocator.free(stub_pantry);
    const stub_log = try std.fs.path.join(allocator, &.{ tmp.path, "stub.log" });
    defer allocator.free(stub_log);

    const home_dir = try std.fs.path.join(allocator, &.{ tmp.path, "home" });
    defer allocator.free(home_dir);
    try std.Io.Dir.cwd().createDirPath(io, home_dir);

    try writeFile(tmp.path, "proj-a/deps.yaml", "dependencies:\n  demo-a: 1.0.0\n", false);
    try writeFile(tmp.path, "proj-a/pantry/.bin/tool-a", "#!/bin/sh\necho from-a\n", true);
    try writeFile(tmp.path, "proj-a/.stub-env.json", "[{\"key\":\"CACHE_VER\",\"value\":\"v1\"}]", false);

    try writeFile(tmp.path, "proj-b/deps.yaml", "dependencies:\n  demo-b: 1.0.0\n", false);
    try writeFile(tmp.path, "proj-b/pantry/.bin/tool-b", "#!/bin/sh\necho from-b\n", true);
    try writeFile(tmp.path, "proj-b/.stub-env.json", "[{\"key\":\"CACHE_VER\",\"value\":\"b1\"}]", false);

    const real_root = try std.Io.Dir.cwd().realPathFileAlloc(io, tmp.path, allocator);
    defer allocator.free(real_root);

    // 1. Toggle A -> B -> A -> B -> A: each project should query `pantry env` only ONCE
    // 2. Edit proj-a/deps.yaml (size changes) + .stub-env.json -> switch B -> A -> must re-query and see v2!
    const script = try std.fmt.allocPrint(allocator,
        \\set -e
        \\cd "{0s}/proj-a"
        \\[ "$CACHE_VER" = "v1" ]
        \\[ "$(tool-a)" = "from-a" ]
        \\cd "{0s}/proj-b"
        \\[ "$CACHE_VER" = "b1" ]
        \\[ "$(tool-b)" = "from-b" ]
        \\cd "{0s}/proj-a"
        \\[ "$CACHE_VER" = "v1" ]
        \\[ "$(tool-a)" = "from-a" ]
        \\cd "{0s}/proj-b"
        \\[ "$CACHE_VER" = "b1" ]
        \\cd "{0s}/proj-a"
        \\[ "$CACHE_VER" = "v1" ]
        \\# Now mutate proj-a manifest (changes size) and stub env output
        \\printf 'dependencies:\n  demo-a: 2.0.0\n  extra: 1.0.0\n' > "{0s}/proj-a/deps.yaml"
        \\printf '[{{"key":"CACHE_VER","value":"v2"}}]' > "{0s}/proj-a/.stub-env.json"
        \\cd "{0s}/proj-b"
        \\cd "{0s}/proj-a"
        \\[ "$CACHE_VER" = "v2" ]
        \\echo "LRU_CACHE_OK"
    , .{real_root});
    defer allocator.free(script);

    const res = try runDen(
        allocator,
        &.{ "--norc", "--pantry" },
        script,
        tmp.path,
        &.{
            .{ .k = "HOME", .v = home_dir },
            .{ .k = "PANTRY_BIN", .v = stub_pantry },
            .{ .k = "PANTRY_QUIET", .v = "1" },
            .{ .k = "STUB_LOG", .v = stub_log },
        },
    );
    defer res.deinit(allocator);

    if (res.exit_code != 0) {
        std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ res.stdout, res.stderr });
    }
    try std.testing.expectEqual(@as(u8, 0), res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "LRU_CACHE_OK") != null);

    // Exactly 3 `env` invocations across 7 directory enters:
    //   1 for proj-a (initial), 1 for proj-b (initial), 0 for the 4 cached switches, 1 for proj-a after manifest edit!
    const log = try readFileAlloc(allocator, tmp.path, "stub.log");
    defer allocator.free(log);
    var env_calls: usize = 0;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "env ")) env_calls += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), env_calls);
}
