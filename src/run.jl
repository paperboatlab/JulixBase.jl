# Runs in the station's module: the engine's own run (paperboat::solvers, SUNDIALS, its run loop), a major step at a
# time (pb_run_step), its samples read as flat records. With inputs given as engine blocks (a flow) or tables, a run
# gives the same bits as Simplicial's (the hub note's parity guarantee); a Julia callback computes its inputs in
# Julia, so a run fed one is not guaranteed.

const PB_TABLE_LINEAR, PB_TABLE_HOLD = 0, 1
const PB_RECORD_NUMBER, PB_RECORD_VECTOR, PB_RECORD_TEXT = 0, 1, 2
const PB_RECORD_INDEX = 0x100
const PB_NONE = typemax(UInt32)
const PB_SERIES_ABI = 3  # pb_run_data
const RUN_SOLVERS = ("rk4", "rk45", "rk2", "euler", "discrete", "cvode", "ida")

"""What a station's run gave. `r.guaranteed` is false when a Julia callback fed its inputs."""
abstract type StationResult end

"""
A run of a station's system (`simulate(st; u, …)`): a table (Tables.jl) whose columns are `t` and the system's
outputs, one row a major step. `r.t`, `r[name]` (a [`Series`](@ref) of one output), `r.y` (a matrix, a row a step);
`r.settings` the run's settings as given, `r.started` and `r.finished` (UTC). `save_results(path, r)` writes it as a
results file.
"""
struct SystemRun <: StationResult
    system::StationSystem
    t::Vector{Float64}
    y::Matrix{Float64}
    guaranteed::Bool
    messages::Vector{String}
    settings::Dict{String, Any}
    started::DateTime
    finished::DateTime
end

"""
One sample of a flow run, as the engine sent it: its monitor (`node`) and input (`port`, "" when it has one), the
run clock `t` (a whole index when `index`), and its value: a number, a vector or text.
"""
struct Record
    node::String
    port::String
    t::Float64
    index::Bool
    value::Union{Float64, Vector{Float64}, String}
end

# What a To series block records (`run.recorded`): the series `name`, of its unit, shape and labels
struct Recording
    node::String
    name::String
    unit::Union{Nothing, String}
    interpolation::Symbol
    shape::Vector{Int}  # empty: a number
    labels::Union{Nothing, Vector{String}}
    file::String  # its own results file, "" for none
end

function recording(m::AbstractDict)
    str(k) = String(get(m, k, ""))
    unit, labels = str("unit"), get(m, "labels", nothing)
    Recording(str("node"), str("name"), isempty(unit) ? nothing : unit, str("interpolation") == "hold" ? :hold : :linear,
              Int[n for n in get(m, "shape", [])], labels === nothing ? nothing : String[l for l in labels], str("file"))
end

"""
A run of a flow on a station (`simulate(st, "flow.psf"; …)`): its samples, each monitor input a series. `r["scope-x.in"]`
(or `r["scope-x"]` for a monitor with one input) is a table (Tables.jl) with columns `t` and `value`; `keys(r)` lists
them, `r.records` has every sample in the order the engine sent them. What a To series block recorded is a series by
its name, with its unit, interpolation and labels: `r["name"]`, or `r.name` (see [`recorded`](@ref)). `r.station`,
`r.system` (the station's system
the flow ran, with its props; `nothing` for a flow run on `load_station(path)`), `r.objects` (the flow's station
objects, their props as the run took them), `r.flow_text`, `r.variables` (the flow's), `r.settings`, `r.started` and
`r.finished` (UTC) say what ran; `save_results(path, r)` writes it as a results file.
"""
struct FlowRun <: StationResult
    flow::String
    records::Vector{Record}
    series::Dict{String, Vector{Int}}  # "node.port" → its records, in order
    guaranteed::Bool
    messages::Vector{String}
    station::Station
    system::Union{Nothing, StationSystem}
    objects::Vector{Any}
    flow_text::String
    variables::Any
    settings::Dict{String, Any}
    started::DateTime
    finished::DateTime
    inputs::Vector{Any}  # what its From series blocks played, in the flow's order (`PlayedSeries`)
    recordings::OrderedDict{String, Recording}  # what its To series blocks recorded, by name
