# Stations in Julia (J1, paperboat#298): a station package (.pst) carries its model as a WebAssembly module,
# station.wasm, which Simplicial's station host and JulixBase both run in Wasmtime, through the station ABI
# (simplicial's paperboat/system.h). The module computes every number; JulixBase moves doubles in and out.

# Statuses and enums of paperboat/system.h
const PB_OK = 0
const PB_DONE = 1
const PB_STATES, PB_INPUTS, PB_OUTPUTS, PB_PARAMETERS, PB_DISCRETE, PB_EVENTS = 0, 1, 2, 3, 4, 5
const PB_KIND_ODE, PB_KIND_LINEAR = 0, 1
const PB_STATUS = Dict(-1 => "a value that doesn't fit", -2 => "not in a state for that", -3 => "not found",
                       -4 => "failed", -5 => "not supported")
const ABIS = (1, 2, 3)  # ABI 3 keeps the ABI 2 calls used here and adds an optional data call

"""The station's module said no: its status and message (`pb_error`)."""
struct StationError <: Exception
    msg::String
end
Base.showerror(io::IO, e::StationError) = print(io, "StationError: ", e.msg)

"""
A station package loaded: its module in Wasmtime, opened on its descriptor. Loaded once per file (by its path and
sha256); every `StationSystem` made from it shares the instance. The module reads the package's files, read only, as
its folder `/`, as it does in Paperboat.
"""
mutable struct Station
    path::String
    name::String
    version::String
    sha256::String          # the .pst's
    module_sha256::String
    abi::Int
    descriptor::String
    types::Vector{String}   # the station's object types, as its descriptor lists them
    instance::Instance
    dead::Vector{Int32}     # system handles whose StationSystem was collected: freed at the next call
    lock::ReentrantLock     # one thread in the module at a time
end

const STATIONS = Dict{Tuple{String, String}, Station}()

function station_status(st::Station, r::Integer, what)
    r >= 0 && return r
    throw(station_error(st, r, what))
end

function station_error(st::Station, r::Integer, what)
    msg = text(st.instance, i32(st.instance, "pb_error"))
    # a run keeps more the longer it is and the smaller its step. A station's own words for it change with the engine
    # it was built with, and none has the limit's figure
    what == "pb_run_step" && occursin(r"out of memory|bad_alloc", something(msg, "")) &&
        (msg = "out of memory: the run needs more than the $(STATION_MEMORY >> 30) GiB a station gets; " *
               "use a larger dt or a shorter duration")
    StationError("$what: $(get(PB_STATUS, Int(r), "status $r"))$(isempty(something(msg, "")) ? "" : ": " * msg)")
end

function free_dead!(st::Station)
    while !isempty(st.dead)
        call(st.instance, "pb_system_free", pop!(st.dead))
    end
end

"""Calls into a station's module: one at a time, systems collected meanwhile freed first."""
function inside(f, st::Station)
    lock(st.lock) do
        free_dead!(st)
        f(st.instance)
    end
end

# The FMU a package's station runs (Articula 0.1's FMU path), named for a person, or "": one in its fmu/ folder, or the
# one its sources load from PAPERBOAT_FMU_DIR. Simplicial's StationManager::fmu_of.
function fmu_of(zip, names)
    for n in names
        startswith(n, "fmu/") && endswith(n, ".fmu") && count(==('/'), n) == 1 && return n
    end
    for n in names
        (n == "main.cpp" || startswith(n, "domain/")) && !endswith(n, "/") || continue
        occursin("PAPERBOAT_FMU_DIR", ZipArchives.zip_readentry(zip, n, String)) &&
            return "the one its sources load from PAPERBOAT_FMU_DIR"
    end
    ""
end

# Why a package whose station runs an FMU doesn't load: Simplicial's refusal (StationManager::fmu_refusal), word for
# word but for the app, naming the command that exports it again on the equations path (articula#186)
function fmu_refusal(fmu::AbstractString, path::AbstractString)
    from = String(path)
    any(in(" \t'\"\$`\\;&|()<>*?[]#~"), from) && (from = "'" * replace(from, "'" => "'\\''") * "'")
    "It runs an FMU ($fmu), which JulixBase doesn't run: a station runs from its WebAssembly module, and an FMU is " *
    "native code. Export it again on the equations path, with Articula 0.4.0 or newer: articula export --from-pst $from"
end

