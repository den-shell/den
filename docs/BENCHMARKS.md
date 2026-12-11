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
| **Den** | `main` (post-v0.3.0), `zig build -Doptimize=ReleaseSmall` (stripped, no unwind tables, local symbols discarded) |
| **Bash** | 3.2.57 (`/bin/bash`) |
| **Zsh** | 5.9 (`/bin/zsh`) |

(Fish was not installed on the reference machine, so it is not benchmarked here rather than estimated.)

## Shell comparison

Den is the stripped `ReleaseSmall` build.

| Metric | Den | Bash 3.2 | Zsh 5.9 |
|---|---|---|---|
| **Startup** (`-c true`) | **2.4 ms** | 1.7 ms | 3.1 ms |
| **Command exec** (per external cmd) | **0.9–1.1 ms** | 1.6 ms | 1.7–1.9 ms |
| **Idle memory** (clean config) | **2.5 MiB** (2,592 KiB) | 2.6 MiB (2,656 KiB) | 2.7 MiB (2,736 KiB) |
| **Binary size** | **1.92 MB** | 1.96 MB | 2.05 MB |
| **Dynamic libraries** | **1** (libSystem) | 2 | 4 |

(Absolute timings shift with machine load; the relative ordering is stable. Measured with clean `HOME` and `DEN_NO_UPDATE_CHECK=1`.)

### Honest interpretation

- **Startup** dropped from 3.9 ms (v0.1.0) → 2.7 ms (v0.3.0) → **2.4 ms** (skipping `/etc/paths.d` scans on non-login `-c`, pre-sizing `env`, lazy history & `ThreadPool`, and bypassing the compound parser on single commands) — faster than zsh 5.9 and within ~0.7 ms of macOS's trust-cached `/bin/bash`.
- **Command execution** dropped from ~1.7–2.0 ms to **~0.9–1.1 ms** per external command via a `posix_spawnp()` fast path (with stack-allocated `argv` and zero `fork()` page-table duplication on non-interactive external commands), beating both bash 3.2 (~1.6 ms) and zsh 5.9 (~1.7–1.9 ms).
- **Idle memory** dropped from 4.6 MB → 4.0 MB → **2.5 MiB** (`1,440 KiB` physical footprint, `36 KiB` heap allocated!) by moving `FunctionManager.call_stack` off the stack, heap-boxing interactive subsystems (`LineEditor`, `PromptRenderer`), lazily allocating & growing history on demand, and disabling Zig's 256 KB per-thread `sigaltstack` in release builds — lower than both bash and zsh.
- **Binary size** dropped from 2.34 MB to **1.92 MB** stripped (smaller than system `/bin/bash` and `/bin/zsh`) by enabling `link_gc_sections`, `discard_local_symbols`, `dead_strip_dylibs`, `.unwind_tables = .none`, and `.omit_frame_pointer = true` on release builds, while keeping all 163 built-in commands, `zunic` Unicode tables, WASM, LSP, AI, and the SHA-256 self-updater.
- **Dependencies** remain Den's cleanest win: **1** (`libSystem` / libc) on macOS and **0** on static Linux `musl` builds, vs 2 for bash and 4 for zsh.

Reducing startup time and footprint further is tracked on the [roadmap](https://github.com/den-shell/den/blob/main/.github/ROADMAP.md). CI enforces startup, idle memory, command exec, external `posix_spawnp`, and binary size budgets on both Linux and macOS in `.github/workflows/performance.yml`. If you reproduce materially different numbers, please open an issue with your environment.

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

Den also ships Zig micro-benchmarks for its own subsystems (startup, command execution, history, completion, prompt, CPU, memory, concurrency) under [`bench/`](https://github.com/den-shell/den/tree/main/bench). These measure Den's internals in isolation — they are not cross-shell comparisons:

```sh
zig build bench            # build the benchmark executables
./zig-out/bin/startup_bench
./zig-out/bin/completion_bench
```

See also [Profiling](./profiling.md), [CPU Optimization](./CPU_OPTIMIZATION.md), and [Memory Optimization](./MEMORY_OPTIMIZATION.md).
