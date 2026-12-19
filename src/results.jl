# The results kind of the Paperboat container (paperboat's docs/pbr/results.md): a run's signals, events, parameters
# and log, on src/pbr.jl.
#
#     r = load_results("runs/motor-step.pbr")      # a zip or a folder
#     r["motor.w"]                                  # a Series: t, value, unit
#     r.parameters, r.origin, r.views               # parameters.csv's rows, [origin], [[results.view]]
#     save_results("out.pbr", (t = [0.0, 0.5], x = [1.0, 0.5]); units = Dict("x" => "m"))
#
# Every double is written in the container's one spelling (container.md 3.3) and read back bit for bit; what a newer
# minor adds is kept on rewrite and counted in `unknown`.

const RESULTS_KIND_VERSION = "1.0"
const RESULTS_TABLE_KINDS = Set(["variable", "fixed", "changes"])
const RESULTS_TYPES = Set(["f64", "i64", "bool", "text"])
const RESULTS_PRIMARY_ROLES = Set(["flow", "model", "script", "cell"])
const EVENTS_HEADER = ["t", "kind", "name", "value", "note"]
const PARAMETERS_HEADER = ["kind", "name", "value", "type", "unit", "path", "description"]
const LOG_HEADER = ["wall", "t", "level", "source", "text"]
const COPY_LIMIT = 8 << 20  # the plain-text sources copied in, in all (container.md 4.1)

const RESULTS_KEYS = Dict{Tuple, Vector{String}}(
    ("results",) => ["model", "guaranteed", "reference", "tolerance", "run", "solver", "table", "signal", "view"],
    ("results", "tolerance") => ["rtol", "atol"],
    ("results", "run") => ["id", "status", "started", "finished", "start", "stop"],
    ("results", "solver") => ["name", "rtol", "atol", "dt", "max_step"],
    ("results", "table") => ["id", "part", "kind", "unit", "dt", "rows"],
    ("results", "signal") => ["id", "table", "name", "unit", "display_unit", "path", "description", "type",
                              "interpolation", "shape", "tolerance"],
    ("results", "signal", "tolerance") => ["rtol", "atol"],
    ("results", "view") => ["name", "mode", "signals", "x", "y", "cursors", "display_units", "hidden"],
)

# The keys results.md gives as doubles: a whole number given for one is written as a double (container.md 2.7).
const RESULTS_DOUBLES = [("run", "start"), ("run", "stop"), ("table", "dt"), ("view", "x"), ("view", "cursors"),
                         ("view", "y"), ("tolerance", nothing), ("signal", "tolerance"), ("solver", "rtol"),
                         ("solver", "atol"), ("solver", "dt"), ("solver", "max_step")]

"""`element_ids(signal)`: a signal's column ids, its id or one per element of its shape, 1-based, row-major (`pos[1]`, `R[1,2]`)."""
function element_ids(signal::AbstractDict)
    shape = get(signal, "shape", nothing)
    (shape === nothing || isempty(shape)) && return [String(signal["id"])]
    idx = Iterators.product((1:n for n in reverse(shape))...)  # the last index runs fastest
    ["$(signal["id"])[$(join(reverse(collect(i)), ','))]" for i in vec(collect(idx))]
end

results_items(m, key) = (s = get(m, "results", nothing); v = s isa AbstractDict ? get(s, key, nothing) : nothing;
                         v isa AbstractVector ? v : Any[])

# What a reader of results 1.0 doesn't know (results.md, "Newer files"): keys, table kinds, signal types and columns
# no signal names
function results_unknown(c::PbrContainer)
    found = String[]
    section = get(c.manifest, "results", TomlTable())
    section isa AbstractDict || return found
    append!(found, ["key results.$k" for k in keys(section) if !(k in RESULTS_KEYS[("results",)])])
    run = get(section, "run", nothing)
    run isa AbstractDict && append!(found, ["key results.run.$k" for k in keys(run) if !(k in RESULTS_KEYS[("results", "run")])])
    for name in ("table", "signal", "view")
        for (i, item) in enumerate(results_items(c.manifest, name))
            item isa AbstractDict || continue
            append!(found, ["key results.$name[$(i - 1)].$k" for k in keys(item) if !(k in RESULTS_KEYS[("results", name)])])
        end
    end
    tables = results_items(c.manifest, "table")
    signals = results_items(c.manifest, "signal")
    append!(found, ["table $(t["id"])" for t in tables if !(get(t, "kind", nothing) in RESULTS_TABLE_KINDS)])
    append!(found, ["signal $(s["id"])" for s in signals if !(get(s, "type", "f64") in RESULTS_TYPES)])
    for t in tables
        haskey(c.parts, get(t, "part", "")) || continue
        header = try
            first(csv_part(c, t["part"]))
        catch e
            e isa PbrError || rethrow()
            continue  # said when the table is read
        end
        named = Set(["t"; [e for s in signals if get(s, "table", nothing) == t["id"] for e in element_ids(s)]])
        append!(found, ["column $(t["id"])/$h" for h in header if !(h in named)])
    end
    found
end

const RESULTS = register_kind!(PbrKind("results", RESULTS_KIND_VERSION; roles = ["table", "events", "parameters"],
                                       keys = RESULTS_KEYS, inline = ["tolerance"], unknown = results_unknown))

# ---- reading ----