# Reads a .pst: its PACKAGE.json, every file checked against its sha256, and the module's entry
function read_pst(path::AbstractString)
    bytes = read(path)
    zip = try
        ZipArchives.ZipReader(bytes)
    catch e
        e isa ArgumentError || rethrow()
        throw(StationError("$path is not a station package (a .pst is a zip file, and this isn't one)"))
    end
    names = ZipArchives.zip_names(zip)
    "PACKAGE.json" in names || throw(StationError("$path is not a station package: PACKAGE.json missing"))
    meta = JSON3.read(ZipArchives.zip_readentry(zip, "PACKAGE.json", String))
    files = Dict{String, Vector{UInt8}}()
    for item in get(meta, :files, [])
        rel = String(item[:path])
        data = ZipArchives.zip_readentry(zip, rel)
        bytes2hex(SHA.sha256(data)) == item[:sha256] || throw(StationError("$path: $rel doesn't match its sha256 in PACKAGE.json"))
        files[rel] = data
    end
    fmu = fmu_of(zip, names)
    isempty(fmu) || throw(StationError(fmu_refusal(fmu, path)))
    m = get(meta, :module, nothing)
    m === nothing && throw(StationError("$path carries no station module (station.wasm): pack it again with Simplicial 0.2 or later"))
    wasm = get(files, String(m[:path]), nothing)
    wasm === nothing && throw(StationError("$path: its module $(m[:path]) isn't among its files"))
    bytes2hex(SHA.sha256(wasm)) == m[:sha256] || throw(StationError("$path: its module doesn't match PACKAGE.json's sha256"))
    abi = Int(m[:abi])
    abi in ABIS || throw(StationError("$path: its module is for station ABI $abi; this JulixBase runs ABI $(join(ABIS, ", ", " and "))"))
    haskey(files, "descriptor.toml") || throw(StationError("$path has no descriptor.toml"))
    (; bytes, meta, files, wasm, abi, descriptor = String(copy(files["descriptor.toml"])))
end

# The package's files in a folder of their own, which the module sees as `/`, as Paperboat's station host gives it the
# station's folder: a private temporary one, removed when Julia ends. Every file written is a plain one (a link in the
# zip is a file that holds its target's name) and no name leads out of the folder.
function station_folder(files::AbstractDict, path::AbstractString)
    bad = Sys.iswindows() ? ('\\', ':', '\0') : ('\0',)
    for rel in keys(files)
        all(p -> !(p in ("", ".", "..")) && !any(in(bad), p), split(rel, '/')) ||
            throw(StationError("$path: its file $(repr(rel)) has no name inside the package"))
    end
    dir = mktempdir(; prefix = "julixbase-station-")  # 0700
    for (rel, data) in files
        file = joinpath(dir, split(rel, '/')...)
        mkpath(dirname(file))
        write(file, data)
    end
    dir
end

"""
    load_station(path) -> Station

The station package at `path`, loaded once: a later call with the same file (path and contents) returns the same.
"""
function load_station(path::AbstractString)
    full = abspath(path)
    pst = read_pst(full)
    sha = bytes2hex(SHA.sha256(pst.bytes))
    get!(STATIONS, (full, sha)) do
        m = load_module(pst.wasm)
        inst = Instance(m; folder = station_folder(pst.files, full))
        abi = i32(inst, "pb_abi")
        abi in ABIS || throw(StationError("$path: its module says ABI $abi"))
        abi == pst.abi || throw(StationError("$path: PACKAGE.json declares ABI $(pst.abi), but its module says ABI $abi"))
        st = Station(full, String(get(pst.meta, :name, splitext(basename(full))[1])), String(get(pst.meta, :version, "")),
                     sha, m.sha256, abi, pst.descriptor, object_types(pst.descriptor), inst, Int32[], ReentrantLock())
        inside(st) do inst
            d = put(inst, pst.descriptor)
            r = i32(inst, "pb_open", d, Int32(sizeof(pst.descriptor)))
            free(inst, d)
            station_status(st, r, "pb_open")
        end
        st
    end
end

# The object types the descriptor's station lists, in its order, each once
function object_types(descriptor::AbstractString)
    d = TOML.parse(descriptor)
    objects = get(get(d, "station", Dict()), "objects", [])
    unique([String(o["type"]) for o in objects if haskey(o, "type")])
end

"""
A station's dynamical system, made from its module with its props:

    dx/dt = f(t, x, u)     x: states, u: inputs (with the parameters p, its props)
    y     = g(t, x, u)     y: outputs

`st.states`, `st.inputs`, `st.outputs`, `st.parameters` name them in the module's fixed order (the order of every
vector JulixBase takes or gives), `st.units` gives their units, `st.kind` is `:ode` or `:linear`, `st.x0` the
initial state and `st.p` the parameters' values. `rhs(st, t, x, u)` is f, `output(st, t, x, u)` is g.
"""
mutable struct StationSystem
    station::Station
    handle::Int32
    type::String
    props::Dict{String, Any}
    states::Vector{String}
    inputs::Vector{String}
    outputs::Vector{String}
    parameters::Vector{String}
    discrete::Vector{String}
    units::Dict{String, String}
    kind::Symbol
    events::Int
    x0::Vector{Float64}
    p::Vector{Float64}
