---
layout: home
title: Den Shell — A modern POSIX shell written in Zig
description: A fast, memory-safe, POSIX & zsh-compatible shell written in Zig. 2.4 ms startup, 1.92 MB single binary, 163 built-in commands, and native structured data pipelines.

hero:
  name: "den shell // written in zig"
  text: "A modern shell built for native speed"
  tagline: "POSIX-compliant, zsh-compatible, and batteries-included in a single 1.92 MB Zig binary — with 163 builtins, structured data pipelines, live syntax highlighting, autosuggestions, and zero plugin manager overhead."
  announcement:
    tag: "v0.3.1"
    text: "2.4 ms cold start · 1.92 MB stripped binary · 163 built-in commands"
    link: /BENCHMARKS
  actions:
    - theme: brand
      text: Install Den
      link: /install
    - theme: alt
      text: Quick Start
      link: /guide/quick-start
    - theme: alt
      text: Benchmarks
      link: /BENCHMARKS
  code:
    - file: "interactive"
      lang: "bash"
      content: |
        ➜  ~/code/den git:(main) den -v
        den 0.3.1 (zig 0.17.1, arm64-macos)

        ➜  ~/code/den git:(main) git che<TAB>
        checkout   cherry-pick   check-ignore   check-ref-format

        ➜  ~/code/den git:(main) cd /u/l/b<TAB>
        ➜  ~/code/den git:(main) cd /usr/local/bin

        ➜  ~/code/den git:(main) ls -lh $(which den)
        -rwxr-xr-x  1 user  staff   1.9M  den
    - file: "data"
      lang: "bash"
      content: |
        # Parse JSON, CSV, TOML, or YAML in pipes
        ➜  cat package.json | from json | get scripts | table

        # Filter and project structured tables
        ➜  ls | where size > 1000 | select name size | table

        # Query whitespace-aligned Unix command output
        ➜  ps aux | detect columns | first 5 | table

        # Convert formats in one pipeline
        ➜  from csv < metrics.csv | where ms > 100 | to json
    - file: "script"
      lang: "bash"
      content: |
        #!/usr/bin/env den
        # Full POSIX + zsh scripting at native speed

        export PROJECT="den"
        files=(src/**/*.zig)

        build_release() {
          local target="${1:-ReleaseSmall}"
          echo "Building $PROJECT ($target) across ${#files[@]} files"
          zig build -Doptimize="$target" && echo "Done in $((SECONDS))s"
        }

        build_release ReleaseSmall
    - file: "migrate"
      lang: "bash"
      content: |
        # Preview what migrates from ~/.zshenv, ~/.zprofile, ~/.zshrc
        ➜  den import-zsh

        # Append translated aliases, exports, functions & sources
        ➜  den import-zsh --write

        # Make Den your login shell & keep it fresh with SHA-256 verification
        ➜  den set-shell
        ➜  den upgrade --check

features:
  - title: "Instant startup, zero plugin tax"
    icon: "⚡"
    span: 2
    link: /BENCHMARKS
    linkText: "Read the benchmarks"
    details: "2.4 ms cold start (faster than zsh 5.9), ~0.9–1.1 ms external command spawns via posix_spawnp (faster than both bash and zsh), and 2.5 MiB idle RSS — all with completion, autosuggestions, syntax highlighting, and an async git prompt compiled straight in."
  - title: "163 built-in commands"
    icon: "🎯"
    link: /BUILTINS
    linkText: "Browse builtins"
    details: "POSIX core, job control, coreutils with automatic $PATH fallback, zsh widgets, diagnostics, and data transforms — no external plugin manager required."
  - title: "Structured data in POSIX pipes"
    icon: "📊"
    link: /features/structured-data
    linkText: "Explore structured data"
    details: "Parse JSON, CSV, TOML, and YAML with from/to, query columns with where, select, sort-by, and group-by, and render crisp tables or grids."
  - title: "Modern interactive line editor"
    icon: "⌨️"
    link: /LINE_EDITING
    linkText: "See line editing"
    details: "Emacs and Vi keymaps, live syntax highlighting, fish-style inline autosuggestions, history substring search, mid-word path completion, and a navigable completion grid."
  - title: "Drop-in zsh & bash compatibility"
    icon: "🔄"
    link: /ZSH_MIGRATION
    linkText: "Migration guides"
    details: "Bring your scripts and muscle memory. Supports setopt/unsetopt, bindkey, glob qualifiers, arrays, associative arrays, and automated migration with den import-zsh."
  - title: "Single 1.92 MB Zig binary"
    icon: "🛡️"
    link: /ARCHITECTURE
    linkText: "Inspect architecture"
    details: "Compiled with Zig 0.17.1 for memory safety and tiny footprints: 1 dynamic library (libc) on macOS, 0 on static Linux musl, plus SHA-256 verified den upgrade."
  - title: "WASM plugins, AI completions, LSP & remote sessions"
    icon: "🧩"
    span: 2
    link: /EXTENDED_FEATURES
    linkText: "Explore extended features"
    details: "Extend Den with sandboxed WebAssembly modules via the built-in interpreter, ask ai to draft shell commands, connect your editor to den --lsp, or share sessions over loopback with den --serve and den --connect."
