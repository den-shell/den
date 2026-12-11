# Installation

Den ships as a single, self-contained native binary (~1.92 MB stripped) with zero external runtime dependencies. Install via your preferred package manager, run the install script, download a prebuilt binary, or compile from source.

## Quick install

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

```sh [From Source]
git clone https://github.com/den-shell/den.git
cd den
zig build -Doptimize=ReleaseSmall
zig build install --prefix ~/.local
```

:::

The install script downloads the latest release archive for your OS and CPU architecture, verifies it, and installs `den` to `/usr/local/bin` (or `~/.local/bin` when installing user-locally). Supported environment variables: `DEN_VERSION` (default `latest`), `INSTALL_DIR`, and `FORCE=true`.

## Prebuilt binaries

Prebuilt release archives are published on [GitHub Releases](https://github.com/den-shell/den/releases) for **macOS** (`arm64` / `x64`), **Linux** (`x64` / `arm64`, static musl with 0 dynamic libraries), **FreeBSD** (`x64` / `arm64`), and **Windows** (`x64` / `arm64`).

::: code-group

```sh [macOS (arm64)]
curl -fsSL https://github.com/den-shell/den/releases/latest/download/den-darwin-arm64.tar.gz | tar xz
chmod +x den && mv den /usr/local/bin/den
```

```sh [macOS (x64)]
curl -fsSL https://github.com/den-shell/den/releases/latest/download/den-darwin-x64.tar.gz | tar xz
chmod +x den && mv den /usr/local/bin/den
```

```sh [Linux (arm64)]
curl -fsSL https://github.com/den-shell/den/releases/latest/download/den-linux-arm64.tar.gz | tar xz
chmod +x den && mv den /usr/local/bin/den
```

```sh [Linux (x64)]
curl -fsSL https://github.com/den-shell/den/releases/latest/download/den-linux-x64.tar.gz | tar xz
chmod +x den && mv den /usr/local/bin/den
```

:::

## Distribution packages

Packaging definitions live in [`packaging/`](https://github.com/den-shell/den/tree/main/packaging):

- **Debian / Ubuntu** — `.deb` (`packaging/build-deb.sh`)
- **Fedora / RHEL** — `.rpm` (`packaging/build-rpm.sh`, `den.spec`)
- **Arch Linux** — `PKGBUILD`
- **Nix** — `flake.nix` / `default.nix`

## Upgrading Den

Den includes a built-in, SHA-256 verified self-updater that replaces the active binary in place from [`den-shell/den` GitHub Releases](https://github.com/den-shell/den/releases):

```sh
den upgrade          # download, verify SHA-256, and install latest release
den upgrade --check  # check whether a newer release is available without installing
den upgrade --force  # reinstall the latest version
```

Interactive sessions also perform a non-blocking background update check (cached for 24 hours in `~/.cache/den/update-check.json`) and surface a quiet hint when a newer version is out. Disable automatic checks with `DEN_NO_UPDATE_CHECK=1` or `"updates": { "check": false }` in `den.jsonc`.

## Building from source

**Requirements:** Zig **0.17.1** (pinned in `build.zig.zon`) on macOS, Linux, FreeBSD, or Windows.

```sh
git clone https://github.com/den-shell/den.git
cd den
zig build -Doptimize=ReleaseSmall      # ~1.92 MB stripped release binary
zig build install --prefix ~/.local    # installs to ~/.local/bin/den
```

Release builds automatically strip symbols and unwind tables (pass `-Dstrip=false` to keep debug symbols). Linux `musl` targets default to static linkage automatically. See [Architecture](./ARCHITECTURE.md) and [Testing](./TESTING.md) if you plan to contribute.

## Setting Den as your login shell

You can switch automatically with `den set-shell`, or configure `/etc/shells` manually:

1. Register Den as an allowed login shell:

   ```sh
   echo "$(command -v den)" | sudo tee -a /etc/shells
   ```

2. Set Den as your default shell:

   ```sh
   chsh -s "$(command -v den)"
   ```

3. Open a new terminal. Coming from zsh? Run `den import-zsh` to preview and migrate your `~/.zshenv`, `~/.zprofile`, and `~/.zshrc` into `~/.denenv`, `~/.denprofile`, and `~/.denrc`.

::: tip
Your previous shell stays listed in `/etc/shells`, so you can switch back at any time with `chsh -s /bin/zsh` (or `/bin/bash`).
:::

## Next steps

- [Quick Start](./guide/quick-start.md) — try interactive editing, pipelines, and structured data
- [Usage](./usage.md) — CLI flags, scripts, and subcommands
- [Configuration](./config.md) — `~/.denenv`, `~/.denrc`, and `den.jsonc`
- [Migration](./ZSH_MIGRATION.md) — moving cleanly from zsh or bash
