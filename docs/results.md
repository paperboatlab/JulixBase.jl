# Results files in Julia

A results file, `.pbr`, is what a run leaves behind in every Paperboat app: a Simplicial run, an Articula simulation,
a Julia or Python script. It is a zip of plain text (a `manifest.toml` that says what ran and from what, one CSV per
time base, the events, the parameters, the log, copies of the sources), and the same files unzipped in a folder are
the same file. Its spec is paperboat's [`docs/pbr/`](https://github.com/paperboatlab/paperboat/tree/main/docs/pbr):
`container.md` (the container every Paperboat file of several parts uses) and `results.md` (its results kind).

JulixBase reads and writes it, held byte for byte to the spec's conformance fixtures, as the kit's TypeScript,
Simplicial's C++ and paperboat's Python are: every double is written in one spelling (`0.1`, `1e-7`, `-0`, `NaN`)
and read back bit for bit, so the same run saved by two apps has the same bytes and the same hashes.

## Reading

```julia
using JulixBase

r = load_results("runs/motor-step.pbr")   # the zip, or the folder form
```

```text
Results("runs/motor-step.pbr": 1 tables, 2 signals)
```

- `r["motor.w"]` is one signal: a series with `t`, `value` and `unit` (a table, Tables.jl, of `t` and `value`). A
  vector or matrix signal's `value` is a matrix, a row per time and a column per element (row-major for a matrix). A
  cell with no sample (a signal that starts late) is `missing`; `NaN` is a value. `i64` signals read as `Int64`,
  `bool` as `Bool`, `text` as `String`.
- `keys(r)` lists the signals; `r.signals` and `r.tables` are their manifest entries by id.
- `r.parameters`, `r.events`, `r.log`: the rows of `parameters.csv`, `events.csv` and `log.csv`, each a NamedTuple by
  column (`t` a `Float64`, every other cell text, `missing` where empty). A parameter's `value` is spelt as its `type`
  says: `JulixBase.decode_cell(p.value, p.type)` reads it.
- `r.origin`, `r.environment`, `r.sources`, `r.components`, `r.seeds`, `r.run`, `r.solver`, `r.views`, `r.title`,
  `r.description`: what made the run, as the manifest says; `r.manifest` is all of it, in the file's order.
- `r.hashes`: each part's hash against the manifest (`:ok`, `:wrong`, `:unchecked`). `r.unknown`: what a newer file
  added that this reader doesn't know (kept, and listed). `r.stopped`: a run that stopped while it wrote (a crash
  leaves the folder `.<name>.writing/`), read to its last whole row.
- `r.edits`: the marks that changes left in the file, oldest first (who, when, what, a note), and `r.edited`: whether
  its data was changed since the run.
- `Results` is itself a table (Tables.jl) of its first table's columns; `JulixBase.results_table(r, "ctrl")` gives
  another, so `DataFrame(r)` works where DataFrames is loaded.

`load_results` refuses (a `PbrRefused`, its `reason` one of `:not_container`, `:path`, `:link`, `:method`,
`:version`) what the container's rules refuse, and a file of another kind, or results of a newer major, is a
`PbrError`: `JulixBase.read_pbr(path)` opens any container (its manifest, its parts).

## Writing

From any Tables.jl table with a time column `t` (a NamedTuple of vectors, a DataFrame, a `SystemRun`):

```julia
t = 0:0.001:1
save_results("runs/step.pbr", (t = t, x = 1 .- exp.(-5t), u = ones(length(t)));
             units = Dict("x" => "m", "u" => "V"), title = "Step", description = "First order, τ = 0.2 s")
```

- Every column after `t` is a signal, its type from its element type: `Float64` (and any other real) `f64`, an
  integer `i64`, `Bool` `bool`, a string `text`; `missing` where a signal has no sample.
- Several time bases: `save_results(path, Dict("main" => table, "ctrl" => table2))`, a table per rate.
- `sources = [(path = "scripts/step.jl", text = read("scripts/step.jl", String))]`: copied in (plain text, up to 8 MiB
  in all; a file with a NUL byte, not UTF-8 or with a secret in it is listed by its hash only); `events`, `parameters`,
  `log`: their rows (the log keeps its first 10 000 lines and its last 1 000, a line between them saying how many were
  left out).
- What looks like a key, a token or a password is written as `[removed]`, in every text the file is given: the log, the
  parameters, the events, a text column's cells and the manifest. The log's last lines say how many there were and which
  sources weren't copied. In a script only a value that is written out counts: `password = readline()` is none.
