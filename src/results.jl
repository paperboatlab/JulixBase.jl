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

const RESULTS_KIND_VERSION = "1.1"
const RESULTS_TABLE_KINDS = Set(["variable", "fixed", "changes"])
const RESULTS_TYPES = Set(["f64", "i64", "bool", "text"])
const RESULTS_PRIMARY_ROLES = Set(["flow", "model", "script", "cell"])
const EVENTS_HEADER = ["t", "kind", "name", "value", "note"]
const EVENTS_HEADER_SIGNAL = ["t", "kind", "name", "value", "note", "signal"]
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
                              "interpolation", "shape", "labels", "start_date", "tolerance"],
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
stopped while it wrote: read to its last whole row), `r.hashes` (each part's hash: `:ok`, `:wrong` or `:unchecked`),
`r.edits` (the marks that changes left, oldest first) and `r.edited` (whether its data was changed since the run).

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
    edits::Vector{TomlTable}
    edited::Bool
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
    c, hashes = if has_pbr_service()
        read_pbr_service(pbr_socket(), path)
    else
        c_local = read_pbr(path)
        c_local, OrderedDict{String, Symbol}(p => check_part(c_local, p) for p in keys(c_local.parts))
    end
    (c.opens == :kind && c.kind == "results") ||
        throw(PbrError("$path: a $(c.kind) $(something(c.kind_version, "?")) file, not results $RESULTS_KIND_VERSION: it opens as a container only (read_pbr)"))
    m = c.manifest
    section = sub_table(m, "results")
    get_s(k) = (v = get(m, k, nothing); v isa String ? v : nothing)
    edits = edit_marks(m)
    tables = OrderedDict{String, TomlTable}(t["id"] => t for t in results_items(m, "table") if t isa AbstractDict && haskey(t, "id"))
    signals = OrderedDict{String, TomlTable}(s["id"] => s for s in results_items(m, "signal")
                                             if s isa AbstractDict && haskey(s, "id") && get(s, "type", "f64") in RESULTS_TYPES)
    r = Results(c, m, get_s("title"), get_s("description"), sub_table(m, "origin"), sub_table(m, "environment"),
                sub_list(m, "source"), sub_list(m, "component"), sub_list(m, "seed"), sub_table(section, "run"),
                sub_table(section, "solver"), results_items(m, "view"), tables, signals, c.state, c.stopped,
                copy(c.unknown), Dict{String, OrderedDict{String, Vector}}(),
                part_rows(c, "events.csv", ("t",)), part_rows(c, "parameters.csv", ()), part_rows(c, "log.csv", ("t",)),
                hashes, edits, is_edited(edits))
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

function empty_typed_vector(ty::AbstractString)
    ty == "f64" && return Float64[]
    ty == "i64" && return Int64[]
    ty == "bool" && return Bool[]
    String[]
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
    for (_, h, ty) in keep
        v = cols[h]
        cols[h] = isempty(v) ? empty_typed_vector(ty) : narrow(v)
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
    sd = get(s, "start_date", nothing)
    start = sd === nothing ? nothing :
            sd isa DateTime ? sd :
            sd isa PbrTime ? DateTime(sd) :
            DateTime(PbrTime(string(sd)))
    raw_labels = get(s, "labels", nothing)
    labels = raw_labels === nothing ? nothing : String[string(l) for l in raw_labels]
    Series(cols["t"], value; name = String(signal_id), unit = get(s, "unit", nothing),
           interpolation, events, start, labels, dt, description = get(s, "description", nothing))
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
function uses_results_1_1(m::AbstractDict)
    for s in results_items(m, "signal")
        s isa AbstractDict || continue
        (haskey(s, "labels") || haskey(s, "start_date")) && return true
    end
    false
end

const LOG_FIRST, LOG_LAST = 10_000, 1_000

# log.csv as it is written: its first lines, and the last ones past them, each with its wall time
mutable struct LogLines
    io::IO
    lines::Int
    head::Int                              # where the first LOG_FIRST lines end
    after::Int                             # the lines past them that are in the file
    last::Vector{Tuple{Union{Nothing, String}, String}}
    left_out::Int
    left_out_wall::Union{Nothing, String}
end
LogLines(io::IO) = LogLines(io, 0, 0, 0, [], 0, nothing)

function add_line!(log::LogLines, wall, line)
    write(log.io, line)
    log.lines += 1
    log.lines == LOG_FIRST && (log.head = position(log.io))
    log.lines <= LOG_FIRST && return
    log.after += 1
    push!(log.last, (wall, line))
    if length(log.last) > LOG_LAST
        log.left_out == 0 && (log.left_out_wall = first(log.last)[1])
        log.left_out += 1
        popfirst!(log.last)
    end
    log.after > 2 * LOG_LAST && cut_log!(log)  # the file stays near its final size while a program goes on writing
    nothing
end

own_line(log::LogLines, wall, text) = write(log.io, format_row((wall, nothing, "info", "log", text)))

function cut_log!(log::LogLines)
    truncate(seek(log.io, log.head), log.head)
    own_line(log, log.left_out_wall, "$(log.left_out) lines left out")
    foreach(((_, line),) -> write(log.io, line), log.last)
    log.after = length(log.last) + 1
end

mutable struct ResultsWriter
    manifest::TomlTable
    caller_kind_version::Bool
    copy_limit::Int
    copied::Int
    tables::OrderedDict{String, TableRows}
    w::PbrWriter
    event_signals::Bool
    log::Union{Nothing, LogLines}
    removed::Int                           # the secrets left out, and the wall time of the first one's line
    removed_wall::Union{Nothing, String}
    key_open::Bool                         # a private key goes on in the log's next line
    not_copied::Vector{String}             # the sources that hold a key
end

function _require_results_1_1!(w::ResultsWriter, reason::AbstractString)
    if !w.caller_kind_version
        w.manifest["kind_version"] = RESULTS_KIND_VERSION
    else
        major_minor(w.manifest["kind_version"], "kind_version") < (1, 1) &&
            throw(PbrError("$reason requires kind_version >= \"1.1\", got $(repr(w.manifest["kind_version"]))"))
    end
end

function ResultsWriter(target::AbstractString, manifest = nothing; copy_limit::Integer = COPY_LIMIT)
    m = manifest === nothing ? TomlTable() : as_table(manifest)
    m["kind"] = "results"
    caller_kv = haskey(m, "kind_version")
    uses_1_1 = uses_results_1_1(m)
    if !caller_kv
        m["kind_version"] = uses_1_1 ? RESULTS_KIND_VERSION : "1.0"
    elseif uses_1_1 && major_minor(m["kind_version"], "kind_version") < (1, 1)
        throw(PbrError("Results 1.1 signal keys (labels, start_date) require kind_version >= \"1.1\", got $(repr(m["kind_version"]))"))
    end
    haskey(m, "created") || (m["created"] = PbrTime(format_time(floor(Dates.now(Dates.UTC), Dates.Second))))
    haskey(m, "origin") || (m["origin"] = script_origin())
    section = get!(TomlTable, m, "results")
    get!(() -> Any[], section, "table")
    get!(() -> Any[], section, "signal")
    results_doubles!(m)
    removed = without_secrets!(m)
    ResultsWriter(m, caller_kv, copy_limit, 0, OrderedDict{String, TableRows}(), PbrWriter(target, m; kind = RESULTS),
                  false, nothing, removed, nothing, false, String[])
end

# The solver's settings without secrets: a program's own values go into them. How many were removed
function without_secrets!(m::TomlTable)
    solver, removed = sub_table(sub_table(m, "results"), "solver"), 0
    for (k, v) in solver
        v isa AbstractString || continue
        solver[k], n = remove_secret_value(v, k)
        removed += n
    end
    removed
end

# The manifest as it is now, to the file being written
function say_manifest!(w::ResultsWriter)
    w.removed += without_secrets!(w.manifest)
    w.w.manifest = w.manifest
    write_manifest(w.w)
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
    say_manifest!(w)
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
and size in its `[[source]]` (added with `role` when the manifest has none for `path`); plain text without a key in it is
copied in, up to the writer's limit, to `copied` (`sources/<path>` by default).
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
    fits = is_plain_text(bytes) && w.copied + length(bytes) <= w.copy_limit
    if fits && holds_key(bytes)
        push!(w.not_copied, String(path))
        fits = false
    end
    if fits
        entry["copied"] = something(copied, source_copy(path))
        w.copied += length(bytes)
        add_part!(w.w, entry["copied"], bytes; type = media_type(path), role = "source")
    else
        delete!(entry, "copied")
    end
    w
end

# Rows of a part, its header before the first ones: more may follow
function write_rows!(w::ResultsWriter, path, role, header, rows, cell)
    begun = haskey(w.w.open, path)
    io = append_part(w.w, path; type = "text/csv", role)
    begun || write(io, format_row(header))
    for row in rows
        write(io, format_row(cell(h, row_get(row, h)) for h in header))
    end
    flush(io)
end
row_get(row::AbstractDict, h) = haskey(row, h) ? row[h] : get(row, Symbol(h), nothing)
row_get(row::NamedTuple, h) = get(row, Symbol(h), nothing)
text_cell(v) = v === nothing || v === missing ? nothing : string(v)

is_blank(v) = v === nothing || v === missing || (v isa AbstractString && isempty(v))

"""`write_events!(w, rows)`: events.csv, rows (NamedTuples, Dicts or Events) of `t`, `kind`, `name`, `value`, `note` (and optional `signal`); more may follow."""
function write_events!(w::ResultsWriter, rows)
    rows = collect(rows)
    if !w.event_signals && any(row -> !is_blank(_event_field(row, "signal")), rows)
        _require_results_1_1!(w, "events.csv signal column")
        w.event_signals = true
        say_manifest!(w)  # a run that stops must say 1.1 before the column is there
        if haskey(w.w.open, "events.csv")  # the column comes to the rows written before it
            io = w.w.open["events.csv"]
            flush(io)
            before = collect(CsvRows(IOBuffer(read(joinpath(w.w.folder, "events.csv"))), "events.csv"))
            truncate(seekstart(io), 0)
            write(io, format_row(EVENTS_HEADER_SIGNAL))
            foreach(row -> write(io, format_row([row; nothing])), before)
        end
    end
    cells = [OrderedDict(h => _event_field(row, h) for h in EVENTS_HEADER_SIGNAL) for row in rows]
    write_rows!(w, "events.csv", "events", w.event_signals ? EVENTS_HEADER_SIGNAL : EVENTS_HEADER, cells,
                (h, v) -> h == "t" ? format_typed(v, "f64") : h == "signal" && is_blank(v) ? nothing : text_cell(v))
end

_event_field(e::Event, h::AbstractString) =
    h == "t" ? e.t : h == "kind" ? e.kind : h == "name" ? e.name : h == "value" ? e.value : h == "note" ? e.note : nothing
_event_field(row, h::AbstractString) = row_get(row, h)

# Each parameter with its type and its value spelt as that type: a number given as its text too
function _normalize_parameters(rows)
    rows isa Union{AbstractDict, NamedTuple} && throw(ArgumentError(
        "parameters are rows, one per parameter, as in [(name = \"m\", value = 1.5)]; from a Dict d: [(name = k, value = v) for (k, v) in d]"))
    map(collect(rows)) do row
        d = OrderedDict{String, Any}(string(k) => v for (k, v) in pairs(row))
        v = get(d, "value", nothing)
        v === missing && (v = nothing)
        given = get(d, "type", nothing)
        ty = d["type"] = !is_blank(given) ? String(given) : v === nothing || v isa AbstractString ? "text" :
                         v isa Bool ? "bool" : v isa Integer ? "i64" : "f64"
        d["value"] = v === nothing ? nothing : ty in RESULTS_TYPES && ty != "text" ?
                     format_typed(v isa AbstractString ? decode_cell(v, ty) : v, ty) : string(v)
        d
    end
end

"""
`write_parameters!(w, rows)`: parameters.csv, rows of `kind`, `name`, `value`, `type`, `unit`, `path`, `description`; more
may follow. A value that isn't text is spelt as its type (given, or `f64` for a float, `i64` for an integer, `bool` for a
Bool); a secret is removed.
"""
function write_parameters!(w::ResultsWriter, rows)
    rows = _normalize_parameters(rows)
    for d in rows
        (d["type"] == "text" && d["value"] !== nothing) || continue
        d["value"], n = remove_secret_value(d["value"], something(text_cell(get(d, "name", nothing)), ""))
        w.removed += n
    end
    write_rows!(w, "parameters.csv", "parameters", PARAMETERS_HEADER, rows, (h, v) -> text_cell(v))
end

"""
`write_log!(w, rows)`: log.csv, rows of `wall` (a `DateTime` in UTC, or its RFC 3339 text), `t`, `level`, `source`,
`text`; more may follow. Secrets are removed, and past 11 000 lines the first 10 000 and the last 1 000 are kept, a line
between them saying how many were left out (container.md 4.5, 5.6).
"""
function write_log!(w::ResultsWriter, rows)
    log = log_lines!(w)
    for row in rows
        wall, t, level, source, text = (row_get(row, h) for h in LOG_HEADER)
        wall, n = is_blank(wall) ? nothing : format_time(wall), 0
        source, text = text_cell(source), text_cell(text)
        source === nothing || ((source, n, _) = remove_secrets(source))
        if text !== nothing
            text, k, w.key_open = remove_secrets(text, w.key_open)
            n += k
        end
        n > 0 && w.removed_wall === nothing && (w.removed_wall = wall)
        w.removed += n
        add_line!(log, wall, format_row((wall, format_typed(t, "f64"), text_cell(level), source, text)))
    end
    flush(log.io)
end

function log_lines!(w::ResultsWriter)
    if w.log === nothing
        io = append_part(w.w, "log.csv"; type = "text/csv", role = "log")
        write(io, format_row(LOG_HEADER))
        w.log = LogLines(io)
    end
    w.log
end

"""`close(w::ResultsWriter; form = :zip)`: every table's `rows` in the manifest, the log's last lines, then the container closed (`PbrWriter`)."""
function Base.close(w::ResultsWriter; form::Symbol = :zip)
    for rows in values(w.tables)
        rows.entry["rows"] = rows.rows
    end
    uses_results_1_1(w.manifest) && _require_results_1_1!(w, "Results 1.1 signal keys (labels, start_date)")
    say_manifest!(w)
    if w.removed > 0 || !isempty(w.not_copied)
        log_lines!(w)
    end
    w.log === nothing || w.log.left_out == 0 || cut_log!(w.log)
    created = format_time(w.manifest["created"])
    for path in w.not_copied
        own_line(w.log, created, "$path not copied: it holds what looks like a key")
    end
    w.removed > 0 && own_line(w.log, something(w.removed_wall, created), "$(w.removed) secret$(w.removed == 1 ? "" : "s") removed")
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
    t = cols["t"]
    for i in firstindex(t):lastindex(t) - 1  # equal times are an event's two sides
        coalesce(t[i + 1] < t[i], false) &&
            throw(PbrError("the times of a results table don't go backwards: t[$i] = $(t[i]), t[$(i + 1)] = $(t[i + 1])"))
    end
    out = OrderedDict{String, Any}("t" => t)
    for (k, v) in cols
        k == "t" || (out[k] = v)
    end
    out
end

# ---- service writing path (paperboat-pbr/0) ----

function _prepare_service_tables(m::TomlTable, tables_in::OrderedDict{String, OrderedDict{String, Any}}, units)
    section = get!(TomlTable, m, "results")
    tbl_list = get!(() -> Any[], section, "table")
    sig_list = get!(() -> Any[], section, "signal")
    existing_tables = Dict{String, TomlTable}(t["id"] => t for t in tbl_list if t isa AbstractDict && haskey(t, "id"))
    by_col = Dict{String, String}()
    for s in sig_list
        s isa AbstractDict || continue
        for e in element_ids(s)
            by_col[e] = get(s, "type", "f64")
        end
    end

    specs = NamedTuple[]
    for (tbl_id, cols) in tables_in
        length(Set(length(v) for v in values(cols))) > 1 &&
            throw(PbrError("table $tbl_id: columns of different lengths"))
        ids = collect(keys(cols))
        (isempty(ids) || ids[1] != "t") && throw(PbrError("table $tbl_id: its first column is t"))
        tbl_entry = get(existing_tables, tbl_id, nothing)
        if tbl_entry === nothing
            tbl_entry = TomlTable("id" => tbl_id, "kind" => "variable")
            push!(tbl_list, tbl_entry)
            existing_tables[tbl_id] = tbl_entry
        end
        col_types = ["f64"]
        for id in ids[2:end]
            if !haskey(by_col, id)
                occursin('[', id) && throw(PbrError("table $tbl_id: column $id has no signal (an element of one with a shape?)"))
                ty = infer_type(cols[id])
                s = TomlTable("id" => id, "table" => tbl_id)
                ty == "f64" || (s["type"] = ty)
                push!(sig_list, s)
                by_col[id] = ty
            end
            push!(col_types, by_col[id])
        end
        if units !== nothing
            for s in sig_list
                get(s, "table", nothing) == tbl_id || continue
                u = row_get(units, s["id"])
                u === nothing || (s["unit"] = String(u))
            end
        end
        tbl_sigs = Any[s for s in sig_list if get(s, "table", nothing) == tbl_id]
        push!(specs, (id = tbl_id, entry = tbl_entry, signals = tbl_sigs, cols = cols, types = col_types))
    end
    specs
end

function _write_results_service(sock::AbstractString, path::AbstractString, m_in::TomlTable,
                                tables_in::OrderedDict{String, OrderedDict{String, Any}};
                                units = nothing, sources = (), events = nothing, parameters = nothing,
                                log = nothing, copy_limit::Integer = COPY_LIMIT)
    m = deepcopy(m_in)
    haskey(m, "created") || (m["created"] = PbrTime(format_time(floor(Dates.now(Dates.UTC), Dates.Second))))
    haskey(m, "origin") || (m["origin"] = script_origin())
    results_doubles!(m)
    specs = _prepare_service_tables(m, tables_in, units)

    # Validate explicit kind_version against 1.1 features before contacting the service.
    caller_kv = haskey(m, "kind_version")
    mat_events = events === nothing ? nothing : collect(events)
    has_event_signal = mat_events !== nothing && any(mat_events) do row
        v = _event_field(row, "signal")
        v !== nothing && v !== missing && !(v isa AbstractString && isempty(v))
    end
    if caller_kv && (uses_results_1_1(m) || has_event_signal) && major_minor(m["kind_version"], "kind_version") < (1, 1)
        throw(PbrError("Results 1.1 features require kind_version >= \"1.1\", got $(repr(m["kind_version"]))"))
    end

    # Base manifest for POST /pbr/0/write: omit format, kind, version, kind_version, state, part, and table/signal.
    base_m = TomlTable()
    for (k, v) in m
        k in ("format", "kind", "version", "kind_version", "state", "part") && continue
        if k == "results" && v isa AbstractDict
            sec = TomlTable()
            for (rk, rv) in v
                rk in ("table", "signal") && continue
                sec[rk] = rv
            end
            base_m["results"] = sec
        else
            base_m[k] = v
        end
    end
    haskey(base_m, "results") || (base_m["results"] = TomlTable())

    rel = service_relpath(path)
    started = _pbr_service_post_json(sock, "write", OrderedDict{String, Any}(
        "kind" => "results",
        "manifest" => base_m,
        "path" => rel,
    ))
    write_id = string(started[:id])

    try
        # Sources: upload copied text parts and track [[source]] entries.
        source_entries = Any[deepcopy(s) for s in get(m, "source", Any[])]
        copied_total = 0
        sources_touched = false
        for s in sources
            sources_touched = true
            src_path = string(row_get(s, "path"))
            raw_data = something(row_get(s, "data"), row_get(s, "text"))
            bytes = raw_data isa AbstractString ? Vector{UInt8}(codeunits(raw_data)) : Vector{UInt8}(raw_data)
            copied_opt = row_get(s, "copied")
            role = row_get(s, "role")
            idx = findfirst(e -> get(e, "path", nothing) == src_path, source_entries)
            entry = if idx === nothing
                e = TomlTable("path" => src_path)
                role === nothing || (e["role"] = String(role))
                push!(source_entries, e)
                e
            else
                source_entries[idx]
            end
            entry["sha256"] = "sha256:" * bytes2hex(SHA.sha256(bytes))
            entry["bytes"] = length(bytes)
            if (row_get(s, "whole") === true || is_plain_text(bytes)) && copied_total + length(bytes) <= copy_limit
                dest = something(copied_opt, source_copy(src_path))
                entry["copied"] = dest
                copied_total += length(bytes)
                _pbr_service_ok(pbr_http_request(sock, "PUT", "write/$write_id/part";
                                                 query = ["part" => dest, "type" => media_type(src_path), "role" => "source"],
                                                 body = bytes, content_type = media_type(src_path)))
            else
                delete!(entry, "copied")
            end
        end

        # Tables & rows
        for spec in specs
            tbl_clean = TomlTable(k => v for (k, v) in spec.entry if k != "rows")
            _pbr_service_post_json(sock, "write/$write_id/results/table", OrderedDict{String, Any}(
                "table" => tbl_clean,
                "signals" => spec.signals,
            ))
            vs = collect(values(spec.cols))
            nrows = isempty(vs) ? 0 : length(vs[1])
            if nrows > 0
                buf = IOBuffer()
                batch = 0
                for i in 1:nrows
                    write(buf, format_row(format_typed(vs[c][i], spec.types[c]) for c in eachindex(vs)))
                    batch += 1
                    if batch == 4096 || i == nrows
                        _pbr_service_ok(pbr_http_request(sock, "POST", "write/$write_id/results/rows";
                                                         query = ["table" => spec.id],
                                                         body = take!(buf), content_type = "text/csv"))
                        batch = 0
                    end
                end
            end
        end

        # Events
        if mat_events !== nothing
            ev_rows = Any[]
            for row in mat_events
                d = OrderedDict{String, Any}(
                    "t" => _event_field(row, "t") === nothing || _event_field(row, "t") === missing ? nothing : Float64(_event_field(row, "t")),
                    "kind" => text_cell(_event_field(row, "kind")),
                    "name" => text_cell(_event_field(row, "name")),
                    "value" => text_cell(_event_field(row, "value")),
                    "note" => text_cell(_event_field(row, "note")),
                )
                if has_event_signal
                    sig = _event_field(row, "signal")
                    d["signal"] = (sig === nothing || sig === missing || (sig isa AbstractString && isempty(sig))) ? nothing : string(sig)
                end
                push!(ev_rows, d)
            end
            _pbr_service_post_json(sock, "write/$write_id/results/events", OrderedDict{String, Any}("rows" => ev_rows))
        end

        # Parameters
        if parameters !== nothing
            param_rows = Any[OrderedDict{String, Any}(h => text_cell(get(d, h, nothing)) for h in PARAMETERS_HEADER)
                             for d in _normalize_parameters(parameters)]
            _pbr_service_post_json(sock, "write/$write_id/results/parameters", OrderedDict{String, Any}("rows" => param_rows))
        end

        # Log
        if log !== nothing
            log_rows = Any[]
            for row in log
                wall = row_get(row, "wall")
                t_val = row_get(row, "t")
                push!(log_rows, OrderedDict{String, Any}(
                    "wall" => (wall === nothing || wall === missing) ? nothing : format_time(wall),
                    "t" => (t_val === nothing || t_val === missing) ? nothing : Float64(t_val),
                    "level" => text_cell(row_get(row, "level")),
                    "source" => text_cell(row_get(row, "source")),
                    "text" => text_cell(row_get(row, "text")),
                ))
            end
            _pbr_service_post_json(sock, "write/$write_id/results/log", OrderedDict{String, Any}("rows" => log_rows))
        end

        # Finish
        finish_payload = OrderedDict{String, Any}()
        if sources_touched
            finish_payload["manifest"] = OrderedDict{String, Any}("source" => source_entries)
        end
        _pbr_service_post_json(sock, "write/$write_id/finish", finish_payload)
    catch
        try
            pbr_http_request(sock, "DELETE", "write/$write_id")
        catch
        end
        rethrow()
    end
    path
end

# ---- saving Series and collections of Series ----

function _series_pbr_type(val::AbstractArray)
    U = nonmissingtype(eltype(val))
    U === Bool && return "bool"
    U <: Integer && return "i64"
    U <: AbstractString && return "text"
    "f64"
end

function _series_matches_dt(s::Series, d::Float64)
    (isfinite(d) && d > 0) || return false
    n = length(s.t)
    n < 2 && return true
    tol = 1e-12 * d
    for i in 1:n-1
        abs((s.t[i + 1] - s.t[i]) - d) <= tol || return false
    end
    true
end

function _is_changes_group(t::Vector{Float64}, items::Vector{Tuple{String, Series}})
    all(p -> p[2].interpolation === :hold, items) || return false
    n = length(t)
    n == 0 && return false
    n == 1 && return true
    for i in 2:n
        changed = false
        for (_, s) in items
            if !isequal(_sample_at(s.value, i), _sample_at(s.value, i - 1))
                changed = true
                break
            end
        end
        changed || return false
    end
    true
end

function _prepare_series_collection(items::Vector{Tuple{String, Series}}; events = nothing)
    isempty(items) && throw(PbrError("cannot save an empty collection of Series"))
    seen = Set{String}()
    for (id, _) in items
        (isempty(id) || id == "t" || occursin('[', id) || occursin(']', id)) &&
            throw(PbrError("invalid signal id $(repr(id)): must be non-empty, not \"t\", and hold no brackets"))
        id in seen && throw(PbrError("duplicate signal id $(repr(id))"))
        push!(seen, id)
    end

    groups = OrderedDict{Vector{UInt64}, Vector{Tuple{String, Series}}}()
    for pair in items
        key = reinterpret.(UInt64, pair[2].t)
        push!(get!(() -> Tuple{String, Series}[], groups, key), pair)
    end

    table_entries = Any[]
    signal_entries = Any[]
    tables_cols = OrderedDict{String, OrderedDict{String, Any}}()

    for (k, (_, group)) in enumerate(groups)
        tbl_id = k == 1 ? "main" : "main$k"
        t = group[1][2].t
        dts = unique(reinterpret(UInt64, s.dt) for (_, s) in group if s.dt !== nothing)
        tbl_entry = if length(dts) == 1 && _series_matches_dt(group[1][2], reinterpret(Float64, only(dts)))
            TomlTable("id" => tbl_id, "kind" => "fixed", "dt" => reinterpret(Float64, only(dts)))
        elseif isempty(dts) && _is_changes_group(t, group)
            TomlTable("id" => tbl_id, "kind" => "changes")
        else
            TomlTable("id" => tbl_id, "kind" => "variable")
        end
        push!(table_entries, tbl_entry)

        cols = OrderedDict{String, Any}("t" => t)
        for (id, s) in group
            sig = TomlTable("id" => id, "table" => tbl_id)
            (!isempty(s.name) && s.name != id) && (sig["name"] = s.name)
            s.unit !== nothing && (sig["unit"] = s.unit)
            s.description !== nothing && (sig["description"] = s.description)
            ty = _series_pbr_type(s.value)
            ty == "f64" || (sig["type"] = ty)
            s.interpolation == :linear || (sig["interpolation"] = string(s.interpolation))
            if ndims(s.value) == 1
                s.labels !== nothing &&
                    throw(PbrError("signal $id: labels requires a vector or matrix Series (with shape)"))
                cols[id] = s.value
            elseif ndims(s.value) == 2
                m_dim = size(s.value, 2)
                sig["shape"] = Any[m_dim]
                if s.labels !== nothing
                    all(!isempty, s.labels) || throw(PbrError("signal $id: labels must be non-empty strings"))
                    sig["labels"] = Any[l for l in s.labels]
                end
                for j in 1:m_dim
                    cols["$id[$j]"] = s.value[:, j]
                end
            else
                r_dim, c_dim = size(s.value, 2), size(s.value, 3)
                sig["shape"] = Any[r_dim, c_dim]
                if s.labels !== nothing
                    all(!isempty, s.labels) || throw(PbrError("signal $id: labels must be non-empty strings"))
                    sig["labels"] = Any[l for l in s.labels]
                end
                for i in 1:r_dim, j in 1:c_dim
                    cols["$id[$i,$j]"] = s.value[:, i, j]
                end
            end
            s.start !== nothing && (sig["start_date"] = PbrTime(format_time(s.start)))
            push!(signal_entries, sig)
        end
        tables_cols[tbl_id] = cols
    end

    all_events = NamedTuple[]
    for (id, s) in items
        for e in s.events
            push!(all_events, (t = e.t, kind = e.kind, name = e.name, value = e.value, note = e.note, signal = id))
        end
    end
    if events !== nothing
        for ev in events
            if ev isa Event
                push!(all_events, (t = ev.t, kind = ev.kind, name = ev.name, value = ev.value, note = ev.note, signal = nothing))
            else
                t_val = row_get(ev, "t")
                push!(all_events, (t = t_val === nothing || t_val === missing ? nothing : Float64(t_val),
                                   kind = row_get(ev, "kind"), name = row_get(ev, "name"),
                                   value = row_get(ev, "value"), note = row_get(ev, "note"),
                                   signal = row_get(ev, "signal")))
            end
        end
    end
    sort!(all_events; by = e -> e.t === nothing ? Inf : Float64(e.t), alg = MergeSort)
    final_events = isempty(all_events) ? nothing : all_events
    table_entries, signal_entries, tables_cols, final_events
end

function _save_series_collection(path::AbstractString, items::Vector{Tuple{String, Series}};
                                 units = nothing, title = nothing, description = nothing,
                                 manifest = nothing, sources = (), events = nothing,
                                 parameters = nothing, log = nothing, form::Symbol = :zip)
    table_entries, signal_entries, tables_cols, final_events = _prepare_series_collection(items; events)
    m = manifest === nothing ? TomlTable("environment" => machine_environment()) : as_table(manifest)
    title === nothing || (m["title"] = String(title))
    description === nothing || (m["description"] = String(description))
    section = get!(TomlTable, m, "results")
    section["table"] = table_entries
    section["signal"] = signal_entries
    if units !== nothing
        for s in signal_entries
            u = row_get(units, s["id"])
            u === nothing || (s["unit"] = String(u))
        end
    end
    if has_pbr_service() && form == :zip
        return _write_results_service(pbr_socket(), path, m, tables_cols;
                                      sources, events = final_events, parameters, log)
    end
    w = ResultsWriter(path, m)
    try
        for s in sources
            add_source!(w, row_get(s, "path"), something(row_get(s, "data"), row_get(s, "text"));
                        copied = row_get(s, "copied"), role = row_get(s, "role"))
        end
        for (id, cols) in tables_cols
            write_table!(w, id, cols)
        end
        final_events === nothing || write_events!(w, final_events)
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
    save_results(path, s::Series; title, description, manifest, sources, events, parameters, log, form = :zip)
    save_results(path, series::AbstractVector{<:Series}; ...)
    save_results(path, nt::NamedTuple; ...)
    save_results(path, table; units, title, description, manifest, sources, events, parameters, log, form = :zip)

Write a results file from a [`Series`](@ref), a collection of `Series` (vector, NamedTuple, Dict, or pairs), or any
Tables.jl table with a time column `t` (a NamedTuple of vectors, a DataFrame, a `SystemRun`), or several tables:
`Dict("main" => table, "ctrl" => table2)`. A table's times don't go backwards.

`parameters` are rows, one per parameter: `[(name = "m", value = 1.5, unit = "kg")]`.

For `Series` collections:
- Series with identical time vectors share a table (`fixed` with `dt` when uniform with `dt`, `changes` for `:hold`
  series whose rows record changes, else `variable`).
- Vector and matrix series are written with `shape` (and `labels` when set; CSV headers stay `id[1]`, `id[1,2]`, …).
- Calendar `start` (`start_date`), `labels`, and per-signal events (`events.csv` `signal` column) emit Results 1.1;
  files without them emit Results 1.0.
- When `PAPERBOAT_PBR` is set and `form == :zip`, writes and reads route through the pbr service; standalone
  otherwise, producing identical bytes.
"""
function save_results(path::AbstractString, s::Series; units = nothing, title = nothing, description = nothing,
                      manifest = nothing, sources = (), events = nothing, parameters = nothing, log = nothing,
                      form::Symbol = :zip)
    id = isempty(s.name) ? "value" : s.name
    _save_series_collection(path, Tuple{String, Series}[(id, s)];
                            units, title, description, manifest, sources, events, parameters, log, form)
end

function save_results(path::AbstractString, series::AbstractVector{<:Series}; units = nothing, title = nothing,
                      description = nothing, manifest = nothing, sources = (), events = nothing,
                      parameters = nothing, log = nothing, form::Symbol = :zip)
    isempty(series) && throw(PbrError("cannot save an empty collection of Series"))
    items = Tuple{String, Series}[
        (if isempty(s.name)
            length(series) == 1 ? "value" :
                throw(PbrError("every Series in a multi-series vector must have a non-empty name (or pass a NamedTuple/Dict)"))
        else
            s.name
        end, s)
        for s in series
    ]
    _save_series_collection(path, items; units, title, description, manifest, sources, events, parameters, log, form)
end

function save_results(path::AbstractString, table; units = nothing, title = nothing, description = nothing,
                      manifest = nothing, sources = (), events = nothing, parameters = nothing, log = nothing,
                      form::Symbol = :zip)
    if table isa NamedTuple && !isempty(table) && all(v -> v isa Series, values(table))
        items = Tuple{String, Series}[(string(k), v) for (k, v) in pairs(table)]
        return _save_series_collection(path, items; units, title, description, manifest, sources, events, parameters, log, form)
    elseif table isa AbstractDict && !isempty(table) && all(v -> v isa Series, values(table))
        items = Tuple{String, Series}[(string(k), v) for (k, v) in table]
        return _save_series_collection(path, items; units, title, description, manifest, sources, events, parameters, log, form)
    elseif table isa AbstractVector && !isempty(table) && all(v -> v isa Pair && last(v) isa Series, table)
        items = Tuple{String, Series}[(string(first(p)), last(p)) for p in table]
        return _save_series_collection(path, items; units, title, description, manifest, sources, events, parameters, log, form)
    elseif table isa Tuple && !isempty(table) && all(v -> v isa Series, table)
        return save_results(path, Series[s for s in table];
                            units, title, description, manifest, sources, events, parameters, log, form)
    end
    tables = table isa AbstractDict && all(v -> !(v isa AbstractVector), values(table)) ?
             OrderedDict{String, Any}(string(k) => v for (k, v) in table) : OrderedDict{String, Any}("main" => table)
    m = manifest === nothing ? TomlTable("environment" => machine_environment()) : as_table(manifest)
    title === nothing || (m["title"] = String(title))
    description === nothing || (m["description"] = String(description))
    if has_pbr_service() && form == :zip
        tables_cols = OrderedDict{String, OrderedDict{String, Any}}(id => table_columns(t) for (id, t) in tables)
        return _write_results_service(pbr_socket(), path, m, tables_cols;
                                      units, sources, events, parameters, log)
    end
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
    rewrite_results(source, target; title, description, views, add_view, form = :zip, app = "script", app_version, note)

Write a results file again with its title, description or views changed, keeping every part, key and column it
doesn't know as it was (container.md 5.1): `views` replaces them all, `add_view` appends one; an empty title,
description or list of views removes it. The change leaves a mark in the file (container.md 2.8), which `r.edits` lists:
`app` made it, and `note` is the person's own words. Where nothing changes, nothing is written.
"""
function rewrite_results(source::AbstractString, target::AbstractString; title = nothing, description = nothing,
                         views = nothing, add_view = nothing, form::Symbol = :zip, app::AbstractString = "script",
                         app_version = nothing, note = nothing)
    c = read_pbr(source)
    (c.opens == :kind && c.kind == "results") ||
        throw(PbrError("$source: a $(c.kind) $(something(c.kind_version, "?")) file, not results $RESULTS_KIND_VERSION"))
    c.stopped && throw(PbrError("$source is still being written, or stopped: it can't be changed"))
    m, changed = deepcopy(c.manifest), Tuple{Tuple, String}[]
    # one key set, or removed when `value` is empty; a change only when the manifest then differs
    put!(ks, value, word) = begin
        before = deepcopy(m)
        put_keys!(m, ks, value)
        results_doubles!(m)
        if isempty(value)
            table = length(ks) == 1 ? m : m[ks[1]]
            delete!(table, ks[end])
            isempty(table) && delete!(m, ks[1])
        end
        isequal(m, before) || push!(changed, (ks, word))
    end
    title === nothing || put!(("title",), String(title), "title")
    description === nothing || put!(("description",), String(description), "description")
    if views !== nothing || add_view !== nothing
        shown = Any[as_table(v) for v in something(views, results_items(m, "view"))]
        add_view === nothing || push!(shown, as_table(add_view))
        put!(("results", "view"), shown, "views")
    end
    isempty(changed) && ispath(target) && samefile(source, target) && return target
    add = isempty(changed) ? Dict{String, Any}() : mark_meta!(c, m, changed; app, app_version, note)
    rewrite_pbr(source, target; form, add, edit = manifest -> begin
        empty!(manifest)
        merge!(manifest, filter(((k, _),) -> !(k in ("format", "state", "part")), m))
    end)
    target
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

# A run's settings with the solver that ran: their own, else the station's (its module says it, from ABI 2)
function ran_with(st::Station, settings::AbstractDict)
    (haskey(settings, "solver") || st.abi < 2) && return settings
    info = inside(st) do inst
        page = i32(inst, "pb_page_new", Int32(0), Int32(0), Int32(0), Int32(0))
        station_status(st, page, "pb_page_new")
        out = text(inst, i32(inst, "pb_page_info", page))
        call(inst, "pb_page_free", page)
        out
    end
    info === nothing && return settings
    solver = get(get(JSON3.read(info, Dict{String, Any}), "run", Dict{String, Any}()), "solver", nothing)
    solver === nothing ? settings : merge(Dict{String, Any}(settings), Dict("solver" => solver))
end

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

# A session series a From series block played, as a small results file of its own: what the run's [[source]] copies
function series_file_bytes(s::Series)
    mktempdir() do dir
        file = joinpath(dir, "series.pbr")
        withenv(() -> save_results(file, s), "PAPERBOAT_PBR" => nothing)  # a scratch file, outside any lease's project
        read(file)
    end
end

# What a flow's From series blocks played (`[[source]]`, role data): a file by its path, hash and size; a session
# series also copied into the results, so the run can be made again. `(entry, bytes)`; `bytes` nothing for a file.
function played_sources(r, target)
    r isa FlowRun || return []
    out = []
    for p in r.inputs
        if p.series === nothing
            entry = TomlTable("path" => source_path(p.file, target), "role" => "data", "sha256" => p.sha256, "bytes" => p.bytes)
            any(o -> o[1]["path"] == entry["path"], out) || push!(out, (entry, nothing))  # two blocks read one file
        else
            name = "data/$(p.node).pbr"
            bytes = series_file_bytes(p.series)
            entry = TomlTable("path" => name, "role" => "data", "sha256" => "sha256:" * bytes2hex(SHA.sha256(bytes)),
                              "bytes" => length(bytes))
            push!(out, (entry, bytes))
        end
    end
    out
end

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
    stop = maximum((maximum(t.t) for t in tables if !isempty(t.t)); init = 0.0)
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
    solver = solver_section(ran_with(st, r.settings))
    isempty(solver) || (section["solver"] = solver)
    section["table"] = Any[TomlTable("id" => t.id, "kind" => "variable") for t in tables]
    section["signal"] = signals
    if manifest !== nothing
        for (k, v) in as_table(manifest)
            m[k] = v
        end
    end
    if has_pbr_service() && form == :zip
        all_sources = Any[]
        if r isa FlowRun && r.flow != "flow"
            fp = source_path(r.flow, path)
            push!(all_sources, (path = fp, data = r.flow_text, role = "flow", copied = copy_path(fp)))
        end
        for s in sources
            p = row_get(s, "path")
            push!(all_sources, (path = p, data = something(row_get(s, "data"), row_get(s, "text")),
                                role = row_get(s, "role"), copied = something(row_get(s, "copied"), copy_path(p))))
        end
        pst = read_pst(st.path)
        bytes2hex(SHA.sha256(pst.bytes)) == st.sha256 ||
            throw(PbrError("$(st.path) changed since the run: save the results before changing it"))
        rel_st = source_path(st.path, path)
        push!(get!(() -> Any[], m, "source"),
              TomlTable("path" => rel_st, "role" => "station", "sha256" => "sha256:" * st.module_sha256, "bytes" => length(pst.wasm)))
        module_path = String(get(pst.meta[:module], :path, "station.wasm"))
        for name in sort(collect(keys(pst.files)); by = codeunits)
            data = pst.files[name]
            (name == module_path || name == "PACKAGE.json" || !isvalid(String, data)) && continue
            push!(all_sources, (path = "$rel_st/$name", data = data, role = "station", copied = copy_path("$rel_st/$name")))
        end
        for (entry, bytes) in played_sources(r, path)
            if bytes === nothing
                push!(m["source"], entry)
            else
                name = entry["path"]
                push!(all_sources, (path = name, data = bytes, role = "data", copied = copy_path(name), whole = true))
            end
        end
        tables_cols = OrderedDict{String, OrderedDict{String, Any}}(t.id => t.columns for t in tables)
        log_rows = isempty(r.messages) ? nothing :
            [(wall = floor(r.finished, Dates.Millisecond), t = nothing, level = "info", source = "station", text = msg) for msg in r.messages]
        return _write_results_service(pbr_socket(), path, m, tables_cols;
                                      sources = all_sources, parameters = station_parameters(r), log = log_rows, copy_limit)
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
        for (entry, bytes) in played_sources(r, path)
            push!(get!(() -> Any[], w.manifest, "source"), entry)
            if bytes !== nothing && w.copied + length(bytes) <= w.copy_limit
                entry["copied"] = copy_path(entry["path"])
                w.copied += length(bytes)
                add_part!(w.w, entry["copied"], bytes; type = media_type(entry["path"]), role = "source")
            end
        end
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

# A flow run's tables laid out as Simplicial lays them out (its results_sink.cpp), so one run gives the same tables in
# both: the series first sampled at one time make a table, in their names' order; a table's row is a time, and a
# series not sampled at it is missing there. Per table: its series' names and its rows, `t => name => record`
function flow_layout(records, names)
    table_of = Dict{String, Int}()
    tables = @NamedTuple{names::Vector{String}, rows::Vector{Pair{Float64, Dict{String, Int}}}}[]
    open_row = Bool[]
    pending = Dict{String, Int}()
    pending_t = 0.0
    function commit()
        isempty(pending) && return
        push!(tables, (names = sort!(collect(keys(pending))), rows = [pending_t => copy(pending)]))
        push!(open_row, false)
        foreach(n -> table_of[n] = length(tables), tables[end].names)
        empty!(pending)
    end
    for (i, record) in enumerate(records)
        name, t = names[i], record.t
        !isempty(pending) && (pending_t != t || haskey(pending, name)) && commit()
        k = get(table_of, name, 0)
        if k == 0
            isempty(pending) && (pending_t = t)
            pending[name] = i
            continue
        end
        rows = tables[k].rows
        if !open_row[k] || rows[end].first != t || haskey(rows[end].second, name)
            push!(rows, t => Dict{String, Int}())
            open_row[k] = true
        end
        rows[end].second[name] = i
    end
    commit()
    tables
end

# A To series block's signal, its keys as Simplicial writes them
function recording_signal(rec::Recording, table)
    s = TomlTable("id" => rec.name, "table" => table)
    rec.unit === nothing || (s["unit"] = rec.unit)
    s["path"] = rec.name
    isempty(rec.shape) || (s["shape"] = Any[rec.shape...])
    rec.labels === nothing || (s["labels"] = Any[rec.labels...])
    rec.interpolation === :hold && (s["interpolation"] = "hold")
    s
end

# A flow run's tables (`flow_layout`), each value a column (a vector one per element, its signal a shape)
function station_tables(r::FlowRun)
    names = Vector{String}(undef, length(r.records))
    for (name, of) in r.series
        names[of] .= name
    end
    tables = NamedTuple[]
    signals = Any[]
    for (k, (series, rows)) in enumerate(flow_layout(r.records, names))
        id = k == 1 ? "main" : "main$k"
        t = Float64[first(row) for row in rows]
        cols = OrderedDict{String, Any}("t" => t)
        for name in series
            vals = [r.records[i].value for i in r.series[name]]
            at = Int[get(last(row), name, 0) for row in rows]
            column(f) = [i == 0 ? missing : f(r.records[i].value) for i in at]
            rec = get(r.recordings, name, nothing)
            sig = rec === nothing ? TomlTable("id" => name, "table" => id) : recording_signal(rec, id)
            if all(v -> v isa Float64, vals)
                cols[name] = column(identity)
            elseif all(v -> v isa Vector{Float64}, vals) && length(unique(length.(vals))) == 1
                rec === nothing && (sig["shape"] = Any[length(first(vals))])
                for (e, element) in enumerate(element_ids(sig))
                    cols[element] = column(v -> v[e])
                end
            else
                sig["type"] = "text"
                cols[name] = column(v -> v isa String ? v : JSON3.write(v))
            end
            rec === nothing && (sig["path"] = name)
            push!(signals, sig)
        end
        push!(tables, (id = id, t = t, columns = cols))
    end
    tables, signals
end

# The folder of the hub `folder` is in (the one with .paperboat/hub.toml), else `folder`
function hub_or_folder(folder)
    d = folder
    while true
        isfile(joinpath(d, ".paperboat", "hub.toml")) && return d
        up = dirname(d)
        up == d && return folder
        d = up
    end
end

# `path` with its links resolved, as far as it is there
function resolved_path(path)
    ispath(path) && return realpath(path)
    up = dirname(path)
    up == path ? path : joinpath(resolved_path(up), basename(path))
end

# Where a To series' `file` goes, by Simplicial's rule: from the flow's folder, inside its hub
function series_target(file, folder)
    endswith(file, ".pbr") || throw(ArgumentError("its name must end in .pbr"))
    folder === nothing && throw(ArgumentError("the flow is not saved, so it has no folder"))
    target = normpath(joinpath(folder, file))  # an absolute `file` replaces the folder
    inside = relpath(resolved_path(target), realpath(hub_or_folder(folder)))
    (inside == "." || first(splitpath(inside)) == "..") && throw(ArgumentError("it is outside the hub"))
    isfile(target) && filemode(target) & 0o222 == 0 && throw(ArgumentError("it is read-only"))
    target
end

# Each To series block's `file`, as Simplicial's host writes it: its signal alone, in one table. One that can't be
# written is said: the run stands. Returns what to say
function save_series_files(recordings, records, series, folder, started)
    warnings = String[]
    for (name, rec) in recordings
        isempty(rec.file) && continue
        try
            target = series_target(rec.file, folder)
            of = series[name]
            sig = recording_signal(rec, "main")
            cols = OrderedDict{String, Any}("t" => Float64[records[i].t for i in of])
            if isempty(rec.shape)
                cols[name] = Float64[records[i].value for i in of]
            else
                for (e, element) in enumerate(element_ids(sig))
                    cols[element] = Float64[records[i].value[e] for i in of]
                end
            end
            m = TomlTable("created" => time_text(floor(started, Dates.Second)), "origin" => script_origin(),
                          "results" => TomlTable("signal" => Any[sig]))
            mkpath(dirname(target))
            if has_pbr_service()
                _write_results_service(pbr_socket(), target, m, OrderedDict("main" => cols))
            else
                w = ResultsWriter(target, m)
                try
                    write_table!(w, "main", cols)
                    close(w)
                catch
                    abort!(w)
                    rethrow()
                end
            end
        catch e
            e isa Union{ArgumentError, PbrError, SystemError, Base.IOError} || rethrow()
            why = e isa ArgumentError || e isa PbrError ? e.msg : sprint(showerror, e)
            push!(warnings, "$(rec.node): $(rec.file) was not written: $why")
        end
    end
    warnings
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
