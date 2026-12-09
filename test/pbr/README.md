# The pbr conformance fixtures

Every library that reads or writes a Paperboat container ([container.md](../container.md)) and its
results kind ([results.md](../results.md)) MUST pass these, byte for byte: the kit's TypeScript, the
engine's C++, JulixBase's Julia, paperboat's Python. A fixture changes only here.

```
numbers.csv            the one spelling of a double, and what a reader takes and refuses
read/container/<case>  what a reader of any kind takes, refuses or flags
read/tables/<case>     the CSV dialect
read/results/<case>    the results kind
write/<case>           what a writer is given, and the bytes it must write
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
`numbers.csv` against a reference in Python (`float.hex`, `repr`'s digits); and checks each part's hash
and size against its manifest where `expected.json` says they agree. The zips come from the script's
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
- `unknown`: what a reader of container 1.0 and results 1.0 doesn't know, kept and counted in its "not
  shown" line: `key <dotted path>` (the outermost unknown key; `results.signal[0].quality` for a key in
  the first signal), `part <path>` (a role the kind doesn't know), `table <id>` (a table kind),
  `signal <id>` (a signal type, skipped), `column <table>/<id>` (a column no signal names). An
  extension is never unknown.
- `tables`, `events`, `parameters`, `log` (results): each table's columns as a reader of results 1.0
  decodes them (`t` and every signal of a known type, a vector's or matrix's element columns by their
  ids); the other parts' rows as objects by column, `t` as bits, `value` as its cell's text, every
  other cell as text.
- `stopped`: a `writing` container, read up to its last whole line.

## input.json (write)

A writer writes the case's `folder/` exactly: every part's bytes, the manifest's included (the
canonical manifest, container.md 2.7). It also writes the zip, which must open in another library's
reader and pass `unzip -t`; the zip's own bytes are not compared (each deflate differs).

- **A container writer** (`container-minimal`, `binary-part`): `manifest` is every manifest key but
  `format`, `version`, `state` and `[[part]]`; `parts` are `{path, type, role, text | base64, extra}`
  (`extra`: keys the kind adds to the part). The writer adds the rest: the versions, `state =
  "complete"`, and each part's `bytes` and `sha256`, in path order.
- **A results writer** (`minimal`, `two-rates`, `changes`, `events`, `numbers`, `types`, `blanks`,
  `made-of`): `manifest` is what the caller gives (no `format`, `kind`, versions, `state`, `[[part]]`;
  no `part` or `rows` in a table; no `sha256`, `bytes` or `copied` for a copied source); `sources` the
  copied sources (`{path, copied, text}`); `tables` each table's columns by id, `t` first, in the
  column order to write; `events`, `parameters`, `log` the rows. The writer adds the parts
  (`tables/<id>.csv`, `events.csv`, `parameters.csv`, `log.csv`, the copies), each table's `part` and
  `rows`, and each copied source's `sha256`, `bytes` and `copied`.
- **A rewrite** (`rewrite`): `source/` and `source.pbr` are a results 1.1 file; `input.json` says
  what changes (`title`, and `add_view`, one view appended). Every unknown key, part and column comes
  out as it went in.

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
| `read/results/made-of` | sources (a flow, a station's text files, its module not copied), components, seeds (one past i64), the environment, `parameters.csv`, `log.csv`, two views, a title and a multi-line description, an extension |
| `read/results/crashed` | the folder form, `writing`, `running`, a last row cut short |
| `read/results/newer-minor` | results 1.1: an unknown key, part, table kind, column and signal type, an extension: read, kept, counted |
| `write/*` | as above; `rewrite` keeps every unknown key and part of a 1.1 file |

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