end

series_name(node, port) = isempty(port) ? node : "$node.$port"

function Base.getindex(r::SystemRun, name::AbstractString)
    j = findfirst(==(name), r.system.outputs)
    j === nothing && throw(KeyError(name))
    unit = get(r.system.units, name, nothing)
    unit = (unit !== nothing && isempty(unit)) ? nothing : unit
    Series(r.t, r.y[:, j]; name = String(name), unit)
end
Base.keys(r::SystemRun) = ["t"; r.system.outputs]
Base.keys(r::FlowRun) = sort!(collect(keys(r.series)))

"""
    recorded(r::FlowRun) -> OrderedDict{String, Series}

What the flow's To series blocks recorded, by name, in the order of their first samples.
"""
recorded(r::FlowRun) = OrderedDict{String, Series}(name => r[name] for name in keys(r.recordings))

# As MATLAB's `out.name`: a recording by its name, beside the run's own fields
function Base.getproperty(r::FlowRun, name::Symbol)
    hasfield(FlowRun, name) && return getfield(r, name)
    haskey(getfield(r, :recordings), String(name)) ? r[String(name)] : getfield(r, name)
end
Base.propertynames(r::FlowRun) = (fieldnames(FlowRun)..., Symbol.(keys(getfield(r, :recordings)))...)

# A recording's samples as a series: a number a row, a vector a column each, a matrix rows × columns (sent row-major)
function recorded_series(rec::Recording, records, of)
    t = Float64[records[i].t for i in of]
    data = if isempty(rec.shape)
        Float64[records[i].value for i in of]
    elseif length(rec.shape) == 2
        rows, columns = rec.shape
        Float64[records[i].value[(x - 1) * columns + y] for i in of, x in 1:rows, y in 1:columns]
    else
        Float64[records[i].value[e] for i in of, e in 1:only(rec.shape)]
    end
    Series(t, data; name = rec.name, unit = rec.unit, interpolation = rec.interpolation, labels = rec.labels)
end

function Base.getindex(r::FlowRun, name::AbstractString)
    rec = get(r.recordings, name, nothing)
    rec === nothing || return recorded_series(rec, r.records, r.series[name])
    idx = get(r.series, name, nothing)
    if idx === nothing  # a monitor's only input by the monitor's name
        found = [k for k in keys(r.series) if startswith(k, name * ".")]
        length(found) == 1 || throw(KeyError(name))
        name = only(found)
        idx = r.series[name]
    end
    ts = Float64[r.records[i].t for i in idx]
    vals = [r.records[i].value for i in idx]
    data = if isempty(vals)
        Float64[]
    elseif all(v -> v isa Float64, vals)
        Float64[v for v in vals]
    elseif all(v -> v isa Vector{Float64}, vals) && length(unique(length.(vals))) == 1
        m = length(first(vals))
        mat = Matrix{Float64}(undef, length(vals), m)
        for (row, v) in enumerate(vals), col in 1:m
            mat[row, col] = v[col]
        end
        mat
    elseif all(v -> v isa String, vals)
        String[v for v in vals]
    else
        String[v isa String ? v : JSON3.write(v) for v in vals]
    end
    interp = data isa Vector{String} ? :hold : :linear
    Series(ts, data; name = String(name), interpolation = interp)
end

guarantee_note(r::StationResult) = r.guaranteed ? "" : ", not guaranteed (a Julia callback fed its inputs)"
Base.show(io::IO, r::SystemRun) =
    print(io, "SystemRun(", r.system.type, ": ", length(r.t), " steps to t = ", isempty(r.t) ? 0 : last(r.t), " s",
          guarantee_note(r), ")")
