# The results kind of the Paperboat container (paperboat's docs/pbr/results.md): a run's signals, events, parameters
# and log, on src/pbr.jl.
#
#     r = load_results("runs/motor-step.pbr")      # a zip or a folder
#     r["motor.w"]                                  # a Series: t, value, unit
#     r.parameters, r.origin, r.views               # parameters.csv's rows, [origin], [[results.view]]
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
One signal of a results file: `name` (its id), `t` and `value` (for a vector or a matrix signal a matrix, a row per
time and a column per element, row-major), `unit`, and `signal`, its manifest entry. A table (Tables.jl) of `t` and
`value`.
"""
struct ResultSeries
    name::String
    t::Vector
    value::AbstractArray
    unit::Union{Nothing, String}
    signal::TomlTable
end
Base.length(s::ResultSeries) = length(s.t)
Base.show(io::IO, s::ResultSeries) =
    print(io, "Series(", s.name, ": ", length(s.t), " samples", s.unit === nothing ? "" : ", $(s.unit)", ")")
Tables.istable(::Type{ResultSeries}) = true
Tables.columnaccess(::Type{ResultSeries}) = true
Tables.columns(s::ResultSeries) = s.value isa AbstractVector ? (t = s.t, value = s.value) :
    NamedTuple{(:t, Symbol.(element_ids(s.signal))...)}((s.t, eachcol(s.value)...))

"""
A results file read (`load_results`): `r["motor.w"]` a series of one signal (`t`, `value`, `unit`); `keys(r)` the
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

function Base.getindex(r::Results, signal_id::AbstractString)
    s = get(r.signals, signal_id, nothing)
    s === nothing && throw(KeyError(signal_id))
    cols = r.columns[s["table"]]
    ids = element_ids(s)
    value = haskey(s, "shape") && !isempty(s["shape"]) ? reduce(hcat, [cols[e] for e in ids]) : cols[ids[1]]
    ResultSeries(signal_id, cols["t"], value, get(s, "unit", nothing), s)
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