"""`decode_cell(text, type)`: a cell as its type's value (`f64` a `Float64`, `i64` an `Int64`, `bool`, `text` a `String`); missing is `missing`."""
decode_cell(::Union{Nothing, Missing}, _) = missing
function decode_cell(text::AbstractString, type)
    type == "f64" && return parse_double(text)
    type == "i64" && return parse_i64(text)
    type == "bool" && return parse_bool(text)
    String(text)
end

# A column's values with the narrowest element type: Vector{Float64}, or Vector{Union{Missing, Float64}} with a gap
narrow(v::Vector) = isempty(v) ? v : identity.(v)

"""
A results file read (`load_results`): `r["motor.w"]` a [`Series`](@ref) of one signal (`t`, `value`, `unit`, ...); `keys(r)` the
signals; `r.parameters`, `r.events`, `r.log` its parts' rows (each a NamedTuple by column: `t` a `Float64`, the
rest text, `missing` where a cell is); `r.origin`, `r.environment`, `r.sources`, `r.components`, `r.seeds`, `r.run`,
`r.solver`, `r.views`, `r.title`, `r.description`; `r.tables` and `r.signals` (their manifest entries by id);
`r.manifest` (all of it, as read), `r.unknown` (what a 1.0 reader doesn't know, kept), `r.stopped` (a run that
stopped while it wrote: read to its last whole row), `r.hashes` (each part's hash: `:ok`, `:wrong` or `:unchecked`).

A table (Tables.jl) of its first table's columns; `results_table(r, id)` gives another.
"""
struct Results
    container::PbrContainer
    manifest::TomlTable
    title::Union{Nothing, String}
    description::Union{Nothing, String}
    origin::TomlTable
    environment::TomlTable
    sources::Vector{Any}
    components::Vector{Any}
    seeds::Vector{Any}
    run::TomlTable
    solver::TomlTable
    views::Vector{Any}
    tables::OrderedDict{String, TomlTable}
    signals::OrderedDict{String, TomlTable}
    state::Union{Nothing, String}
    stopped::Bool
    unknown::Vector{String}
    columns::Dict{String, OrderedDict{String, Vector}}
    events::Vector{NamedTuple}
    parameters::Vector{NamedTuple}
    log::Vector{NamedTuple}
    hashes::OrderedDict{String, Symbol}
end

Base.show(io::IO, r::Results) = print(io, "Results(", repr(r.container.source), ": ", length(r.tables), " tables, ",
                                      length(r.signals), " signals", r.stopped ? ", stopped" : "", ")")
Base.keys(r::Results) = collect(keys(r.signals))
Base.haskey(r::Results, id::AbstractString) = haskey(r.signals, id)

sub_table(m, key) = (v = get(m, key, nothing); v isa AbstractDict ? v : TomlTable())
sub_list(m, key) = (v = get(m, key, nothing); v isa AbstractVector ? v : Any[])

"""
    load_results(path) -> Results

Read a results file, the zip form or the folder form: every table, events, parameters and the log, and every part's
hash. A `PbrRefused` when a reader must refuse it; a `PbrError` when it isn't results this library reads (another
kind, or a newer results major: `read_pbr` opens it as a container).
"""
function load_results(path::AbstractString)
    c = read_pbr(path)
    (c.opens == :kind && c.kind == "results") ||
        throw(PbrError("$path: a $(c.kind) $(something(c.kind_version, "?")) file, not results $RESULTS_KIND_VERSION: it opens as a container only (read_pbr)"))
    m = c.manifest
    section = sub_table(m, "results")
    get_s(k) = (v = get(m, k, nothing); v isa String ? v : nothing)
    tables = OrderedDict{String, TomlTable}(t["id"] => t for t in results_items(m, "table") if t isa AbstractDict && haskey(t, "id"))
    signals = OrderedDict{String, TomlTable}(s["id"] => s for s in results_items(m, "signal")
                                             if s isa AbstractDict && haskey(s, "id") && get(s, "type", "f64") in RESULTS_TYPES)
    r = Results(c, m, get_s("title"), get_s("description"), sub_table(m, "origin"), sub_table(m, "environment"),
                sub_list(m, "source"), sub_list(m, "component"), sub_list(m, "seed"), sub_table(section, "run"),
                sub_table(section, "solver"), results_items(m, "view"), tables, signals, c.state, c.stopped,
                copy(c.unknown), Dict{String, OrderedDict{String, Vector}}(),
                part_rows(c, "events.csv", ("t",)), part_rows(c, "parameters.csv", ()), part_rows(c, "log.csv", ("t",)),
                OrderedDict{String, Symbol}(p => check_part(c, p) for p in keys(c.parts)))
    for (id, t) in tables
        haskey(c.parts, get(t, "part", "")) && read_columns!(r, id)
    end
    r
end

function column_types(r::Results, table_id)
    types = Dict{String, String}("t" => "f64")
    for s in values(r.signals)
        get(s, "table", nothing) == table_id || continue
        for e in element_ids(s)
            types[e] = get(s, "type", "f64")
        end
    end
    types
end