end

function Base.show(io::IO, s::StationSystem)
    print(io, "StationSystem(", repr(s.type), " of ", s.station.name, ": ", length(s.states), " states, ",
          length(s.inputs), " inputs, ", length(s.outputs), " outputs, ", s.kind, ")")
end

function Base.show(io::IO, ::MIME"text/plain", s::StationSystem)
    show(io, s)
    for (label, list) in (("states", s.states), ("inputs", s.inputs), ("outputs", s.outputs), ("parameters", s.parameters))
        isempty(list) && continue
        print(io, "\n  ", label, ": ", join([isempty(get(s.units, n, "")) ? n : "$n [$(s.units[n])]" for n in list], ", "))
    end
end

json_props(p::Nothing) = ""
json_props(p::AbstractDict) = JSON3.write(Dict{String, Any}(string(k) => v for (k, v) in p))
json_props(p::NamedTuple) = json_props(Dict(pairs(p)))

"""
    Station(path; p = nothing, type = nothing) -> StationSystem

The station package (`.pst`) at `path` as a dynamical system: its model's object type (`type`, needed only when the
station has several) made with props `p` (a NamedTuple or Dict, by the props' names; left out, its defaults). The
package is read and its module compiled once per file (a compiled module is cached for the next session, shared with
Paperboat's station host).

```julia
st = Station("stations/MotorMSDLumped.pst"; p = (k = 2.0,))
st.states, st.inputs, st.outputs
```
"""
function Station(path::AbstractString; p = nothing, type = nothing)
    st = load_station(path)
    props = json_props(p)
    candidates = type === nothing ? st.types : [String(type)]
    isempty(candidates) && throw(StationError("$(st.path): its descriptor's station lists no objects; give type = …, or run a flow on it with simulate(JulixBase.load_station(path), flow)"))
    errors = String[]
    for t in candidates
        h = inside(st) do inst
            a = put(inst, t)
            b = isempty(props) ? Int32(0) : put(inst, props)
            r = i32(inst, "pb_system_new", a, Int32(sizeof(t)), b, Int32(sizeof(props)))
            free(inst, a); free(inst, b)
            r <= 0 && push!(errors, "$t: " * something(text(inst, i32(inst, "pb_error")), ""))
            r
        end
        h > 0 || continue
        if type === nothing && length(candidates) > 1
            inside(inst -> call(inst, "pb_system_free", h), st)
            throw(StationError("$(st.path) has several object types ($(join(candidates, ", "))): give type = …"))
        end
        if p !== nothing
            try
                check_props(st, t, p)
            catch
                inside(inst -> call(inst, "pb_system_free", h), st)
                rethrow()
            end
        end
        return make_system(st, h, t, p)
    end
    throw(StationError("$(st.path): no system: " * join(errors, "; ")))
end

# The names of an object type's props, as the module's catalog lists them (from ABI 2); nothing when it can't say
function prop_names(st::Station, type::String)
    st.abi < 2 && return nothing
    hello = inside(st) do inst
        page = i32(inst, "pb_page_new", Int32(0), Int32(0), Int32(0), Int32(0))
        station_status(st, page, "pb_page_new")
        out = text(inst, i32(inst, "pb_page_hello", page))
        call(inst, "pb_page_free", page)
        out
    end
    hello === nothing && return nothing
    catalog = get(JSON3.read(hello, Dict{String, Any}), "catalog", Dict{String, Any}())
    for o in get(catalog, "objects", [])
        get(o, "type", "") == type && return String[x["id"] for x in get(o, "props", [])]
    end
    nothing
end

# The module passes over a prop it doesn't know without a word: a name in `p` the type doesn't have is an error
function check_props(st::Station, type::String, p)
    have = prop_names(st, type)
    have === nothing && return
    for key in keys(p)
        name = string(key)
        name in have && continue
        near = isempty(have) ? "" : argmin(n -> edit_distance(name, n), have)
        d = isempty(near) ? typemax(Int) : edit_distance(name, near)
        hint = d <= max(1, length(name) ÷ 3) && d < length(name) ? " (did you mean $near?)" : ""
        throw(ArgumentError("$type has no prop \"$name\"$hint; it has " * (isempty(have) ? "none" : join(have, ", "))))
    end
end

# How many letters apart two names are (Levenshtein), case aside
function edit_distance(a::AbstractString, b::AbstractString)
    x, y = collect(lowercase(a)), collect(lowercase(b))
    row = collect(0:length(y))
    for i in eachindex(x)
        diagonal, row[1] = row[1], i
        for j in eachindex(y)
            diagonal, row[j + 1] = row[j + 1], min(row[j + 1] + 1, row[j] + 1, diagonal + (x[i] != y[j]))
        end
    end
    row[end]
