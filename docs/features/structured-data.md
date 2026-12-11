# Structured Data Pipelines

Traditional POSIX shells pass untyped byte streams between commands, forcing you to chain `awk`, `sed`, `cut`, and `jq` for everyday inspection tasks. Den supports standard POSIX text pipes **and** ships native structured data builtins — parse JSON, CSV, TOML, YAML, or whitespace-aligned tables, filter and transform rows, and render crisp tables or re-serialize back to any format.

## Parsing & serializing (`from` / `to`)

Use `from <format>` to parse text into structured values and `to <format>` to serialize back out. Supported formats: **`json`**, **`csv`**, **`toml`**, and **`yaml`**.

```bash
# Parse JSON and render as a formatted table
cat package.json | from json | table

# Read a CSV file and export as JSON
from csv < metrics.csv | to json

# Convert YAML configuration into TOML
cat config.yaml | from yaml | to toml
```

For classic Unix tools that emit whitespace-aligned columns (`ps`, `df`, `ls -l`), use `detect columns`:

```bash
ps aux | detect columns | first 10 | table
df -h | detect columns | select Filesystem Size Avail Mounted | table
```

## Filtering & projecting rows

Narrow datasets with `where`, `select`, `reject`, `get`, and slicing helpers:

```bash
# Filter rows with ==, !=, >, <, >=, <=, or =~
ls | where size > 1000 | select name size | table

# Pull a single field or element
cat package.json | from json | get scripts
ls | get 0

# Slice and count
from csv < events.csv | where status == error | skip 5 | take 20 | table
from csv < events.csv | where status == error | length
```

| Command | Usage | Purpose |
| --- | --- | --- |
| `where` | `where <field> <op> <value>` | Keep rows matching `==`, `!=`, `>`, `<`, `>=`, `<=`, or `=~` |
| `select` | `select <col1> [col2...]` | Keep only the named columns |
| `reject` | `reject <col1> [col2...]` | Drop the named columns |
| `get` | `get <field\|index>` | Extract a field from a record or element from a list |
| `first` / `last` | `first [n]` · `last [n]` | Take the first or last `n` rows |
| `skip` / `take` | `skip <n>` · `take <n>` | Offset and limit rows |
| `length` | `length` | Count list elements, table rows, or string characters |

## Shaping & aggregating

Reshape tables and lists directly in the pipeline:

```bash
# Sort, reverse, and deduplicate
from csv < deploys.csv | sort-by duration | reverse | first 5 | table
from json < tags.json | flatten | uniq

# Group and inspect schema
from csv < logs.csv | group-by level | table
from json < users.json | columns
from json < users.json | rename old_name new_name | compact
```

Available shaping builtins include: `sort-by`, `group-by`, `reverse`, `flatten`, `uniq`, `transpose`, `enumerate`, `wrap`, `columns`, `values`, `headers`, `compact`, `rename`, `append`, and `prepend`.

## Strings, math, paths, types & encoding

Den also ships focused subcommand families so common one-liners never need an external process:

::: code-group

```bash [Strings (str)]
echo "hello world" | str upcase
str replace foo bar "foo-baz-foo"
str split , "a,b,c"
```

```bash [Math (math)]
echo "10 20 30 40" | math sum
echo "10 20 30 40" | math avg
math sqrt 144
```

```bash [Paths (path)]
path parse /usr/local/bin/den
path basename /usr/local/bin/den
path exists ./build.zig
```

```bash [Types & Encoding]
echo 42 | into float
echo yes | into bool
echo "hello" | encode base64
echo "aGVsbG8=" | decode base64
```

:::

## Rendering & utilities

- **`table`** — format piped records or lists into an aligned terminal table.
- **`grid`** — pack items into a compact multi-column grid (`ls | grid`, `seq 1 20 | grid`).
- **`par-each`** — run an operation across pipeline items in parallel.
- **`bench`** — run a built-in micro-benchmark (`bench --rounds 100 echo hello`).
- **`http`** — make HTTP requests directly (`http get https://api.github.com/repos/den-shell/den | from json | select full_name stargazers_count | table`).

## Next steps

- [Pipelines](./pipelines.md) — concurrent stages, exit status, and POSIX pipe semantics
- [Builtins Reference](../BUILTINS.md) — complete guide to Den's 163 built-in commands
- [Scripting](../SCRIPTING.md) — combining structured pipelines with functions and loops