function read_columns!(r::Results, table_id)
    types = column_types(r, table_id)
    part = r.tables[table_id]["part"]
    header, rows = csv_part(r.container, part)
    keep = [(i, h, types[h]) for (i, h) in enumerate(header) if haskey(types, h)]
    cols = OrderedDict{String, Vector}(h => Any[] for (_, h, _) in keep)
    for row in rows
        try
            for (i, h, ty) in keep
                push!(cols[h], decode_cell(row[i], ty))
            end
        catch e
            e isa PbrError || rethrow()
            throw(PbrError("$part, row $(rows.row): $(e.msg)"))
        end
    end
    for (h, v) in cols
        cols[h] = narrow(v)
    end
    r.columns[table_id] = cols
end

function part_rows(c::PbrContainer, path, doubles)
    haskey(c.parts, path) || return NamedTuple[]
    header, rows = csv_part(c, path)
    names = Tuple(Symbol.(something.(header, "")))
    NamedTuple[NamedTuple{names}(Tuple(h in doubles && v !== nothing ? parse_double(v) : something(v, missing)
                                       for (h, v) in zip(header, row))) for row in rows]
end

"""`results_table(r, id = first) -> NamedTuple`: a table's known columns, `t` and each signal's (a vector's elements by their ids), a Tables.jl table."""
function results_table(r::Results, table_id::AbstractString = first(keys(r.tables)))
    cols = get(r.columns, table_id, nothing)
    cols === nothing && throw(KeyError(table_id))
    NamedTuple{Tuple(Symbol.(keys(cols)))}(Tuple(values(cols)))
end

function _results_events(rows::Vector{NamedTuple}, signal_id::AbstractString)
    out = Event[]
    for row in rows
        if hasproperty(row, :signal)
            sig = getproperty(row, :signal)
            (sig === missing || sig == signal_id) || continue
        end
        t_val = hasproperty(row, :t) ? getproperty(row, :t) : missing
        t_val isa Real || continue
        nm = hasproperty(row, :name) ? getproperty(row, :name) : missing
        nm_str = nm === missing ? "" : string(nm)
        kind = hasproperty(row, :kind) ? getproperty(row, :kind) : nothing
        val = hasproperty(row, :value) ? getproperty(row, :value) : nothing
        note = hasproperty(row, :note) ? getproperty(row, :note) : nothing
        push!(out, Event(t_val, nm_str; kind, value = val, note))
    end
    out
end

function Base.getindex(r::Results, signal_id::AbstractString)
    s = get(r.signals, signal_id, nothing)
    s === nothing && throw(KeyError(signal_id))
    tbl_id = s["table"]
    cols = r.columns[tbl_id]
    ids = element_ids(s)
    shape = get(s, "shape", nothing)
    value = if shape === nothing || isempty(shape)
        cols[ids[1]]
    elseif length(shape) == 1
        _combine_columns([cols[e] for e in ids])
    elseif length(shape) == 2
        _combine_columns_3d([cols[e] for e in ids], Int(shape[1]), Int(shape[2]))
    else
        _combine_columns([cols[e] for e in ids])
    end
    interp_raw = get(s, "interpolation", nothing)
    interpolation = interp_raw == "hold" ? :hold : interp_raw == "none" ? :none : :linear
    tbl = r.tables[tbl_id]
    dt = get(tbl, "kind", nothing) == "fixed" && haskey(tbl, "dt") ? Float64(tbl["dt"]) : nothing
    events = _results_events(r.events, signal_id)
    Series(cols["t"], value; name = String(signal_id), unit = get(s, "unit", nothing),
           interpolation, events, dt, description = get(s, "description", nothing))
end

"""`primary_source(r)`: the source that decides stale (container.md 2.3), the first whose role is flow, model, script or cell."""
primary_source(r::Results) = findfirst_source(r.sources)
function findfirst_source(sources)
    for s in sources
        s isa AbstractDict && get(s, "role", nothing) in RESULTS_PRIMARY_ROLES && return s
    end
    nothing
end

Tables.istable(::Type{Results}) = true
Tables.columnaccess(::Type{Results}) = true
Tables.columns(r::Results) = results_table(r)

# ---- writing ----

# The keys results.md gives as doubles, written as doubles when given whole numbers
as_doubles(v::Bool) = v
as_doubles(v::Integer) = Float64(v)
as_doubles(v::AbstractVector) = Any[as_doubles(x) for x in v]
as_doubles(v::AbstractDict) = TomlTable(k => as_doubles(x) for (k, x) in v)
as_doubles(v) = v

function results_doubles!(m::TomlTable)
    section = get(m, "results", nothing)
    section isa AbstractDict || return m
    for (sub, key) in RESULTS_DOUBLES
        if sub == "tolerance"
            get(section, "tolerance", nothing) isa AbstractDict && (section["tolerance"] = as_doubles(section["tolerance"]))
            continue
        end
        items = get(section, sub, nothing)
        for item in (items isa AbstractVector ? items : items isa AbstractDict ? [items] : [])
            item isa AbstractDict && haskey(item, key) && (item[key] = as_doubles(item[key]))
        end
    end
    m
end
results_doubles!(m) = m

function format_typed(v, type)
    (v === nothing || v === missing) && return nothing
    type == "f64" && return format_double(v)
    if type == "i64"
        v isa AbstractString && return (parse_i64(v); String(v))
        typemin(Int64) <= v <= typemax(Int64) || throw(PbrError("$v is past an i64"))
        return string(Int64(v))
    end
    type == "bool" && return v ? "1" : "0"
    string(v)
