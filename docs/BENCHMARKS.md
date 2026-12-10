# Benchmarks

All numbers on this page are **measured and reproducible** — there are no aspirational or hand-written figures. Run them yourself with `scripts/bench.sh comparison` (it uses [`hyperfine`](https://github.com/sharkdp/hyperfine) when available).

> Benchmarks are machine-, OS-, and version-specific. The table below is one data point, not a universal claim. Reproduce on your own hardware before drawing conclusions.

## Methodology

- **Tool:** `hyperfine` (warmup runs + many timed runs, mean ± σ reported).
- **Startup:** `<shell> -c true` — the bare interpreter cost, no rc files.
- **Command exec:** 100 invocations of an external `/usr/bin/true` in a POSIX `while` loop; per-command figure is the total divided by 100 (verified against 10x sequential external invocations minus startup). This is dominated by OS `fork`/`exec`, so all shells land close together.
- **Idle memory:** RSS of the shell started with a clean config (`den --norc`, `bash --norc --noprofile -i`, `zsh -f -i`), sampled via `ps`.
- **Binary size / dependencies:** `stat` and `otool -L`.

## Test environment (reference run)

| | |
|---|---|
| **Machine** | Apple M3 Pro, arm64 |
| **OS** | macOS 27.2.1 (arm64) |
| **Den** | v0.3.0, `zig build -Doptimize=ReleaseSmall` (stripped) |
| **Bash** | 3.2.57 (`/bin/bash`) |
| **Zsh** | 5.9 (`/bin/zsh`) |

(Fish was not installed on the reference machine, so it is not benchmarked here rather than estimated.)

## Shell comparison

Den is the v0.3.0 stripped `ReleaseSmall` build.

| Metric | Den 0.3.0 | Bash 3.2 | Zsh 5.9 |
|---|---|---|---|
| **Startup** (`-c true`) | **2.7 ms** | 1.5 ms | 2.7 ms |
| **Command exec** (per external cmd) | **~1.6 ms** | ~1.5 ms | ~1.6 ms |
| **Idle memory** (clean config) | 4.0 MB | 2.6 MB | 2.7 MB |
| **Binary size** | 2.34 MB | 1.96 MB | 2.05 MB |
| **Dynamic libraries** | **1** (libSystem) | 2 | 4 |

(Absolute timings shift with machine load; the relative ordering is stable. The reference run above was taken with clean `HOME` and `DEN_NO_UPDATE_CHECK=1`.)

### Honest interpretation

- **Startup** dropped from 3.9 ms (v0.1.0) to **2.7 ms** (v0.3.0) — matching zsh 5.9 and instant to a human. Bash remains ~1 ms faster at bare startup due to smaller fixed init/link overhead.
- **Command execution** is dominated by the OS `fork`/`exec` syscalls; Den matches zsh (~1.6 ms) and sits right beside bash (~1.5 ms).
- **Idle memory** dropped from 4.6 MB to **4.0 MB** (after shrinking `LineEditor` and heap-slicing history/undo state) — still higher than bare bash/zsh because Den ships completion, autosuggestions, syntax highlighting, and a git prompt built in with no external plugins.
- **Binary size** is **2.34 MB** stripped (~1.12 MB `.tar.gz`), reflecting 163 built-in commands, `zunic` Unicode tables, WASM interpreter, LSP server, AI completion, and the SHA-256 self-updater. (System `/bin/bash` and `/bin/zsh` on macOS are multi-architecture universal binaries at ~2.0 MB on disk.)
- **Dependencies** are where Den wins cleanly: it links only `libSystem` (libc) on macOS and **0** dynamic libraries on static Linux `musl` builds, while bash also links `libncurses` and zsh links `libpcre`, `libiconv`, and `libncurses`.

Reducing startup time and idle footprint further is tracked on the [roadmap](../.github/ROADMAP.md). If you reproduce materially different numbers, please open an issue with your environment.

## Reproducing

```sh
# Prerequisites
brew install hyperfine          # accurate timing (optional but recommended)
zig build -Doptimize=ReleaseSmall

# Full shell comparison (startup, exec, memory, size, deps)
scripts/bench.sh comparison

# Or measure startup directly
hyperfine -N --warmup 30 './zig-out/bin/den -c true' 'bash -c true' 'zsh -c true'
```

## Internal micro-benchmarks

Den also ships Zig micro-benchmarks for its own subsystems (startup, command execution, history, completion, prompt, CPU, memory, concurrency) under [`bench/`](../bench). These measure Den's internals in isolation — they are not cross-shell comparisons:

```sh
zig build bench            # build the benchmark executables
./zig-out/bin/startup_bench
./zig-out/bin/completion_bench
```

See also [Profiling](./profiling.md), [CPU Optimization](./CPU_OPTIMIZATION.md), and [Memory Optimization](./MEMORY_OPTIMIZATION.md).