Base.show(io::IO, r::FlowRun) =
    print(io, "FlowRun(", r.flow, ": ", length(r.records), " samples in ", length(r.series), " series", guarantee_note(r), ")")

# Tables.jl: a system run is a table of t and its outputs
Tables.istable(::Type{SystemRun}) = true
Tables.columnaccess(::Type{SystemRun}) = true
Tables.columns(r::SystemRun) =
    NamedTuple{Tuple(Symbol.(["t"; r.system.outputs]))}(Tuple([[r.t]; [r.y[:, j] for j in axes(r.y, 2)]]))

function run_settings(; duration = nothing, dt = nothing, solver = nothing, rtol = nothing, atol = nothing,
                      max_step = nothing, base = Dict{String, Any}())
    s = Dict{String, Any}(base)
    duration === nothing || (s["duration"] = Float64(duration))
    # the call's, else the flow's: the engine takes 0 as "until cancelled", and nothing here cancels
    d = get(s, "duration", nothing)
    d === nothing || (d isa Real && 0 < d < Inf) ||
        throw(ArgumentError("a run needs an end: give a duration in seconds above 0, as in duration = 10 (it is $d)"))
    dt === nothing || (dt > 0 || throw(ArgumentError("dt must be > 0")); s["dt"] = Float64(dt))
    if solver !== nothing
        name = lowercase(string(solver))
        name in RUN_SOLVERS || throw(ArgumentError("solver must be one of $(join(RUN_SOLVERS, ", "))"))
        s["solver"] = name
    end
    o = Dict{String, Any}(get(s, "solver_options", Dict{String, Any}()))
    rtol === nothing || (o["rtol"] = Float64(rtol))
    atol === nothing || (o["atol"] = Float64(atol))
    max_step === nothing || (o["max_step"] = Float64(max_step))
    isempty(o) || (s["solver_options"] = o)
    s
end

# An input as the run takes it: a table (times, values, interpolation) or a callback
struct TableInput
    times::Vector{Float64}
    values::Vector{Float64}
    interpolation::Int
end

"""
How `u` becomes the inputs of a system run, one per input in `st.inputs` order:
- a number or a vector of them (one per input): held constant;
- a table `(t = times, u = values)`: `values` a vector (one input) or a matrix with a row per time and a column per
  input, read linearly between rows (`interpolation = :hold` holds each row), the end rows held outside them;
- a `Function` `u(t)` returning a number or a vector: called by the run at each time it needs the inputs. **Not
  guaranteed:** Julia computes these doubles, not the module.
"""
function system_inputs(s::StationSystem, u)
    m = length(s.inputs)
    if u isa Function
        return [:callback for _ in 1:m], u
    elseif u === nothing
        return [TableInput([0.0], [0.0], PB_TABLE_HOLD) for _ in 1:m], nothing
    elseif u isa Real
        return [TableInput([0.0], [Float64(u)], PB_TABLE_HOLD) for _ in 1:m], nothing
    elseif u isa AbstractVector{<:Real}
        check_length(u, m, "u")
        return [TableInput([0.0], [Float64(v)], PB_TABLE_HOLD) for v in u], nothing
    elseif u isa NamedTuple && haskey(u, :t) && haskey(u, :u)
        times = Vector{Float64}(u.t)
        vals = u.u isa AbstractVector ? reshape(Vector{Float64}(u.u), :, 1) : Matrix{Float64}(u.u)
        size(vals, 1) == length(times) || throw(DimensionMismatch("u's table has $(length(times)) times and $(size(vals, 1)) rows"))
        size(vals, 2) == m || throw(DimensionMismatch("u's table has $(size(vals, 2)) columns; the system has $m inputs"))
        interp = get(u, :interpolation, :linear) === :hold ? PB_TABLE_HOLD : PB_TABLE_LINEAR
        return [TableInput(times, vals[:, j], interp) for j in 1:m], nothing
    end
    throw(ArgumentError("u is a number, a vector (one per input), a table (t = …, u = …) or a function u(t)"))
