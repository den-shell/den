# Usage

Den works interactively at your terminal, as a fast POSIX/zsh script interpreter, as a remote session server, and as an editor language server.

## Interactive shell

```bash
den
```

Interactive sessions open with a responsive prompt, inline autosuggestions from history, live syntax highlighting, and a navigable tab-completion menu:

```text
➜  ~/projects/den git:(main) echo "Hello from Den!"
Hello from Den!
```

## Running commands and scripts

```bash
# Run a single command string
den -c 'echo "Today is $(date +%Y-%m-%d)"'

# Run a script file
den script.sh

# Execute directly via shebang (#!/usr/bin/env den)
./script.sh
```

Example `script.sh`:

```bash
#!/usr/bin/env den
export PROJECT="my-app"

for file in *.zig; do
  echo "checking $(basename "$file")"
done
```

See the [Scripting guide](./SCRIPTING.md) for control flow, functions, arrays, here-documents, and traps.

## Built-in subcommands

Den ships a handful of dedicated CLI subcommands alongside the shell itself:

| Command | Purpose |
| --- | --- |
| `den upgrade` | Download, SHA-256 verify, and install the latest GitHub release (`--check`, `--force`) |
| `den import-zsh` | Inspect and migrate `~/.zshenv`, `~/.zprofile`, and `~/.zshrc` (`--write` to apply) |
| `den set-shell` | Register Den and configure it as your login shell |

## Common CLI flags

| Flag | Description |
| --- | --- |
| `-c <command>` | Execute a command string and exit |
| `-l`, `--login` | Start as a login shell (sources `~/.denprofile`) |
| `-i`, `--interactive` | Force interactive mode |
| `--norc` | Skip loading `~/.denenv`, `~/.denprofile`, `~/.denrc`, and `den.jsonc` |
| `--config <path>` | Load an explicit `den.jsonc` configuration file |
| `--pantry` / `--no-pantry` | Enable or disable optional native [Pantry](./config.md#pantry-optional) integration (overrides config and `DEN_PANTRY`) |
| `-v`, `--version` | Print version information |
| `--serve` / `--connect` | Start or join a [distributed session](./EXTENDED_FEATURES.md) |
| `--lsp` | Run the [language server](./EXTENDED_FEATURES.md) over stdio for editor integration |

## Startup file order

When Den starts (without `--norc`), it loads configuration in predictable order:

1. **Declarative config** — `$XDG_CONFIG_HOME/den/den.jsonc`, `$XDG_CONFIG_HOME/den.jsonc`, `~/.config/den/den.jsonc`, or `~/.config/den.jsonc` (or `--config <path>`).
2. **`~/.denenv`** — sourced by every shell (interactive, scripts, and `den -c`). Put `$PATH` and exports here.
3. **`~/.denprofile`** — sourced by login shells.
4. **`~/.denrc`** — sourced by interactive shells (aliases, functions, `bindkey`, prompt hooks).

See [Configuration](./config.md) for full details.

## Next steps

- [Quick Start](./guide/quick-start.md) — hands-on walkthrough
- [Features Overview](./features/overview.md) — core shell, expansions, and comparisons
- [Structured Data](./features/structured-data.md) — native JSON, CSV, TOML, and YAML pipelines
- [Builtins Reference](./BUILTINS.md) — all 164 built-in commands
