# Features Overview

Den provides a comprehensive set of shell features for interactive use and scripting.

**Focused guides:** [Pipelines](./pipelines.md) · [Structured Data](./structured-data.md) · [Redirections](./redirections.md) · [Job Control](./job-control.md) · [Expansions](./expansions.md) · [Scripting](../SCRIPTING.md) · [Builtins](../BUILTINS.md)

## Core Shell Capabilities

### Pipelines

Multi-stage command pipelines for data processing:

```bash
cat file.txt | grep "pattern" | sort | uniq
ls -la | awk '{print $9}' | head -10
ps aux | grep node | wc -l
```

### I/O Redirections

Full input/output redirection support:

```bash
# Output redirection
echo "Hello" > file.txt      # Overwrite
echo "World" >> file.txt     # Append

# Input redirection
sort < unsorted.txt

# Error redirection
command 2> errors.txt        # Redirect stderr
command > out.txt 2>&1       # Redirect both
command &> all.txt           # Redirect both (shorthand)

# Discard output
command > /dev/null 2>&1
```

### Background Jobs

Job control with background process management:

```bash
# Run in background
sleep 30 &

# List jobs
jobs

# Bring to foreground
fg %1

# Send to background
bg %1

# Suspend foreground job
# Press Ctrl+Z
```

### Boolean Operators

Conditional command execution:

```bash
# AND - run second if first succeeds
mkdir dir && cd dir

# OR - run second if first fails
test -f config.json || echo "No config"

# Combine operators
test -d dir && cd dir || mkdir dir
```

### Command Chaining

Sequential command execution:

```bash
# Run regardless of exit status
echo "First"; echo "Second"; echo "Third"

# Mix with conditionals
test -d build && rm -rf build; mkdir build
```

## Expansion Features

### Variable Expansion

```bash
# Basic
echo $HOME
echo ${PATH}

# With defaults
echo ${NAME:-default}
echo ${CONFIG:=fallback}

# Special variables
echo $?    # Last exit status
echo $$    # Current PID
echo $!    # Last background PID
echo $_    # Last argument
```

### Command Substitution

Capture command output:

```bash
# Modern syntax
CURRENT=$(pwd)
DATE=$(date +%Y-%m-%d)

# Use in commands
cp file.txt "backup-$(date +%s).txt"
echo "You have $(ls | wc -l) files"
```

### Arithmetic Expansion

Calculate expressions:

```bash
echo $((1 + 2))         # 3
echo $((10 * 5))        # 50
echo $((100 / 4))       # 25
echo $((17 % 5))        # 2
echo $((2 ** 10))       # 1024

# With variables
X=10
Y=3
echo $((X + Y))         # 13
```

### Brace Expansion

Generate sequences and lists:

```bash
# Sequences
echo {1..5}             # 1 2 3 4 5
echo {a..e}             # a b c d e
echo file{1..3}.txt     # file1.txt file2.txt file3.txt

# Lists
echo {foo,bar,baz}      # foo bar baz
cp file.{txt,bak}       # cp file.txt file.bak
```

### Tilde Expansion

Home directory shortcuts:

```bash
cd ~                    # Go to home
cd ~/projects           # Go to ~/projects
echo ~/.config          # Print home config path
```

### Glob Expansion

Pattern matching for files:

```bash
ls *.txt                # All .txt files
ls *.{jpg,png}          # All .jpg and .png files
ls **/*.zig             # All .zig files (recursive)
ls src/*.?s             # .ts, .js, etc.
ls file?.txt            # file1.txt, file2.txt, etc.
```

## Interactive Features

### Command History

Navigate and search history:

```bash
# View history
history

# Navigate with arrow keys
# Up/Down - Previous/Next command

# Search history
# Ctrl+R - Reverse search

# Use history expansion
!!                      # Repeat last command
!grep                   # Run last grep command
!?pattern               # Run last command with pattern
```

### Tab Completion

Intelligent auto-completion:

- **Commands** - Complete command names from PATH
- **Files** - Complete file and directory paths
- **Built-ins** - Complete built-in command names
- **Aliases** - Complete alias names

Press Tab once for completion, twice for listing options.

### Aliases

Create command shortcuts:

```bash
# Define alias
alias ll='ls -la'
alias gs='git status'

# List all aliases
alias

# Show specific alias
alias ll

# Remove alias
unalias ll
```

## Built-in Commands

Den ships **163 built-in commands** (defined in `src/utils/builtin_names.zig`) organized by category:

| Category | Commands |
| --- | --- |
| **Core** | `exit`, `help`, `true`, `false`, `:` |
| **File System** | `cd`, `pwd`, `pushd`, `popd`, `dirs`, `realpath` |
| **Environment** | `env`, `export`, `set`, `unset`, `shopt` |
| **Introspection** | `alias`, `unalias`, `type`, `which`, `enable`, `caller` |
| **Job Control** | `jobs`, `fg`, `bg`, `kill`, `wait`, `disown`, `coproc` |
| **History & Completion** | `history`, `complete`, `compgen`, `compdef`, `compinit`, `bashcompinit` |
| **Scripting** | `source`, `.`, `read`, `test`, `[`, `[[`, `eval`, `shift`, `command`, `return`, `break`, `continue`, `local`, `declare`, `typeset`, `readonly`, `let`, `getopts`, `mapfile`, `readarray` |
| **Structured Data** | `from`, `to`, `table`, `grid`, `where`, `select`, `reject`, `get`, `first`, `last`, `skip`, `take`, `length`, `flatten`, `uniq`, `sort-by`, `reverse`, `transpose`, `group-by`, `str`, `path`, `math`, `into`, `encode`, `decode`, `detect`, `par-each` |
| **Output & Coreutils** | `echo`, `printf`, `basename`, `dirname`, `ls`, `grep`, `find`, `tree`, `date`, `seq`, `base64`, `uuid`, `json`, `calc`, `http`, `parallel` |
| **System & Diagnostics** | `time`, `times`, `timeout`, `sleep`, `umask`, `hash`, `clear`, `uname`, `whoami`, `watch`, `bench`, `sys-stats`, `netstats`, `net-check`, `log-tail`, `proc-monitor`, `log-parse` |
| **Advanced & zsh** | `exec`, `builtin`, `trap`, `hook`, `reload`, `setopt`, `unsetopt`, `bindkey`, `zle`, `zstyle`, `add-zsh-hook`, `autoload`, `emulate`, `is-at-least`, `zmodload`, `ai`, `wasm` |

## Performance Characteristics

Measured on an Apple M3 Pro (macOS arm64; see [Benchmarks](../BENCHMARKS.md) for methodology and reproduce with `scripts/bench.sh comparison`):

| Metric | Den | Bash 3.2 | Zsh 5.9 |
| --- | --- | --- | --- |
| Startup (`-c true`) | **2.4 ms** | 1.7 ms | 3.1 ms |
| Command exec (per external cmd) | **0.9–1.1 ms** | 1.6 ms | 1.7–1.9 ms |
| Idle memory (clean config) | **2.5 MiB** | 2.6 MiB | 2.7 MiB |
| Binary size (`ReleaseSmall`, stripped) | **1.92 MB** | 1.96 MB | 2.05 MB |
| Dynamic libraries | **1** (libc) | 2 | 4 |

## Feature Comparison

| Feature | Den | Bash | Zsh | Fish |
| --- | --- | --- | --- | --- |
| POSIX pipelines & redirections | Yes | Yes | Yes | Partial |
| Structured data pipelines | Yes | No | No | No |
| Job control | Yes | Yes | Yes | Yes |
| Autosuggestions & syntax highlighting | Built-in | Plugin | Plugin | Built-in |
| Navigable completion grid | Built-in | No | Built-in | Built-in |
| Arrays & associative arrays | Yes | Yes | Yes | Lists |
| Functions & traps | Yes | Yes | Yes | Yes |
| WASM plugins & LSP server | Built-in | No | No | No |
| Single static binary | Yes | No | No | No |

## Next Steps

- [Pipelines](/features/pipelines) — deep dive into concurrent pipelines
- [Structured Data](/features/structured-data) — JSON, CSV, TOML, YAML, and table transforms
- [Redirections](/features/redirections) — I/O redirection details
- [Job Control](/features/job-control) — managing background processes
- [Expansions](/features/expansions) — variable, arithmetic, brace, tilde, and glob expansion