end

with_props(s::StationSystem, p) = p === nothing ? s : Station(s.station.path; p = merge(s.props, Dict(string(k) => v for (k, v) in pairs(p))), type = s.type)

"""
    simulate(st::StationSystem; u, p, duration, dt, solver, rtol, atol, max_step) -> SystemRun

The station's system run by the engine's own run in its module, from its initial state: `u` its inputs (a number, a
vector, a table `(t = …, u = …)`, or a function `u(t)`; see `JulixBase.system_inputs`), `p` props over the system's
own, and the run's settings (left out: the station's). The same bits as Simplicial for constant and table inputs; a
function `u(t)` is a Julia callback, **not guaranteed** (`r.guaranteed` is false).
"""
function simulate(s0::StationSystem; u = nothing, p = nothing, duration = nothing, dt = nothing, solver = nothing,
                  rtol = nothing, atol = nothing, max_step = nothing)
    s = with_props(s0, p)
    inputs, callback = system_inputs(s, u)
    given = run_settings(; duration, dt, solver, rtol, atol, max_step)
    settings = JSON3.write(given)
    started = Dates.now(Dates.UTC)
    n_out = length(s.outputs)
    ts = Float64[]
    ys = Float64[]
    messages = String[]
    inside(s.station) do inst
        a = put(inst, settings)
        run = i32(inst, "pb_run_system", s.handle, a, Int32(sizeof(settings)))
        free(inst, a)
        station_status(s.station, run, "pb_run_system")
        y, t = room(inst, n_out), room(inst, 1)
        try
            for (j, input) in enumerate(inputs)
                if input === :callback
                    station_status(s.station, i32(inst, "pb_run_callback", run, Int32(j - 1)), "pb_run_callback")
                else
                    pt, pv = put(inst, input.times), put(inst, input.values)
                    r = i32(inst, "pb_run_table", run, Int32(j - 1), pt, pv, Int32(length(input.times)), Int32(input.interpolation))
                    free(inst, pt); free(inst, pv)
                    station_status(s.station, r, "pb_run_table")
                end
            end
            inst.input = callback === nothing ? nothing : (_, input, time) -> begin
                v = callback(time)
                v isa Real ? Float64(v) : Float64(v[input + 1])
            end
            while true
                status = i32(inst, "pb_run_step", run, y, t)
                status < 0 && (collect_messages!(messages, inst, run); station_status(s.station, status, "pb_run_step"))
                push!(ts, only(doubles(inst, t, 1)))
                append!(ys, doubles(inst, y, n_out))
                i32(inst, "pb_run_records", run)  # a system run has no monitors; its buffer emptied
                status == PB_DONE && break
            end
            collect_messages!(messages, inst, run)
        finally
            inst.input = nothing
            free(inst, y); free(inst, t)
            call(inst, "pb_run_free", run)
        end
    end
    SystemRun(s, ts, permutedims(reshape(ys, n_out, length(ts))), callback === nothing, messages, given, started,
              Dates.now(Dates.UTC))
end

# The messages since the last call. A To series block's `run.recorded` is taken for the run's `recordings`, and its
# `series.state` (the Board's readout in Simplicial) is left out
function collect_messages!(out, inst, run, recordings = nothing)
    m = text(inst, i32(inst, "pb_run_messages", run))
    m === nothing && return out
    for line in split(m, '\n'; keepempty = false)
        if occursin("\"series.state\"", line) || occursin("\"run.recorded\"", line)
            msg = JSON3.read(line, Dict{String, Any})
            type = get(msg, "type", "")
            type == "series.state" && continue
            if type == "run.recorded" && recordings !== nothing
                r = recording(msg)
                recordings[r.name] = r
                continue
            end
        end
        push!(out, String(line))
    end
    out