end

# A source is plain text when it is valid UTF-8 with no NUL byte (container.md 4.1)
is_plain_text(bytes) = isvalid(String, bytes) && !(0x00 in bytes)

# Where a source is copied: sources/<its path>, a package's file under the package's path less its extension
# (stations/motor-msd.pst/main.cpp to sources/stations/motor-msd/main.cpp, container.md 4.1)
function source_copy(path::AbstractString)
    names = split(path, '/')
    for i in 1:length(names)-1
        endswith(names[i], ".pst") && (names[i] = names[i][1:end-4])
    end
    "sources/" * join(names, '/')
end

"""`script_origin()`: the `[origin]` of a script in this Julia (`app = "script"`, `engine_version = "julia 1.11.2"`)."""
script_origin() = TomlTable("app" => "script", "engine_version" => "julia $VERSION")

"""
`machine_environment()`: this machine, for `[environment]`: `os` (`linux`, `darwin`, `windows`), `os_version` (the
kernel's release; Windows' version), `arch` (Julia's `Sys.ARCH`), `cpu` (its model) and `cores` (logical), as
paperboat's Python library gives them.
"""
function machine_environment()
    os = Sys.islinux() ? "linux" : Sys.isapple() ? "darwin" : Sys.iswindows() ? "windows" : lowercase(string(Sys.KERNEL))
    version = try
        Sys.iswindows() ? string(Sys.windows_version()) : readchomp(`uname -r`)
    catch
        ""
    end
    env = TomlTable("os" => os, "os_version" => version, "arch" => string(Sys.ARCH))
    cpu = try
        strip(first(Sys.cpu_info()).model)
    catch
        ""
    end
    isempty(cpu) || (env["cpu"] = String(cpu))
    env["cores"] = Sys.CPU_THREADS
    env
end

"""A table being written row by row (`open_table`): `push!(rows, row)`, a value per column in order; `flush(rows)`."""
mutable struct TableRows
    entry::TomlTable
    ids::Vector{String}
    types::Vector{String}
    io::IO
    rows::Int
end
function TableRows(entry, ids, types, io)
    write(io, format_row(ids))
    TableRows(entry, ids, types, io, 0)
end
function Base.push!(r::TableRows, row)
    length(row) == length(r.ids) || throw(PbrError("table $(r.entry["id"]): $(length(row)) values for $(length(r.ids)) columns"))
    write(r.io, format_row(format_typed(v, ty) for (v, ty) in zip(row, r.types)))
    r.rows += 1
    r
end
Base.flush(r::TableRows) = flush(r.io)

"""
    ResultsWriter(target, manifest = nothing; copy_limit = 8 MiB)

Writes a results file (results.md). `manifest` is what the caller gives (a Dict or NamedTuple, its order kept): the
container's keys and `results` with its tables and signals, without what the writer adds (each table's `part` and
`rows`, a copied source's `sha256`, `bytes` and `copied`, the `[[part]]` list). `created` defaults to now and
`origin` to a script in Julia.

While it writes, the file is the folder `.<name>.writing/` beside the target, a valid results file a crash leaves
behind; `close(w)` makes the zip and renames it onto the target (`form = :folder`: the folder form). Parts:
`write_table!`, `open_table` (row by row), `add_source!`, `write_events!`, `write_parameters!`, `write_log!`.
"""
mutable struct ResultsWriter
    manifest::TomlTable
    copy_limit::Int
    copied::Int
    tables::OrderedDict{String, TableRows}
    w::PbrWriter
end

function ResultsWriter(target::AbstractString, manifest = nothing; copy_limit::Integer = COPY_LIMIT)
    m = manifest === nothing ? TomlTable() : as_table(manifest)
    m["kind"] = "results"
    haskey(m, "kind_version") || (m["kind_version"] = RESULTS_KIND_VERSION)
    haskey(m, "created") || (m["created"] = PbrTime(format_time(floor(Dates.now(Dates.UTC), Dates.Second))))
    haskey(m, "origin") || (m["origin"] = script_origin())
    section = get!(TomlTable, m, "results")
    get!(() -> Any[], section, "table")
    get!(() -> Any[], section, "signal")
    results_doubles!(m)
    ResultsWriter(m, copy_limit, 0, OrderedDict{String, TableRows}(), PbrWriter(target, m; kind = RESULTS))
end

function table_entry!(w::ResultsWriter, table_id)
    for t in w.manifest["results"]["table"]
        t["id"] == table_id && return t
    end
    t = TomlTable("id" => String(table_id), "kind" => "variable")
    push!(w.manifest["results"]["table"], t)
    t
end

# a column's type from its values: Bool bool, an integer i64, text text, else f64 (missing anywhere)
function infer_type(values)
    T = nonmissingtype(eltype(values))
    if T === Any || T === Union{}
        vals = [v for v in values if v !== missing && v !== nothing]
        isempty(vals) && return "f64"
        all(v -> v isa Bool, vals) && return "bool"
        all(v -> v isa Integer, vals) && return "i64"
        all(v -> v isa AbstractString, vals) && return "text"
        return "f64"
    end
    T <: Bool ? "bool" : T <: Integer ? "i64" : T <: AbstractString || T <: Symbol ? "text" : "f64"
end