end

function make_system(st::Station, h::Int32, type::String, p)
    names(what) = inside(st) do inst
        n = station_status(st, i32(inst, "pb_system_count", h, Int32(what)), "pb_system_count")
        [something(text(inst, i32(inst, "pb_system_name", h, Int32(what), Int32(i))), "") for i in 0:n - 1]
    end
    units = Dict{String, String}()
    lists = Dict{Int, Vector{String}}()
    for what in (PB_STATES, PB_INPUTS, PB_OUTPUTS, PB_PARAMETERS, PB_DISCRETE)
        lists[what] = names(what)
        inside(st) do inst
            for (i, n) in enumerate(lists[what])
                u = something(text(inst, i32(inst, "pb_system_unit", h, Int32(what), Int32(i - 1))), "")
                isempty(u) || (units[n] = u)
            end
        end
    end
    kind, events = inside(st) do inst
        k = station_status(st, i32(inst, "pb_system_kind", h), "pb_system_kind")
        e = station_status(st, i32(inst, "pb_system_count", h, Int32(PB_EVENTS)), "pb_system_count")
        (k == PB_KIND_LINEAR ? :linear : :ode, Int(e))
    end
    props = p === nothing ? Dict{String, Any}() : Dict{String, Any}(string(k) => v for (k, v) in pairs(p))
    s = StationSystem(st, h, type, props, lists[PB_STATES], lists[PB_INPUTS], lists[PB_OUTPUTS], lists[PB_PARAMETERS],
                      lists[PB_DISCRETE], units, kind, events, Float64[], Float64[])
    s.x0 = read_into(s, "pb_system_start", length(s.states))
    s.p = read_into(s, "pb_system_parameters", length(s.parameters))
    finalizer(s) do s
        push!(s.station.dead, s.handle)  # freed at the station's next call, never from here (another may be inside)
    end
    s
end

# A call that writes n doubles: them, NaNs canonical
function read_into(s::StationSystem, fn::String, n::Integer)
    inside(s.station) do inst
        at = room(inst, n)
        station_status(s.station, i32(inst, fn, s.handle, at), fn)
        out = doubles(inst, at, n)
        free(inst, at)
        out
    end
end

function check_length(v, n, what)
    length(v) == n || throw(DimensionMismatch("$what has $(length(v)) values; the system has $n"))
end

# f or g at (t, x, u): the module's answer, NaNs canonical
function system_call(s::StationSystem, fn::String, t::Real, x::AbstractVector, u::AbstractVector, n::Integer)
    check_length(x, length(s.states), "x")
    check_length(u, length(s.inputs), "u")
    inside(s.station) do inst
        px = put(inst, Vector{Float64}(x))
        pu = put(inst, Vector{Float64}(u))
        out = room(inst, n)
        r = i32(inst, fn, s.handle, Float64(t), px, pu, out)
        result = r < 0 ? nothing : doubles(inst, out, n)
        free(inst, px); free(inst, pu); free(inst, out)
        station_status(s.station, r, fn)
        result
    end
end

"""`rhs(st, t, x, u)`: f, the states' derivatives at time `t`, state `x` and inputs `u` (computed by the module)."""
rhs(s::StationSystem, t::Real, x::AbstractVector, u::AbstractVector = Float64[]) =
    system_call(s, "pb_system_f", t, x, u, length(s.states))

"""`output(st, t, x, u)`: g, the outputs at time `t`, state `x` and inputs `u` (computed by the module)."""
output(s::StationSystem, t::Real, x::AbstractVector, u::AbstractVector = Float64[]) =
    system_call(s, "pb_system_g", t, x, u, length(s.outputs))

"""`matrices(st)`: a linear station's exact `(A, B, C, D)` (`st.kind == :linear`)."""
function matrices(s::StationSystem)
    s.kind === :linear || throw(ArgumentError("$(s.type) isn't a linear system: linearize it"))
    n, m, q = length(s.states), length(s.inputs), length(s.outputs)
    inside(s.station) do inst
        a, b, c, d = room(inst, n * n), room(inst, n * m), room(inst, q * n), room(inst, q * m)
        r = i32(inst, "pb_system_matrices", s.handle, a, b, c, d)
        rows(at, r_, c_) = permutedims(reshape(doubles(inst, at, r_ * c_), c_, r_))  # row-major in the module
        out = r < 0 ? nothing : (rows(a, n, n), rows(b, n, m), rows(c, q, n), rows(d, q, m))
        foreach(p -> free(inst, p), (a, b, c, d))
        station_status(s.station, r, "pb_system_matrices")
        out
    end
end