end

# A To series block's samples are the series of its name, not a monitor's
function name_recordings!(series, records, recordings)
    for (name, rec) in collect(recordings)
        of = findall(x -> x.node == rec.node, records)
        if isempty(of)
            delete!(recordings, name)
        else
            filter!(kv -> records[first(kv.second)].node != rec.node, series)
            series[name] = of
        end
    end
end

# What a From series block is given: the samples `pb_run_data` takes (rows of `columns` values, row-major), and where
# they came from: the file read (`file`, its bytes' count and hash), or a session series (`series`).
struct PlayedSeries
    node::String
    signal::String
    times::Vector{Float64}
    values::Vector{Float64}
    columns::Int
    interpolation::Int
    file::String
    bytes::Int
    sha256::String
    series::Union{Nothing, Series}
end

# A series' samples as the module takes them: a row per time, a matrix sample's elements row-major
function series_rows(s::Series)
    s.interpolation === :none && throw(ArgumentError("holds samples only (interpolation :none)"))
    isempty(s.t) && throw(ArgumentError("has no samples"))
    n = length(s.t)
    v = s.value
    size(v, 1) == n || throw(DimensionMismatch("has $(length(s.t)) times and $(size(v, 1)) samples"))
    columns = length(v) ÷ n
    columns > 0 || throw(ArgumentError("has no samples"))
    values = Vector{Float64}(undef, n * columns)
    across = ndims(v) == 1 ? () : reverse(size(v)[2:end])  # the last index runs fastest
    at = 0
    for row in 1:n, i in CartesianIndices(across)
        x = ndims(v) == 1 ? v[row] : v[row, reverse(Tuple(i))...]
        x isa Real || throw(ArgumentError("has a missing value or one that is no number"))
        values[at += 1] = Float64(x)
    end
    values, columns, s.interpolation === :hold ? PB_TABLE_HOLD : PB_TABLE_LINEAR
end

# Why a From series' file itself can't be played (not one of its signals): completes "the file u.pbr …"
struct SeriesFileError <: Exception
    msg::String
end

# A results file's bytes, or a folder's manifest and then its other files in their names' order (as the hosts hash it)
function container_bytes(path)
    isdir(path) || return read(path)
    parts = String[]
    for (root, dirs, files) in walkdir(path)
        for name in [dirs; files]
            islink(joinpath(root, name)) && throw(SeriesFileError("holds a symbolic link"))
        end
        # a pipe or a device, which may never end
        all(f -> isfile(joinpath(root, f)), files) || throw(SeriesFileError("is not a results file"))
        append!(parts, (replace(relpath(joinpath(root, f), path), '\\' => '/') for f in files))
    end
    sort!(parts)
    bytes = read(joinpath(path, "manifest.toml"))
    for part in parts
        part == "manifest.toml" || append!(bytes, read(joinpath(path, part)))
    end
    bytes
end

function file_series(path, signal)
    ispath(path) || throw(SeriesFileError("is not there"))
    path = realpath(path)  # what is checked is what is opened
    # only a regular file or a results folder is read: a device would never end
    isfile(path) || isfile(joinpath(path, "manifest.toml")) || throw(SeriesFileError("is not a results file"))
    bytes = container_bytes(path)
    results = load_results(path)
    haskey(results.signals, signal) || throw(ArgumentError("has no such signal"))
    s = sampled(results[signal])
    container_bytes(path) == bytes || throw(SeriesFileError("changed while it was read"))  # the hash is of what is played
    s, length(bytes), "sha256:" * bytes2hex(SHA.sha256(bytes))
end

# A signal at the rows that sampled it: its table may have rows where only its other signals were
function sampled(s::Series)
    across = ntuple(_ -> Colon(), ndims(s.value) - 1)
    keep = Bool[!all(ismissing, view(s.value, row, across...)) for row in eachindex(s.t)]
    all(keep) ? s : s[keep]