- A value removed for its name (a column `api_token`, a parameter `mail_password.value`) is also left out of what is
  written after it, wherever it stands, when it has 8 characters or more with a letter and a digit.
- `manifest`: anything else the manifest carries (results.md), as a NamedTuple or Dict; by default the file says it
  was written by a script in this Julia (`[origin]`, `app = "script"`, `engine_version = "julia 1.11.7"`) on this
  machine (`[environment]`).
- `form = :folder` writes the folder form instead of the zip.
- Dates and times are written in UTC, to the millisecond (`2026-12-09T14:42:08.250Z`), as every library writes them.

A run written as it goes: `w = JulixBase.ResultsWriter(path, manifest)`, then `rows = JulixBase.open_table(w, "main",
["t", "x"])`, `push!(rows, [t, x])` per row, `close(w)`. Until it closes, the file is the folder `.<name>.writing/`
beside it, itself a readable results file.

`JulixBase.rewrite_results(path, path; title, description, views, add_view, note)` changes the title, the description or
the views and keeps everything else, what this library doesn't know included, as it was. The change leaves a mark in
the file (container.md 2.8) with who made it, when, your `note` and the values from before, which an app can put back.

In a session of Paperboat (Julix, or a flow that runs Julia), a results file in the project or the session's work folder
is read and written by Paperboat's own service with the session's rights: a folder that is only read stays so, and a
run shows while it is written. The files have the same bytes as those the library writes alone, and nothing changes in
a script.

## A station's run

`save_results(path, r)` writes a station's run, a `SystemRun` or a `FlowRun` from `simulate`, with what made it:

```julia
st = Station("stations/MotorMSDLumped.pst")
r = simulate(st, "flows/pid-position.psf"; solver = :rk4, duration = 3)
save_results("runs/pid-position.pbr", r; title = "PID, rk4")
```

- **Signals:** a system run's outputs, one table; a flow run's monitor inputs (`scope-x.a`, `graph-x`), a table per
  time base (the series sampled at the same times share one: `main`, then `main2`, …). A vector sample is a signal
  with a `shape`, text a `text` signal.
- **`guaranteed`:** false when a Julia callback `u(t)` fed the run; then two apps computing it may not give the same
  bits.
- **What ran:** `[results.run]` (finished, its start and end in UTC, `stop` its last time), `[results.solver]` (the
  settings the run was given, the flow's and the keywords'), `parameters.csv` (the station's props and initial
  states, a flow's variables), `log.csv` (the station's messages).
- **What made it:** the flow file, copied under `sources/` (the primary source, which decides stale); the station's
  `.pst` listed by its module's hash and size, its text files (`station.toml`, `descriptor.toml`, `main.cpp`, …)
  copied under `sources/<its path less .pst>/`, the module never copied; `[[component]]` the station's module, Julia,
  Wasmtime and every package of the session's manifest (`git-tree-sha1:…`); `sources = [(path = "run.jl", text = …,
  role = "script")]` adds your script.

A flow given as its text rather than its file has no path, so it isn't a source. The random seeds a flow's blocks
drew are not reported by the module yet (Simplicial's engine reports them in stage 10 of the results format), so a
flow run has no `[[seed]]`.

## The container

`JulixBase.read_pbr`, `PbrWriter` (`add_part!`, `append_part`, `close`), `rewrite_pbr`, `format_double` and
`parse_double` are the container itself, for any kind. A kind JulixBase doesn't know opens as a container only.

## What this library settles

Where the spec leaves a choice to each library, JulixBase takes the simplest:

- **The manifest is read by JulixBase's own TOML reader,** not the standard library's: Julia's `TOML` gives tables
  without their keys' order (a rewrite writes the keys it doesn't know in the order they were read, container.md 2.7)
  and refuses offset date-times, which are valid TOML. Dates and times are kept as their text, `PbrTime`
  (`Dates.DateTime(t)` converts one).
- **A column's type comes from its Julia element type,** an integer column is `i64` (Python's writer, with untyped
  lists, writes numbers as `f64`).
- **A station's run** lists the `.pst` in `[[source]]` by its module's hash and size, as Simplicial's results do (the
  module is what the bit-identity guarantee names), and the `.pst`'s text files as sources of their own at
  `<the .pst's path>/<file>`; its `PACKAGE.json` (the package's index) is not copied.
- **`[environment]`** names the OS as Python's library does: `os` is `linux`, `darwin` or `windows`, `os_version` the
  kernel's release (Windows' version), `arch` Julia's `Sys.ARCH`, `cores` the logical cores.
- **A file is read whole into memory** (a zip or a folder), not part by part: a run of a few hundred megabytes needs
  that much memory to open.
