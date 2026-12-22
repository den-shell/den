# Den Shell

> A modern, POSIX-compliant shell written in Zig — a rich built-in feature set, a single self-contained binary, and memory safety.

Den combines the familiarity of traditional shells with a modern, batteries-included interactive experience. It was originally prototyped in TypeScript/Bun and rewritten in Zig for native code and a self-contained binary.

- ⚡ **Instant startup & fast execution** — ~2.4 ms cold start (`-c true`, faster than zsh) and ~1.0 ms external command spawns via `posix_spawnp` (faster than both bash and zsh)
- 📦 **Self-contained & lean** — a single **1.92 MB** stripped binary (smaller than system bash/zsh), **2.5 MiB** idle RSS, linking only libc on macOS and **0** dynamic libraries on static Linux musl
- 🛡️ **Memory safe** — Zig's compile-time safety prevents whole classes of bugs
- 🎯 **Feature rich** — 164 builtins (POSIX core, structured data pipelines, coreutils, zsh widgets, optional Pantry integration), job control, persistent history, completion, and a full line editor — no plugin manager required
- 🧩 **Extensible** — WASM plugins, AI-assisted completions, distributed sessions, an LSP server, and a built-in SHA-256 verified self-updater (`den upgrade`)
- ✅ **Compatible** — POSIX-compliant with a zsh compatibility layer (`den import-zsh`) and a bash migration path