end

# What each From series block of the flow's graph plays: a session series of `data` (by the block's id), else its
# file's signal, the file relative to `folder`
function played_series(graph, data, folder)
    given = Dict{String, Any}(string(k) => v for (k, v) in pairs(something(data, Dict{String, Any}())))
    played = PlayedSeries[]
    for node in (graph isa AbstractDict ? get(graph, "nodes", Any[]) : Any[])
        get(node, "type", "") in ("from_series", "base/from_series") || continue
        id = String(node["id"])
        session = pop!(given, id, nothing)
        get(node, "commented", false) === true && continue
        params = get(node, "params", Dict{String, Any}())
        file, signal = String(get(params, "file", "")), String(get(params, "signal", ""))
        what = session === nothing ? "signal '$signal' of $(basename(file))" : "data[\"$id\"]"
        try
            if session === nothing
                (isempty(file) || isempty(signal)) && continue  # the block says what it lacks
                path = normpath(isabspath(file) ? file : joinpath(folder, file))
                s, bytes, sha = file_series(path, signal)
                values, columns, interpolation = series_rows(s)
                push!(played, PlayedSeries(id, signal, s.t, values, columns, interpolation, path, bytes, sha, nothing))
            else
                session isa Series || throw(ArgumentError("is a $(typeof(session)), not a Series"))
                values, columns, interpolation = series_rows(session)
                push!(played, PlayedSeries(id, session.name, session.t, values, columns, interpolation, "", 0, "", session))
            end
        catch e
            e isa Union{ArgumentError, DimensionMismatch, PbrError, SystemError, Base.IOError, SeriesFileError} || rethrow()
            unread = e isa SystemError || e isa Base.IOError
            msg = unread ? "cannot be read" : e.msg
            # what is wrong with the file is said of the file, not of the signal
            session === nothing && (unread || e isa SeriesFileError) && (what = "the file $(basename(file))")
            throw(StationError("From series $id: $what $msg"))
        end
    end
    isempty(given) || throw(ArgumentError("data: the flow has no From series block $(join(("\"$k\"" for k in sort!(collect(keys(given)))), ", "))"))
    played
end

function give_series(st, inst, run, played)
    isempty(played) && return
    st.abi >= PB_SERIES_ABI ||
        throw(StationError("From series needs a station of ABI $PB_SERIES_ABI or later; this one is ABI $(st.abi): build it again"))
    for p in played
        node, times, values = put(inst, p.node), put(inst, p.times), put(inst, p.values)
        r = i32(inst, "pb_run_data", run, node, Int32(sizeof(p.node)), times, values, Int32(length(p.times)),
                Int32(p.columns), Int32(p.interpolation))
        free(inst, node); free(inst, times); free(inst, values)
        try
            station_status(st, r, "pb_run_data")
        catch e
            e isa StationError || rethrow()
            from = p.series === nothing ? "signal '$(p.signal)' of $(basename(p.file))" : "data[\"$(p.node)\"]"
            throw(StationError("From series $(p.node): $from: $(e.msg)"))
        end
    end
end