# each column's type, from its signal; a column no signal names gets one (by its values)
function column_types!(w::ResultsWriter, table_id, ids, columns = nothing)
    by_column = Dict{String, String}()
    for s in w.manifest["results"]["signal"]
        get(s, "table", nothing) == table_id || continue
        for e in element_ids(s)
            by_column[e] = get(s, "type", "f64")
        end
    end
    (isempty(ids) || ids[1] != "t") && throw(PbrError("table $table_id: its first column is t"))
    types = ["f64"]
    for i in ids[2:end]
        if !haskey(by_column, i)
            occursin('[', i) && throw(PbrError("table $table_id: column $i has no signal (an element of one with a shape?)"))
            ty = columns === nothing ? "f64" : infer_type(columns[i])
            s = TomlTable("id" => i, "table" => String(table_id))
            ty == "f64" || (s["type"] = ty)
            push!(w.manifest["results"]["signal"], s)
            by_column[i] = ty
        end
        push!(types, by_column[i])
    end
    types
end

"""`open_table(w, id, ids) -> TableRows`: a table to write row by row, `ids` its columns, `t` first."""
function open_table(w::ResultsWriter, table_id::AbstractString, ids)
    ids = String[string(i) for i in ids]
    entry = table_entry!(w, table_id)
    types = column_types!(w, table_id, ids)
    haskey(entry, "part") || (entry["part"] = "tables/$table_id.csv")
    rows = TableRows(entry, ids, types, append_part(w.w, entry["part"]; type = "text/csv", role = "table"))
    w.tables[table_id] = rows
    w.w.manifest = w.manifest
    write_manifest(w.w)
    rows
end

"""`write_table!(w, id, columns)`: a whole table, `columns` id => values (an OrderedDict, a NamedTuple, pairs), `t` first."""
function write_table!(w::ResultsWriter, table_id::AbstractString, columns)
    cols = OrderedDict{String, Any}(string(k) => v for (k, v) in pairs(columns))
    length(Set(length(v) for v in values(cols))) > 1 && throw(PbrError("table $table_id: columns of different lengths"))
    ids = collect(keys(cols))
    entry = table_entry!(w, table_id)
    types = column_types!(w, table_id, ids, cols)
    haskey(entry, "part") || (entry["part"] = "tables/$table_id.csv")
    rows = TableRows(entry, ids, types, append_part(w.w, entry["part"]; type = "text/csv", role = "table"))
    vs = collect(values(cols))
    for i in eachindex(vs[1])
        push!(rows, [v[i] for v in vs])
    end
    w.tables[table_id] = rows
    w
end

"""
`add_source!(w, path, data; copied = nothing, role = nothing)`: a source that made the run (container.md 4.1): its hash
and size in its `[[source]]` (added with `role` when the manifest has none for `path`); plain text is copied in, up to
the writer's limit, to `copied` (`sources/<path>` by default).
"""
function add_source!(w::ResultsWriter, path::AbstractString, data; copied = nothing, role = nothing)
    bytes = data isa AbstractString ? Vector{UInt8}(codeunits(data)) : Vector{UInt8}(data)
    sources = get!(() -> Any[], w.manifest, "source")
    i = findfirst(s -> get(s, "path", nothing) == path, sources)
    entry = if i === nothing
        e = TomlTable("path" => String(path))
        role === nothing || (e["role"] = String(role))
        push!(sources, e)
        e
    else
        sources[i]
    end
    entry["sha256"] = "sha256:" * bytes2hex(SHA.sha256(bytes))
    entry["bytes"] = length(bytes)
    if is_plain_text(bytes) && w.copied + length(bytes) <= w.copy_limit
        entry["copied"] = something(copied, source_copy(path))
        w.copied += length(bytes)
        add_part!(w.w, entry["copied"], bytes; type = media_type(path), role = "source")
    else
        delete!(entry, "copied")
    end
    w
end

function write_rows!(w::ResultsWriter, path, role, header, rows, cell)
    io = append_part(w.w, path; type = "text/csv", role)
    write(io, format_row(header))
    for row in rows
        write(io, format_row(cell(h, row_get(row, h)) for h in header))
    end
end
row_get(row::AbstractDict, h) = haskey(row, h) ? row[h] : get(row, Symbol(h), nothing)
row_get(row::NamedTuple, h) = get(row, Symbol(h), nothing)
text_cell(v) = v === nothing || v === missing ? nothing : string(v)

"""`write_events!(w, rows)`: events.csv, rows (NamedTuples or Dicts) of `t`, `kind`, `name`, `value`, `note`."""
write_events!(w::ResultsWriter, rows) =
    write_rows!(w, "events.csv", "events", EVENTS_HEADER, rows, (h, v) -> h == "t" ? format_typed(v, "f64") : text_cell(v))

"""
`write_parameters!(w, rows)`: parameters.csv, rows of `kind`, `name`, `value`, `type`, `unit`, `path`, `description`. A
value that isn't text is spelt as its type (given, or `f64` for a float, `i64` for an integer, `bool` for a Bool).
"""
function write_parameters!(w::ResultsWriter, rows)
    out = map(rows) do row
        d = OrderedDict{String, Any}(string(k) => v for (k, v) in pairs(row))
        v = get(d, "value", nothing)
        if v !== nothing && v !== missing && !(v isa AbstractString)
            ty = something(get(d, "type", nothing), v isa Bool ? "bool" : v isa Integer ? "i64" : "f64")
            d["type"], d["value"] = ty, format_typed(v, ty)
        end
        get(d, "type", nothing) === nothing && (d["type"] = "text")
        d
    end
    write_rows!(w, "parameters.csv", "parameters", PARAMETERS_HEADER, out, (h, v) -> text_cell(v))