📖 **Full documentation lives at [den-shell.org](https://den-shell.org) (powered by [`./docs`](docs/) via BunPress) — every feature below links to its dedicated page.**

## Table of Contents

- [Why Den](#why-den) · [Performance](#performance)
- [Quick Start](#quick-start) · [Installation](#installation) · [Configuration](#configuration)
- [Features](#features) — [core](#core-shell), [expansion](#expansion), [interactive](#interactive-experience), [completion](#completion), [builtins](#built-in-commands), [scripting](#scripting), [extended](#extended-capabilities)
- [Compatibility & Migration](#compatibility--migration)
- [Documentation](#documentation) · [Building from Source](#building-from-source) · [Contributing](#contributing)

## Why Den

Den's draw is what's **built in** — completion, autosuggestions, syntax highlighting, a git prompt, and a zsh-style feature set with no plugin manager — plus a single self-contained binary and a memory-safe implementation. On raw micro-benchmarks it's competitive with, not dramatically faster than, established shells.

### Performance

Measured on an Apple M3 Pro (macOS 27.2.1, arm64) with [`hyperfine`](https://github.com/sharkdp/hyperfine), against system `bash` 3.2.57 and `zsh` 5.9. Den is the stripped `ReleaseSmall` build. These are real numbers from one machine — reproduce them with `scripts/bench.sh comparison`.

| Metric | Den | Bash 3.2 | Zsh 5.9 |
|---|---|---|---|
| Startup, `-c true` | **2.4 ms** | 1.7 ms | 3.1 ms |
| Command exec (per external cmd) | **~0.9–1.1 ms** | ~1.6 ms | ~1.7–1.9 ms |
| Idle memory (clean config) | **2.5 MiB** | 2.6 MiB | 2.7 MiB |
| Binary size | **1.92 MB** | 1.96 MB | 2.05 MB |
| Dynamic libraries | **1** (libc) | 2 | 4 |

Honest read: Den beats zsh 5.9 on every metric and beats bash 3.2 on external command execution (via `posix_spawnp`, avoiding `fork()` page-table copies), idle RSS (2.5 MiB via lazy history/subsystem allocation), binary size (1.92 MB stripped), and dynamic dependencies (**1** on macOS; **0** on static Linux musl) — while shipping 163 built-in commands, full Unicode tables (`zunic`), completion, autosuggestions, syntax highlighting, git prompt, WASM, LSP, and self-update support with zero external plugins. Bare startup is ~2.4 ms (within ~0.7 ms of system bash, which lives in macOS's dyld trust cache). Further performance work is tracked on the [roadmap](.github/ROADMAP.md).

The engineering behind Den's hot paths is documented in depth:

- [Benchmarks](docs/BENCHMARKS.md) — methodology and full results
- [Algorithms](docs/ALGORITHMS.md) — the algorithmic choices behind hot paths
- [Data Structures](docs/DATA_STRUCTURES.md) — the structures backing history, completion, and expansion
- [CPU Optimization](docs/CPU_OPTIMIZATION.md) — branch-friendly, cache-aware execution
- [Memory Optimization](docs/MEMORY_OPTIMIZATION.md) — arena/pool strategies and zero-copy parsing
- [Concurrency](docs/CONCURRENCY.md) — async git status, background jobs, and the prompt fetcher
- [Profiling](docs/profiling.md) — how to profile Den and read the output

## Quick Start

```bash
# Build Den (see Installation for prebuilt binaries / package managers)
zig build -Doptimize=ReleaseSmall

# Start an interactive shell
./zig-out/bin/den

# Run a script
./zig-out/bin/den script.sh

# Run a single command
./zig-out/bin/den -c 'echo "Hello from Den!"'
```

A first interactive session:

```text
➜  echo "Hello, World!"
Hello, World!

➜  export MY_VAR="test"
➜  echo $MY_VAR
test

➜  ls -la | grep zig
-rw-r--r--  1 user  staff  42627 build.zig
drwxr-xr-x  3 user  staff     96 zig-out
```

New to Den? Start with the [Introduction](docs/intro.md) and the [Quick Reference](docs/QUICK_REFERENCE.md) cheat sheet.

## Installation

```bash
# Homebrew (macOS / Linux)
brew install stacksjs/tap/den

# Pantry
pantry install den

# Install script (downloads & verifies the latest GitHub release binary)
curl -fsSL https://raw.githubusercontent.com/den-shell/den/main/scripts/install.sh | bash

# From source (Zig 0.17.1)
zig build -Doptimize=ReleaseSmall && zig build install --prefix ~/.local
```

Prebuilt release binaries are published for **macOS** (`arm64`/`x64`), **Linux** (`x64`/`arm64`, static musl), **FreeBSD** (`x64`/`arm64`), and **Windows** (`x64`/`arm64`), alongside distribution packages for Debian/Ubuntu (`.deb`), Fedora/RHEL (`.rpm`), Arch (`PKGBUILD`), and Nix ([`packaging/`](packaging/)). To make Den your login shell, add it to `/etc/shells` and run `chsh` (or `den set-shell`). Full details live in the [Installation guide](docs/install.md).

**Upgrading:** Run `den upgrade` to download, SHA-256 verify, and install the latest GitHub release in place (`den upgrade --check` checks without installing). Interactive sessions also run a non-blocking background update check (cached 24h in `~/.cache/den/update-check.json`), prompting on startup and hinting on interactive `den -v` when a newer version is available. Disable via `DEN_NO_UPDATE_CHECK=1` or `"updates": { "check": false }` in `den.jsonc`.

## Configuration

Den reads startup scripts in zsh's order, plus a declarative JSONC config:

- **`~/.denenv`** — sourced by every shell (set `$PATH` and environment variables needed by scripts and `den -c`).
- **`~/.denprofile`** — sourced by login shells.
- **`~/.denrc`** — sourced by interactive shells (aliases, functions, `bindkey`, interactive setup). Coming from zsh? Run `den import-zsh` to migrate `~/.zshenv`, `~/.zprofile`, and `~/.zshrc`.
- **`~/.config/den/den.jsonc`** (or `~/.config/den.jsonc`, respecting `$XDG_CONFIG_HOME`, or explicit `--config <path>`) — declarative JSONC config for prompt, history, completion, theme, aliases, keybindings, and update checks. Untrusted project-local `./den.jsonc` files are never auto-loaded. A fully-commented example lives at [`den.jsonc`](den.jsonc).

Everything you can configure — prompt format, history behaviour, completion, colours/symbols, and keybindings — is documented in the [Configuration reference](docs/config.md). Prompt styling has its own deep-dive in [Themes](docs/THEMES.md).

## Features

### Core Shell

| Feature | Description |
|---|---|
| [Pipelines](docs/features/pipelines.md) | Multi-stage `cmd1 \| cmd2 \| cmd3` |
| [I/O redirection](docs/features/redirections.md) | `>`, `>>`, `<`, `2>`, `2>&1`, here-docs, here-strings |
| [Boolean operators](docs/FEATURES.md) | Short-circuit `&&` and `\|\|` |
| [Command chaining](docs/FEATURES.md) | Sequential `;` lists |
| [Background jobs](docs/features/job-control.md) | `&`, `jobs`, `fg`, `bg`, `wait`, `disown` |
| [Subshells & grouping](docs/SCRIPTING.md) | `( … )` and `{ …; }` |

### Expansion

| Feature | Description |
|---|---|
| [Variable expansion](docs/features/expansions.md) | `$VAR`, `${VAR}`, `${VAR:-default}`, `${#VAR}`, `${VAR#prefix}`, special vars (`$?`, `$$`, `$!`, `$_`, `$0`–`$9`, `$@`, `$*`, `$#`) |
| [Command substitution](docs/features/expansions.md) | `$(command)` (and backticks) |
| [Arithmetic](docs/features/expansions.md) | `$(( expr ))` with `+ - * / % **` |
| [Brace expansion](docs/features/expansions.md) | `{1..10}`, `{a..z}`, `{foo,bar,baz}` |
| [Tilde expansion](docs/features/expansions.md) | `~`, `~/path`, `~user` |
| [Glob expansion](docs/features/expansions.md) | `*.zig`, `**/*.txt`, plus zsh glob qualifiers |

### Interactive Experience

| Feature | Description |
|---|---|
| [Line editor](docs/LINE_EDITING.md) | Emacs & Vi keymaps, word motions, kill-ring, multi-line editing |
| [Inline autosuggestions](docs/AUTOCOMPLETION.md) | fish-style suggestions from history as you type |
| [Syntax highlighting](docs/LINE_EDITING.md) | Live command highlighting in the prompt |
| [Persistent history](docs/FEATURES.md) | Shared, de-duplicated, configurable history file |
| [History substring search](docs/HISTORY_SUBSTRING_SEARCH.md) | Up/Down filters history by what you've typed |
| [Prompt & themes](docs/THEMES.md) | Two-line prompt, git status, runtime modules, colours/symbols |

### Completion

| Feature | Description |
|---|---|
| [Tab completion](docs/TAB_COMPLETION.md) | Commands, files, options, and a navigable grid menu (arrow keys move by row/column) |
| [Mid-word completion](docs/MID_WORD_COMPLETION.md) | Expand abbreviated paths like `/u/l/b` → `/usr/local/bin` |
| [Git completion](docs/GIT_COMPLETION.md) | Branches, remotes, files, and subcommands for `git` |
| [Context-aware completion](docs/AUTOCOMPLETION.md) | Per-command argument/flag completion (npm, bun, docker, …) |

### Built-in Commands

Den ships **164 built-in commands** (defined in [`src/utils/builtin_names.zig`](src/utils/builtin_names.zig)). The complete reference — flags, behaviour, and examples for each — is in [Builtins](docs/BUILTINS.md) (run `help` inside Den for a quick summary).

- **Core**: `exit`, `help`, `true`, `false`, `:`
- **File system**: `cd`, `pwd`, `pushd`, `popd`, `dirs`, `realpath`
- **Environment**: `env`, `export`, `set`, `unset`, `shopt`
- **Introspection**: `alias`, `unalias`, `type`, `which`, `enable`, `caller`
- **Job control**: `jobs`, `fg`, `bg`, `kill`, `wait`, `disown`, `coproc`
- **History & completion**: `history`, `complete`, `compgen`, `compdef`, `compinit`, `bashcompinit`
- **Scripting**: `source`/`.`, `read`, `test`/`[`/`[[`, `eval`, `shift`, `command`, `return`, `break`, `continue`, `local`, `declare`/`typeset`, `readonly`, `let`, `getopts`, `mapfile`/`readarray`
- **Path & output**: `basename`, `dirname`, `echo`, `printf`
- **Structured data & transforms**: `from`/`to` (`json`, `csv`, `toml`, `yaml`), `table`, `grid`, `where`, `select`, `reject`, `get`, `first`, `last`, `skip`, `take`, `length`, `flatten`, `uniq`, `sort-by`, `reverse`, `transpose`, `group-by`, `str`, `path`, `math`, `encode`, `decode`, `json`, `calc`
- **System & diagnostics**: `time`, `times`, `timeout`, `sleep`, `umask`, `hash`, `clear`, `uname`, `whoami`, `watch`, `sys-stats`, `netstats`, `net-check`, `log-tail`, `proc-monitor`, `log-parse`
- **Advanced execution**: `exec`, `builtin`, `trap`, `hook`, `reload`
- **zsh & extended**: `setopt`, `unsetopt`, `bindkey`, `zle`, `zstyle`, `add-zsh-hook`, `autoload`, `emulate`, `is-at-least`, `zmodload`, `ai`, `wasm`, `pantry-env`

> Den also provides fast built-in implementations of common coreutils (`grep`, `ls`, `find`, `date`, `seq`, `base64`, `tree`, …). When invoked with options the builtin doesn't implement, Den transparently falls back to the real tool on `$PATH`, so advanced usage always works.

### Scripting

Full POSIX scripting — `if`/`then`/`else`, `for`, `while`, `until`, `case`, and functions — plus here-documents and traps. See the [Scripting guide](docs/SCRIPTING.md).

```bash
#!/usr/bin/env den

export PROJECT="my-app"

if test -f README.md; then
  echo "$PROJECT: README present"
fi

for file in *.zig; do
  echo "compiling $(basename "$file")"
done

greet() { echo "hello, $1"; }
greet world
```

### Extended Capabilities

| Feature | Description |
|---|---|
| [zsh compatibility](docs/ZSH_MIGRATION.md) | `setopt`/`unsetopt`, `%`-prompt escapes, glob qualifiers, arrays, associative arrays, named directories, auto-cd |
| [WASM plugins](docs/PLUGIN_DEVELOPMENT.md) | `wasm <module.wasm> <export> [args]` via a built-in interpreter; write your own |
| [AI-assisted completions](docs/EXTENDED_FEATURES.md) | `ai <describe a command>` (OpenAI/Anthropic-compatible) |
| [Distributed sessions](docs/EXTENDED_FEATURES.md) | `den --serve` / `den --connect` (loopback-only by default) |
| [Language Server](docs/EXTENDED_FEATURES.md) | `den --lsp` for editor integration |
| [Pantry integration](docs/config.md#pantry-optional) | Optional native system-dependency auto-management (`--pantry`, `pantry-env`, `{pantry}` prompt) |

## Compatibility & Migration

- Coming from **bash**? See the [Bash Migration guide](docs/BASH_MIGRATION.md).
- Coming from **zsh**? Run `den import-zsh` and see [zsh Compatibility](docs/ZSH_MIGRATION.md).
- Upgrading from an older Den / the TypeScript prototype? See the [Migration guide](docs/MIGRATION.md).
- Stuck? The [Troubleshooting guide](docs/TROUBLESHOOTING.md) covers common issues.

## Documentation

Everything is under [`./docs`](docs/). Highlights by audience:

**Get started**
- [Introduction](docs/intro.md) · [Installation](docs/install.md) · [Quick Start](docs/guide/quick-start.md) · [Usage](docs/usage.md) · [Quick Reference](docs/QUICK_REFERENCE.md)

**Use Den**
- [Features](docs/FEATURES.md) · [Builtins](docs/BUILTINS.md) · [Scripting](docs/SCRIPTING.md) · [Configuration](docs/config.md) · [Themes](docs/THEMES.md)
- [Line Editing](docs/LINE_EDITING.md) · [Tab Completion](docs/TAB_COMPLETION.md) · [Autocompletion](docs/AUTOCOMPLETION.md) · [Git Completion](docs/GIT_COMPLETION.md) · [Mid-word Completion](docs/MID_WORD_COMPLETION.md) · [History Substring Search](docs/HISTORY_SUBSTRING_SEARCH.md)
- [Advanced Usage](docs/ADVANCED.md) · [Extended Features](docs/EXTENDED_FEATURES.md) · [Custom Commands](docs/guide/custom-commands.md)

**Migrate**
- [Bash Migration](docs/BASH_MIGRATION.md) · [zsh Compatibility](docs/ZSH_MIGRATION.md) · [Migration](docs/MIGRATION.md) · [Troubleshooting](docs/TROUBLESHOOTING.md)

**Performance**
- [Benchmarks](docs/BENCHMARKS.md) · [Algorithms](docs/ALGORITHMS.md) · [Data Structures](docs/DATA_STRUCTURES.md) · [CPU Optimization](docs/CPU_OPTIMIZATION.md) · [Memory Optimization](docs/MEMORY_OPTIMIZATION.md) · [Concurrency](docs/CONCURRENCY.md) · [Profiling](docs/profiling.md)

**Develop & extend**
- [Architecture](docs/ARCHITECTURE.md) · [API Reference](docs/API.md) · [Plugin Development](docs/PLUGIN_DEVELOPMENT.md) · [Testing](docs/TESTING.md) · [CI/CD](docs/CI_CD.md) · [Dependencies](docs/DEPENDENCIES.md) · [Contributing](docs/CONTRIBUTING.md)

## Building from Source

**Requirements:** Zig 0.17.1; macOS, Linux, FreeBSD, or Windows.

```bash
zig build                            # debug build (installs only zig-out/bin/den)
zig build -Doptimize=ReleaseSmall    # release build (~1.9 MB stripped)
zig build -Doptimize=ReleaseFast     # release tuned for max speed (larger)
zig build install --prefix ~/.local  # install
zig build test                       # run core unit tests
zig build test-all                   # run all unit, LSP, subsystem, and integration suites
zig build bench                      # build internal benchmark tools
```

Release builds are stripped automatically; pass `-Dstrip=false` to keep symbols. Linux `musl` targets default to static linkage automatically.

See [Architecture](docs/ARCHITECTURE.md) for the source layout and [Testing](docs/TESTING.md) for the test framework. The full feature roadmap is in [.github/ROADMAP.md](.github/ROADMAP.md).

## Contributing

Contributions are welcome! Please read the [Contributing guide](docs/CONTRIBUTING.md) to get started.

## License

MIT License — see [LICENSE](LICENSE.md).

Made with 💙 by the Stacks team.

## Community

- [GitHub Discussions](https://github.com/den-shell/den/discussions)
- [Discord Server](https://stacksjs.com/discord)
