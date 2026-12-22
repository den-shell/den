# Changelog

## v0.4.1 - 2026-12-22

- fix(build): keep unwind tables on Windows release targets for SEH (949cdb8)

## v0.4.0 - 2026-12-22

- fix(build): link libc for test-context-completion on Linux (fe07a9c)
- docs: document pantry-env builtin and CLI flags, refresh pantry.lock (fbba512)
- test(pantry): add E2E test for zero-fork LRU cache and manifest invalidation (e78e851)
- feat(completion): add context completion for pantry-env, pantry, and den flags (2c62c8f)
- feat(pantry): add LRU report cache and pre-prompt manifest freshness check (86ed727)
- fix(windows): support nullable SetEnvironmentVariableA and cross-platform spawn stdio (aa8f336)
- ci(test): run test-pantry in GitHub Actions test workflow (04f2577)
- fix(help): document pantry-env in help output and compute builtin count (ccc15fa)
- docs: document optional Pantry integration and pantry-env builtin (66c55c5)
- test(pantry): add hermetic E2E test suite for Pantry integration (ce63f98)
- feat(prompt): add {pantry} placeholder for active Pantry project (022ae56)
- feat(shell): wire Pantry lifecycle, CLI flags, and pantry-env builtin (64e3b51)
- feat(pantry): add native optional Pantry manager for system deps (a28396d)
- feat(config): add optional pantry configuration section and validation (ee20431)
- fix(spawn): avoid closing stdio or shared fds after dup2 (598e2e4)
- style(docs): refine Fox-in-Den logo assets, warm ember theme, and unified code-group UI (667915f)
- feat(docs): launch den-shell.org site with custom BunPress theme and push-to-deploy CI (ae9a26f)

## v0.3.1 - 2026-12-10

- fix(concurrency): synchronize ThreadPool.waitIdle under queue mutex to prevent early return race (47b2ca4)
- perf(ci): tighten performance budgets, add external spawn and binary size gates, and update docs (8c65f40)
- perf(build): drop release unwind tables, local symbols, and 256 KB sigaltstack TLS (52d6182)
- perf(executor): add posix_spawnp fast path and stack argv for external commands (09ad776)
- perf(startup): make getcwd lazy for non-glob commands and use IO.eprint in upgrade (8401059)
- perf(memory): slim Shell stack footprint and lazily allocate history, ThreadPool, and interactive subsystems (7a0117e)
- docs: update README and benchmarks with v0.3.0 measurements, 163 builtins, and fixed links (bcb45b2)

## v0.3.0 - 2026-12-10

- fix(tests): resolve /tmp canonically in test_shell_features.sh for Linux and macOS (97562a6)
- fix(build): link libc explicitly for integration test modules on Linux (366cf2e)
- fix(windows): guard heredoc target_fd and HOST_NAME_MAX for Windows cross-compilation (4ceed04)
- fix(builtins): use std.os.linux.statx for ls owner lookup on Linux (5b79198)
- chore(build): default musl release-target to static, add LSP tests, trim default install, and expand CI test suites (1180a4b)
- refactor(arch): remove broken dead modules and fix child job-control SIGTTOU ordering (a087427)
- fix(compat): fix zsh qualifier/tilde boundaries and stdlib bench.den/math.den (77c486b)
- fix(plugins): fix PluginRegistry/API UAFs, HookManager async threads, ModuleRegistry, system.zig, ThreadPool, and Profiler (706017c)
- fix(lsp): cap Content-Length, fix leaks/panics, UTF-16 positions, and diagnostic false positives (11ee33b)
- fix(prompt): wire AsyncGitFetcher, fix wall-clock time, zunic visibleWidth, GitModule worktrees/packed-refs, and SystemInfo (e52f0e6)
- feat(upgrade): add non-blocking update checks, startup upgrade prompt, TTY version hint, and non-interactive/heredoc/PATH fixes (0693d51)
- fix(history): add flock locking, 0o600 permissions, tail load, epoch clock, and explicit config in tests (6fa0e07)
- fix(completion): fix iterator aliasing, root '/' paths, context timeouts, syntax highlighting, and typo correction (775d833)
- fix(terminal): distinguish EOF from timeout, restore raw mode on signals, shrink LineEditor, and fix CSI/UTF-8 editing (1839dc9)
- fix(parser): protect quoted braces from brace expansion (9739f56)
- fix(builtins): harden tree, ls, dev/macos/monitoring, import_zsh, hash, and structured data builtins (5b6f159)
- fix(builtins): enforce restricted shell checks, unify dispatch, and fix builtin/IPv6 panics (f502a69)
- fix(jobs): implement process-group/TTY job control, signal handling, and spawn safety (9e8711d)
- fix(executor): fix prefix assignments in chains, pipeline errexit/ERR, let/mut hijacking, and memory leaks (913d6dd)
- fix(redirection): fix custom FDs, dup2 self-close, SavedFds collisions, and atomic noclobber (e5c793e)
- fix(printf): replace STDOUT pipe with in-memory buffer, enforce readonly/restricted, and fix overflows (647ec24)
- fix(scripting): fix ControlFlowExecutor quoting/arrays/braces/C-for and Value filesize/compare/Closure leaks (4c363dc)
- fix(parser): fix tokenizer/parser leaks, nested quoting, heredocs, fast-path drops, and collectCommand (d0cf1c3)
- fix(glob): fix extglob infinite recursion, POSIX classes, ReDoS, and regex quantifiers (c0889c0)
- fix(arithmetic): fix short-circuiting, local var writes, trailing tokens, base 37-64, and depth limit (d06f394)
- fix(expansion): fix operator precedence, longest-match replace, process-sub leaks, dynamic buffers, and OOM UB (2515de6)
- fix(scripting): fix FunctionManager UAF/FUNCNAME, ScriptManager UAF/validation, and typed-param OOB (617627f)
- fix(brace): fix stack/integer overflows, enforce global budget, and fix for ranges (aa83d0d)
- fix(loadable): fix stack buffer overflow and partial-OOM UB in LoadableBuiltins (c799fcb)
- fix(wasm): harden WASM bounds checks, 32-bit ops, division traps, and resource caps (7ef3a2e)
- fix(builtins): fix explore static-literal free, piped TTY mode, and empty JSON panic (6a9e662)
- fix(security): harden ai completion, http builtin, upgrade.zig, and uuid CSPRNG (ab1057a)
- chore(release): migrate release workflow to Pantry and remove scripts/release.sh (d081883)
- fix(builtins): eliminate command injection and fix env -i, par-each, generate, watch, and time (a8af88e)
- fix(config): block untrusted CWD auto-load, restore hot-reload, fix JSONC, and free config arenas (739a3c6)
- fix(cli): stop flag parsing at subcommands, fix truncation/exit codes, and authenticate --serve (8fcc10b)
- fix(heredoc): eliminate command injection and pipe-buffer deadlocks (a6ca05d)
- fix(shell): guard ERR trap re-entrancy and clone hook/trap slices (1dd84d5)
- fix(expansion): prevent expandCommand double-free, remove 1KB truncation, and sync alias quoted_args (05c894f)
- fix(shell): drop setgid/setuid privileges early and fail closed (f10b8c1)
- chore(repo): clean up package.json and CLAUDE.md for Zig codebase (678d0dd)
- chore(ci): clean up buddy-bot, integration, and performance workflows (0d32d2d)
- chore(repo): remove committed main binary and obsolete renovate config (df875e8)
- fix(scripts): repair test-all.sh exit handling and run full Zig test suite (4d30229)
- fix(release): align installers and Formula with release archives and verify SHA-256 (7fd44d5)
- fix(scripts): harden uninstall.sh /etc/shells and PATH cleanup (3341dee)
- fix: include license notices in local Den archives (8f07665)
- fix: link terminal Unicode data in shell test targets (23fdd3c)
- fix: edit terminal graphemes as whole characters (191e04f)
- fix: return the interactive shell exit status (d805bad)
- fix: redraw embedded prompts from their terminal position (5dcfc5b)
- fix: use the Linux kernel ABI for terminal modes (5ebd8e4)
- test: check compound directory markers in a real PTY (487ce95)
- feat: report terminal directory changes within command chains (8bd50e3)
- feat: report the working directory before shell prompts (46e7dba)
- fix: preserve positional arguments after -c (66f77de)
- fix: accept grouped login shell flags (0d5637d)
- fix: evaluate negated bracket conditions correctly (5325f19)