end

const LOG_FIRST, LOG_LAST = 10_000, 1_000

"""
`write_log!(w, rows)`: log.csv, rows of `wall` (a `DateTime` in UTC, or its RFC 3339 text), `t`, `level`, `source`,
`text`. At most the first 10 000 rows and the last 1 000, a row between them saying how many were left out
(container.md 4.5).
"""
function write_log!(w::ResultsWriter, rows)
    rows = collect(rows)
    if length(rows) > LOG_FIRST + LOG_LAST
        n = length(rows) - LOG_FIRST - LOG_LAST
        gap = (wall = row_get(rows[LOG_FIRST + 1], "wall"), t = nothing, level = "info", source = "log", text = "$n lines left out")
        rows = [rows[1:LOG_FIRST]; gap; rows[end-LOG_LAST+1:end]]
    end
    write_rows!(w, "log.csv", "log", LOG_HEADER, rows, (h, v) ->
        v === nothing || v === missing ? nothing : h == "wall" ? format_time(v) : h == "t" ? format_typed(v, "f64") : string(v))
end

"""`close(w::ResultsWriter; form = :zip)`: every table's `rows` in the manifest, then the container closed (`PbrWriter`)."""
function Base.close(w::ResultsWriter; form::Symbol = :zip)
    for rows in values(w.tables)
        rows.entry["rows"] = rows.rows
    end
    w.w.manifest = w.manifest
    close(w.w; form)
end

"""`abort!(w::ResultsWriter)`: stop without a file."""
abort!(w::ResultsWriter) = abort!(w.w)

# A table's columns, t first: any Tables.jl table, or id => values
function table_columns(table)
    cols = if Tables.istable(table)
        c = Tables.columns(table)
        OrderedDict{String, Any}(string(n) => Tables.getcolumn(c, n) for n in Tables.columnnames(c))
    else
        OrderedDict{String, Any}(string(k) => v for (k, v) in pairs(table))
    end
    haskey(cols, "t") || throw(PbrError("a results table has a time column, t"))
    out = OrderedDict{String, Any}("t" => cols["t"])
    for (k, v) in cols
        k == "t" || (out[k] = v)
    end
    out
end

"""
    save_results(path, table; units, title, description, manifest, sources, events, parameters, log, form = :zip)

Write a results file in one go from any Tables.jl table with a time column `t` (a NamedTuple of vectors, a
DataFrame, a `SystemRun`), or several: `Dict("main" => table, "ctrl" => table2)`. Each other column is a signal, its
type by its element type (`Float64` f64, an integer i64, `Bool` bool, a string text; `missing` where it has no sample).

- `units`: signal id => unit; `title`, `description`: the user's words.
- `manifest`: as `ResultsWriter` takes it; by default a script's (`origin`), with this machine in `[environment]`.
- `sources`: `(path, text or data, copied?, role?)` each (NamedTuples or Dicts).
- `events`, `parameters`, `log`: their rows (`write_events!`, `write_parameters!`, `write_log!`).
"""
function save_results(path::AbstractString, table; units = nothing, title = nothing, description = nothing,
                      manifest = nothing, sources = (), events = nothing, parameters = nothing, log = nothing,
                      form::Symbol = :zip)
    tables = table isa AbstractDict && all(v -> !(v isa AbstractVector), values(table)) ?
             OrderedDict{String, Any}(string(k) => v for (k, v) in table) : OrderedDict{String, Any}("main" => table)
    m = manifest === nothing ? TomlTable("environment" => machine_environment()) : as_table(manifest)
    title === nothing || (m["title"] = String(title))
    description === nothing || (m["description"] = String(description))
    w = ResultsWriter(path, m)
    try
        for s in sources
            add_source!(w, row_get(s, "path"), something(row_get(s, "data"), row_get(s, "text"));
                        copied = row_get(s, "copied"), role = row_get(s, "role"))
        end
        for (id, t) in tables
            write_table!(w, id, table_columns(t))
        end
        if units !== nothing
            for s in w.manifest["results"]["signal"]
                u = row_get(units, s["id"])
                u === nothing || (s["unit"] = String(u))
            end
        end
        events === nothing || write_events!(w, events)
        parameters === nothing || write_parameters!(w, parameters)
        log === nothing || write_log!(w, log)
        close(w; form)
    catch
        abort!(w)
        rethrow()
    end
    path
end

"""
    rewrite_results(source, target; title, description, views, add_view, form = :zip)

Write a results file again with its title, description or views changed, keeping every part, key and column it
doesn't know as it was (container.md 5.1): `views` replaces them all, `add_view` appends one.
"""
function rewrite_results(source::AbstractString, target::AbstractString; title = nothing, description = nothing,
                         views = nothing, add_view = nothing, form::Symbol = :zip)
    edit(m) = begin
        title === nothing || (m["title"] = String(title))
        description === nothing || (m["description"] = String(description))
        section = get!(TomlTable, m, "results")
        views === nothing || (section["view"] = Any[as_table(v) for v in views])
        add_view === nothing || push!(get!(() -> Any[], section, "view"), as_table(add_view))
        results_doubles!(m)
    end
    rewrite_pbr(source, target; edit, form)