# A flow file read as Simplicial reads it: its graph, station and variables, and its run settings
function flow_parts(st::Station, psf_text::String)
    if st.abi >= 2  # the module's own reading (pb_page_flow_start), the page's
        parts = inside(st) do inst
            page = i32(inst, "pb_page_new", Int32(0), Int32(0), Int32(0), Int32(0))
            station_status(st, page, "pb_page_new")
            a = put(inst, psf_text)
            out = text(inst, i32(inst, "pb_page_flow_start", page, a, Int32(sizeof(psf_text))))
            free(inst, a)
            call(inst, "pb_page_free", page)
            out
        end
        if parts === nothing
            why = something(inside(i -> text(i, i32(i, "pb_error")), st), "")
            throw(StationError("the flow file can't be read: " * (isempty(why) ? "it isn't a flow (a .psf is JSON)" : why)))
        end
        j = JSON3.read(parts, Dict{String, Any})
        haskey(j, "error") && throw(StationError("the flow file can't be read: $(j["error"])"))
        return j["graph"], j["station"], j["variables"], something(j["run"], Dict{String, Any}())
    end
    psf = JSON3.read(psf_text, Dict{String, Any})
    station = get(TOML.parse(st.descriptor), "station", Dict{String, Any}())
    psf["flow"], Dict{String, Any}("objects" => get(station, "objects", [])), get(psf, "variables", nothing),
        something(get(psf, "run", nothing), Dict{String, Any}())
end

"""
    simulate(st::StationSystem, psf; p, data, duration, dt, solver, rtol, atol, max_step) -> FlowRun

A flow file (`.psf`, its path or its text) run on the station by the engine in its module: the flow's own blocks
(steps, controllers, the station's linked block) feed the station, so the run gives the same bits as Simplicial's.
The flow's station object of `st`'s type takes `st`'s props, and `p` over them; the keywords override the flow's
run settings.

A From series block of the flow plays its file's signal, the file relative to the flow's folder; `data`
(`Dict("from-1" => u)`, by the block's id) gives it a session [`Series`](@ref) instead. A To series block records
into the run (`r["name"]`, `r.name`); its `file`, when set, is written when the run ends, as Simplicial writes it:
relative to the flow's folder, inside its hub. A file that can't be written is warned of and the run stands.

```julia
st = Station("stations/MotorMSDLumped.pst")
r = simulate(st, "flows/pid-position.psf"; solver = :rk4, duration = 3)
r["scope-x"]          # a table: t, value
```
"""
function simulate(s0::StationSystem, psf::AbstractString; p = nothing, kw...)
    s = with_props(s0, p)
    run_flow(s.station, s.type, s.props, psf; system = s, kw...)
end

"""
    simulate(st::JulixBase.Station, psf; data, duration, dt, solver, rtol, atol, max_step) -> FlowRun

A flow file run on a station's module with no system of the station's own, from `JulixBase.load_station(path)`: for a
station whose descriptor lists no objects (built-in blocks only), or several types, which `Station(path)` can't make
one system of. The flow's station objects keep the flow's props.
"""
simulate(st::Station, psf::AbstractString; kw...) = run_flow(st, "", Dict{String, Any}(), psf; kw...)

# A flow's path rather than its text: a text (a newline, or too long for a name) is never stat'ed, which macOS refuses
is_flow_path(psf::AbstractString) = !occursin('\n', psf) && ncodeunits(psf) < 1024 && isfile(psf)

