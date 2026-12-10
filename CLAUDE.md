# Claude Code Guidelines

## About

A modern POSIX-compliant shell written in Zig, delivering native performance with a ~1.8MB binary and ~5ms startup time (5-9x faster than bash/zsh/fish). It includes built-in commands, pipelines, I/O redirection, job control, variable/command/arithmetic/brace/tilde/glob expansion, persistent history, tab completion, and aliases, plus a zsh compatibility layer, AI-assisted completions, distributed sessions, a WebAssembly plugin host, and an LSP server.

## Build & Test

- Minimum Zig version: `0.17.1` (pinned in `build.zig.zon` and `.github/workflows/`)
- Build binary: `zig build` (or `zig build release-target` for only the `den` executable)
- Run full test suite: `zig build test-all`
- Format Zig sources: `zig fmt src/ tests/`

## Linting (Docs & Config)

- Use **pickier** for linting non-Zig files — never use eslint directly
- Run `bunx --bun pickier .` to lint, `bunx --bun pickier . --fix` to auto-fix

## Dependencies

- **buddy-bot** handles dependency updates — not renovatebot
- **better-dx** provides shared dev tooling as peer dependencies — do not install its peers (e.g., `typescript`, `pickier`, `bun-plugin-dtsx`) separately if `better-dx` is already in `package.json`
- If `better-dx` is in `package.json`, ensure `bunfig.toml` includes `linker = "hoisted"`

## Commits

- Use conventional commit messages (e.g., `fix:`, `feat:`, `chore:`)