end

# ---- a station's run (SystemRun, FlowRun) ----

# A file's path as a [[source]] names it: relative to the folder the results file lives in, with /
function source_path(file::AbstractString, target::AbstractString)
    rel = try
        relpath(abspath(file), dirname(abspath(target)))
    catch
        basename(file)
    end
    isabspath(rel) && (rel = basename(file))  # on another drive (Windows): no relative path, its name
    replace(rel, '\\' => '/')
end

# Where a source outside the results file's folder is copied: its path without the ..s
copy_path(path::AbstractString) = source_copy(join(filter(n -> n != ".." && n != ".", split(path, '/')), '/'))

"""
`session_components()`: the Julia packages of the active project's manifest, each a `[[component]]` (`kind =
"package"`, its name, version and tree hash as `git-tree-sha1:…`), by name.
"""
function session_components()
    project = Base.active_project()
    project === nothing && return Any[]
    dir = dirname(project)
    v = "v$(VERSION.major).$(VERSION.minor)"
    files = filter(isfile, [joinpath(dir, n) for n in ("JuliaManifest-$v.toml", "Manifest-$v.toml", "JuliaManifest.toml", "Manifest.toml")])
    isempty(files) && return Any[]
    m = TOML.parsefile(first(files))
    deps = haskey(m, "manifest_format") ? get(m, "deps", Dict{String, Any}()) : m
    out = Any[]
    for name in sort(collect(keys(deps)))
        entries = deps[name]
        for e in (entries isa AbstractVector ? entries : [entries])
            e isa AbstractDict || continue
            c = TomlTable("kind" => "package", "name" => name)
            haskey(e, "version") && (c["version"] = string(e["version"]))
            haskey(e, "git-tree-sha1") && (c["sha256"] = "git-tree-sha1:" * string(e["git-tree-sha1"]))
            push!(out, c)
        end
    end
    out
end

# A value of a prop or a variable for parameters.csv: a number, a Bool, text; anything else as its JSON
parameter_value(v::Union{Real, AbstractString}) = v
parameter_value(v) = JSON3.write(v)

function solver_section(settings::AbstractDict)
    s = TomlTable()
    haskey(settings, "solver") && (s["name"] = string(settings["solver"]))
    for (k, v) in sort(collect(settings); by = first)
        k == "solver" && continue
        if k == "solver_options" && v isa AbstractDict
            for (kk, vv) in sort(collect(v); by = first)
                (vv isa Union{Real, AbstractString}) && (s[string(kk)] = vv)
            end
        elseif v isa Union{Real, AbstractString}
            s[string(k)] = v
        end
    end
    s
end

time_text(t::DateTime) = PbrTime(format_time(t))

"""
    save_results(path, r::StationResult; title, description, sources, manifest, copy_limit, form = :zip)

A station's run (`SystemRun`, `FlowRun`) as a results file: its signals (a system run's outputs in one table; a flow
run's monitor inputs, a table per time base), `guaranteed` (false when a Julia callback fed its inputs), the run's
times and settings (`[results.run]`, `[results.solver]`), the station's props and initial states and the flow's
variables (`parameters.csv`), its messages (`log.csv`); what made it: the flow file and the station's text files
copied under `sources/` and the station's module by its hash (`[[source]]`), the module, Julia, Wasmtime and the
session's packages (`[[component]]`); `[origin]` a script in this Julia and `[environment]` this machine. `sources`
adds others (a script: `(path = "run.jl", text = …, role = "script")`), `manifest` keys over these.
"""
function save_results(path::AbstractString, r::StationResult; title = nothing, description = nothing, sources = (),
                      manifest = nothing, copy_limit::Integer = COPY_LIMIT, form::Symbol = :zip)
    st = r isa SystemRun ? r.system.station : r.station
    tables, signals = station_tables(r)
    stop = maximum((last(t.t) for t in tables if !isempty(t.t)); init = 0.0)
    m = TomlTable("created" => time_text(floor(r.finished, Dates.Second)), "origin" => script_origin(),
                  "environment" => machine_environment(), "component" => Any[], "results" => TomlTable())
    title === nothing || (m["title"] = String(title))
    description === nothing || (m["description"] = String(description))
    push!(m["component"], TomlTable("kind" => "module", "name" => st.name, "version" => st.version, "sha256" => "sha256:" * st.module_sha256))
    push!(m["component"], TomlTable("kind" => "runtime", "name" => "julia", "version" => string(VERSION)))
    push!(m["component"], TomlTable("kind" => "runtime", "name" => "wasmtime", "version" => WASMTIME_VERSION))
    append!(m["component"], session_components())
    section = m["results"]
    section["model"] = r isa SystemRun ? r.system.type : r.system !== nothing ? r.system.type : st.name
    section["guaranteed"] = r.guaranteed
    section["run"] = TomlTable("status" => "finished", "started" => time_text(r.started), "finished" => time_text(r.finished),
                               "start" => 0.0, "stop" => stop)
    solver = solver_section(r.settings)
    isempty(solver) || (section["solver"] = solver)
    section["table"] = Any[TomlTable("id" => t.id, "kind" => "variable") for t in tables]
    section["signal"] = signals
    if manifest !== nothing
        for (k, v) in as_table(manifest)
            m[k] = v
        end
    end
    w = ResultsWriter(path, m; copy_limit)
    try
        if r isa FlowRun && r.flow != "flow"  # a flow given as its file (a text has no path)
            add_source!(w, source_path(r.flow, path), r.flow_text; role = "flow",
                        copied = copy_path(source_path(r.flow, path)))
        end
        for s in sources
            p = row_get(s, "path")
            add_source!(w, p, something(row_get(s, "data"), row_get(s, "text")); role = row_get(s, "role"),
                        copied = something(row_get(s, "copied"), copy_path(p)))
        end
        station_sources!(w, st, path)
        for t in tables
            write_table!(w, t.id, t.columns)
        end
        write_parameters!(w, station_parameters(r))
        isempty(r.messages) || write_log!(w, [(wall = floor(r.finished, Dates.Millisecond), t = nothing, level = "info",
                                               source = "station", text = msg) for msg in r.messages])
        close(w; form)
    catch
        abort!(w)
        rethrow()
    end
    path