---

<div class="DenMetrics">
  <div class="DenMetric">
    <span class="DenMetric-value">2.4 ms</span>
    <span class="DenMetric-label">Cold startup</span>
    <span class="DenMetric-sub"><code>den -c true</code> — faster than zsh 5.9</span>
  </div>
  <div class="DenMetric">
    <span class="DenMetric-value">~1.0 ms</span>
    <span class="DenMetric-label">External spawn</span>
    <span class="DenMetric-sub"><code>posix_spawnp</code> fast path — beats bash &amp; zsh</span>
  </div>
  <div class="DenMetric">
    <span class="DenMetric-value">1.92 MB</span>
    <span class="DenMetric-label">Single binary</span>
    <span class="DenMetric-sub">2.5 MiB idle RSS · 0 dylibs on static Linux musl</span>
  </div>
  <div class="DenMetric">
    <span class="DenMetric-value">163</span>
    <span class="DenMetric-label">Built-in commands</span>
    <span class="DenMetric-sub">POSIX, structured data, coreutils &amp; zsh widgets</span>
  </div>
</div>

## Install in seconds

Den ships as a single self-contained native binary for **macOS**, **Linux** (static musl), **FreeBSD**, and **Windows**:

::: code-group

```sh [Pantry]
pantry install den
```

```sh [Homebrew]
brew install stacksjs/tap/den
```

```sh [Install Script]
curl -fsSL https://raw.githubusercontent.com/den-shell/den/main/scripts/install.sh | bash
```

```sh [From Source (Zig 0.17.1)]
git clone https://github.com/den-shell/den.git
cd den
zig build -Doptimize=ReleaseSmall && zig build install --prefix ~/.local
```

:::

Already installed? Run `den upgrade` any time to download, SHA-256 verify, and replace your binary in place.

<div class="DenPaths">
  <a href="/guide/quick-start">
    <strong>Quick Start <span aria-hidden="true">→</span></strong>
    <span>Run your first interactive session, pipelines, job control, and structured queries in five minutes.</span>
    <code>den</code>
  </a>
  <a href="/ZSH_MIGRATION">
    <strong>Migrate from zsh or bash <span aria-hidden="true">→</span></strong>
    <span>Translate aliases, exports, and functions from your existing rc files without overwriting anything.</span>
    <code>den import-zsh</code>
  </a>
  <a href="/config">
    <strong>Configure &amp; Theme <span aria-hidden="true">→</span></strong>
    <span>Tailor prompts, async git status, keybindings, and history in clean declarative JSONC.</span>
    <code>~/.config/den/den.jsonc</code>
  </a>
</div>

## Measured performance, not marketing numbers

