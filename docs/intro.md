# Introduction

**Den** is a modern, POSIX-compliant shell written in [Zig](https://ziglang.org). It pairs the familiarity of bash and zsh with native performance, compile-time memory safety, and a single self-contained binary — no runtime, no plugin manager, no shell startup tax.

Den was originally prototyped in TypeScript/Bun and rewritten from scratch in Zig for native speed, predictable memory usage, and zero-dependency distribution.

## Why Den

- **Instant startup & fast execution** — ~2.4 ms cold start (`-c true`, faster than zsh) and ~0.9–1.1 ms external command spawns via `posix_spawnp` (faster than both bash and zsh).
- **Single lean binary** — **1.92 MB** stripped (smaller than system bash and zsh) and **2.5 MiB** idle RSS, linking only libc on macOS and **0** dynamic libraries on static Linux musl.
- **Memory safe** — written in Zig with explicit allocators, bounds checking, and compile-time safety.
- **Batteries included** — **163 built-in commands**, structured data pipelines (`from json`, `where`, `select`, `table`), interactive line editing, inline autosuggestions, syntax highlighting, git prompt, and navigable tab completion out of the box.
- **Extensible** — WebAssembly plugins (`wasm`), AI-assisted completions (`ai`), distributed shell sessions (`--serve` / `--connect`), an LSP server (`--lsp`), and a SHA-256 verified self-updater (`den upgrade`).
- **Drop-in compatible** — POSIX-compliant scripting, a zsh compatibility layer with automated migration (`den import-zsh`), and a clear bash migration path.

See [Benchmarks](./BENCHMARKS.md) for measured, reproducible `hyperfine` numbers you can verify on your own hardware.

## What ships out of the box

| Area | Highlights | Learn more |
| --- | --- | --- |
| **Interactive prompt** | Two-line or single-line prompt, async git status, runtime version modules, built-in themes | [Themes & Prompt](./THEMES.md) |
| **Line editor & completion** | Emacs & Vi keymaps, live syntax highlighting, fish-style autosuggestions, grid completion, mid-word path expansion | [Line Editing](./LINE_EDITING.md) · [Tab Completion](./TAB_COMPLETION.md) |
| **Structured data** | Parse and transform JSON, CSV, TOML, YAML, and tabular output natively in pipelines | [Structured Data](./features/structured-data.md) |
| **POSIX & zsh scripting** | Functions, arrays, associative arrays, glob qualifiers, traps, here-docs, job control | [Scripting](./SCRIPTING.md) · [Builtins](./BUILTINS.md) |
| **Extended tooling** | WASM plugins, AI completions, LSP server, distributed sessions, `den upgrade` | [Extended Features](./EXTENDED_FEATURES.md) |

## Where to go next

1. **[Install Den](./install.md)** via Pantry, Homebrew, install script, prebuilt binary, or Zig source.
2. Follow the **[Quick Start](./guide/quick-start.md)** for a guided tour of your first interactive session.
3. **[Configure](./config.md)** `~/.denenv`, `~/.denrc`, and `~/.config/den/den.jsonc` — or run `den import-zsh` to bring over your existing zsh setup.
4. Keep the **[Quick Reference](./QUICK_REFERENCE.md)** handy for shortcuts and everyday patterns.

## Community & License

- [GitHub Repository](https://github.com/den-shell/den)
- [GitHub Discussions](https://github.com/den-shell/den/discussions)
- [Stacks Discord Server](https://stacksjs.com/discord)

Released under the [MIT License](https://github.com/den-shell/den/blob/main/LICENSE.md).
