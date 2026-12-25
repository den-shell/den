const std = @import("std");

const manifest = @embedFile("package.json");
const version_prefix = "\"version\": \"";
const version_start = (std.mem.indexOf(u8, manifest, version_prefix) orelse
    @compileError("package.json is missing its version field")) + version_prefix.len;
const version_end = std.mem.indexOfScalarPos(u8, manifest, version_start, '"') orelse
    @compileError("package.json contains an unterminated version field");
const package_version = manifest[version_start..version_end];

/// Forward `zig build <step> -- <args>` to a Run step, across zig versions.
/// Newer zig (>= ~0.17.0-dev.200) replaced the `b.args` field + `addArgs` with
/// `Run.addPassthruArgs`; feature-detect so den builds on whatever toolchain is
/// installed (pantry currently ships 0.17.0-dev.131, the default `zig` is newer).
fn forwardRunArgs(b: *std.Build, run: *std.Build.Step.Run) void {
    if (comptime @hasDecl(std.Build.Step.Run, "addPassthruArgs")) {
        run.addPassthruArgs();
    } else {
        if (b.args) |args| run.addArgs(args);
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Build options
    const static_build = b.option(bool, "static", "Build statically linked binary") orelse false;
    // Strip release builds by default (smaller binary, no runtime cost); keep
    // symbols for Debug. Override explicitly with -Dstrip=false.
    const strip = b.option(bool, "strip", "Strip debug symbols") orelse (optimize != .debug);
    const link_libc = b.option(bool, "link-libc", "Link against libc") orelse true;
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", package_version);

    const unicode = b.dependency("zunic", .{ .target = target, .optimize = optimize }).module("zunic");

    // Create a module for our source with target
    const is_release = optimize != .debug;
    const omit_unwind = is_release and target.result.os.tag != .windows;
    const den_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = if (omit_unwind) .none else null,
        .omit_frame_pointer = if (omit_unwind) true else null,
    });

    // Compat module (Mutex, Condition, Instant replacements for Zig 0.16)
    const compat_module = b.createModule(.{
        .root_source_file = b.path("src/utils/compat.zig"),
        .target = target,
        .optimize = optimize,
        .unwind_tables = if (omit_unwind) .none else null,
        .omit_frame_pointer = if (omit_unwind) true else null,
    });
    const windows_compat_module = b.createModule(.{
        .root_source_file = b.path("src/utils/windows_compat.zig"),
        .target = target,
        .optimize = optimize,
        .unwind_tables = if (omit_unwind) .none else null,
        .omit_frame_pointer = if (omit_unwind) true else null,
    });
    compat_module.link_libc = true;
    den_module.addImport("compat", compat_module);
    den_module.addImport("zunic", unicode);
    den_module.addImport("windows_compat", windows_compat_module);
    den_module.addOptions("build_options", build_options);

    // Den shell executable
    const exe = b.addExecutable(.{
        .name = "den",
        .root_module = den_module,
    });
    if (is_release) {
        exe.link_gc_sections = true;
        exe.discard_local_symbols = true;
        exe.dead_strip_dylibs = true;
    }

    // Static linking requires not linking libc (or using musl on Linux).
    // Match `release` by defaulting Linux musl targets to static linkage so
    // `zig build release-target -Dtarget=x86_64-linux-musl` produces a fully
    // self-contained static binary.
    const use_static = static_build or (target.result.os.tag == .linux and target.result.abi == .musl);
    if (use_static) {
        exe.linkage = .static;
        // Only link libc if we're not doing static build, or if target supports it
        if (target.result.os.tag == .linux) {
            den_module.link_libc = true; // musl on Linux supports static
        }
    } else {
        exe.linkage = .dynamic;
        if (link_libc) den_module.link_libc = true;
    }
    const install_den = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_den.step);

    // Suites driven through DenShellFixture run ./zig-out/bin/den, a path Zig's
    // build graph knows nothing about. So the run step was cached against its own
    // sources only: change the shell, re-run `zig build test-e2e`, and it would
    // report success without executing anything -- the tests had not changed, and
    // the binary they actually exercise was not an input. Every behavioural suite
    // in this file had that hole.
    //
    // Binding each one to the installed binary fixes both halves: dependOn makes
    // zig-out/bin/den current before the tests run, and addFileInput puts it in
    // the run's cache key so a rebuilt shell re-runs them.
    const bindDenBinary = struct {
        fn f(run: *std.Build.Step.Run, install: *std.Build.Step.InstallArtifact, bin: std.Build.LazyPath) void {
            run.step.dependOn(&install.step);
            run.addFileInput(bin);
        }
    }.f;
    const den_bin = exe.getEmittedBin();

    // Build only the distributable shell for a single `-Dtarget`. The default
    // install step also includes developer tools, examples, and benchmarks,
    // which are not release artifacts and needlessly break cross-compilation.
    const release_target_step = b.step("release-target", "Build one release binary for -Dtarget");
    release_target_step.dependOn(&install_den.step);

    // Cross-compilation targets for release builds
    const release_step = b.step("release", "Build release binaries for all platforms");

    const targets = [_]std.Target.Query{
        // Linux x64
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl },
        // Linux ARM64
        .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl },
        // macOS x64 (Intel)
        .{ .cpu_arch = .x86_64, .os_tag = .macos },
        // macOS ARM64 (Apple Silicon)
        .{ .cpu_arch = .aarch64, .os_tag = .macos },
        // Windows x64
        .{ .cpu_arch = .x86_64, .os_tag = .windows },
        // Windows ARM64
        .{ .cpu_arch = .aarch64, .os_tag = .windows },
        // FreeBSD x64
        .{ .cpu_arch = .x86_64, .os_tag = .freebsd },
        // FreeBSD ARM64
        .{ .cpu_arch = .aarch64, .os_tag = .freebsd },
    };

    const target_names = [_][]const u8{
        "linux-x64",
        "linux-arm64",
        "darwin-x64",
        "darwin-arm64",
        "windows-x64",
        "windows-arm64",
        "freebsd-x64",
        "freebsd-arm64",
    };

    inline for (targets, target_names) |t, name| {
        const release_target = b.resolveTargetQuery(t);
        const release_omit_unwind = release_target.result.os.tag != .windows;

        const release_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = release_target,
            .optimize = .small,
            .strip = true, // distributed binaries: smallest + stripped
            .unwind_tables = if (release_omit_unwind) .none else null,
            .omit_frame_pointer = if (release_omit_unwind) true else null,
        });
        const release_compat_module = b.createModule(.{
            .root_source_file = b.path("src/utils/compat.zig"),
            .target = release_target,
            .optimize = .small,
            .unwind_tables = if (release_omit_unwind) .none else null,
            .omit_frame_pointer = if (release_omit_unwind) true else null,
        });
        const release_windows_compat_module = b.createModule(.{
            .root_source_file = b.path("src/utils/windows_compat.zig"),
            .target = release_target,
            .optimize = .small,
            .unwind_tables = if (release_omit_unwind) .none else null,
            .omit_frame_pointer = if (release_omit_unwind) true else null,
        });
        release_compat_module.link_libc = true;
        release_module.addImport("compat", release_compat_module);
        release_module.addImport("zunic", b.dependency("zunic", .{ .target = release_target, .optimize = .small }).module("zunic"));
        release_module.addImport("windows_compat", release_windows_compat_module);
        release_module.addOptions("build_options", build_options);

        const release_exe = b.addExecutable(.{
            .name = "den",
            .root_module = release_module,
        });
        release_exe.link_gc_sections = true;
        release_exe.discard_local_symbols = true;
        release_exe.dead_strip_dylibs = true;

        // Linux release binaries are fully static (musl): zero dynamic
        // dependencies and no dynamic linker at launch, which also shaves
        // startup time. macOS can't statically link libSystem and Windows links
        // its CRT, so those stay dynamic. -Dstatic forces static everywhere it can.
        release_module.link_libc = true;
        if (static_build or release_target.result.os.tag == .linux) {
            release_exe.linkage = .static;
        } else {
            release_exe.linkage = .dynamic;
        }

        const install_exe = b.addInstallArtifact(release_exe, .{
            .dest_dir = .{
                .override = .{
                    .custom = std.fmt.allocPrint(
                        b.allocator,
                        "release/{s}",
                        .{name},
                    ) catch @panic("OOM"),
                },
            },
        });

        release_step.dependOn(&install_exe.step);
    }

    // Test runner executable
    const test_runner_module = b.createModule(.{
        .root_source_file = b.path("src/test_framework/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_runner_module.addImport("compat", compat_module);
    // The runner spawns `zig build <step>` per module. `std.process.spawn` is
    // the Windows path in this tree; on POSIX it fails outright, which is why
    // the shell has its own fork/execvp helper. The runner uses that helper now
    // rather than a second, unproven spawn.
    const test_runner_spawn_module = b.createModule(.{
        .root_source_file = b.path("src/utils/spawn.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_runner_spawn_module.addImport("compat", compat_module);
    test_runner_spawn_module.link_libc = true;
    test_runner_module.addImport("spawn", test_runner_spawn_module);
    test_runner_module.link_libc = true;

    const test_runner_exe = b.addExecutable(.{
        .name = "den-test",
        .root_module = test_runner_module,
    });
    const install_test_runner = b.addInstallArtifact(test_runner_exe, .{});

    const test_runner_cmd = b.addRunArtifact(test_runner_exe);
    test_runner_cmd.step.dependOn(&install_den.step);

    forwardRunArgs(b, test_runner_cmd);

    const test_runner_step = b.step("test-runner", "Run the test runner");
    test_runner_step.dependOn(&install_test_runner.step);
    test_runner_step.dependOn(&test_runner_cmd.step);

    // Run step
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(&install_den.step);

    forwardRunArgs(b, run_cmd);

    const run_step = b.step("run", "Run the den shell");
    run_step.dependOn(&run_cmd.step);

    // Unit tests
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_module.addImport("compat", compat_module);
    test_module.addImport("windows_compat", windows_compat_module);
    test_module.addImport("zunic", unicode);
    test_module.addOptions("build_options", build_options);
    const unit_tests = b.addTest(.{
        .root_module = test_module,
    });

    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    // Plugin tests
    const plugin_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_plugins_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    plugin_test_module.addImport("compat", compat_module);

    const plugin_tests = b.addTest(.{
        .root_module = plugin_test_module,
    });

    const run_plugin_tests = b.addRunArtifact(plugin_tests);
    const plugin_test_step = b.step("test-plugins", "Run plugin tests");
    plugin_test_step.dependOn(&run_plugin_tests.step);

    // Plugin interface tests
    const interface_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_plugin_interface_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    interface_test_module.addImport("compat", compat_module);

    const interface_tests = b.addTest(.{
        .root_module = interface_test_module,
    });

    const run_interface_tests = b.addRunArtifact(interface_tests);
    const interface_test_step = b.step("test-interface", "Run plugin interface tests");
    interface_test_step.dependOn(&run_interface_tests.step);

    // Builtin plugin tests
    const builtin_plugin_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_plugin_builtin_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    builtin_plugin_test_module.addImport("compat", compat_module);

    const builtin_plugin_tests = b.addTest(.{
        .root_module = builtin_plugin_test_module,
    });

    const run_builtin_plugin_tests = b.addRunArtifact(builtin_plugin_tests);
    const builtin_plugin_test_step = b.step("test-builtin-plugins", "Run builtin plugin tests");
    builtin_plugin_test_step.dependOn(&run_builtin_plugin_tests.step);

    // Integration tests
    const integration_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_plugin_integration_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    integration_test_module.addImport("compat", compat_module);

    const integration_tests = b.addTest(.{
        .root_module = integration_test_module,
    });

    const run_integration_tests = b.addRunArtifact(integration_tests);
    const integration_test_step = b.step("test-plugin-integration", "Run plugin integration tests");
    integration_test_step.dependOn(&run_integration_tests.step);

    // Discovery tests
    const discovery_test_module = b.createModule(.{
        .root_source_file = b.path("src/plugins/test_discovery.zig"),
        .target = target,
        .optimize = optimize,
    });

    const discovery_tests = b.addTest(.{
        .root_module = discovery_test_module,
    });

    const run_discovery_tests = b.addRunArtifact(discovery_tests);
    const discovery_test_step = b.step("test-plugin-discovery", "Run plugin discovery tests");
    discovery_test_step.dependOn(&run_discovery_tests.step);

    // API tests
    const api_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_plugin_api_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    api_test_module.addImport("compat", compat_module);
    api_test_module.addImport("windows_compat", windows_compat_module);
    // plugins/api.zig reaches src/shell.zig, which reads its version from
    // build_options -- same reason expansion_test_module needs it below.
    api_test_module.addImport("zunic", unicode);
    api_test_module.addOptions("build_options", build_options);

    const api_tests = b.addTest(.{
        .root_module = api_test_module,
    });

    const run_api_tests = b.addRunArtifact(api_tests);
    const api_test_step = b.step("test-plugin-api", "Run plugin API tests");
    api_test_step.dependOn(&run_api_tests.step);

    // All plugin tests combined
    const all_plugin_test_step = b.step("test-all-plugins", "Run all plugin tests");
    all_plugin_test_step.dependOn(&run_plugin_tests.step);
    all_plugin_test_step.dependOn(&run_interface_tests.step);
    all_plugin_test_step.dependOn(&run_builtin_plugin_tests.step);
    all_plugin_test_step.dependOn(&run_integration_tests.step);
    all_plugin_test_step.dependOn(&run_discovery_tests.step);
    all_plugin_test_step.dependOn(&run_api_tests.step);

    // Hook manager tests
    const hook_manager_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_hook_manager_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    hook_manager_test_module.addImport("compat", compat_module);

    const hook_manager_tests = b.addTest(.{
        .root_module = hook_manager_test_module,
    });

    const run_hook_manager_tests = b.addRunArtifact(hook_manager_tests);
    const hook_manager_test_step = b.step("test-hook-manager", "Run hook manager tests");
    hook_manager_test_step.dependOn(&run_hook_manager_tests.step);

    // Built-in hooks tests
    const builtin_hooks_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_hook_builtin_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    builtin_hooks_test_module.addImport("compat", compat_module);

    const builtin_hooks_tests = b.addTest(.{
        .root_module = builtin_hooks_test_module,
    });

    const run_builtin_hooks_tests = b.addRunArtifact(builtin_hooks_tests);
    const builtin_hooks_test_step = b.step("test-builtin-hooks", "Run built-in hooks tests");
    builtin_hooks_test_step.dependOn(&run_builtin_hooks_tests.step);

    // All hook tests combined
    const all_hook_test_step = b.step("test-all-hooks", "Run all hook tests");
    all_hook_test_step.dependOn(&run_hook_manager_tests.step);
    all_hook_test_step.dependOn(&run_builtin_hooks_tests.step);

    // Theme tests
    const theme_test_module = b.createModule(.{
        .root_source_file = b.path("src/theme/test_theme.zig"),
        .target = target,
        .optimize = optimize,
    });

    const theme_tests = b.addTest(.{
        .root_module = theme_test_module,
    });
    theme_test_module.link_libc = true;

    const run_theme_tests = b.addRunArtifact(theme_tests);
    const theme_test_step = b.step("test-theme", "Run theme tests");
    theme_test_step.dependOn(&run_theme_tests.step);

    // Prompt tests
    const prompt_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_prompt_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    prompt_test_module.addImport("compat", compat_module);
    prompt_test_module.addImport("zunic", unicode);

    const prompt_tests = b.addTest(.{
        .root_module = prompt_test_module,
    });

    const run_prompt_tests = b.addRunArtifact(prompt_tests);
    const prompt_test_step = b.step("test-prompt", "Run prompt tests");
    prompt_test_step.dependOn(&run_prompt_tests.step);

    // Module tests
    const module_test_module = b.createModule(.{
        .root_source_file = b.path("src/modules/test_modules.zig"),
        .target = target,
        .optimize = optimize,
    });
    module_test_module.addImport("compat", compat_module);

    const module_tests = b.addTest(.{
        .root_module = module_test_module,
    });

    const run_module_tests = b.addRunArtifact(module_tests);
    const module_test_step = b.step("test-modules", "Run module tests");
    module_test_step.dependOn(&run_module_tests.step);

    // System module tests
    const system_module_test_module = b.createModule(.{
        .root_source_file = b.path("src/modules/test_system.zig"),
        .target = target,
        .optimize = optimize,
    });
    system_module_test_module.addImport("compat", compat_module);

    const system_module_tests = b.addTest(.{
        .root_module = system_module_test_module,
    });

    const run_system_module_tests = b.addRunArtifact(system_module_tests);
    const system_module_test_step = b.step("test-system-modules", "Run system module tests");
    system_module_test_step.dependOn(&run_system_module_tests.step);

    // Parser tests (rooted at src/ so parser.zig's `../types` import resolves)
    const parser_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_parser_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    parser_test_module.link_libc = true;

    const parser_tests = b.addTest(.{
        .root_module = parser_test_module,
    });

    const run_parser_tests = b.addRunArtifact(parser_tests);
    const parser_test_step = b.step("test-parser", "Run parser tests");
    parser_test_step.dependOn(&run_parser_tests.step);

    // Tokenizer tests
    const tokenizer_test_module = b.createModule(.{
        .root_source_file = b.path("src/parser/test_tokenizer.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tokenizer_tests = b.addTest(.{
        .root_module = tokenizer_test_module,
    });

    const run_tokenizer_tests = b.addRunArtifact(tokenizer_tests);
    const tokenizer_test_step = b.step("test-tokenizer", "Run tokenizer tests");
    tokenizer_test_step.dependOn(&run_tokenizer_tests.step);

    // Test utilities tests
    const test_utils_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_utils.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const test_utils_tests = b.addTest(.{
        .root_module = test_utils_test_module,
    });

    const run_test_utils_tests = b.addRunArtifact(test_utils_tests);
    const test_utils_test_step = b.step("test-utils", "Run test utilities tests");
    test_utils_test_step.dependOn(&run_test_utils_tests.step);

    // Expansion tests
    const expansion_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_expansion_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    expansion_test_module.addImport("compat", compat_module);
    expansion_test_module.addImport("windows_compat", windows_compat_module);
    // src/shell.zig reads the version from build_options.
    expansion_test_module.addImport("zunic", unicode);
    expansion_test_module.addOptions("build_options", build_options);

    const expansion_tests = b.addTest(.{
        .root_module = expansion_test_module,
    });

    const run_expansion_tests = b.addRunArtifact(expansion_tests);
    const expansion_test_step = b.step("test-expansion", "Run expansion tests");
    expansion_test_step.dependOn(&run_expansion_tests.step);

    // Regression tests
    const regression_test_module = b.createModule(.{
        .root_source_file = b.path("src/parser/test_regression.zig"),
        .target = target,
        .optimize = optimize,
    });

    const regression_tests = b.addTest(.{
        .root_module = regression_test_module,
    });

    const run_regression_tests = b.addRunArtifact(regression_tests);
    const regression_test_step = b.step("test-regression", "Run regression tests");
    regression_test_step.dependOn(&run_regression_tests.step);

    // Fuzzing tests
    const fuzz_test_module = b.createModule(.{
        .root_source_file = b.path("src/parser/test_fuzz_simple.zig"),
        .target = target,
        .optimize = optimize,
    });

    const fuzz_tests = b.addTest(.{
        .root_module = fuzz_test_module,
    });

    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
    const fuzz_test_step = b.step("test-fuzz", "Run fuzzing tests");
    fuzz_test_step.dependOn(&run_fuzz_tests.step);

    // Integration tests
    const integration_e2e_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_integration.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const integration_e2e_tests = b.addTest(.{
        .root_module = integration_e2e_test_module,
    });

    const run_integration_e2e_tests = b.addRunArtifact(integration_e2e_tests);
    bindDenBinary(run_integration_e2e_tests, install_den, den_bin);
    const integration_e2e_test_step = b.step("test-integration-e2e", "Run integration tests");
    integration_e2e_test_step.dependOn(&run_integration_e2e_tests.step);

    // E2E tests
    const e2e_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_e2e.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const e2e_tests = b.addTest(.{
        .root_module = e2e_test_module,
    });

    const run_e2e_tests = b.addRunArtifact(e2e_tests);
    bindDenBinary(run_e2e_tests, install_den, den_bin);
    const e2e_test_step = b.step("test-e2e", "Run end-to-end tests");
    e2e_test_step.dependOn(&run_e2e_tests.step);

    // Pantry integration E2E tests
    const pantry_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_pantry.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const pantry_tests = b.addTest(.{
        .root_module = pantry_test_module,
    });
    const run_pantry_tests = b.addRunArtifact(pantry_tests);
    bindDenBinary(run_pantry_tests, install_den, den_bin);
    const pantry_test_step = b.step("test-pantry", "Run Pantry integration E2E tests");
    pantry_test_step.dependOn(&run_pantry_tests.step);

    // REPL tests
    const repl_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_repl.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const repl_tests = b.addTest(.{
        .root_module = repl_test_module,
    });

    const run_repl_tests = b.addRunArtifact(repl_tests);
    bindDenBinary(run_repl_tests, install_den, den_bin);
    const repl_test_step = b.step("test-repl", "Run REPL tests");
    repl_test_step.dependOn(&run_repl_tests.step);

    // Shell integration tests
    const shell_integration_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_shell_integration.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const shell_integration_tests = b.addTest(.{
        .root_module = shell_integration_test_module,
    });

    const run_shell_integration_tests = b.addRunArtifact(shell_integration_tests);
    bindDenBinary(run_shell_integration_tests, install_den, den_bin);
    const shell_integration_test_step = b.step("test-shell-integration", "Run shell integration tests");
    shell_integration_test_step.dependOn(&run_shell_integration_tests.step);

    // Operator regression tests
    const operators_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_operators.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const operators_tests = b.addTest(.{
        .root_module = operators_test_module,
    });

    const run_operators_tests = b.addRunArtifact(operators_tests);
    bindDenBinary(run_operators_tests, install_den, den_bin);
    const operators_test_step = b.step("test-operators", "Run operator regression tests");
    operators_test_step.dependOn(&run_operators_tests.step);

    // Shell options tests (pipefail, xtrace, nounset, errexit)
    const shell_options_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_shell_options.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const shell_options_tests = b.addTest(.{
        .root_module = shell_options_test_module,
    });

    const run_shell_options_tests = b.addRunArtifact(shell_options_tests);
    bindDenBinary(run_shell_options_tests, install_den, den_bin);
    const shell_options_test_step = b.step("test-shell-options", "Run shell options tests");
    shell_options_test_step.dependOn(&run_shell_options_tests.step);

    // Parser regression tests
    const parser_regression_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_parser_regression.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const parser_regression_tests = b.addTest(.{
        .root_module = parser_regression_test_module,
    });

    const run_parser_regression_tests = b.addRunArtifact(parser_regression_tests);
    bindDenBinary(run_parser_regression_tests, install_den, den_bin);
    const parser_regression_test_step = b.step("test-parser-regression", "Run parser regression tests");
    parser_regression_test_step.dependOn(&run_parser_regression_tests.step);

    // Comprehensive fuzzing tests (completion, expansion, input handling)
    const fuzzing_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_fuzzing.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const fuzzing_tests = b.addTest(.{
        .root_module = fuzzing_test_module,
    });

    const run_fuzzing_tests = b.addRunArtifact(fuzzing_tests);
    bindDenBinary(run_fuzzing_tests, install_den, den_bin);
    const fuzzing_test_step = b.step("test-fuzzing", "Run comprehensive fuzzing tests");
    fuzzing_test_step.dependOn(&run_fuzzing_tests.step);

    // Terminal tests (line editor, autosuggestions, multi-line input)
    const terminal_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_line_editor_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    terminal_test_module.addImport("zunic", unicode);
    terminal_test_module.addImport("windows_compat", windows_compat_module);
    terminal_test_module.link_libc = true;

    const terminal_tests = b.addTest(.{
        .root_module = terminal_test_module,
    });

    const run_terminal_tests = b.addRunArtifact(terminal_tests);
    const terminal_test_step = b.step("test-terminal", "Run terminal and multi-line input tests");
    terminal_test_step.dependOn(&run_terminal_tests.step);

    // History expansion tests
    const history_expansion_test_module = b.createModule(.{
        .root_source_file = b.path("src/utils/history_expansion.zig"),
        .target = target,
        .optimize = optimize,
    });

    const history_expansion_tests = b.addTest(.{
        .root_module = history_expansion_test_module,
    });

    const run_history_expansion_tests = b.addRunArtifact(history_expansion_tests);
    const history_expansion_test_step = b.step("test-history-expansion", "Run history expansion tests");
    history_expansion_test_step.dependOn(&run_history_expansion_tests.step);

    // Context completion tests
    const context_completion_test_module = b.createModule(.{
        .root_source_file = b.path("src/utils/context_completion.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const context_completion_tests = b.addTest(.{
        .root_module = context_completion_test_module,
    });

    const run_context_completion_tests = b.addRunArtifact(context_completion_tests);
    const context_completion_test_step = b.step("test-context-completion", "Run context-aware completion tests");
    context_completion_test_step.dependOn(&run_context_completion_tests.step);

    // Completion engine unit tests (completeFile/completeCommand, path prefixes)
    const completion_unit_test_module = b.createModule(.{
        .root_source_file = b.path("src/utils/completion.zig"),
        .target = target,
        .optimize = optimize,
    });
    completion_unit_test_module.addImport("compat", compat_module);
    completion_unit_test_module.link_libc = true;
    const completion_unit_tests = b.addTest(.{
        .root_module = completion_unit_test_module,
    });
    const run_completion_unit_tests = b.addRunArtifact(completion_unit_tests);
    const completion_unit_test_step = b.step("test-completion-unit", "Run completion engine unit tests");
    completion_unit_test_step.dependOn(&run_completion_unit_tests.step);

    // Shell tab-completion routing tests (pipeline/list context and limits)
    const tab_completion_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_tab_completion_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    tab_completion_test_module.addImport("compat", compat_module);
    tab_completion_test_module.link_libc = true;
    const tab_completion_tests = b.addTest(.{
        .root_module = tab_completion_test_module,
    });
    const run_tab_completion_tests = b.addRunArtifact(tab_completion_tests);
    const tab_completion_test_step = b.step("test-tab-completion", "Run shell tab-completion routing tests");
    tab_completion_test_step.dependOn(&run_tab_completion_tests.step);

    // Spawn/capture-output unit tests
    const spawn_test_module = b.createModule(.{
        .root_source_file = b.path("src/utils/spawn.zig"),
        .target = target,
        .optimize = optimize,
    });
    spawn_test_module.addImport("compat", compat_module);
    spawn_test_module.link_libc = true;
    const spawn_tests = b.addTest(.{
        .root_module = spawn_test_module,
    });
    const run_spawn_tests = b.addRunArtifact(spawn_tests);
    const spawn_test_step = b.step("test-spawn", "Run spawn/capture-output unit tests");
    spawn_test_step.dependOn(&run_spawn_tests.step);

    // Cross-platform process tests
    const process_test_module = b.createModule(.{
        .root_source_file = b.path("src/utils/process.zig"),
        .target = target,
        .optimize = optimize,
    });

    const process_tests = b.addTest(.{
        .root_module = process_test_module,
    });

    const run_process_tests = b.addRunArtifact(process_tests);
    const process_test_step = b.step("test-process", "Run cross-platform process tests");
    process_test_step.dependOn(&run_process_tests.step);

    // Builtin tests
    const builtin_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_builtins.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const builtin_tests = b.addTest(.{
        .root_module = builtin_test_module,
    });

    const run_builtin_tests = b.addRunArtifact(builtin_tests);
    bindDenBinary(run_builtin_tests, install_den, den_bin);
    const builtin_test_step = b.step("test-builtins", "Run builtin command tests");
    builtin_test_step.dependOn(&run_builtin_tests.step);

    // History tests
    const history_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_history.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const history_tests = b.addTest(.{
        .root_module = history_test_module,
    });

    const run_history_tests = b.addRunArtifact(history_tests);
    bindDenBinary(run_history_tests, install_den, den_bin);
    const history_test_step = b.step("test-history", "Run history tests");
    history_test_step.dependOn(&run_history_tests.step);

    // History store unit tests (load/save ordering, persistence)
    const history_store_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_history_store_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    history_store_test_module.addImport("windows_compat", windows_compat_module);
    history_store_test_module.link_libc = true;
    const history_store_tests = b.addTest(.{
        .root_module = history_store_test_module,
    });
    const run_history_store_tests = b.addRunArtifact(history_store_tests);
    const history_store_test_step = b.step("test-history-store", "Run history store unit tests");
    history_store_test_step.dependOn(&run_history_store_tests.step);

    // Alias tests
    const alias_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_alias.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const alias_tests = b.addTest(.{
        .root_module = alias_test_module,
    });

    const run_alias_tests = b.addRunArtifact(alias_tests);
    bindDenBinary(run_alias_tests, install_den, den_bin);
    const alias_test_step = b.step("test-alias", "Run alias tests");
    alias_test_step.dependOn(&run_alias_tests.step);

    // Suffix alias tests (zsh-style)
    const suffix_alias_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_suffix_alias.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const suffix_alias_tests = b.addTest(.{
        .root_module = suffix_alias_test_module,
    });

    const run_suffix_alias_tests = b.addRunArtifact(suffix_alias_tests);
    bindDenBinary(run_suffix_alias_tests, install_den, den_bin);
    const suffix_alias_test_step = b.step("test-suffix-alias", "Run suffix alias tests");
    suffix_alias_test_step.dependOn(&run_suffix_alias_tests.step);

    // Job control tests
    const job_control_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_job_control.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const job_control_tests = b.addTest(.{
        .root_module = job_control_test_module,
    });

    const run_job_control_tests = b.addRunArtifact(job_control_tests);
    bindDenBinary(run_job_control_tests, install_den, den_bin);
    const job_control_test_step = b.step("test-job-control", "Run job control tests");
    job_control_test_step.dependOn(&run_job_control_tests.step);

    // Completion tests
    const completion_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_completion.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const completion_tests = b.addTest(.{
        .root_module = completion_test_module,
    });

    const run_completion_tests = b.addRunArtifact(completion_tests);
    const completion_test_step = b.step("test-completion", "Run completion tests");
    completion_test_step.dependOn(&run_completion_tests.step);

    // Pipeline integration tests
    const pipeline_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_pipeline.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const pipeline_tests = b.addTest(.{
        .root_module = pipeline_test_module,
    });

    const run_pipeline_tests = b.addRunArtifact(pipeline_tests);
    bindDenBinary(run_pipeline_tests, install_den, den_bin);
    const pipeline_test_step = b.step("test-pipeline", "Run pipeline integration tests");
    pipeline_test_step.dependOn(&run_pipeline_tests.step);

    // Chaining integration tests
    const chaining_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_chaining.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const chaining_tests = b.addTest(.{
        .root_module = chaining_test_module,
    });

    const run_chaining_tests = b.addRunArtifact(chaining_tests);
    bindDenBinary(run_chaining_tests, install_den, den_bin);
    const chaining_test_step = b.step("test-chaining", "Run chaining integration tests");
    chaining_test_step.dependOn(&run_chaining_tests.step);

    // Compound commands (for/while/until/if/case, groups, subshells) run by
    // the den binary itself, so the binary must be built first.
    const compound_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_compound_commands.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const compound_tests = b.addTest(.{
        .root_module = compound_test_module,
    });

    const run_compound_tests = b.addRunArtifact(compound_tests);
    bindDenBinary(run_compound_tests, install_den, den_bin);
    const compound_test_step = b.step("test-compound", "Run compound command integration tests (den -c)");
    compound_test_step.dependOn(&run_compound_tests.step);

    // Scripting integration tests
    const scripting_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_scripting.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const scripting_tests = b.addTest(.{
        .root_module = scripting_test_module,
    });

    const run_scripting_tests = b.addRunArtifact(scripting_tests);
    bindDenBinary(run_scripting_tests, install_den, den_bin);
    const scripting_test_step = b.step("test-scripting", "Run scripting integration tests");
    scripting_test_step.dependOn(&run_scripting_tests.step);

    // CLI tests
    const cli_module = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_module.addImport("compat", compat_module);
    cli_module.addImport("windows_compat", windows_compat_module);
    cli_module.addImport("zunic", unicode);
    cli_module.addOptions("build_options", build_options);

    const cli_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_cli.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    cli_test_module.addImport("cli", cli_module);

    const cli_tests = b.addTest(.{
        .root_module = cli_test_module,
    });

    const run_cli_tests = b.addRunArtifact(cli_tests);
    const cli_test_step = b.step("test-cli", "Run CLI tests");
    cli_test_step.dependOn(&run_cli_tests.step);

    // Performance tests
    const performance_test_module = b.createModule(.{
        .root_source_file = b.path("tests/test_performance.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const performance_tests = b.addTest(.{
        .root_module = performance_test_module,
    });

    const run_performance_tests = b.addRunArtifact(performance_tests);
    bindDenBinary(run_performance_tests, install_den, den_bin);
    const performance_test_step = b.step("test-performance", "Run performance benchmark tests");
    performance_test_step.dependOn(&run_performance_tests.step);

    // LSP server, completion, hover, and diagnostics tests
    const lsp_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_lsp_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    lsp_test_module.addImport("windows_compat", windows_compat_module);
    const lsp_tests = b.addTest(.{
        .root_module = lsp_test_module,
    });
    const run_lsp_tests = b.addRunArtifact(lsp_tests);
    const lsp_test_step = b.step("test-lsp", "Run LSP server, completion, hover, and diagnostics tests");
    lsp_test_step.dependOn(&run_lsp_tests.step);

    // All tests combined (main test suite)
    const all_tests_step = b.step("test-all", "Run all test suites");
    all_tests_step.dependOn(&run_unit_tests.step);
    all_tests_step.dependOn(&run_plugin_tests.step);
    all_tests_step.dependOn(&run_interface_tests.step);
    all_tests_step.dependOn(&run_builtin_plugin_tests.step);
    all_tests_step.dependOn(&run_integration_tests.step);
    all_tests_step.dependOn(&run_discovery_tests.step);
    all_tests_step.dependOn(&run_api_tests.step);
    all_tests_step.dependOn(&run_hook_manager_tests.step);
    all_tests_step.dependOn(&run_builtin_hooks_tests.step);
    all_tests_step.dependOn(&run_theme_tests.step);
    all_tests_step.dependOn(&run_parser_tests.step);
    all_tests_step.dependOn(&run_tokenizer_tests.step);
    all_tests_step.dependOn(&run_test_utils_tests.step);
    all_tests_step.dependOn(&run_system_module_tests.step);
    all_tests_step.dependOn(&run_expansion_tests.step);
    all_tests_step.dependOn(&run_regression_tests.step);
    all_tests_step.dependOn(&run_fuzz_tests.step);
    all_tests_step.dependOn(&run_integration_e2e_tests.step);
    all_tests_step.dependOn(&run_e2e_tests.step);
    all_tests_step.dependOn(&run_cli_tests.step);
    all_tests_step.dependOn(&run_builtin_tests.step);
    all_tests_step.dependOn(&run_history_tests.step);
    all_tests_step.dependOn(&run_history_store_tests.step);
    all_tests_step.dependOn(&run_alias_tests.step);
    all_tests_step.dependOn(&run_job_control_tests.step);
    all_tests_step.dependOn(&run_completion_tests.step);
    all_tests_step.dependOn(&run_pipeline_tests.step);
    all_tests_step.dependOn(&run_chaining_tests.step);
    all_tests_step.dependOn(&run_compound_tests.step);
    all_tests_step.dependOn(&run_scripting_tests.step);
    all_tests_step.dependOn(&run_repl_tests.step);
    all_tests_step.dependOn(&run_shell_integration_tests.step);
    all_tests_step.dependOn(&run_operators_tests.step);
    all_tests_step.dependOn(&run_shell_options_tests.step);
    all_tests_step.dependOn(&run_history_expansion_tests.step);
    all_tests_step.dependOn(&run_context_completion_tests.step);
    all_tests_step.dependOn(&run_tab_completion_tests.step);
    all_tests_step.dependOn(&run_process_tests.step);
    all_tests_step.dependOn(&run_parser_regression_tests.step);
    all_tests_step.dependOn(&run_fuzzing_tests.step);
    all_tests_step.dependOn(&run_terminal_tests.step);
    all_tests_step.dependOn(&run_performance_tests.step);
    all_tests_step.dependOn(&run_lsp_tests.step);

    // New-feature subsystems (zsh compat, AI, sessions, WebAssembly)
    const features_test_module = b.createModule(.{
        .root_source_file = b.path("src/test_new_features.zig"),
        .target = target,
        .optimize = optimize,
    });
    features_test_module.addImport("compat", compat_module);
    const features_tests = b.addTest(.{ .root_module = features_test_module });
    const run_features_tests = b.addRunArtifact(features_tests);
    const features_test_step = b.step("test-features", "Run zsh/AI/session/wasm subsystem tests");
    features_test_step.dependOn(&run_features_tests.step);
    all_tests_step.dependOn(&run_features_tests.step);

    // ========================================
    // Profiling and Benchmarks
    // ========================================

    // Profiling CLI tool
    const profiling_cli_module = b.createModule(.{
        .root_source_file = b.path("src/profiling/cli.zig"),
        .target = target,
        .optimize = optimize,
    });

    profiling_cli_module.addImport("compat", compat_module);

    // Expose src/utils/io.zig as a module so profiling/cli.zig can import it
    // without reaching outside its own module's source path.
    const io_module = b.createModule(.{
        .root_source_file = b.path("src/utils/io.zig"),
        .target = target,
        .optimize = optimize,
    });
    profiling_cli_module.addImport("io", io_module);

    const profiling_cli = b.addExecutable(.{
        .name = "den-profile",
        .root_module = profiling_cli_module,
    });
    const install_profiling_cli = b.addInstallArtifact(profiling_cli, .{});
    const profile_cli_step = b.step("profile-cli", "Build the den-profile CLI tool");
    profile_cli_step.dependOn(&install_profiling_cli.step);

    // Benchmark executables
    const bench_step = b.step("bench", "Build all benchmarks");
    bench_step.dependOn(&install_profiling_cli.step);

    // Profiling module for benchmarks
    const profiling_module = b.createModule(.{
        .root_source_file = b.path("src/profiling.zig"),
        .target = target,
        .optimize = .fast,
    });
    profiling_module.addImport("compat", compat_module);

    // Startup benchmark
    const startup_bench_module = b.createModule(.{
        .root_source_file = b.path("bench/startup_bench.zig"),
        .target = target,
        .optimize = .fast,
    });
    startup_bench_module.addImport("profiling", profiling_module);

    const startup_bench = b.addExecutable(.{
        .name = "startup_bench",
        .root_module = startup_bench_module,
    });
    bench_step.dependOn(&b.addInstallArtifact(startup_bench, .{}).step);

    // Command execution benchmark
    const command_bench_module = b.createModule(.{
        .root_source_file = b.path("bench/command_exec_bench.zig"),
        .target = target,
        .optimize = .fast,
    });
    command_bench_module.addImport("profiling", profiling_module);

    const command_bench = b.addExecutable(.{
        .name = "command_exec_bench",
        .root_module = command_bench_module,
    });
    bench_step.dependOn(&b.addInstallArtifact(command_bench, .{}).step);

    // Completion benchmark
    const completion_bench_module = b.createModule(.{
        .root_source_file = b.path("bench/completion_bench.zig"),
        .target = target,
        .optimize = .fast,
    });
    completion_bench_module.addImport("profiling", profiling_module);

    const completion_bench = b.addExecutable(.{
        .name = "completion_bench",
        .root_module = completion_bench_module,
    });
    bench_step.dependOn(&b.addInstallArtifact(completion_bench, .{}).step);

    // History benchmark
    const history_bench_module = b.createModule(.{
        .root_source_file = b.path("bench/history_bench.zig"),
        .target = target,
        .optimize = .fast,
    });
    history_bench_module.addImport("profiling", profiling_module);

    const history_bench = b.addExecutable(.{
        .name = "history_bench",
        .root_module = history_bench_module,
    });
    bench_step.dependOn(&b.addInstallArtifact(history_bench, .{}).step);

    // Prompt rendering benchmark
    const prompt_bench_module = b.createModule(.{
        .root_source_file = b.path("bench/prompt_bench.zig"),
        .target = target,
        .optimize = .fast,
    });
    prompt_bench_module.addImport("profiling", profiling_module);

    const prompt_bench = b.addExecutable(.{
        .name = "prompt_bench",
        .root_module = prompt_bench_module,
    });
    bench_step.dependOn(&b.addInstallArtifact(prompt_bench, .{}).step);

    // Memory optimization benchmark
    const memory_module = b.createModule(.{
        .root_source_file = b.path("src/utils/memory.zig"),
        .target = target,
        .optimize = .fast,
    });

    const memory_bench_module = b.createModule(.{
        .root_source_file = b.path("bench/memory_bench.zig"),
        .target = target,
        .optimize = .fast,
    });
    memory_bench_module.addImport("profiling", profiling_module);
    memory_bench_module.addImport("memory", memory_module);

    const memory_bench = b.addExecutable(.{
        .name = "memory_bench",
        .root_module = memory_bench_module,
    });
    bench_step.dependOn(&b.addInstallArtifact(memory_bench, .{}).step);

    // CPU optimization benchmark
    const cpu_opt_module = b.createModule(.{
        .root_source_file = b.path("src/utils/cpu_opt.zig"),
        .target = target,
        .optimize = .fast,
    });

    const optimized_parser_module = b.createModule(.{
        .root_source_file = b.path("src/parser/optimized_parser.zig"),
        .target = target,
        .optimize = .fast,
    });

    const cpu_bench_module = b.createModule(.{
        .root_source_file = b.path("bench/cpu_bench.zig"),
        .target = target,
        .optimize = .fast,
    });
    cpu_bench_module.addImport("profiling", profiling_module);
    cpu_bench_module.addImport("cpu_opt", cpu_opt_module);
    cpu_bench_module.addImport("optimized_parser", optimized_parser_module);

    const cpu_bench = b.addExecutable(.{
        .name = "cpu_bench",
        .root_module = cpu_bench_module,
    });
    bench_step.dependOn(&b.addInstallArtifact(cpu_bench, .{}).step);

    // Concurrency benchmark
    const concurrency_module = b.createModule(.{
        .root_source_file = b.path("src/utils/concurrency.zig"),
        .target = target,
        .optimize = .fast,
    });
    concurrency_module.addImport("compat", compat_module);

    const parallel_discovery_module = b.createModule(.{
        .root_source_file = b.path("src/utils/parallel_discovery.zig"),
        .target = target,
        .optimize = .fast,
    });
    parallel_discovery_module.addImport("concurrency", concurrency_module);
    parallel_discovery_module.addImport("compat", compat_module);

    const concurrency_bench_module = b.createModule(.{
        .root_source_file = b.path("bench/concurrency_bench.zig"),
        .target = target,
        .optimize = .fast,
    });
    concurrency_bench_module.addImport("profiling", profiling_module);
    concurrency_bench_module.addImport("concurrency", concurrency_module);
    concurrency_bench_module.addImport("parallel_discovery", parallel_discovery_module);

    const concurrency_bench = b.addExecutable(.{
        .name = "concurrency_bench",
        .root_module = concurrency_bench_module,
    });
    bench_step.dependOn(&b.addInstallArtifact(concurrency_bench, .{}).step);

    // Profiler tests
    const profiler_test_module = b.createModule(.{
        .root_source_file = b.path("src/profiling/profiler.zig"),
        .target = target,
        .optimize = optimize,
    });
    profiler_test_module.addImport("compat", compat_module);

    const profiler_tests = b.addTest(.{
        .root_module = profiler_test_module,
    });

    const run_profiler_tests = b.addRunArtifact(profiler_tests);
    const profiler_test_step = b.step("test-profiler", "Run profiler tests");
    profiler_test_step.dependOn(&run_profiler_tests.step);

    // Benchmark tests
    const benchmark_test_module = b.createModule(.{
        .root_source_file = b.path("src/profiling/benchmarks.zig"),
        .target = target,
        .optimize = optimize,
    });
    benchmark_test_module.addImport("compat", compat_module);

    const benchmark_tests = b.addTest(.{
        .root_module = benchmark_test_module,
    });

    const run_benchmark_tests = b.addRunArtifact(benchmark_tests);
    const benchmark_test_step = b.step("test-benchmarks", "Run benchmark framework tests");
    benchmark_test_step.dependOn(&run_benchmark_tests.step);

    // Add profiler tests to all_tests
    all_tests_step.dependOn(&run_profiler_tests.step);
    all_tests_step.dependOn(&run_benchmark_tests.step);

    // Concurrency tests
    const concurrency_test_module = b.createModule(.{
        .root_source_file = b.path("src/utils/test_concurrency.zig"),
        .target = target,
        .optimize = optimize,
    });
    const concurrency_import_module = b.createModule(.{
        .root_source_file = b.path("src/utils/concurrency.zig"),
        .target = target,
        .optimize = optimize,
    });
    concurrency_import_module.addImport("compat", compat_module);

    const parallel_discovery_import_module = b.createModule(.{
        .root_source_file = b.path("src/utils/parallel_discovery.zig"),
        .target = target,
        .optimize = optimize,
    });
    parallel_discovery_import_module.addImport("compat", compat_module);
    parallel_discovery_import_module.addImport("concurrency", concurrency_import_module);

    concurrency_test_module.addImport("concurrency", concurrency_import_module);
    concurrency_test_module.addImport("parallel_discovery", parallel_discovery_import_module);

    const concurrency_tests = b.addTest(.{
        .root_module = concurrency_test_module,
    });

    const run_concurrency_tests = b.addRunArtifact(concurrency_tests);
    const concurrency_test_step = b.step("test-concurrency", "Run concurrency tests");
    concurrency_test_step.dependOn(&run_concurrency_tests.step);

    // Add to all tests
    all_tests_step.dependOn(&run_concurrency_tests.step);

    // Suites that declare a `test-*` step but were never reached from test-all,
    // so nothing ever compiled them. test-modules and test-prompt had both
    // rotted into compile errors while unreachable here. `test-runner` stays
    // out on purpose: it is the den-test executable, which shells out to
    // `zig build <step>` and would recurse.
    all_tests_step.dependOn(&run_module_tests.step);
    all_tests_step.dependOn(&run_prompt_tests.step);
    all_tests_step.dependOn(&run_completion_unit_tests.step);
    all_tests_step.dependOn(&run_spawn_tests.step);
    all_tests_step.dependOn(&run_suffix_alias_tests.step);
    all_tests_step.dependOn(&run_pantry_tests.step);

    // ==================== Examples ====================

    // Create utils module for examples
    const utils_module = b.createModule(.{
        .root_source_file = b.path("src/utils.zig"),
        .target = target,
        .optimize = optimize,
    });
    utils_module.addImport("compat", compat_module);

    // Logging example
    const logging_example_module = b.createModule(.{
        .root_source_file = b.path("examples/logging_example.zig"),
        .target = target,
        .optimize = optimize,
    });
    logging_example_module.addImport("utils", utils_module);

    const logging_example = b.addExecutable(.{
        .name = "logging_example",
        .root_module = logging_example_module,
    });

    const run_logging_example = b.addRunArtifact(logging_example);
    const logging_example_step = b.step("example-logging", "Run logging example");
    logging_example_step.dependOn(&run_logging_example.step);

    // ANSI/Terminal example
    const ansi_example_module = b.createModule(.{
        .root_source_file = b.path("examples/ansi_example.zig"),
        .target = target,
        .optimize = optimize,
    });
    ansi_example_module.addImport("utils", utils_module);

    const ansi_example = b.addExecutable(.{
        .name = "ansi_example",
        .root_module = ansi_example_module,
    });

    const run_ansi_example = b.addRunArtifact(ansi_example);
    const ansi_example_step = b.step("example-ansi", "Run ANSI/Terminal example");
    ansi_example_step.dependOn(&run_ansi_example.step);

    // ==================== libghostty-vt Integration (Lazy) ====================
    // Kept lazy so default `zig build` / `zig build release-target` never pulls
    // libghostty-vt into the lean `den` shell binary (~1.9 MB, ~2.4 ms start).
    const vt_test_step = b.step("test-vt", "Run libghostty-vt virtual-terminal editor & prompt tests");
    const dend_step = b.step("dend", "Build dend persistent PTY + libghostty-vt session daemon");
    if (b.lazyDependency("ghostty", .{
        .target = target,
        .optimize = optimize,
        .@"emit-lib-vt" = true,
        .@"emit-exe" = false,
        .@"emit-docs" = false,
        .@"emit-themes" = false,
        .@"emit-terminfo" = false,
        .@"emit-termcap" = false,
        .i18n = false,
        .simd = false,
    })) |ghostty_dep| {
        const ghostty_vt_mod = ghostty_dep.module("ghostty-vt");

        const vt_test_mod = b.createModule(.{
            .root_source_file = b.path("src/test_vt_root.zig"),
            .target = target,
            .optimize = optimize,
        });
        vt_test_mod.link_libc = true;
        vt_test_mod.addImport("ghostty-vt", ghostty_vt_mod);
        vt_test_mod.addImport("compat", compat_module);
        vt_test_mod.addImport("zunic", unicode);
        vt_test_mod.addImport("windows_compat", windows_compat_module);

        const vt_tests = b.addTest(.{
            .name = "vt-editor-tests",
            .root_module = vt_test_mod,
        });
        const run_vt_tests = b.addRunArtifact(vt_tests);
        vt_test_step.dependOn(&run_vt_tests.step);

        // `dend` persistent PTY + libghostty-vt session daemon (separate lean binary)
        const dend_mod = b.createModule(.{
            .root_source_file = b.path("src/dend_main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .unwind_tables = if (omit_unwind) .none else null,
            .omit_frame_pointer = if (omit_unwind) true else null,
        });
        dend_mod.link_libc = true;
        dend_mod.addImport("ghostty-vt", ghostty_vt_mod);

        const dend_exe = b.addExecutable(.{
            .name = "dend",
            .root_module = dend_mod,
        });
        if (is_release) {
            dend_exe.link_gc_sections = true;
            dend_exe.discard_local_symbols = true;
            dend_exe.dead_strip_dylibs = true;
        }
        const install_dend = b.addInstallArtifact(dend_exe, .{});
        dend_step.dependOn(&install_dend.step);
    }
}