Measured on an Apple M3 Pro (macOS arm64) with [`hyperfine`](https://github.com/sharkdp/hyperfine) against system Bash 3.2.57 and Zsh 5.9, using Den's stripped `ReleaseSmall` build. Reproduce on your own machine with `scripts/bench.sh comparison`.

| Metric | Den (v0.3.1) | Bash 3.2 | Zsh 5.9 |
| --- | --- | --- | --- |
| **Startup** (`-c true`) | **2.4 ms** | 1.7 ms | 3.1 ms |
| **Command exec** (per external cmd) | **0.9–1.1 ms** | 1.6 ms | 1.7–1.9 ms |
| **Idle memory** (clean config) | **2.5 MiB** | 2.6 MiB | 2.7 MiB |
| **Binary size** | **1.92 MB** | 1.96 MB | 2.05 MB |
| **Dynamic libraries** | **1** (libc) | 2 | 4 |

Den beats Zsh 5.9 on every metric and beats Bash 3.2 on external process spawning, idle RSS, binary size, and dynamic library count — while shipping 163 builtins, Unicode tables, completion, autosuggestions, syntax highlighting, git prompt, WASM, LSP, and self-update support with zero external plugins. Dive into the full methodology in [Benchmarks](/BENCHMARKS) and [CPU Optimization](/CPU_OPTIMIZATION).

## Structured data right inside POSIX pipes

Keep your classic Unix pipelines — and reach for native structured transforms whenever you need to inspect JSON, CSV, TOML, YAML, or command tables without piping through `jq`, `awk`, and `sed`:

```bash
# Inspect JSON directly as a formatted table
cat package.json | from json | get scripts | table

# Query file listings or CSV logs with familiar operators
ls | where size > 4096 | select name size | sort-by size | reverse | table

# Parse whitespace-aligned Unix command output into structured rows
df -h | detect columns | select Filesystem Size Avail Mounted | table

# Built-in string, math, path, and encoding utilities
echo "10 20 30 40" | math avg
echo "hello den" | encode base64
```

Read the full guide in [Structured Data Pipelines](/features/structured-data).

## Familiar config, zero surprises

Den follows zsh's clean separation of startup files alongside a declarative, user-owned `den.jsonc` configuration (untrusted project-local `./den.jsonc` files are never auto-loaded):

| File | When it runs | Best for |
| --- | --- | --- |
| `~/.config/den/den.jsonc` | Every shell | Prompt format, theme, history, completion, keybindings, aliases |
| `~/.denenv` | Every shell (including `den -c` & scripts) | `$PATH`, `$EDITOR`, exported environment variables |
| `~/.denprofile` | Login shells | One-time login environment setup |
| `~/.denrc` | Interactive shells | Interactive aliases, shell functions, `bindkey`, prompt hooks |

```jsonc
{
  "prompt": {
    "format": "{symbol} {path}{git}{modules} ",
    "path_style": "full",
    "git_style": "compact",
    "show_git": true
  },
  "history": {
    "max_entries": 50000,
    "search_mode": "fuzzy",
    "ignore_duplicates": true
  },
  "keybindings": {
    "mode": "emacs"
  }
}
```

Explore every option in the [Configuration Reference](/config) and [Themes & Prompt](/THEMES).

## Everything built in

| Category | Built-ins & Capabilities |
| --- | --- |
| **Core & Scripting** | `cd`, `pushd`, `popd`, `dirs`, `export`, `local`, `declare`, `readonly`, `trap`, `eval`, `exec`, `source`, `getopts`, `mapfile`, `coproc` |
| **Structured Data** | `from`, `to` (`json`/`csv`/`toml`/`yaml`), `detect`, `where`, `select`, `reject`, `get`, `sort-by`, `group-by`, `table`, `grid`, `str`, `math`, `path`, `into`, `encode`, `decode` |
| **Interactive & Completion** | Emacs & Vi modes, live syntax highlighting, inline autosuggestions, history substring search, git completion, mid-word path completion (`/u/l/b` → `/usr/local/bin`) |
| **Fast Coreutils** | `ls`, `grep`, `find`, `tree`, `date`, `seq`, `base64`, `uuid`, `json`, `calc`, `http`, `parallel`, `watch`, `bench` (with automatic `$PATH` fallback for specialized flags) |
| **Extended & zsh** | `setopt`, `bindkey`, `zle`, `zstyle`, `autoload`, `emulate`, `wasm`, `ai`, `den --lsp`, `den --serve`, `den upgrade`, `den import-zsh` |

<figure class="DenSignoff">

```text
     _
  __| | ___ _ __
 / _` |/ _ \ '_ \
| (_| |  __/ | | |
 \__,_|\___|_| |_|
```

<figcaption>

Den Shell is free, open source, and MIT licensed —
<a href="https://den-shell.org">den-shell.org</a> ·
<a href="https://github.com/den-shell/den">github.com/den-shell/den</a> ·
<a href="/intro">Read the Docs</a>

</figcaption>

</figure>