function run_flow(st::Station, type::String, props::Dict{String, Any}, psf::AbstractString; system = nothing,
                  data = nothing, duration = nothing, dt = nothing, solver = nothing, rtol = nothing, atol = nothing,
                  max_step = nothing)
    path = is_flow_path(psf)
    path || occursin('{', psf) || throw(StationError("there is no flow file at $(abspath(psf))"))
    text_ = path ? read(psf, String) : String(psf)
    graph, station, variables, run = flow_parts(st, text_)
    if !isempty(props) && station isa AbstractDict && haskey(station, "objects")
        for o in station["objects"]
            get(o, "type", "") == type || continue
            o["props"] = merge(Dict{String, Any}(get(o, "props", Dict{String, Any}())), props)
        end
    end
    settings = run_settings(; duration, dt, solver, rtol, atol, max_step, base = run)
    args = map(x -> x === nothing ? "" : JSON3.write(x), (graph, station, variables, settings))
    played = played_series(graph, data, path ? dirname(abspath(psf)) : pwd())
    records = Record[]
    series = Dict{String, Vector{Int}}()
    messages = String[]
    recordings = OrderedDict{String, Recording}()
    started = Dates.now(Dates.UTC)
    # the run over, however it ended: what was recorded takes its name, and its files are written
    finish_recordings() = begin
        name_recordings!(series, records, recordings)
        save_series_files(recordings, records, series, path ? dirname(abspath(psf)) : nothing, started)
    end
    inside(st) do inst
        ptrs = [isempty(a) ? Int32(0) : put(inst, a) for a in args]
        run_ = i32(inst, "pb_run_flow", ptrs[1], Int32(sizeof(args[1])), ptrs[2], Int32(sizeof(args[2])),
                   ptrs[3], Int32(sizeof(args[3])), ptrs[4], Int32(sizeof(args[4])))
        foreach(p_ -> free(inst, p_), ptrs)
        station_status(st, run_, "pb_run_flow")
        t = room(inst, 1)
        names = Dict{UInt32, String}()
        name(i) = i == PB_NONE ? "" : get!(() -> something(text(inst, i32(inst, "pb_run_name", run_, reinterpret(Int32, i))), ""), names, i)
        try
            give_series(st, inst, run_, played)
            while true
                status = i32(inst, "pb_run_step", run_, Int32(0), t)
                if status < 0
                    err = station_error(st, status, "pb_run_step")  # read before the next call clears it
                    collect_messages!(messages, inst, run_, recordings)
                    read_records!(records, series, inst, run_, name)  # a limit's samples are sent as it fails too
                    foreach(w -> @warn(w), finish_recordings())
                    throw(err)
                end
                read_records!(records, series, inst, run_, name)
                status == PB_DONE && break
            end
            collect_messages!(messages, inst, run_, recordings)
        finally
            free(inst, t)
            call(inst, "pb_run_free", run_)
        end
    end
    for w in finish_recordings()
        @warn w
        push!(messages, JSON3.write((type = "log", level = "warn", text = w)))
    end
    objects = station isa AbstractDict ? Vector{Any}(get(station, "objects", Any[])) : Any[]
    FlowRun(path ? String(psf) : "flow", records, series, true, messages, st, system, objects, text_, variables, settings,
            started, Dates.now(Dates.UTC), Any[played...], recordings)
end

# The records the last step sent: flat (node, port, kind, components, t, first, count), values and text in buffers
function read_records!(records, series, inst, run, name)
    n = i32(inst, "pb_run_records", run)
    n <= 0 && return
    at = i32(inst, "pb_run_record_data", run)
    mem = memory(inst)
    raw = Vector{UInt8}(undef, 32n)
    copyto!(raw, 1, mem, at + 1, 32n)
    word(i, off) = reinterpret(UInt32, raw[32(i - 1) + off + 1:32(i - 1) + off + 4])[1]
    nvalues = 0
    for i in 1:n
        k = word(i, 8) & 0xff
        k == PB_RECORD_TEXT || (nvalues = max(nvalues, Int(word(i, 24) + word(i, 28))))
    end
    values = nvalues == 0 ? Float64[] : doubles(inst, i32(inst, "pb_run_values", run), nvalues)
    textbuf = i32(inst, "pb_run_text", run)
    for i in 1:n
        node, port, kind = name(word(i, 0)), name(word(i, 4)), word(i, 8)
        t = reinterpret(Float64, raw[32(i - 1) + 17:32(i - 1) + 24])[1]
        first, count = Int(word(i, 24)), Int(word(i, 28))
        base = kind & 0xff
        v = base == PB_RECORD_NUMBER ? values[first + 1] :
            base == PB_RECORD_VECTOR ? values[first + 1:first + count] :
            String(memory(inst)[textbuf + first + 1:textbuf + first + count])
        push!(records, Record(node, port, isnan(t) ? NaN : t, (kind & PB_RECORD_INDEX) != 0, v))
        push!(get!(series, series_name(node, port), Int[]), length(records))
    end
end