[Compare changes](https://github.com/den-shell/den/compare/v0.2.3...v0.2.4)

## 💥 Breaking Changes

- refactor(editor)!: dispatch every key through the keymap ([d839d84](https://github.com/den-shell/den/commit/d839d84)) _(by glennmichael123)_

## 🚀 Features

- **shell**: report prompt and command activity to terminals ([983e31d](https://github.com/den-shell/den/commit/983e31d)) _(by Chris)_
- **cli**: den import-zsh, to carry a zsh setup across ([2a4f89c](https://github.com/den-shell/den/commit/2a4f89c)) _(by glennmichael123)_
- **shell**: run startup files for every kind of shell, not just interactive ([e87997a](https://github.com/den-shell/den/commit/e87997a)) _(by glennmichael123)_
- **builtins**: one canonical list of builtin names ([5bbef05](https://github.com/den-shell/den/commit/5bbef05)) _(by glennmichael123)_
- **shell**: autoload, resolved from fpath on first use ([2ace02d](https://github.com/den-shell/den/commit/2ace02d)) _(by glennmichael123)_
- **shell**: compinit, zmodload, emulate and friends ([e5f42ec](https://github.com/den-shell/den/commit/e5f42ec)) _(by glennmichael123)_
- **compat**: version comparison for is-at-least ([85e5d83](https://github.com/den-shell/den/commit/85e5d83)) _(by glennmichael123)_
- **shell**: add-zsh-hook ([6af4832](https://github.com/den-shell/den/commit/6af4832)) _(by glennmichael123)_
- **shell**: preexec and zshexit hooks ([2f71e9a](https://github.com/den-shell/den/commit/2f71e9a)) _(by glennmichael123)_
- **shell**: the zstyle builtin ([4ac2af9](https://github.com/den-shell/den/commit/4ac2af9)) _(by glennmichael123)_
- **compat**: add the zstyle database ([c82380e](https://github.com/den-shell/den/commit/c82380e)) _(by glennmichael123)_
- **shell**: zle -N, shell functions as widgets ([7b380da](https://github.com/den-shell/den/commit/7b380da)) _(by glennmichael123)_
- **editor**: numeric arguments, in both modes ([7893ed3](https://github.com/den-shell/den/commit/7893ed3)) _(by glennmichael123)_
- **editor**: yank-pop and redo ([f755cff](https://github.com/den-shell/den/commit/f755cff)) _(by glennmichael123)_
- **editor**: vi marks and the . repeat ([83c997c](https://github.com/den-shell/den/commit/83c997c)) _(by glennmichael123)_
- **editor**: vi character searches and text objects ([03b6f9f](https://github.com/den-shell/den/commit/03b6f9f)) _(by glennmichael123)_
- **editor**: vi operator-motion pairs ([017ba02](https://github.com/den-shell/den/commit/017ba02)) _(by glennmichael123)_
- **editor**: honour vi numeric counts through the keymap ([74957af](https://github.com/den-shell/den/commit/74957af)) _(by glennmichael123)_
- **config**: apply keybindings.custom ([2f0860d](https://github.com/den-shell/den/commit/2f0860d)) _(by glennmichael123)_
- **shell**: add the bindkey builtin ([042f1d2](https://github.com/den-shell/den/commit/042f1d2)) _(by glennmichael123)_
- **editor**: support macro key bindings ([09b320f](https://github.com/den-shell/den/commit/09b320f)) _(by glennmichael123)_
- **editor**: probe the keymap ahead of the built-in key handling ([839380c](https://github.com/den-shell/den/commit/839380c)) _(by glennmichael123)_
- **editor**: add invokeWidget dispatch, and fix a Ctrl+U hang it exposed ([d69e785](https://github.com/den-shell/den/commit/d69e785)) _(by glennmichael123)_
- **editor**: add keymap storage and comptime default keybindings ([0f81c6e](https://github.com/den-shell/den/commit/0f81c6e)) _(by glennmichael123)_
- **compat**: add zsh bindkey key-spec parser ([262e70e](https://github.com/den-shell/den/commit/262e70e)) _(by glennmichael123)_
- **editor**: honour config.keybindings.mode ([20079e1](https://github.com/den-shell/den/commit/20079e1)) _(by glennmichael123)_
- **parser**: know where lists, pipelines and compound commands end ([9ab85da](https://github.com/den-shell/den/commit/9ab85da)) _(by Chris)_

## 🐛 Bug Fixes

- **release**: restore Windows shell builds ([528b964](https://github.com/den-shell/den/commit/528b964)) _(by Chris)_
- **expansion**: $@ and $* with the default and alternative operators ([ca862f0](https://github.com/den-shell/den/commit/ca862f0)) _(by glennmichael123)_
- **expansion**: "$@" expands to one field per parameter ([8f2f2c5](https://github.com/den-shell/den/commit/8f2f2c5)) _(by glennmichael123)_
- **expansion**: slice the positional parameters ([c8f2ac3](https://github.com/den-shell/den/commit/c8f2ac3)) _(by glennmichael123)_
- **io**: don't write to stdout from a test binary ([5ebe0d6](https://github.com/den-shell/den/commit/5ebe0d6)) _(by glennmichael123)_
- **shell**: backtick substitution in a bare assignment ([65b4caf](https://github.com/den-shell/den/commit/65b4caf)) _(by glennmichael123)_
- **expansion**: parameter operators whose word contains a colon ([d492d1b](https://github.com/den-shell/den/commit/d492d1b)) _(by glennmichael123)_
- **tokenizer**: don't escape single-quoted $ inside a substitution ([4739ea6](https://github.com/den-shell/den/commit/4739ea6)) _(by glennmichael123)_
- **build**: compile the plugin API test suite ([4a0f3a2](https://github.com/den-shell/den/commit/4a0f3a2)) _(by glennmichael123)_
- **build**: make test-modules and test-prompt compile again ([eb434ae](https://github.com/den-shell/den/commit/eb434ae)) _(by glennmichael123)_
- **help**: one listing, and per-topic help is reachable ([7507289](https://github.com/den-shell/den/commit/7507289)) _(by glennmichael123)_
- **scripting**: for and case run their substitutions in den ([90d46d9](https://github.com/den-shell/den/commit/90d46d9)) _(by glennmichael123)_
- **completion**: Tab offers builtins, not only what is on PATH ([8d3cb2b](https://github.com/den-shell/den/commit/8d3cb2b)) _(by glennmichael123)_
- **builtins**: kill signal names, alias status, grep colour ([61cfcc5](https://github.com/den-shell/den/commit/61cfcc5)) _(by glennmichael123)_
- **parser**: single quotes suppress backticks, stray parens are an error ([7f6b46b](https://github.com/den-shell/den/commit/7f6b46b)) _(by glennmichael123)_
- **exec**: negation anywhere, and 126 for what cannot be executed ([ebb4e20](https://github.com/den-shell/den/commit/ebb4e20)) _(by glennmichael123)_
- **shell**: set -f disables globbing, and set -euo pipefail works ([0acefea](https://github.com/den-shell/den/commit/0acefea)) _(by glennmichael123)_
- **shell**: malformed function definitions no longer crash ([6712e63](https://github.com/den-shell/den/commit/6712e63)) _(by glennmichael123)_
- **expansion**: an invalid brace range no longer recurses forever ([6f7d967](https://github.com/den-shell/den/commit/6f7d967)) _(by glennmichael123)_
- **scripting**: run the command sharing a function's line ([b5d5f5a](https://github.com/den-shell/den/commit/b5d5f5a)) _(by glennmichael123)_
- **shell**: array assignment anywhere a command can appear ([c46aca6](https://github.com/den-shell/den/commit/c46aca6)) _(by glennmichael123)_
- **parser**: scan name=(...) as a single word ([aece8bf](https://github.com/den-shell/den/commit/aece8bf)) _(by glennmichael123)_
- **shell**: expand array assignment elements ([4255f6c](https://github.com/den-shell/den/commit/4255f6c)) _(by glennmichael123)_
- **exec**: a failed redirection must not exit the shell ([e7dc3fa](https://github.com/den-shell/den/commit/e7dc3fa)) _(by glennmichael123)_
- **parser**: 2>> appends stderr instead of failing to parse ([05b88f5](https://github.com/den-shell/den/commit/05b88f5)) _(by glennmichael123)_
- **shell**: redirect shell builtins through the shared code ([324ec1e](https://github.com/den-shell/den/commit/324ec1e)) _(by glennmichael123)_
- **editor**: recover a key sequence that matches nothing ([0b94a9c](https://github.com/den-shell/den/commit/0b94a9c)) _(by glennmichael123)_
- **jobs**: a backgrounded list reports the status of what it ran ([078f5b6](https://github.com/den-shell/den/commit/078f5b6)) _(by glennmichael123)_
- **jobs**: make background jobs and wait behave like zsh ([1fc0905](https://github.com/den-shell/den/commit/1fc0905)) _(by glennmichael123)_
- **shell**: expand a chained alias all the way ([ef00127](https://github.com/den-shell/den/commit/ef00127)) _(by glennmichael123)_
- **executor**: recognise every shell-level builtin, not a stale copy ([127e274](https://github.com/den-shell/den/commit/127e274)) _(by glennmichael123)_
- **editor**: record and replay real editing commands in macros ([4322993](https://github.com/den-shell/den/commit/4322993)) _(by glennmichael123)_
- **editor**: give an unbound key its own widget ([10f9e42](https://github.com/den-shell/den/commit/10f9e42)) _(by glennmichael123)_
- **ci**: the Tests workflow passes again ([5907d1d](https://github.com/den-shell/den/commit/5907d1d)) _(by Chris)_
- **line-editor**: paste is literal input, and typed-ahead input is kept ([bd8a955](https://github.com/den-shell/den/commit/bd8a955)) _(by Chris)_
- **line-editor**: highlight the line without changing it ([53be872](https://github.com/den-shell/den/commit/53be872)) _(by Chris)_
- **executor**: no "did you mean" for reserved words, and each name once ([63cefdb](https://github.com/den-shell/den/commit/63cefdb)) _(by Chris)_
- **shell**: run compound commands anywhere in a list or pipeline ([e51c848](https://github.com/den-shell/den/commit/e51c848)) _(by Chris)_
- **docs**: point the config at the package that exists, and at the right key ([376f7d7](https://github.com/den-shell/den/commit/376f7d7)) _(by Chris)_

## ♻️ Code Refactoring

- **scripting**: for loops share the "$@" field logic ([7972e63](https://github.com/den-shell/den/commit/7972e63)) _(by glennmichael123)_
- **builtins**: every inventory reads the canonical list ([c227a71](https://github.com/den-shell/den/commit/c227a71)) _(by glennmichael123)_
- **shell**: share the word-expansion pipeline ([71c4284](https://github.com/den-shell/den/commit/71c4284)) _(by glennmichael123)_
- **editor**: route all input through nextByte ([989ea92](https://github.com/den-shell/den/commit/989ea92)) _(by glennmichael123)_
- **editor**: extract acceptLine and add test seams ([07c11fb](https://github.com/den-shell/den/commit/07c11fb)) _(by glennmichael123)_
- **scripting**: read multi-line input one complete command at a time ([855d89a](https://github.com/den-shell/den/commit/855d89a)) _(by Chris)_

## 📚 Documentation

- which startup file a setting belongs in ([797454c](https://github.com/den-shell/den/commit/797454c)) _(by glennmichael123)_
- point contributors at where builtins actually live ([dd8c7d3](https://github.com/den-shell/den/commit/dd8c7d3)) _(by glennmichael123)_
- **help**: a line for every builtin, and honest about the stubs ([64018cc](https://github.com/den-shell/den/commit/64018cc)) _(by glennmichael123)_
- document the zsh startup preamble ([da830c8](https://github.com/den-shell/den/commit/da830c8)) _(by glennmichael123)_
- document zstyle, and what it does not do ([c4ae1ce](https://github.com/den-shell/den/commit/c4ae1ce)) _(by glennmichael123)_
- zle -N is implemented ([4c1aa20](https://github.com/den-shell/den/commit/4c1aa20)) _(by glennmichael123)_
- correct the menu and numeric-count behaviour ([bdbb8af](https://github.com/den-shell/den/commit/bdbb8af)) _(by glennmichael123)_
- document bindkey ([eb0fea6](https://github.com/den-shell/den/commit/eb0fea6)) _(by glennmichael123)_

## 🧪 Tests

- **build**: bind behavioural suites to the den binary they exercise ([c58d48a](https://github.com/den-shell/den/commit/c58d48a)) _(by glennmichael123)_
- **build**: reach the five orphaned suites from test-all ([17f170d](https://github.com/den-shell/den/commit/17f170d)) _(by glennmichael123)_
- **builtins**: keep help and the builtin list in agreement ([469ca8d](https://github.com/den-shell/den/commit/469ca8d)) _(by glennmichael123)_
- **builtins**: cover builtin completion and the listings ([712f09c](https://github.com/den-shell/den/commit/712f09c)) _(by glennmichael123)_
- the remaining 317 tests now run den, not /bin/sh ([844344b](https://github.com/den-shell/den/commit/844344b)) _(by glennmichael123)_
- **utils**: give the den fixture the surface the sh one had ([d807667](https://github.com/den-shell/den/commit/d807667)) _(by glennmichael123)_
- **fuzzing**: generate inputs instead of listing them ([8750871](https://github.com/den-shell/den/commit/8750871)) _(by glennmichael123)_
- **utils**: a hung den fails the suite instead of blocking it ([96b969f](https://github.com/den-shell/den/commit/96b969f)) _(by glennmichael123)_
- **fuzzing**: run den, and fail on a crash ([3d9f61d](https://github.com/den-shell/den/commit/3d9f61d)) _(by glennmichael123)_
- **utils**: den fixtures share one spawn, and report a crash ([88714cc](https://github.com/den-shell/den/commit/88714cc)) _(by glennmichael123)_
- **builtins**: cover function definitions in a script file ([bf762e2](https://github.com/den-shell/den/commit/bf762e2)) _(by glennmichael123)_
- **builtins**: cover array assignment as a chain segment ([6deb300](https://github.com/den-shell/den/commit/6deb300)) _(by glennmichael123)_
- **builtins**: cover array element expansion ([ef1bd30](https://github.com/den-shell/den/commit/ef1bd30)) _(by glennmichael123)_
- **builtins**: cover redirection on the shell-builtin path ([346df5e](https://github.com/den-shell/den/commit/346df5e)) _(by glennmichael123)_
- **builtins**: cover autoload ([5308850](https://github.com/den-shell/den/commit/5308850)) _(by glennmichael123)_
- **history**: drive den, hermetically ([72dd082](https://github.com/den-shell/den/commit/72dd082)) _(by glennmichael123)_

## 🧹 Chores

- remove 21 files unreachable from every build root ([32b6677](https://github.com/den-shell/den/commit/32b6677)) _(by glennmichael123)_
- **prompt**: drop the dead prompt coordinator ([b96e32b](https://github.com/den-shell/den/commit/b96e32b)) _(by glennmichael123)_
- **shell**: list the zsh preamble builtins ([41795b7](https://github.com/den-shell/den/commit/41795b7)) _(by glennmichael123)_
- **shell**: list zstyle among the builtins ([669cf4a](https://github.com/den-shell/den/commit/669cf4a)) _(by glennmichael123)_
- remove the dead repl module ([28180d1](https://github.com/den-shell/den/commit/28180d1)) _(by glennmichael123)_
- **shell**: list bindkey and zle in the builtin inventories ([284536c](https://github.com/den-shell/den/commit/284536c)) _(by glennmichael123)_
- **zig**: build on zig 0.17.0-dev.2313 ([461d690](https://github.com/den-shell/den/commit/461d690)) _(by Chris)_
- **deps**: move to TypeScript 7 ([e754c15](https://github.com/den-shell/den/commit/e754c15)) _(by Chris)_

## 📄 Miscellaneous

- Merge origin/main into the bindkey work ([c3ca456](https://github.com/den-shell/den/commit/c3ca456)) _(by glennmichael123)_

## Contributors

- _Chris_
- _glennmichael123_

[Compare changes](https://github.com/den-shell/den/compare/v0.2.2...v0.2.3)

## 🚀 Features

- **prompt**: default {path} back to the full home-relative path ([083bf2c](https://github.com/den-shell/den/commit/083bf2c)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- **prompt**: show working-tree counts in the compact git segment ([925bf1b](https://github.com/den-shell/den/commit/925bf1b)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- **prompt**: robbyrussell-style git segment and leading arrow ([2e21c7c](https://github.com/den-shell/den/commit/2e21c7c)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- **prompt**: single-line prompt with basename-only path ([e88ff97](https://github.com/den-shell/den/commit/e88ff97)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- export DEN_VERSION ([23e6a6e](https://github.com/den-shell/den/commit/23e6a6e)) _(by Chris <chrisbreuer93@gmail.com>)_
- chpwd and precmd hooks ([8afc3e6](https://github.com/den-shell/den/commit/8afc3e6)) _(by Chris <chrisbreuer93@gmail.com>)_

## 🐛 Bug Fixes

- **shell**: a one-line function definition keeps its body ([adf78d5](https://github.com/den-shell/den/commit/adf78d5)) _(by Chris <chrisbreuer93@gmail.com>)_
- **shell**: a function's arguments reach its case, and eval carries functions ([740c73b](https://github.com/den-shell/den/commit/740c73b)) _(by Chris <chrisbreuer93@gmail.com>)_
- **prompt**: use the bun mascot instead of a dumpling ([d5287e4](https://github.com/den-shell/den/commit/d5287e4)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- **line-editor**: handle standalone escape ([eac756c](https://github.com/den-shell/den/commit/eac756c)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: recognize modified navigation keys ([55958f1](https://github.com/den-shell/den/commit/55958f1)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: support option-delete ([a08a4e6](https://github.com/den-shell/den/commit/a08a4e6)) _(by Chris <chrisbreuer93@gmail.com>)_
- **test-runner**: spawn through the shell's own helper ([bc14e50](https://github.com/den-shell/den/commit/bc14e50)) _(by Chris <chrisbreuer93@gmail.com>)_
- **grep**: hand regex patterns to the real grep ([e854ac1](https://github.com/den-shell/den/commit/e854ac1)) _(by Chris <chrisbreuer93@gmail.com>)_
- export DEN_VERSION to child processes ([a9ca9b8](https://github.com/den-shell/den/commit/a9ca9b8)) _(by Chris <chrisbreuer93@gmail.com>)_
- set PWD to this shell's working directory ([96dc11c](https://github.com/den-shell/den/commit/96dc11c)) _(by Chris <chrisbreuer93@gmail.com>)_
- stop a same-named directory from swallowing a command ([a436b1e](https://github.com/den-shell/den/commit/a436b1e)) _(by Chris <chrisbreuer93@gmail.com>)_
- run one-line control flow in sourced files ([86e9d20](https://github.com/den-shell/den/commit/86e9d20)) _(by Chris <chrisbreuer93@gmail.com>)_
- expand variables in substitution patterns ([cad7a67](https://github.com/den-shell/den/commit/cad7a67)) _(by Chris <chrisbreuer93@gmail.com>)_

## 📚 Documentation

- link the community as stacksjs.com/discord ([219f1a2](https://github.com/den-shell/den/commit/219f1a2)) _(by Chris <chrisbreuer93@gmail.com>)_

## 🧪 Tests

- **grep**: exercise the builtin rather than the alias ([da7b43b](https://github.com/den-shell/den/commit/da7b43b)) _(by Chris <chrisbreuer93@gmail.com>)_
- cover the auto-cd and PWD regressions ([3b653bd](https://github.com/den-shell/den/commit/3b653bd)) _(by Chris <chrisbreuer93@gmail.com>)_

## 🧹 Chores

- release v0.2.3 ([6d84189](https://github.com/den-shell/den/commit/6d84189)) _(by Chris <chrisbreuer93@gmail.com>)_

## Contributors

- _Chris <chrisbreuer93@gmail.com>_
- _glennmichael123 <gtorregosa@gmail.com>_

[Compare changes](https://github.com/den-shell/den/compare/v0.2.1...v0.2.2)

## 🚀 Features

- **release**: run the whole release on our own tooling ([4c48ea7](https://github.com/den-shell/den/commit/4c48ea7)) _(by Chris <chrisbreuer93@gmail.com>)_
- **completion**: rank command completions by recent use ([1478344](https://github.com/den-shell/den/commit/1478344)) _(by Chris <chrisbreuer93@gmail.com>)_

## 🐛 Bug Fixes

- **deps**: declare the Zig toolchain where pantry reads it ([d7c2d93](https://github.com/den-shell/den/commit/d7c2d93)) _(by Chris <chrisbreuer93@gmail.com>)_
- **history**: honour history.ignore_space ([127d074](https://github.com/den-shell/den/commit/127d074)) _(by Chris <chrisbreuer93@gmail.com>)_
- **completion**: offer symlinked executables ([fbd10af](https://github.com/den-shell/den/commit/fbd10af)) _(by Chris <chrisbreuer93@gmail.com>)_
- **suggestions**: keep ghost text on one row and match case-insensitively ([bc82239](https://github.com/den-shell/den/commit/bc82239)) _(by Chris <chrisbreuer93@gmail.com>)_
- **history**: stop shells from overwriting each other's history ([9376cfe](https://github.com/den-shell/den/commit/9376cfe)) _(by Chris <chrisbreuer93@gmail.com>)_
- **history**: rank suggestions by most recent run ([a8329e7](https://github.com/den-shell/den/commit/a8329e7)) _(by Chris <chrisbreuer93@gmail.com>)_
- **ci**: calibrate idle memory budgets ([2d42208](https://github.com/den-shell/den/commit/2d42208)) _(by Chris <chrisbreuer93@gmail.com>)_
- **prompt**: handle hostname EOF safely ([95e1458](https://github.com/den-shell/den/commit/95e1458)) _(by Chris <chrisbreuer93@gmail.com>)_
- **test**: link parser suite with libc ([b0bde95](https://github.com/den-shell/den/commit/b0bde95)) _(by Chris <chrisbreuer93@gmail.com>)_
- **completion**: stabilize equally ranked matches ([41a306e](https://github.com/den-shell/den/commit/41a306e)) _(by Chris <chrisbreuer93@gmail.com>)_
- **ci**: make performance probes portable ([9318565](https://github.com/den-shell/den/commit/9318565)) _(by Chris <chrisbreuer93@gmail.com>)_
- **ci**: align workflows with release toolchain ([6107332](https://github.com/den-shell/den/commit/6107332)) _(by Chris <chrisbreuer93@gmail.com>)_
- **test**: capture stdout in formatting cases ([75a0c00](https://github.com/den-shell/den/commit/75a0c00)) _(by Chris <chrisbreuer93@gmail.com>)_

## 🧪 Tests

- **terminal**: actually run the line editor's tests ([96cca46](https://github.com/den-shell/den/commit/96cca46)) _(by Chris <chrisbreuer93@gmail.com>)_

## 🤖 Continuous Integration

- install Zig with our own pantry action ([c4fa021](https://github.com/den-shell/den/commit/c4fa021)) _(by Chris <chrisbreuer93@gmail.com>)_

## 🧹 Chores

- release v0.2.2 ([279aa4e](https://github.com/den-shell/den/commit/279aa4e)) _(by Chris <chrisbreuer93@gmail.com>)_

## Contributors

- _Chris <chrisbreuer93@gmail.com>_

[Compare changes](https://github.com/den-shell/den/compare/v0.2.0...v0.2.1)

## 🚀 Features

- **cli**: add verified self-upgrades ([d081712](https://github.com/den-shell/den/commit/d081712)) _(by Chris <chrisbreuer93@gmail.com>)_

## 🐛 Bug Fixes

- **release**: derive binary version from manifest ([eb413cb](https://github.com/den-shell/den/commit/eb413cb)) _(by Chris <chrisbreuer93@gmail.com>)_
- **editor**: extend quoted completion prefixes ([0cc68b0](https://github.com/den-shell/den/commit/0cc68b0)) _(by Chris <chrisbreuer93@gmail.com>)_
- **editor**: preserve shell-aware navigation state ([596d811](https://github.com/den-shell/den/commit/596d811)) _(by Chris <chrisbreuer93@gmail.com>)_
- **completion**: support escaped directory paths ([11f2229](https://github.com/den-shell/den/commit/11f2229)) _(by Chris <chrisbreuer93@gmail.com>)_
- **completion**: respect shell command context ([87e0824](https://github.com/den-shell/den/commit/87e0824)) _(by Chris <chrisbreuer93@gmail.com>)_
- **completion**: honor case sensitivity ([13a4110](https://github.com/den-shell/den/commit/13a4110)) _(by Chris <chrisbreuer93@gmail.com>)_
- **editor**: refine completion selection ([48b12e5](https://github.com/den-shell/den/commit/48b12e5)) _(by Chris <chrisbreuer93@gmail.com>)_
- **completion**: normalize nested directory candidates ([b1979ac](https://github.com/den-shell/den/commit/b1979ac)) _(by Chris <chrisbreuer93@gmail.com>)_
- **history**: stabilize prefix navigation ([0996687](https://github.com/den-shell/den/commit/0996687)) _(by Chris <chrisbreuer93@gmail.com>)_
- **ci**: replace assets when updating releases ([83bbd2a](https://github.com/den-shell/den/commit/83bbd2a)) _(by Chris <chrisbreuer93@gmail.com>)_
- **release**: use maintained scoped tooling ([8e161af](https://github.com/den-shell/den/commit/8e161af)) _(by Chris <chrisbreuer93@gmail.com>)_

## 📚 Documentation

- **install**: document verified upgrades ([1b1a581](https://github.com/den-shell/den/commit/1b1a581)) _(by Chris <chrisbreuer93@gmail.com>)_

## 🧹 Chores

- release v0.2.1 ([64bf262](https://github.com/den-shell/den/commit/64bf262)) _(by Chris <chrisbreuer93@gmail.com>)_

## Contributors

- _Chris <chrisbreuer93@gmail.com>_

[Compare changes](https://github.com/den-shell/den/compare/v0.1.0...v0.2.0)

## 🚀 Features

- **builtins**: finish native ls implementation ([e88c122](https://github.com/den-shell/den/commit/e88c122)) _(by Chris <chrisbreuer93@gmail.com>)_
- process substitution as redirection target (< <(cmd)) ([68e535a](https://github.com/den-shell/den/commit/68e535a)) _(by Chris <chrisbreuer93@gmail.com>)_
- $'\cX' control-character escapes in ANSI-C quoting ([a31d6be](https://github.com/den-shell/den/commit/a31d6be)) _(by Chris <chrisbreuer93@gmail.com>)_
- negative-subscript array element assignment (a[-1]=x) ([de8b4bf](https://github.com/den-shell/den/commit/de8b4bf)) _(by Chris <chrisbreuer93@gmail.com>)_
- array literals with explicit [subscript]=value elements ([0ffd184](https://github.com/den-shell/den/commit/0ffd184)) _(by Chris <chrisbreuer93@gmail.com>)_
- test -t FD checks whether a descriptor is a terminal ([b2db861](https://github.com/den-shell/den/commit/b2db861)) _(by Chris <chrisbreuer93@gmail.com>)_
- sparse indexed arrays matching bash semantics ([8140948](https://github.com/den-shell/den/commit/8140948)) _(by Chris <chrisbreuer93@gmail.com>)_
- multi-segment glob expansion for wildcard directory components ([1a5863e](https://github.com/den-shell/den/commit/1a5863e)) _(by Chris <chrisbreuer93@gmail.com>)_
- Shift+Tab cycles completions in reverse ([189dc9f](https://github.com/den-shell/den/commit/189dc9f)) _(by Chris <chrisbreuer93@gmail.com>)_
- for loop without in iterates positional params ([1f4bada](https://github.com/den-shell/den/commit/1f4bada)) _(by Chris <chrisbreuer93@gmail.com>)_
- pattern substitution on array expansions ([eaf4138](https://github.com/den-shell/den/commit/eaf4138)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: grid-aware arrow navigation in completion menu ([b7813a0](https://github.com/den-shell/den/commit/b7813a0)) _(by Chris <chrisbreuer93@gmail.com>)_
- **prompt**: show home-relative path like ~/Code ([79e4c75](https://github.com/den-shell/den/commit/79e4c75)) _(by Chris <chrisbreuer93@gmail.com>)_
- **which**: report paths, aliases, functions and builtins ([6993ffd](https://github.com/den-shell/den/commit/6993ffd)) _(by Chris <chrisbreuer93@gmail.com>)_
- **shell**: build full macOS PATH from /etc/paths on startup ([dc47225](https://github.com/den-shell/den/commit/dc47225)) _(by Chris <chrisbreuer93@gmail.com>)_
- **prompt**: show Bun version via spawn.captureOutput ([2816735](https://github.com/den-shell/den/commit/2816735)) _(by Chris <chrisbreuer93@gmail.com>)_
- **prompt**: show working-tree git status via spawn.captureOutput ([3622f5e](https://github.com/den-shell/den/commit/3622f5e)) _(by Chris <chrisbreuer93@gmail.com>)_
- **shell**: gate startup/exit banner behind DEN_BANNER env var ([fae4e54](https://github.com/den-shell/den/commit/fae4e54)) _(by Chris <chrisbreuer93@gmail.com>)_
- **cli**: accept -l/--login/-i/--interactive flags for login-shell use ([f4565bf](https://github.com/den-shell/den/commit/f4565bf)) _(by Chris <chrisbreuer93@gmail.com>)_
- **history**: prefix-match command history on up/down arrows ([e759e30](https://github.com/den-shell/den/commit/e759e30)) _(by Chris <chrisbreuer93@gmail.com>)_
- **cd**: zsh-style manydots expansion (... -> ../..) for cd and auto-cd ([aeb994b](https://github.com/den-shell/den/commit/aeb994b)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: wrap-aware redraw for long and multi-row input ([b3db709](https://github.com/den-shell/den/commit/b3db709)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: wrap-aware redraw for long and multi-row input ([2ace566](https://github.com/den-shell/den/commit/2ace566)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: account for wide (CJK/emoji) character display width ([b75b999](https://github.com/den-shell/den/commit/b75b999)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: UTF-8-aware input, cursor movement, and deletion (#57) ([b3ce646](https://github.com/den-shell/den/commit/b3ce646)) _(by Chris <chrisbreuer93@gmail.com>)_ ([#57](https://github.com/den-shell/den/issues/57), [#57](https://github.com/den-shell/den/issues/57))
- **line-editor**: support bracketed paste mode (#55) ([fb0eada](https://github.com/den-shell/den/commit/fb0eada)) _(by Chris <chrisbreuer93@gmail.com>)_ ([#55](https://github.com/den-shell/den/issues/55), [#55](https://github.com/den-shell/den/issues/55))
- **line-editor**: add Ctrl+P / Ctrl+N history navigation (#53) ([5ec0ee9](https://github.com/den-shell/den/commit/5ec0ee9)) _(by Chris <chrisbreuer93@gmail.com>)_ ([#53](https://github.com/den-shell/den/issues/53), [#53](https://github.com/den-shell/den/issues/53))
- **shell**: zsh compat, AI completions, distributed sessions, WASM plugins ([5141002](https://github.com/den-shell/den/commit/5141002)) _(by Chris <chrisbreuer93@gmail.com>)_
- show low battery warning in prompt when below 10% ([23e0380](https://github.com/den-shell/den/commit/23e0380)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- source ~/.denrc at startup for interactive shells ([45471a3](https://github.com/den-shell/den/commit/45471a3)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- implement auto-cd (type directory name to cd into it) ([78a34b8](https://github.com/den-shell/den/commit/78a34b8)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- use zsh-style ➜ arrow instead of ❯ for prompt symbol ([a905289](https://github.com/den-shell/den/commit/a905289)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- git branch tab completion by reading .git/refs directly ([f02d9c3](https://github.com/den-shell/den/commit/f02d9c3)) _(by glennmichael123 <gtorregosa@gmail.com>)_

## 🐛 Bug Fixes

- **build**: restore cross-platform release binaries ([2765573](https://github.com/den-shell/den/commit/2765573)) _(by Chris <chrisbreuer93@gmail.com>)_
- **builtins**: correct mapfile/readarray to bash 4+ semantics ([fef07df](https://github.com/den-shell/den/commit/fef07df)) _(by Chris <chrisbreuer93@gmail.com>)_
- PIPESTATUS is set after every command, not just pipelines ([b85a36a](https://github.com/den-shell/den/commit/b85a36a)) _(by Chris <chrisbreuer93@gmail.com>)_
- case statement ;& and ;;& terminators in one-liners ([4b8e030](https://github.com/den-shell/den/commit/4b8e030)) _(by Chris <chrisbreuer93@gmail.com>)_
- ${#} expands to the positional-parameter count ([8afb4d8](https://github.com/den-shell/den/commit/8afb4d8)) _(by Chris <chrisbreuer93@gmail.com>)_
- printf integer precision (%.Nd minimum digits) ([0bac09c](https://github.com/den-shell/den/commit/0bac09c)) _(by Chris <chrisbreuer93@gmail.com>)_
- $'\\NNN' octal escapes in ANSI-C quoting ([1b6a7ea](https://github.com/den-shell/den/commit/1b6a7ea)) _(by Chris <chrisbreuer93@gmail.com>)_
- support **= power compound assignment in arithmetic ([61ffc9e](https://github.com/den-shell/den/commit/61ffc9e)) _(by Chris <chrisbreuer93@gmail.com>)_
- parameter expansion — non-colon operators, nested defaults, neg length ([3eaf601](https://github.com/den-shell/den/commit/3eaf601)) _(by Chris <chrisbreuer93@gmail.com>)_
- Ctrl+C redraws multi-line prompt without stair-stepping ([ff23c84](https://github.com/den-shell/den/commit/ff23c84)) _(by Chris <chrisbreuer93@gmail.com>)_
- make process.zig process-group helpers compile on pinned Zig ([f214249](https://github.com/den-shell/den/commit/f214249)) _(by Chris <chrisbreuer93@gmail.com>)_
- remove dead job-control wrappers, fix fd helpers in platform.zig ([a5f2b5d](https://github.com/den-shell/den/commit/a5f2b5d)) _(by Chris <chrisbreuer93@gmail.com>)_
- expand "$*" inside double quotes ([470f6a0](https://github.com/den-shell/den/commit/470f6a0)) _(by Chris <chrisbreuer93@gmail.com>)_
- ls only colorizes and columnizes for a terminal ([7c6719e](https://github.com/den-shell/den/commit/7c6719e)) _(by Chris <chrisbreuer93@gmail.com>)_
- wildcards no longer match dotfiles by default ([12a7a4b](https://github.com/den-shell/den/commit/12a7a4b)) _(by Chris <chrisbreuer93@gmail.com>)_
- globs expand to relative paths, not absolute ([cba2a4a](https://github.com/den-shell/den/commit/cba2a4a)) _(by Chris <chrisbreuer93@gmail.com>)_
- ${var:?} sets non-zero exit and aborts the command ([a1966ad](https://github.com/den-shell/den/commit/a1966ad)) _(by Chris <chrisbreuer93@gmail.com>)_
- printf honors the + and space sign flags ([138e144](https://github.com/den-shell/den/commit/138e144)) _(by Chris <chrisbreuer93@gmail.com>)_
- sleep accepts fractional seconds in builtinSleep ([0e0ff4d](https://github.com/den-shell/den/commit/0e0ff4d)) _(by Chris <chrisbreuer93@gmail.com>)_
- keep spaced $((...)) as one word in assignment values ([12756c8](https://github.com/den-shell/den/commit/12756c8)) _(by Chris <chrisbreuer93@gmail.com>)_
- **completion**: preserve leading ./ and ../ in path completions ([38d8227](https://github.com/den-shell/den/commit/38d8227)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: don't duplicate multi-line prompt on resize ([8494db4](https://github.com/den-shell/den/commit/8494db4)) _(by Chris <chrisbreuer93@gmail.com>)_
- **completion**: complete ./path commands as files ([fd46d70](https://github.com/den-shell/den/commit/fd46d70)) _(by Chris <chrisbreuer93@gmail.com>)_
- **shell**: parse single-line function definitions with body semicolons ([a0cb666](https://github.com/den-shell/den/commit/a0cb666)) _(by Chris <chrisbreuer93@gmail.com>)_
- **shell**: run a bare assignment before && / || as its own chain segment ([ddccc2c](https://github.com/den-shell/den/commit/ddccc2c)) _(by Chris <chrisbreuer93@gmail.com>)_
- **shell**: expand command-chain segments lazily at execution time ([389124b](https://github.com/den-shell/den/commit/389124b)) _(by Chris <chrisbreuer93@gmail.com>)_
- **builtins**: base64 reads stdin, seq handles -s, and unknown flags ([e3f1da7](https://github.com/den-shell/den/commit/e3f1da7)) _(by Chris <chrisbreuer93@gmail.com>)_
- **builtins**: defer coreutils builtins to real tools; fix find ([6710c2a](https://github.com/den-shell/den/commit/6710c2a)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: erase inline suggestion when submitting ([176ffa9](https://github.com/den-shell/den/commit/176ffa9)) _(by Chris <chrisbreuer93@gmail.com>)_
- **spawn**: avoid free-size mismatch when trimming captured output ([37a9362](https://github.com/den-shell/den/commit/37a9362)) _(by Chris <chrisbreuer93@gmail.com>)_
- **shell**: source builtin skips quotes inside comments ([36e7fa3](https://github.com/den-shell/den/commit/36e7fa3)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: render multi-line prompts correctly ([144d02e](https://github.com/den-shell/den/commit/144d02e)) _(by Chris <chrisbreuer93@gmail.com>)_
- **prompt**: honor configured format and prompt symbol from den.jsonc ([d18a73b](https://github.com/den-shell/den/commit/d18a73b)) _(by Chris <chrisbreuer93@gmail.com>)_
- **build**: replace nonexistent addPassthruArgs with b.args passthrough ([3c66955](https://github.com/den-shell/den/commit/3c66955)) _(by Chris <chrisbreuer93@gmail.com>)_
- **expansion**: expand tilde at each word start ([1af80a9](https://github.com/den-shell/den/commit/1af80a9)) _(by Chris <chrisbreuer93@gmail.com>)_
- **brace**: exclude sign when zero-padding negative ranges ([1b5a038](https://github.com/den-shell/den/commit/1b5a038)) _(by Chris <chrisbreuer93@gmail.com>)_
- **calc**: handle unary +/- in arithmetic expressions ([1925a3f](https://github.com/den-shell/den/commit/1925a3f)) _(by Chris <chrisbreuer93@gmail.com>)_
- **prompt**: stop visibleWidth swallowing text after a truncated escape ([00606de](https://github.com/den-shell/den/commit/00606de)) _(by Chris <chrisbreuer93@gmail.com>)_
- **concurrency**: count active jobs atomically with dequeue ([98db720](https://github.com/den-shell/den/commit/98db720)) _(by Chris <chrisbreuer93@gmail.com>)_
- **tokenizer**: free keyword token values to prevent leak ([5409567](https://github.com/den-shell/den/commit/5409567)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: remove leftover mangled helper block so main compiles ([343c258](https://github.com/den-shell/den/commit/343c258)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: remove duplicated wrap-redraw helpers that broke the build ([1da1fbf](https://github.com/den-shell/den/commit/1da1fbf)) _(by Chris <chrisbreuer93@gmail.com>)_
- **line-editor**: complete UTF-8 input/editing so main builds ([e727e7f](https://github.com/den-shell/den/commit/e727e7f)) _(by Chris <chrisbreuer93@gmail.com>)_ ([#57](https://github.com/den-shell/den/issues/57))
- **line-editor**: Alt+D saves the killed word to the kill ring (#56) ([a0c5968](https://github.com/den-shell/den/commit/a0c5968)) _(by Chris <chrisbreuer93@gmail.com>)_ ([#56](https://github.com/den-shell/den/issues/56), [#56](https://github.com/den-shell/den/issues/56))
- **line-editor**: Ctrl+K kills to end of line instead of clearing screen (#52) ([351869b](https://github.com/den-shell/den/commit/351869b)) _(by Chris <chrisbreuer93@gmail.com>)_ ([#52](https://github.com/den-shell/den/issues/52), [#52](https://github.com/den-shell/den/issues/52))
- arrow-first prompt layout and skip terminal reset for builtins ([11d3bac](https://github.com/den-shell/den/commit/11d3bac)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- terminal cleanup after child process exit ([996a14b](https://github.com/den-shell/den/commit/996a14b)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- clean up terminal after external commands exit ([ee82e81](https://github.com/den-shell/den/commit/ee82e81)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- revert battery display to only show below 10% ([4069eb6](https://github.com/den-shell/den/commit/4069eb6)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- Ctrl+C during tab completion clears screen and correct row count ([163fe2a](https://github.com/den-shell/den/commit/163fe2a)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- single-line prompt and cursor flicker during tab completion ([132f25a](https://github.com/den-shell/den/commit/132f25a)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- memory leaks in typo correction and Cmd+K prompt refresh ([f70168a](https://github.com/den-shell/den/commit/f70168a)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- use -c flag for startup benchmark instead of piping exit ([f3a5704](https://github.com/den-shell/den/commit/f3a5704)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- quote glob character in calc integration test ([6e4fb11](https://github.com/den-shell/den/commit/6e4fb11)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- link libc on compat module for bench/test/example targets ([b3d263c](https://github.com/den-shell/den/commit/b3d263c)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- read git info from .git/ files instead of spawning processes ([c948b5e](https://github.com/den-shell/den/commit/c948b5e)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- resolve memory leaks in prompt context and git repo detection ([61961f2](https://github.com/den-shell/den/commit/61961f2)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- comprehensive shell improvements (146→193 tests) ([424657b](https://github.com/den-shell/den/commit/424657b)) _(by Chris <chrisbreuer93@gmail.com>)_

## ⚡ Performance Improvements

- fast-path name=$((expr)) arithmetic assignment ([949012f](https://github.com/den-shell/den/commit/949012f)) _(by Chris <chrisbreuer93@gmail.com>)_
- fast-path integer test conditions in loops ([d63ef87](https://github.com/den-shell/den/commit/d63ef87)) _(by Chris <chrisbreuer93@gmail.com>)_
- use lightweight Init.Minimal entry point ([504f1f1](https://github.com/den-shell/den/commit/504f1f1)) _(by Chris <chrisbreuer93@gmail.com>)_
- libc allocator in release; static-musl Linux binaries ([73ab34e](https://github.com/den-shell/den/commit/73ab34e)) _(by Chris <chrisbreuer93@gmail.com>)_

## 📚 Documentation

- link feature names in README tables; real ReleaseSmall numbers ([e5bb46f](https://github.com/den-shell/den/commit/e5bb46f)) _(by Chris <chrisbreuer93@gmail.com>)_
- replace fabricated benchmarks with real measured numbers ([2689354](https://github.com/den-shell/den/commit/2689354)) _(by Chris <chrisbreuer93@gmail.com>)_
- create focused feature & advanced pages, restore site structure ([54c44f0](https://github.com/den-shell/den/commit/54c44f0)) _(by Chris <chrisbreuer93@gmail.com>)_
- **site**: complete the BunPress sidebar with every feature page ([49c8424](https://github.com/den-shell/den/commit/49c8424)) _(by Chris <chrisbreuer93@gmail.com>)_
- add Language Server page and modernize prompt/builtin count ([fd03467](https://github.com/den-shell/den/commit/fd03467)) _(by Chris <chrisbreuer93@gmail.com>)_
- replace wrong-product content with real Den docs ([0e6d609](https://github.com/den-shell/den/commit/0e6d609)) _(by Chris <chrisbreuer93@gmail.com>)_
- **readme**: rewrite README and link every feature to its docs page ([86ebc1f](https://github.com/den-shell/den/commit/86ebc1f)) _(by Chris <chrisbreuer93@gmail.com>)_
- **git**: note working-tree status counts are not yet computed ([0ac25dc](https://github.com/den-shell/den/commit/0ac25dc)) _(by Chris <chrisbreuer93@gmail.com>)_
- make plugin authoring a first-class, accurate workflow (#51) ([c9b6405](https://github.com/den-shell/den/commit/c9b6405)) _(by Chris <chrisbreuer93@gmail.com>)_ ([#51](https://github.com/den-shell/den/issues/51), [#51](https://github.com/den-shell/den/issues/51))
- document extended features; mark ROADMAP complete; pin CI to Zig 0.17-dev ([05aa081](https://github.com/den-shell/den/commit/05aa081)) _(by Chris <chrisbreuer93@gmail.com>)_

## 💅 Styles

- zig fmt src (fix pre-existing lint-gate failures) ([ab1116a](https://github.com/den-shell/den/commit/ab1116a)) _(by Chris <chrisbreuer93@gmail.com>)_

## 🧪 Tests

- **builtins**: cover native ls behavior ([b242c30](https://github.com/den-shell/den/commit/b242c30)) _(by Chris <chrisbreuer93@gmail.com>)_
- scalar path assignment never clobbers PATH ([4268207](https://github.com/den-shell/den/commit/4268207)) _(by Chris <chrisbreuer93@gmail.com>)_
- cover PIPESTATUS for pipelines and single commands ([4fa7b13](https://github.com/den-shell/den/commit/4fa7b13)) _(by Chris <chrisbreuer93@gmail.com>)_
- cover recent shell features; fix **= in (( )) statement form ([fd74d1e](https://github.com/den-shell/den/commit/fd74d1e)) _(by Chris <chrisbreuer93@gmail.com>)_
- unit coverage for completion ./ prefix and spawn capture free ([068b8b0](https://github.com/den-shell/den/commit/068b8b0)) _(by Chris <chrisbreuer93@gmail.com>)_
- **builtins**: cover which paths/builtins/aliases and coreutils fallbacks ([5536622](https://github.com/den-shell/den/commit/5536622)) _(by Chris <chrisbreuer93@gmail.com>)_
- **operators**: cover assignments and operators in AND-OR lists ([258fbd6](https://github.com/den-shell/den/commit/258fbd6)) _(by Chris <chrisbreuer93@gmail.com>)_
- **builtins**: cover find -type recursion into subdirectories ([7322f2b](https://github.com/den-shell/den/commit/7322f2b)) _(by Chris <chrisbreuer93@gmail.com>)_
- **scripting**: cover source comment-quote handling ([1775af0](https://github.com/den-shell/den/commit/1775af0)) _(by Chris <chrisbreuer93@gmail.com>)_
- **fuzzing**: free temp paths returned by createFile/createDir ([f39b826](https://github.com/den-shell/den/commit/f39b826)) _(by Chris <chrisbreuer93@gmail.com>)_
- **expansion**: expect escaped $ to drop its backslash ([acdc1d8](https://github.com/den-shell/den/commit/acdc1d8)) _(by Chris <chrisbreuer93@gmail.com>)_
- migrate suites to Zig 0.17-dev and add src-rooted aggregators ([fd9feeb](https://github.com/den-shell/den/commit/fd9feeb)) _(by Chris <chrisbreuer93@gmail.com>)_
- **cpu_opt**: correct expected match index for FastStringMatcher ([da80ef6](https://github.com/den-shell/den/commit/da80ef6)) _(by Chris <chrisbreuer93@gmail.com>)_

## 📦 Build System

- strip release builds; ship ReleaseSmall (~1.3MB) ([ea71129](https://github.com/den-shell/den/commit/ea71129)) _(by Chris <chrisbreuer93@gmail.com>)_
- support newer zig (0.17 dev) toolchain ([5f78ed7](https://github.com/den-shell/den/commit/5f78ed7)) _(by Chris <chrisbreuer93@gmail.com>)_

## 🤖 Continuous Integration

- **release**: build only distributable binaries ([43e4d76](https://github.com/den-shell/den/commit/43e4d76)) _(by Chris <chrisbreuer93@gmail.com>)_
- **release**: publish every binary with Pantry ([5891ec4](https://github.com/den-shell/den/commit/5891ec4)) _(by Chris <chrisbreuer93@gmail.com>)_
- build release + benchmark artifacts as ReleaseSmall ([28ac314](https://github.com/den-shell/den/commit/28ac314)) _(by Chris <chrisbreuer93@gmail.com>)_
- call the renamed test-expansion build step ([b7d359c](https://github.com/den-shell/den/commit/b7d359c)) _(by Chris <chrisbreuer93@gmail.com>)_

## 🧹 Chores

- **release**: add conventional release scripts ([d207d19](https://github.com/den-shell/den/commit/d207d19)) _(by Chris <chrisbreuer93@gmail.com>)_
- housekeeping ([90b8f36](https://github.com/den-shell/den/commit/90b8f36)) _(by Chris <chrisbreuer93@gmail.com>)_
- **deps**: declare bun ^1.3.14 in deps.yaml ([02b2722](https://github.com/den-shell/den/commit/02b2722)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([98e24e2](https://github.com/den-shell/den/commit/98e24e2)) _(by Chris <chrisbreuer93@gmail.com>)_
- ignore .claude/scheduled_tasks.lock ([bb61acd](https://github.com/den-shell/den/commit/bb61acd)) _(by Chris <chrisbreuer93@gmail.com>)_
- **compat**: migrate runtime sources to Zig 0.17-dev APIs ([8af15e0](https://github.com/den-shell/den/commit/8af15e0)) _(by Chris <chrisbreuer93@gmail.com>)_
- **docs**: move docs config to .config/docs.ts ([2e0a700](https://github.com/den-shell/den/commit/2e0a700)) _(by Chris <chrisbreuer93@gmail.com>)_
- **build**: migrate to Zig 0.17-dev toolchain ([eddbba0](https://github.com/den-shell/den/commit/eddbba0)) _(by Chris <chrisbreuer93@gmail.com>)_
- **deps**: refresh bun.lock to pick up @stacksjs/logsmith 0.2.3 ([fc0f8e9](https://github.com/den-shell/den/commit/fc0f8e9)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- **deps**: refresh bun.lock to pick up buddy-bot 0.9.20 ([51b33e0](https://github.com/den-shell/den/commit/51b33e0)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- **deps**: bump better-dx to ^0.2.15 ([266a896](https://github.com/den-shell/den/commit/266a896)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- **ci**: bump actions/checkout to v6, actions/cache to v5 ([b1ee459](https://github.com/den-shell/den/commit/b1ee459)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- refresh bun.lock to pick up bun-plugin-dtsx@0.9.18 ([76ee221](https://github.com/den-shell/den/commit/76ee221)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- migrate to Zig 0.17 ([dff607c](https://github.com/den-shell/den/commit/dff607c)) _(by glennmichael123 <gtorregosa@gmail.com>)_ ([#50](https://github.com/den-shell/den/issues/50))
- refresh bun.lock and apply pickier --fix ([109682b](https://github.com/den-shell/den/commit/109682b)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- refresh bun.lock ([72157a8](https://github.com/den-shell/den/commit/72157a8)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- lint:fix ([4320057](https://github.com/den-shell/den/commit/4320057)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- refresh bun.lock to pick up latest pickier ([6e7609d](https://github.com/den-shell/den/commit/6e7609d)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- fresh install to pick up dtsx 0.9.14 and bunfig 0.15.9 ([d23ecdc](https://github.com/den-shell/den/commit/d23ecdc)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- fresh install to pick up pickier 0.1.21 ([1518c76](https://github.com/den-shell/den/commit/1518c76)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- bump zig to 0.17.0-dev.56+a8226cd53 ([a20543c](https://github.com/den-shell/den/commit/a20543c)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- fix lint errors ([6e5bab7](https://github.com/den-shell/den/commit/6e5bab7)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([8beed1f](https://github.com/den-shell/den/commit/8beed1f)) _(by Chris <chrisbreuer93@gmail.com>)_
- gitignore pantry directory ([ae0b211](https://github.com/den-shell/den/commit/ae0b211)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([4d942d4](https://github.com/den-shell/den/commit/4d942d4)) _(by Chris <chrisbreuer93@gmail.com>)_
- auto-fix lint errors ([8b97f1f](https://github.com/den-shell/den/commit/8b97f1f)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- include md in pickier lint extensions ([c49399e](https://github.com/den-shell/den/commit/c49399e)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- minor updates ([1f5f028](https://github.com/den-shell/den/commit/1f5f028)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([c525206](https://github.com/den-shell/den/commit/c525206)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- update vscode config ([6b7854e](https://github.com/den-shell/den/commit/6b7854e)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- increase command execution budget from 5ms to 15ms ([c2c3735](https://github.com/den-shell/den/commit/c2c3735)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- remove stale ci.yml from TypeScript era ([ba72769](https://github.com/den-shell/den/commit/ba72769)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([eba5523](https://github.com/den-shell/den/commit/eba5523)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([6b1a123](https://github.com/den-shell/den/commit/6b1a123)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- update zig APIs for 0.16.0-dev.2962 ([a4834ac](https://github.com/den-shell/den/commit/a4834ac)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- repo cleanup and modernization ([c977705](https://github.com/den-shell/den/commit/c977705)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([91cf3d4](https://github.com/den-shell/den/commit/91cf3d4)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([4b3e9d5](https://github.com/den-shell/den/commit/4b3e9d5)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([d54042e](https://github.com/den-shell/den/commit/d54042e)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([778dc5d](https://github.com/den-shell/den/commit/778dc5d)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([1155f6a](https://github.com/den-shell/den/commit/1155f6a)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([9fad5f6](https://github.com/den-shell/den/commit/9fad5f6)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([0a0be7f](https://github.com/den-shell/den/commit/0a0be7f)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([7b962e0](https://github.com/den-shell/den/commit/7b962e0)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([b958816](https://github.com/den-shell/den/commit/b958816)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([17fa7cc](https://github.com/den-shell/den/commit/17fa7cc)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([eaa763d](https://github.com/den-shell/den/commit/eaa763d)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([189c31b](https://github.com/den-shell/den/commit/189c31b)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([193fd8b](https://github.com/den-shell/den/commit/193fd8b)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([a6124da](https://github.com/den-shell/den/commit/a6124da)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([5072cf2](https://github.com/den-shell/den/commit/5072cf2)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([9c91f98](https://github.com/den-shell/den/commit/9c91f98)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([ad65f89](https://github.com/den-shell/den/commit/ad65f89)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([da1e947](https://github.com/den-shell/den/commit/da1e947)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([17dda79](https://github.com/den-shell/den/commit/17dda79)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([60261d4](https://github.com/den-shell/den/commit/60261d4)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([34f7ed0](https://github.com/den-shell/den/commit/34f7ed0)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([e2a594d](https://github.com/den-shell/den/commit/e2a594d)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([8b99880](https://github.com/den-shell/den/commit/8b99880)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([7628268](https://github.com/den-shell/den/commit/7628268)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([6740aa0](https://github.com/den-shell/den/commit/6740aa0)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([4188a74](https://github.com/den-shell/den/commit/4188a74)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([4f2c0cf](https://github.com/den-shell/den/commit/4f2c0cf)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([9e0eb50](https://github.com/den-shell/den/commit/9e0eb50)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([1a20f3a](https://github.com/den-shell/den/commit/1a20f3a)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([e8dee83](https://github.com/den-shell/den/commit/e8dee83)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([5faf560](https://github.com/den-shell/den/commit/5faf560)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([1086a27](https://github.com/den-shell/den/commit/1086a27)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([37ee661](https://github.com/den-shell/den/commit/37ee661)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([d5693f5](https://github.com/den-shell/den/commit/d5693f5)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([1765167](https://github.com/den-shell/den/commit/1765167)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([c9ed7cc](https://github.com/den-shell/den/commit/c9ed7cc)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([e62ddae](https://github.com/den-shell/den/commit/e62ddae)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([4782362](https://github.com/den-shell/den/commit/4782362)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([16b5ab1](https://github.com/den-shell/den/commit/16b5ab1)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([445c537](https://github.com/den-shell/den/commit/445c537)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([baec614](https://github.com/den-shell/den/commit/baec614)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([5809eea](https://github.com/den-shell/den/commit/5809eea)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([4638a13](https://github.com/den-shell/den/commit/4638a13)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([034b8af](https://github.com/den-shell/den/commit/034b8af)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([d5148d3](https://github.com/den-shell/den/commit/d5148d3)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([1179c0f](https://github.com/den-shell/den/commit/1179c0f)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([21eb497](https://github.com/den-shell/den/commit/21eb497)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([96fc30c](https://github.com/den-shell/den/commit/96fc30c)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([705979d](https://github.com/den-shell/den/commit/705979d)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([82cb4fc](https://github.com/den-shell/den/commit/82cb4fc)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([eab6037](https://github.com/den-shell/den/commit/eab6037)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([a788219](https://github.com/den-shell/den/commit/a788219)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([036c61b](https://github.com/den-shell/den/commit/036c61b)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([9b840a4](https://github.com/den-shell/den/commit/9b840a4)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([ca23b1e](https://github.com/den-shell/den/commit/ca23b1e)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([3c66536](https://github.com/den-shell/den/commit/3c66536)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([424e72b](https://github.com/den-shell/den/commit/424e72b)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([3da2f75](https://github.com/den-shell/den/commit/3da2f75)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([a3a3179](https://github.com/den-shell/den/commit/a3a3179)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([5f75803](https://github.com/den-shell/den/commit/5f75803)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([bc3775e](https://github.com/den-shell/den/commit/bc3775e)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([41b14d8](https://github.com/den-shell/den/commit/41b14d8)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([0ee54c0](https://github.com/den-shell/den/commit/0ee54c0)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([0eba778](https://github.com/den-shell/den/commit/0eba778)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([8e04cb9](https://github.com/den-shell/den/commit/8e04cb9)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([0a4d79f](https://github.com/den-shell/den/commit/0a4d79f)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([c1f588b](https://github.com/den-shell/den/commit/c1f588b)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([a08d06e](https://github.com/den-shell/den/commit/a08d06e)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([3d61411](https://github.com/den-shell/den/commit/3d61411)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([2aad424](https://github.com/den-shell/den/commit/2aad424)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([fc09330](https://github.com/den-shell/den/commit/fc09330)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([256b724](https://github.com/den-shell/den/commit/256b724)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([7168222](https://github.com/den-shell/den/commit/7168222)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([164164b](https://github.com/den-shell/den/commit/164164b)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([fbc0c7c](https://github.com/den-shell/den/commit/fbc0c7c)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([36a65e9](https://github.com/den-shell/den/commit/36a65e9)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([3a59feb](https://github.com/den-shell/den/commit/3a59feb)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([e31298b](https://github.com/den-shell/den/commit/e31298b)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([0bb0256](https://github.com/den-shell/den/commit/0bb0256)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([d58f0bb](https://github.com/den-shell/den/commit/d58f0bb)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([79c0270](https://github.com/den-shell/den/commit/79c0270)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([ee8a477](https://github.com/den-shell/den/commit/ee8a477)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([b9c5601](https://github.com/den-shell/den/commit/b9c5601)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([0e306e0](https://github.com/den-shell/den/commit/0e306e0)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([0440365](https://github.com/den-shell/den/commit/0440365)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([efcdc0b](https://github.com/den-shell/den/commit/efcdc0b)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([722f2e1](https://github.com/den-shell/den/commit/722f2e1)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([048c8fe](https://github.com/den-shell/den/commit/048c8fe)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([f0b0905](https://github.com/den-shell/den/commit/f0b0905)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([75f5d33](https://github.com/den-shell/den/commit/75f5d33)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([290a135](https://github.com/den-shell/den/commit/290a135)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([67fce62](https://github.com/den-shell/den/commit/67fce62)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([98c1798](https://github.com/den-shell/den/commit/98c1798)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([cd088af](https://github.com/den-shell/den/commit/cd088af)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([b082d01](https://github.com/den-shell/den/commit/b082d01)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([4ddcfc7](https://github.com/den-shell/den/commit/4ddcfc7)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([6079514](https://github.com/den-shell/den/commit/6079514)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([66052c1](https://github.com/den-shell/den/commit/66052c1)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([ca919d0](https://github.com/den-shell/den/commit/ca919d0)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([cc33793](https://github.com/den-shell/den/commit/cc33793)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([ec57094](https://github.com/den-shell/den/commit/ec57094)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([b65ba6d](https://github.com/den-shell/den/commit/b65ba6d)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([b9f477c](https://github.com/den-shell/den/commit/b9f477c)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([6d7e65e](https://github.com/den-shell/den/commit/6d7e65e)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([507710c](https://github.com/den-shell/den/commit/507710c)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([2028f15](https://github.com/den-shell/den/commit/2028f15)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([777d5f5](https://github.com/den-shell/den/commit/777d5f5)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([7f3253c](https://github.com/den-shell/den/commit/7f3253c)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([dba046a](https://github.com/den-shell/den/commit/dba046a)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([a1cb655](https://github.com/den-shell/den/commit/a1cb655)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([dd2b7fd](https://github.com/den-shell/den/commit/dd2b7fd)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([a36d1da](https://github.com/den-shell/den/commit/a36d1da)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([95bb572](https://github.com/den-shell/den/commit/95bb572)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([d55e9cb](https://github.com/den-shell/den/commit/d55e9cb)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([8f14f62](https://github.com/den-shell/den/commit/8f14f62)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([9d27868](https://github.com/den-shell/den/commit/9d27868)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([a4a068f](https://github.com/den-shell/den/commit/a4a068f)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([fe3422e](https://github.com/den-shell/den/commit/fe3422e)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([2489b74](https://github.com/den-shell/den/commit/2489b74)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([0a10919](https://github.com/den-shell/den/commit/0a10919)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([e1bfb27](https://github.com/den-shell/den/commit/e1bfb27)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([53694c4](https://github.com/den-shell/den/commit/53694c4)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([e595c29](https://github.com/den-shell/den/commit/e595c29)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([8a6c570](https://github.com/den-shell/den/commit/8a6c570)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([ec28610](https://github.com/den-shell/den/commit/ec28610)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([26e12d7](https://github.com/den-shell/den/commit/26e12d7)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([0b5c7d8](https://github.com/den-shell/den/commit/0b5c7d8)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([436876a](https://github.com/den-shell/den/commit/436876a)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- docs ([36d88cf](https://github.com/den-shell/den/commit/36d88cf)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([402a921](https://github.com/den-shell/den/commit/402a921)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([0d1a8c1](https://github.com/den-shell/den/commit/0d1a8c1)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([509c3aa](https://github.com/den-shell/den/commit/509c3aa)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([61e0351](https://github.com/den-shell/den/commit/61e0351)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([e720e5f](https://github.com/den-shell/den/commit/e720e5f)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([7a0e701](https://github.com/den-shell/den/commit/7a0e701)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([25792b5](https://github.com/den-shell/den/commit/25792b5)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([80f8c6b](https://github.com/den-shell/den/commit/80f8c6b)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([759d0e3](https://github.com/den-shell/den/commit/759d0e3)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([1a69ca5](https://github.com/den-shell/den/commit/1a69ca5)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([958624f](https://github.com/den-shell/den/commit/958624f)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([83d900e](https://github.com/den-shell/den/commit/83d900e)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([4a7e5ca](https://github.com/den-shell/den/commit/4a7e5ca)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([3283cd1](https://github.com/den-shell/den/commit/3283cd1)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([03fc58e](https://github.com/den-shell/den/commit/03fc58e)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([762ab05](https://github.com/den-shell/den/commit/762ab05)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([fdb84d8](https://github.com/den-shell/den/commit/fdb84d8)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([e3c2f79](https://github.com/den-shell/den/commit/e3c2f79)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([516c6f7](https://github.com/den-shell/den/commit/516c6f7)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([72bccd6](https://github.com/den-shell/den/commit/72bccd6)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([6fb8173](https://github.com/den-shell/den/commit/6fb8173)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([ac33bf3](https://github.com/den-shell/den/commit/ac33bf3)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([62fcba5](https://github.com/den-shell/den/commit/62fcba5)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([c664df5](https://github.com/den-shell/den/commit/c664df5)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([81461b1](https://github.com/den-shell/den/commit/81461b1)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([786c081](https://github.com/den-shell/den/commit/786c081)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([1e25e4c](https://github.com/den-shell/den/commit/1e25e4c)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([9d27798](https://github.com/den-shell/den/commit/9d27798)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([d3abd33](https://github.com/den-shell/den/commit/d3abd33)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([ca87125](https://github.com/den-shell/den/commit/ca87125)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([3b1ad87](https://github.com/den-shell/den/commit/3b1ad87)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([239da4d](https://github.com/den-shell/den/commit/239da4d)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([8b6bc0b](https://github.com/den-shell/den/commit/8b6bc0b)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([4ea40c9](https://github.com/den-shell/den/commit/4ea40c9)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([f2ef0f8](https://github.com/den-shell/den/commit/f2ef0f8)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([0586b8c](https://github.com/den-shell/den/commit/0586b8c)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([5f719c9](https://github.com/den-shell/den/commit/5f719c9)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([48e6c24](https://github.com/den-shell/den/commit/48e6c24)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([17556d7](https://github.com/den-shell/den/commit/17556d7)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- wip ([ffc56d1](https://github.com/den-shell/den/commit/ffc56d1)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([61a1287](https://github.com/den-shell/den/commit/61a1287)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([a983abc](https://github.com/den-shell/den/commit/a983abc)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([e6690e7](https://github.com/den-shell/den/commit/e6690e7)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([5149af5](https://github.com/den-shell/den/commit/5149af5)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([684471e](https://github.com/den-shell/den/commit/684471e)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([670239a](https://github.com/den-shell/den/commit/670239a)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([f6ae81b](https://github.com/den-shell/den/commit/f6ae81b)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([47308ef](https://github.com/den-shell/den/commit/47308ef)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([0e8f5c0](https://github.com/den-shell/den/commit/0e8f5c0)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([1f61269](https://github.com/den-shell/den/commit/1f61269)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([be77433](https://github.com/den-shell/den/commit/be77433)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([3acf057](https://github.com/den-shell/den/commit/3acf057)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([afca651](https://github.com/den-shell/den/commit/afca651)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([83cb592](https://github.com/den-shell/den/commit/83cb592)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([43568e3](https://github.com/den-shell/den/commit/43568e3)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([71aad82](https://github.com/den-shell/den/commit/71aad82)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([0a5fd8a](https://github.com/den-shell/den/commit/0a5fd8a)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([f41cc58](https://github.com/den-shell/den/commit/f41cc58)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([cb0c6f4](https://github.com/den-shell/den/commit/cb0c6f4)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([248ac0e](https://github.com/den-shell/den/commit/248ac0e)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([4b25e64](https://github.com/den-shell/den/commit/4b25e64)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([8eed820](https://github.com/den-shell/den/commit/8eed820)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([c505cd8](https://github.com/den-shell/den/commit/c505cd8)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([7bc8d1b](https://github.com/den-shell/den/commit/7bc8d1b)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([1361a88](https://github.com/den-shell/den/commit/1361a88)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([ab9b4df](https://github.com/den-shell/den/commit/ab9b4df)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([3986a47](https://github.com/den-shell/den/commit/3986a47)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([8ccfd20](https://github.com/den-shell/den/commit/8ccfd20)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([54dd982](https://github.com/den-shell/den/commit/54dd982)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([bcc2c30](https://github.com/den-shell/den/commit/bcc2c30)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([1513674](https://github.com/den-shell/den/commit/1513674)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([e883cf2](https://github.com/den-shell/den/commit/e883cf2)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([033f999](https://github.com/den-shell/den/commit/033f999)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([faabe2e](https://github.com/den-shell/den/commit/faabe2e)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([941f2dd](https://github.com/den-shell/den/commit/941f2dd)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([6f8caf8](https://github.com/den-shell/den/commit/6f8caf8)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([0bbde8c](https://github.com/den-shell/den/commit/0bbde8c)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([35b9c71](https://github.com/den-shell/den/commit/35b9c71)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([b8885a1](https://github.com/den-shell/den/commit/b8885a1)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([a20a769](https://github.com/den-shell/den/commit/a20a769)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([0a98472](https://github.com/den-shell/den/commit/0a98472)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([92f3c6d](https://github.com/den-shell/den/commit/92f3c6d)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([1523bab](https://github.com/den-shell/den/commit/1523bab)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([01f9114](https://github.com/den-shell/den/commit/01f9114)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([ded3a62](https://github.com/den-shell/den/commit/ded3a62)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([b644157](https://github.com/den-shell/den/commit/b644157)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([c509465](https://github.com/den-shell/den/commit/c509465)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([61fbaff](https://github.com/den-shell/den/commit/61fbaff)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([8bc3409](https://github.com/den-shell/den/commit/8bc3409)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([adec8b1](https://github.com/den-shell/den/commit/adec8b1)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([bd821e0](https://github.com/den-shell/den/commit/bd821e0)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([4223c86](https://github.com/den-shell/den/commit/4223c86)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([c99bd2d](https://github.com/den-shell/den/commit/c99bd2d)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([57cb9ea](https://github.com/den-shell/den/commit/57cb9ea)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([9219a38](https://github.com/den-shell/den/commit/9219a38)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([15bb83d](https://github.com/den-shell/den/commit/15bb83d)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([3daba92](https://github.com/den-shell/den/commit/3daba92)) _(by Chris <chrisbreuer93@gmail.com>)_
- **deps**: update dependency bunfig to 0.15.0 (#46) ([283c754](https://github.com/den-shell/den/commit/283c754)) _(by Chris <chrisbreuer93@gmail.com>)_ ([#46](https://github.com/den-shell/den/issues/46), [#46](https://github.com/den-shell/den/issues/46))
- **deps**: update dependency buddy-bot to 0.9.4 (#47) ([1153d10](https://github.com/den-shell/den/commit/1153d10)) _(by Chris <chrisbreuer93@gmail.com>)_ ([#47](https://github.com/den-shell/den/issues/47), [#47](https://github.com/den-shell/den/issues/47))
- wip ([a8110da](https://github.com/den-shell/den/commit/a8110da)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([58076ca](https://github.com/den-shell/den/commit/58076ca)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([ec8abcf](https://github.com/den-shell/den/commit/ec8abcf)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([8010986](https://github.com/den-shell/den/commit/8010986)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([d18bd9c](https://github.com/den-shell/den/commit/d18bd9c)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([005131e](https://github.com/den-shell/den/commit/005131e)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([3b20939](https://github.com/den-shell/den/commit/3b20939)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([2a3b848](https://github.com/den-shell/den/commit/2a3b848)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([d3c9cf1](https://github.com/den-shell/den/commit/d3c9cf1)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([4ed8747](https://github.com/den-shell/den/commit/4ed8747)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([46d8968](https://github.com/den-shell/den/commit/46d8968)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([2595b58](https://github.com/den-shell/den/commit/2595b58)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([7a5d42f](https://github.com/den-shell/den/commit/7a5d42f)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([73a925e](https://github.com/den-shell/den/commit/73a925e)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([69e9441](https://github.com/den-shell/den/commit/69e9441)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([982a92a](https://github.com/den-shell/den/commit/982a92a)) _(by Test User <test@example.com>)_
- wip ([55e75ea](https://github.com/den-shell/den/commit/55e75ea)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([aeb3dfd](https://github.com/den-shell/den/commit/aeb3dfd)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([f8f5026](https://github.com/den-shell/den/commit/f8f5026)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([2835add](https://github.com/den-shell/den/commit/2835add)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([cbb10d4](https://github.com/den-shell/den/commit/cbb10d4)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([4ff517a](https://github.com/den-shell/den/commit/4ff517a)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([68fe525](https://github.com/den-shell/den/commit/68fe525)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([2b3d741](https://github.com/den-shell/den/commit/2b3d741)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([ca3aa5c](https://github.com/den-shell/den/commit/ca3aa5c)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([7bbf909](https://github.com/den-shell/den/commit/7bbf909)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([b92fba2](https://github.com/den-shell/den/commit/b92fba2)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([4451c14](https://github.com/den-shell/den/commit/4451c14)) _(by Chris <chrisbreuer93@gmail.com>)_
- update tooling ([c5f086b](https://github.com/den-shell/den/commit/c5f086b)) _(by Adelino Ngomacha <adelinob335@gmail.com>)_
- wip ([12cd257](https://github.com/den-shell/den/commit/12cd257)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([0643b38](https://github.com/den-shell/den/commit/0643b38)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([90e2849](https://github.com/den-shell/den/commit/90e2849)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([48c8843](https://github.com/den-shell/den/commit/48c8843)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([0a45692](https://github.com/den-shell/den/commit/0a45692)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([038b225](https://github.com/den-shell/den/commit/038b225)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([b52fc5c](https://github.com/den-shell/den/commit/b52fc5c)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([c0c65b0](https://github.com/den-shell/den/commit/c0c65b0)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([ec1546a](https://github.com/den-shell/den/commit/ec1546a)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([32de44f](https://github.com/den-shell/den/commit/32de44f)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([e5c0a22](https://github.com/den-shell/den/commit/e5c0a22)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([0cb1a20](https://github.com/den-shell/den/commit/0cb1a20)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([d739d1a](https://github.com/den-shell/den/commit/d739d1a)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([afa24ff](https://github.com/den-shell/den/commit/afa24ff)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([8f72bd7](https://github.com/den-shell/den/commit/8f72bd7)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([acfc9eb](https://github.com/den-shell/den/commit/acfc9eb)) _(by Chris <chrisbreuer93@gmail.com>)_
- wip ([56c7fe0](https://github.com/den-shell/den/commit/56c7fe0)) _(by Chris <chrisbreuer93@gmail.com>)_

## ⏪ Reverts

- **line-editor**: roll back the corrupted wrap-redraw refactor ([484db86](https://github.com/den-shell/den/commit/484db86)) _(by Chris <chrisbreuer93@gmail.com>)_

## bench

- make 'bench.sh comparison' emit a real measured table ([6ecb97a](https://github.com/den-shell/den/commit/6ecb97a)) _(by Chris <chrisbreuer93@gmail.com>)_

## 📄 Miscellaneous

- Update shell.zig ([20fd891](https://github.com/den-shell/den/commit/20fd891)) _(by glennmichael123 <gtorregosa@gmail.com>)_
- Update TODO.md ([5dad897](https://github.com/den-shell/den/commit/5dad897)) _(by glennmichael123 <gtorregosa@gmail.com>)_

## Contributors

- _Adelino Ngomacha <adelinob335@gmail.com>_
- _Chris <chrisbreuer93@gmail.com>_
- _Test User <test@example.com>_
- _glennmichael123 <gtorregosa@gmail.com>_
