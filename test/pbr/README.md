# The pbr conformance fixtures

Every library that reads or writes a Paperboat container ([container.md](../container.md)) and its
results kind ([results.md](../results.md)) MUST pass these, byte for byte: the kit's TypeScript, paperboat's
C++ (`paperboat::pbr`) and Python, JulixBase's Julia. A fixture changes only here.

```
numbers.csv            the one spelling of a double, and what a reader takes and refuses
read/container/<case>  what a reader of any kind takes, refuses or flags
read/tables/<case>     the CSV dialect
read/results/<case>    the results kind
write/<case>           what a writer is given, and the bytes it must write
api/<case>             the pbr API (../api.md): a root, requests and the answers they must get
```

## A case

| File | What |
| --- | --- |
| `folder/` | the folder form: the container's parts at their paths |
| `file.pbr` | the zip form, made from `folder/` by `scripts/pbr-fixtures.py zip`: `manifest.toml` first and stored, then every other part in path order, deflated (stored when its media type is binary), every entry dated 1980-01-01 00:00 with the UTF-8 flag |
| `zip.json` | when the zip differs from that: `methods` (an entry's method), `zip64` (Zip64 records on every entry, the classic fields at their maximum), `descriptors` (sizes in data descriptors), `add` (entries no folder can hold: a `..`, a case clash, a reserved name, a symbolic link), `first` (another entry first), `zip: false` (no zip: the case is a folder only) |
| `expected.json` | (`read/`) what a reader must make of it |
| `input.json` | (`write/`) what a writer's caller gives it |

CI (`scripts/pbr-fixtures.py check`) makes every zip again and fails unless it is byte-identical to
the one kept; validates every manifest against [manifest.schema.json](../manifest.schema.json); checks
`numbers.csv` against a reference in Python (`float.hex`, `repr`'s digits); checks each part's hash
and size against its manifest where `expected.json` says they agree (and every part of a `write/` case);
checks that the edit marks of every manifest chain (each mark's `before` is the `after` the last one left, the last
`after` is the part's hash, the undo parts are there and read) and agree with `expected.json`'s `edits`; validates
every [kinds/](../kinds/) file against its schema; and validates every API case against
[api/case.schema.json](api/case.schema.json), the routes it asks for against [api.md](../api.md), and the files it
names against the fixtures. The zips come from the script's
own zip writer and deflate, so they don't depend on a zlib build.

## Values in JSON

`expected.json` and `input.json` write every value so no language's own spelling enters:

- a double as `{"f64": "<its IEEE 754 bits, 16 lower-case hex digits>"}` in a manifest, and as the
  bare 16 hex digits in a table's column;
- a date and time as `{"datetime": "2026-12-09T14:42:09Z"}`;
- an integer as a JSON number (every one in the fixtures is below 2^53), except an `i64` column's
  cells, which are strings of digits;
- strings, booleans, arrays and tables as themselves; a missing cell as `null`; a `bool` cell as
  `true` or `false`.

A NaN read from a file compares equal to any NaN; every NaN a fixture writes is `7ff8000000000000`.

## numbers.csv

`bits,hex,text,use,note`. `use`:

- `both`: writing the double `bits` gives `text`, and reading `text` gives `bits` (any NaN for NaN);
- `read`: reading `text` gives `bits` (a spelling a reader takes but a writer never writes);
- `refuse`: reading `text` is refused (`bits` and `hex` are empty).

`hex` is Python's `float.hex` of the same double, for a person to read. `read/results/numbers` and
`write/numbers` hold every `both` row as a table.

## expected.json (read)

```json
{
  "forms": ["folder", "zip"],
  "opens": "kind",
  "state": "complete",
  "manifest": { "format": "paperboat", "…": "…" },
  "parts": { "tables/main.csv": { "listed": true, "hash": "ok" } },
  "unknown": [],
  "tables": { "main": { "t": ["0000000000000000", "…"], "x": ["3ff0000000000000", "…"] } },
  "events": [], "parameters": [], "log": [],
  "stopped": true
}
```

- `forms`: the forms to read. A case that can't be a folder (a `..`, a link) is `["zip"]`; a crashed
  run is `["folder"]`.
- `opens`: `"kind"` (a reader that knows the kind reads it as that kind), `"container"` (every reader
  opens it as a container only: an unknown kind, a newer kind major), or `false` (refused).
- `refusal` (when refused), one word: `not-container` (the first entry isn't the manifest), `path` (a
  name that breaks container.md 1.2: `..`, a reserved name, a case clash), `link` (a symbolic link),
  `method` (a method other than stored or deflated), `version` (a newer container major, with `needs`,
  the version it names).
- `manifest`: every key of the manifest, the unknown ones too, as values.
- `parts`: every file but the manifest: `listed` (in `[[part]]`), `hash` (`ok`, `wrong`, or `unchecked`
  for a part not listed or a `writing` container).
- `unknown`: what a reader of container 1.1 and results 1.1 doesn't know, kept and counted in its "not
  shown" line: `key <dotted path>` (the outermost unknown key; `results.signal[0].quality` for a key in
  the first signal), `part <path>` (a role the kind doesn't know), `table <id>` (a table kind),
  `signal <id>` (a signal type, skipped), `column <table>/<id>` (a column no signal names). An
  extension is never unknown.
- `tables`, `events`, `parameters`, `log` (results): each table's columns as a reader of results 1.1
  decodes them (`t` and every signal of a known type, a vector's or matrix's element columns by their
  ids); the other parts' rows as objects by column, `t` as bits, `value` as its cell's text, every
  other cell as text.
- `stopped`: a `writing` container, read up to its last whole line.
- `edits` and `edited` (a case with `[[edit]]`, container.md 2.8): for each mark in order, `{ "n", "what",
  "in_force", "undoable" }` (is it in force; may it be undone now), and whether the file shows as Edited. CI
  checks them against the marks with its own copy of the rule.

## input.json (write)

A writer writes the case's `folder/` exactly: every part's bytes, the manifest's included (the
canonical manifest, container.md 2.7). It also writes the zip, which must open in another library's
reader and pass `unzip -t`; the zip's own bytes are not compared (each deflate differs).

- **A container writer** (`container-minimal`, `binary-part`): `manifest` is every manifest key but
  `format`, `version`, `state` and `[[part]]`; `parts` are `{path, type, role, text | base64, extra}`
  (`extra`: keys the kind adds to the part). The writer adds the rest: the versions, `state =
  "complete"`, and each part's `bytes` and `sha256`, in path order.
- **A results writer** (`minimal`, `two-rates`, `changes`, `events`, `numbers`, `types`, `blanks`,
  `made-of`, `secrets`, `secrets-again`, `series`): `manifest` is what the caller gives (no `format`, `kind`, versions, `state`,
  `[[part]]`; no `part` or `rows` in a table; no `sha256`, `bytes` or `copied` for a copied source);
  `sources` the sources (`{path, copied, text}`, `copied` for one that is); `tables` each table's columns by id, `t` first,
  in the column order to write; `events`, `parameters`, `log` the rows. The writer adds the parts
  (`tables/<id>.csv`, `events.csv`, `parameters.csv`, `log.csv`, the copies), each table's `part` and
  `rows`, and each copied source's `sha256`, `bytes` and `copied`.
- **A rewrite** (`rewrite`): `source/` and `source.pbr` are a results 1.2 file; `input.json` says
  what changes (`title`, and `add_view`, one view appended). Every unknown key, part and column comes
  out as it went in.
- **An edit** (`edit-data`, `edit-whole`, `edit-twice`, `edit-meta`, `undo`, `undo-whole`, `subset`): `source/` and `source.pbr` are the file
  before, `folder/` and `file.pbr` the file after, every part's bytes compared (the zip's own bytes are not).
  `input.json` has `writer`, who writes now (`at`, `via`, `by`: the mark's own words, so the bytes don't depend on a
  clock or a host) and one of:
  - `edit`: `{ app, app_version, note, summary, ops }`, the ops of [results.md](../results.md) ("Edits"), every
    double as `{"f64": …}`; `POST edit`'s body (`summary` absent: the writer composes it);
  - `patch`: `{ app, app_version, title, description, views }`, `PATCH file`'s body;
  - `undo`: `{ app, app_version, edit }`;
  - `subset`: `{ app, app_version, from: { path }, signals, range: [from, to], parameters }`: `from.path` is
    the source's path as the writer knows it, written in the mark with the hash of `source/manifest.toml`.

  The writer writes `version = "1.1"`, the mark, the `edits/` parts and every part and key it doesn't touch as it
  came (container.md 5.1, 5.7). A library alone and the service must give the same bytes.

## The cases

| Case | What a reader does |
| --- | --- |
| `read/container/minimal` | reads it: one table, one signal; the manifest stored, the table deflated |
| `read/container/stored` | every entry stored |
| `read/container/zip64` | Zip64 records on a small file |
| `read/container/data-descriptors` | sizes after the data (flag bit 3) |
| `read/container/unicode` | paths, a title and a column id in NFC |
| `read/container/case-clash`, `dot-dot`, `reserved-name` | refuses: `path` |
| `read/container/symlink` | refuses: `link` |
| `read/container/not-first` | refuses: `not-container` (the manifest isn't the first entry) |
| `read/container/method` | refuses: `method` (bzip2) |
| `read/container/toml-1-1` | refuses: `not-container` (`created` without seconds: TOML 1.1, and a manifest is TOML 1.0) |
| `read/container/not-listed` | reads it; a part the manifest doesn't list is kept and flagged |
| `read/container/bad-hash` | reads it; the table's hash is flagged |
| `read/container/writing` | a `writing` folder, its last line cut short: read up to the last whole line |
| `read/container/binary-part` | a screenshot with a binary part: opened as a container, the part kept, named, its hash checked |
| `read/container/newer-minor` | container 1.1: unknown keys, a table, a part, an extension: read, kept, counted |
| `read/container/newer-major` | container 2.0: refuses, `version`, needs `2.0` |
| `read/container/kind-major`, `unknown-kind` | results 2.0, a kind `sketch`: opened as a container only |
| `read/tables/quoting` | a comma, a quote, a line break, a leading and a trailing space; a quoted header |
| `read/tables/crlf` | `\r\n` read as `\n` |
| `read/tables/missing` | missing against `NaN` against `""` |
| `read/tables/integers` | `i64` past 2^53 and at its limits; `bool` |
| `read/tables/time` | `log.csv`'s `time` column, with and without fractions of a second |
| `read/results/minimal` | one table, one signal |
| `read/results/two-rates` | a variable-step `main` and a fixed `ctrl` at 1 ms, each its own `t` |
| `read/results/changes` | a `changes` table of a `hold` signal, three rows |
| `read/results/events` | two rows at the same `t` (left limit, then right); `events.csv` with a crossing, a `when`, a mode switch and the stop |
| `read/results/numbers` | every `both` row of `numbers.csv` as a column |
| `read/results/types` | `i64`, `bool`, `text`; a vector (`shape = [3]`) and a matrix (`[2, 2]`, row-major) |
| `read/results/blanks` | a signal that starts late: missing only before its first sample |
| `read/results/gaps` | cells missing in the middle of a signal: a line drawn of it breaks there |
| `read/results/made-of` | sources (a flow, a station's text files, its module not copied), components, seeds (one past i64), the environment, `parameters.csv`, `log.csv`, two views, a title and a multi-line description, an extension |
| `read/results/crashed` | the folder form, `writing`, `running`, a last row cut short |
| `read/results/series` | results 1.1: a held series with per-signal events (`events.csv`'s `signal` column, plus a run-wide event), a vector with `labels`, and a signal with `start_date` |
| `read/results/newer-minor` | results 1.2: an unknown key, part, table kind, column and signal type, an extension: read, kept, counted |
| `read/container/edited` | container 1.1: a data mark and a meta mark, in force, the undo part and its fragment: shows as Edited |
| `read/container/undone` | the edit and its undo: the first mark is not in force, the undo can be undone (a redo), not Edited, the table's hash is the original's |
| `write/*` | as above; `series` writes results 1.1; `rewrite` keeps every unknown key and part of a 1.2 file |
| `write/secrets` | passwords in each text a writer is given (container.md 5.6): a flow's strings, a program's text, a text column, events, parameters (one a JSON text), the log and the manifest; five sources, of which three are not copied |
| `write/secrets-again` | values removed for their names, followed (container.md 5.6) into a text column, events, settings, the log, the manifest and two sources; a row removed by its path; and what stays: ordinary words, a short password, names, ids and paths |
| `write/times` | dates and times given with an offset, a short or a fine fraction, or none: each in UTC, whole seconds without a fraction, else milliseconds as three digits |
| `write/edit-data` | `set`, `clear` and `delete_rows` on one table (5 of its 12 cells, so the replaced values are kept); the mark, its spans, `edits/1.ndjson` and the manifest fragment |
| `write/edit-whole` | an edit that replaces 7 of 12 cells: more than half, so the table is kept whole, the first time, in `edits/1/tables/main.csv` |
| `write/edit-twice` | a second large edit of that table (11 of 12 cells): no second copy, `edits/2.ndjson` keeps the replaced values only, with compact row lists |
| `write/undo-whole` | the undo of `write/edit-whole`: the table back to its original, its redo kept as `cells` records of the cells that differ, no whole copy |
| `write/edit-meta` | a description and a view set; merged into the meta mark before it (same app, same person), its fragment gaining the new keys |
| `write/undo` | the undo of `write/edit-data`: the table back to its original bytes, its own mark and `edits/2.ndjson`, the redo |
| `write/subset` | a subset of an edited file: one signal, a time range, no parameters; a new `created`, the marks kept without their `undo`, no `edits/` |
| `api/*` | the API cases (below) |

## The API cases

`api/<case>/case.json`, valid against [api/case.schema.json](api/case.schema.json): a root, and steps of one request
and the answer it must get ([api.md](../api.md)). A harness (the service's tests, a library alone, the kit's client
against a fake service built from the same cases) runs the steps in order, on a fresh root:

- `root.files`: the files in the root, by their path: a string is a fixture of this folder (a `.pbr`, or any file),
  `{ "text": … }` a file of that text; `write` says whether the root may be written (default no). `service` names
  the `via` and `by` the service writes in marks, and a step's `clock` the time it takes as now.
- `request`: `method`, `path` (the route after `/pbr/0/`; `{id}` is the `id` of the last answer that had one),
  `query`, `headers` (`null`: the header is left out; a write without `Paperboat-Pbr` is refused), and its body:
  `body` JSON, `text`, or `file` (a fixture's bytes).
- `response`: the `status`; `headers` the answer must have (those named only); and one body: `json` (equal after
  parsing, numbers by value, any key order; the string `"@any"` matches any value, and as the whole `json` any body),
  `text`, `base64` (the exact bytes: columns frames), `file` (byte for byte the bytes of that fixture file: this is
  how a case holds the service to the write fixtures) or `registry` (`kinds`: `{ "kinds": [every file of
  [../kinds/](../kinds/) as JSON] }`, `results`: that kind's file as JSON).

| Case | What it holds |
| --- | --- |
| `hello`, `head`, `manifest`, `check`, `state`, `state-stale` | open and inspect: heads, the manifest and its ETag, parts, the check (a wrong hash, an edited file's note), the stale rule |
| `results` | signals, exact rows as CSV and as columns frames, `thin`, `at` |
| `edits` | the marks of an edited and undone file, newest first, with what is in force and what can be undone |
| `edit-data`, `edit-whole`, `edit-twice`, `undo`, `patch`, `subset`, `write-live` | the service writes what the write fixtures say, byte for byte: edit, edit keeping the table whole, a second large edit keeping values only, undo and its conflict, a merged meta mark, a subset, a file written while it is made |
| `errors`, `read-only` | every error code and status of api.md 1.4 that a case can reach |
| `find`, `kinds` | find in a folder; the kinds registry |

## A copy in another repository: PIN

Each repository that holds a library keeps a copy of this folder under its tests, with the paperboat
commit it came from in a file `PIN` (the commit's full hash, one line). Its CI checks the copy is
byte for byte the fixtures at that commit:

```sh
curl -fsSL "https://raw.githubusercontent.com/paperboatlab/paperboat/$(cat tests/pbr/PIN)/scripts/pbr-fixtures.py" \
  | python3 - pin-check tests/pbr
```

To take newer fixtures, from a paperboat checkout: `scripts/pbr-fixtures.py pin <that repo>/tests/pbr
<commit>` writes the fixtures at that commit and its `PIN`. Both fetch the commit from GitHub
(`--repo` names another clone or URL).