end

# The station: its .pst by its module's hash (a binary file, not copied) and its text files, copied
function station_sources!(w::ResultsWriter, st::Station, target)
    pst = read_pst(st.path)
    bytes2hex(SHA.sha256(pst.bytes)) == st.sha256 || throw(PbrError("$(st.path) changed since the run: save the results before changing it"))
    rel = source_path(st.path, target)
    push!(get!(() -> Any[], w.manifest, "source"),
          TomlTable("path" => rel, "role" => "station", "sha256" => "sha256:" * st.module_sha256, "bytes" => length(pst.wasm)))
    module_path = String(get(pst.meta[:module], :path, "station.wasm"))
    for name in sort(collect(keys(pst.files)); by = codeunits)
        data = pst.files[name]
        (name == module_path || name == "PACKAGE.json" || !isvalid(String, data)) && continue
        add_source!(w, "$rel/$name", data; role = "station", copied = copy_path("$rel/$name"))
    end
end

# A run's tables: a system run's outputs in one; a flow run's series, a table per time base (series with the same
# times share one), each value a column (a vector one per element, its signal a shape)
function station_tables(r::SystemRun)
    s = r.system
    cols = OrderedDict{String, Any}("t" => r.t)
    signals = Any[]
    for (j, name) in enumerate(s.outputs)
        cols[name] = r.y[:, j]
        sig = TomlTable("id" => name, "table" => "main")
        haskey(s.units, name) && (sig["unit"] = s.units[name])
        sig["path"] = name
        push!(signals, sig)
    end
    [(id = "main", t = r.t, columns = cols)], signals
end

function station_tables(r::FlowRun)
    groups = OrderedDict{Vector{Float64}, Vector{String}}()
    for name in keys(r)
        t = [r.records[i].t for i in r.series[name]]
        push!(get!(() -> String[], groups, t), name)
    end
    tables = NamedTuple[]
    signals = Any[]
    for (k, (t, names)) in enumerate(groups)
        id = k == 1 ? "main" : "main$k"
        cols = OrderedDict{String, Any}("t" => t)
        for name in names
            vals = [r.records[i].value for i in r.series[name]]
            sig = TomlTable("id" => name, "table" => id)
            if all(v -> v isa Float64, vals)
                cols[name] = Float64.(vals)
            elseif all(v -> v isa Vector{Float64}, vals) && length(unique(length.(vals))) == 1
                n = length(first(vals))
                sig["shape"] = Any[n]
                for e in 1:n
                    cols["$name[$e]"] = [v[e] for v in vals]
                end
            else
                sig["type"] = "text"
                cols[name] = [v isa String ? v : JSON3.write(v) for v in vals]
            end
            sig["path"] = name
            push!(signals, sig)
        end
        push!(tables, (id = id, t = t, columns = cols))
    end
    tables, signals
end

function system_parameters(s::StationSystem)
    rows = NamedTuple[]
    for (name, v) in zip(s.parameters, s.p)
        push!(rows, (kind = "prop", name = name, value = v, unit = get(s.units, name, nothing), path = name))
    end
    for (name, v) in zip(s.states, s.x0)
        push!(rows, (kind = "initial", name = name, value = v, unit = get(s.units, name, nothing), path = name))
    end
    rows
end

station_parameters(r::SystemRun) = system_parameters(r.system)

# A flow run: its station's system's props and initial states (else its station objects' props, as the flow gives
# them), then the flow's variables
function station_parameters(r::FlowRun)
    rows = r.system === nothing ? NamedTuple[] : system_parameters(r.system)
    if r.system === nothing
        for o in r.objects
            o isa AbstractDict && get(o, "props", nothing) isa AbstractDict || continue
            id = string(get(o, "id", get(o, "type", "")))
            for (k, v) in sort(collect(o["props"]); by = x -> string(first(x)))
                push!(rows, (kind = "prop", name = string(k), value = parameter_value(v), path = "$id.$k"))
            end
        end
    end
    if r.variables isa AbstractDict
        for (k, v) in sort(collect(r.variables); by = x -> string(first(x)))
            push!(rows, (kind = "variable", name = string(k), value = parameter_value(v), path = string(k)))
        end
    end
    rows
end
