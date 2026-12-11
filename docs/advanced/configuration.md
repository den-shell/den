# Advanced Configuration

This page covers patterns beyond the [Configuration reference](../config.md): layered config, project-local overrides, and sharing settings with other shells.

## Config discovery and explicit overrides

Den loads `den.jsonc` from the first user-owned location that exists:

1. `$XDG_CONFIG_HOME/den/den.jsonc` (when `XDG_CONFIG_HOME` is set)
2. `$XDG_CONFIG_HOME/den.jsonc`
3. `~/.config/den/den.jsonc`
4. `~/.config/den.jsonc`

For security, Den **never** auto-loads untrusted project-local `./den.jsonc` files from your current working directory. To run a workspace with a dedicated configuration, pass it explicitly:

```bash
den --config ./den.jsonc
```

## Splitting `~/.denrc`

`~/.denrc` is plain shell sourced at startup. Keep it small and `source` focused files so the same environment works in Den *and* a fallback shell:

```bash
# ~/.denrc
source "$HOME/.dotfiles/env.sh"      # exports + PATH
source "$HOME/.dotfiles/aliases.sh"  # aliases
```

```bash
# ~/.zshrc (fallback) — single source of truth
source "$HOME/.dotfiles/env.sh"
source "$HOME/.dotfiles/aliases.sh"
```

> Keep shared files POSIX-compatible (no shell-specific syntax) so both shells agree.

## PATH on a fresh login

On macOS, GUI terminals start a login shell with a minimal `PATH`. Den builds the full system `PATH` from `/etc/paths` and `/etc/paths.d/*` automatically (like `path_helper`), then your `~/.denrc` exports layer on top. Prepend your own directories in `env.sh`:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

## Conditional configuration

Because `~/.denrc` is a script, you can branch on environment:

```bash
[ -n "$SSH_CONNECTION" ] && export EDITOR=vim || export EDITOR="code --wait"
command -v eza >/dev/null && alias ls='eza'
```

## Skipping startup files

```bash
den --norc        # start without sourcing ~/.denrc
```

## See also

- [Configuration reference](../config.md) · [Themes](../THEMES.md) · [Shell Integration](./shell-integration.md)
