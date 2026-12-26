# Wasmtime 48.0.11 through its C API: the runtime every station module runs in (the hub note "Articula stations in
# Julix"). The library is upstream's own release, pinned by sha256 in Artifacts.toml (the pins of paperboat's
# scripts/wasmtime.sh); on Windows, whose release is a zip Pkg can't unpack, it is fetched at first use with the same
# pin. Calls go through Wasmtime's raw ("unchecked") forms: every value is a 16-byte slot, so no struct of
# Wasmtime's but the opaque extern and instance handles crosses into Julia.

const WASMTIME_VERSION = "48.0.11"

# Windows's releases, fetched at first use (paperboat's scripts/wasmtime.sh pins)
const WINDOWS_WASMTIME = Dict(
    "x86_64" => "ac85fed2dc7cfed8daab447afc436968e1ac18028a03ae39fd4d33ebd4c4c06d",
    "aarch64" => "69a49641f11a9df159439e337b55ad152160ba7d75212a7bdb99cb16268d4091",
)

# The C API's functions this package calls, resolved once when it loads
const FUNCTIONS = (
    :wasm_config_new, :wasm_engine_new_with_config, :wasm_engine_delete,
    :wasmtime_config_wasm_relaxed_simd_set, :wasmtime_config_wasm_relaxed_simd_deterministic_set,
    :wasmtime_config_wasm_threads_set, :wasmtime_config_shared_memory_set, :wasmtime_config_wasm_simd_set,
    :wasmtime_config_cranelift_nan_canonicalization_set, :wasmtime_config_wasm_exceptions_set,
    :wasmtime_store_new, :wasmtime_store_delete, :wasmtime_store_context, :wasmtime_store_limiter,
    :wasmtime_module_new, :wasmtime_module_delete, :wasmtime_module_serialize, :wasmtime_module_deserialize,
    :wasmtime_linker_new, :wasmtime_linker_delete, :wasmtime_linker_define_wasi,
    :wasmtime_linker_define_func_unchecked, :wasmtime_linker_instantiate,
    :wasi_config_new, :wasi_config_delete, :wasi_config_inherit_stderr, :wasi_config_preopen_dir,
    :wasmtime_context_set_wasi,
    :wasmtime_instance_export_get, :wasmtime_func_call_unchecked, :wasmtime_extern_delete,
    :wasmtime_memory_data, :wasmtime_memory_data_size,
    :wasm_functype_new, :wasm_functype_delete, :wasm_valtype_new, :wasm_valtype_vec_new, :wasm_valtype_vec_new_empty,
    :wasmtime_error_message, :wasmtime_error_delete, :wasm_trap_message, :wasm_trap_delete, :wasmtime_trap_new,
    :wasm_byte_vec_delete,
)
const ARTIFACTS_TOML = joinpath(@__DIR__, "..", "Artifacts.toml")
const LIBWASMTIME = Ref{String}("")
const HANDLE = Ref{Ptr{Cvoid}}(C_NULL)
for f in FUNCTIONS
    @eval const $(Symbol(:fp_, f)) = Ref{Ptr{Cvoid}}(C_NULL)
end

"""`@wt name(rettype, (argtypes...), args...)`: a call of Wasmtime's C function `name`."""
macro wt(call)
    call.head === :call || error("@wt f(rettype, argtypes, args...)")
    f = call.args[1]
    p = Symbol(:fp_, f)
    esc(:(ccall($p[], $(call.args[2:end]...))))
end

# Where the library is: the artifact's (Linux, macOS), or the Windows release fetched with its pin
function wasmtime_library()
    arch = string(Sys.ARCH)
    if Sys.iswindows()
        root = windows_wasmtime(arch)
        return joinpath(root, "lib", "wasmtime.dll")
    end
    h = Artifacts.artifact_hash("wasmtime", ARTIFACTS_TOML)
    h === nothing && error("JulixBase: no pinned Wasmtime for $(Base.BinaryPlatforms.triplet(Base.BinaryPlatforms.HostPlatform()))")
    dir = Artifacts.artifact_path(h)
    sub = only(filter(startswith("wasmtime-v$WASMTIME_VERSION-"), readdir(dir)))
    return joinpath(dir, sub, "lib", Sys.isapple() ? "libwasmtime.dylib" : "libwasmtime.so")
end

function windows_wasmtime(arch)
    haskey(WINDOWS_WASMTIME, arch) || error("JulixBase: no pinned Wasmtime for Windows on $arch")
    sha = WINDOWS_WASMTIME[arch]
    name = "wasmtime-v$WASMTIME_VERSION-$arch-windows-c-api"
    base = joinpath(first(DEPOT_PATH), "scratchspaces", "JulixBase", "wasmtime-$sha")
    root = joinpath(base, name)
    isfile(joinpath(root, "lib", "wasmtime.dll")) && return root
    mkpath(base)
    zip = joinpath(base, "$name.zip")
    Downloads.download("https://github.com/bytecodealliance/wasmtime/releases/download/v$WASMTIME_VERSION/$name.zip", zip)
    got = bytes2hex(open(SHA.sha256, zip))
    got == sha || (rm(zip; force = true); error("JulixBase: $name.zip: sha256 $got differs from the pinned $sha"))
    run(`$(p7zip_jll.p7zip()) x -y -o$base $zip`, devnull, devnull, devnull)
    rm(zip; force = true)
    return root
end

function load_wasmtime()
    HANDLE[] == C_NULL || return
    LIBWASMTIME[] = wasmtime_library()
    HANDLE[] = Libdl.dlopen(LIBWASMTIME[])
    for f in FUNCTIONS
        getfield(@__MODULE__, Symbol(:fp_, f))[] = Libdl.dlsym(HANDLE[], f)
    end
    return
end

# A wasm_byte_vec_t, filled by Wasmtime: its text, freed
mutable struct ByteVec
    size::Csize_t
    data::Ptr{UInt8}
    ByteVec() = new(0, C_NULL)
end
function take_bytes!(v::ByteVec; nul = false)
    s = v.data == C_NULL ? "" : unsafe_string(v.data, v.size)
    v.data == C_NULL || @wt wasm_byte_vec_delete(Cvoid, (Ref{ByteVec},), v)
    nul && endswith(s, '\0') ? chop(s) : s
end

function error_text(e::Ptr{Cvoid})
    v = ByteVec()
    @wt wasmtime_error_message(Cvoid, (Ptr{Cvoid}, Ref{ByteVec}), e, v)
    @wt wasmtime_error_delete(Cvoid, (Ptr{Cvoid},), e)
    take_bytes!(v)
end
function trap_text(t::Ptr{Cvoid})
    v = ByteVec()
    @wt wasm_trap_message(Cvoid, (Ptr{Cvoid}, Ref{ByteVec}), t, v)
    @wt wasm_trap_delete(Cvoid, (Ptr{Cvoid},), t)
    take_bytes!(v; nul = true)
end

"""A station module could not be loaded or run in Wasmtime: what it said."""
struct WasmtimeError <: Exception
    msg::String
end
Base.showerror(io::IO, e::WasmtimeError) = print(io, "WasmtimeError: ", e.msg)

check(e::Ptr{Cvoid}, what) = e == C_NULL || throw(WasmtimeError("$what: $(error_text(e))"))

"""
The station engine (paperboat's `module_cache::station_engine()`, docs/runtime.md): what could give other bits on
another CPU is off (relaxed SIMD, and its deterministic lowering should a module get it anyway; threads and shared
memory); SIMD stays; Cranelift's NaN canonicalisation stays off (the host makes NaNs canonical as they leave);
exceptions on (a module throws C++ exceptions in the new encoding). Everything else is Wasmtime 48's default, so a
`.cwasm` either host compiled loads in the other.
"""
mutable struct Engine
    ptr::Ptr{Cvoid}
    function Engine()
        load_wasmtime()
        c = @wt wasm_config_new(Ptr{Cvoid}, ())
        @wt wasmtime_config_wasm_relaxed_simd_set(Cvoid, (Ptr{Cvoid}, Bool), c, false)
        @wt wasmtime_config_wasm_relaxed_simd_deterministic_set(Cvoid, (Ptr{Cvoid}, Bool), c, true)
        @wt wasmtime_config_wasm_threads_set(Cvoid, (Ptr{Cvoid}, Bool), c, false)
        @wt wasmtime_config_shared_memory_set(Cvoid, (Ptr{Cvoid}, Bool), c, false)
        @wt wasmtime_config_wasm_simd_set(Cvoid, (Ptr{Cvoid}, Bool), c, true)
        @wt wasmtime_config_cranelift_nan_canonicalization_set(Cvoid, (Ptr{Cvoid}, Bool), c, false)
        @wt wasmtime_config_wasm_exceptions_set(Cvoid, (Ptr{Cvoid}, Bool), c, true)
        p = @wt wasm_engine_new_with_config(Ptr{Cvoid}, (Ptr{Cvoid},), c)  # takes the config
        p == C_NULL && throw(WasmtimeError("Wasmtime refused the station engine's config"))
        finalizer(e -> @wt(wasm_engine_delete(Cvoid, (Ptr{Cvoid},), e.ptr)), new(p))
    end
end

const ENGINE = Ref{Union{Nothing, Engine}}(nothing)
"""The one station engine of this process."""
engine() = ENGINE[] === nothing ? (ENGINE[] = Engine()) : ENGINE[]

"""A module compiled for the station engine."""
mutable struct WasmModule
    ptr::Ptr{Cvoid}
    engine::Engine
    sha256::String
    from::Symbol  # :compiled, :cache or :recompiled (another Wasmtime's or a refused .cwasm replaced)
    function WasmModule(ptr, engine, sha, from)
        finalizer(m -> @wt(wasmtime_module_delete(Cvoid, (Ptr{Cvoid},), m.ptr)), new(ptr, engine, sha, from))
    end
end

function compile_module(e::Engine, wasm::Vector{UInt8})
    out = Ref{Ptr{Cvoid}}(C_NULL)
    check(@wt(wasmtime_module_new(Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{UInt8}, Csize_t, Ref{Ptr{Cvoid}}), e.ptr, wasm, length(wasm), out)),
          "the station's module doesn't compile")
    out[]
end

function serialize_module(m::Ptr{Cvoid})
    v = ByteVec()
    e = @wt wasmtime_module_serialize(Ptr{Cvoid}, (Ptr{Cvoid}, Ref{ByteVec}), m, v)
    e == C_NULL || (error_text(e); return nothing)
    bytes = unsafe_wrap(Array, v.data, v.size) |> copy
    @wt wasm_byte_vec_delete(Cvoid, (Ref{ByteVec},), v)
    bytes
end

function deserialize_module(e::Engine, payload::Vector{UInt8})
    out = Ref{Ptr{Cvoid}}(C_NULL)
    err = @wt wasmtime_module_deserialize(Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{UInt8}, Csize_t, Ref{Ptr{Cvoid}}), e.ptr, payload, length(payload), out)
    err == C_NULL || (error_text(err); return nothing)  # Wasmtime's own refusal: another build or engine config
    out[]
end

"""
    load_module(wasm; cache = module_cache_root()) -> WasmModule

The module compiled for the station engine: loaded from the precompile cache shared with Paperboat's station host
(`<PAPERBOAT_HOME>/cache/modules/<wasmtime>/<cpu>/<sha256>.cwasm`, docs/runtime.md) when a trusted, matching
`.cwasm` is there; else compiled and stored. `cache = nothing` compiles without it.
"""
# Why the last store into the precompile cache failed, or nothing: a cache that can't be written isn't an error
const CACHE_ERROR = Ref{Union{Nothing, String}}(nothing)

function load_module(wasm::Vector{UInt8}; cache = module_cache_root())
    e = engine()
    k = cache_key(wasm)
    cache === nothing && return WasmModule(compile_module(e, wasm), e, k.sha256, :compiled)
    refused = Ref(false)
    payload = cache_load(cache, k, refused)
    if payload !== nothing
        p = deserialize_module(e, payload)
        p === nothing || return WasmModule(p, e, k.sha256, :cache)
        refused[] = true
    end
    from = :compiled
    if refused[]
        cache_forget(cache, k)
        from = :recompiled
    end
    p = compile_module(e, wasm)
    bytes = serialize_module(p)
    if bytes !== nothing
        try
            cache_store(cache, k, bytes)
            CACHE_ERROR[] = nothing
        catch e  # a cache that can't be written: compiled each time instead, the reason kept
            CACHE_ERROR[] = sprint(showerror, e, catch_backtrace())
        end
    end
    WasmModule(p, e, k.sha256, from)
end

# Each instance's store: 1 GiB of linear memory and one instance (module_cache::limit, kStationMemory)
const STATION_MEMORY = Int64(1) << 30
# memory, table elements, instances, tables, memories (-1: Wasmtime's default)
limit_memory!(store, bytes) =
    @wt wasmtime_store_limiter(Cvoid, (Ptr{Cvoid}, Int64, Int64, Int64, Int64, Int64), store, bytes, -1, 1, -1, 1)

# The value slots of an unchecked call: 16 bytes each, little-endian (wasmtime_val_raw_t)
const Slots = Vector{UInt64}
@inline slot_i32(s::Slots, i) = s[2i - 1] % UInt32 % Int32
@inline slot_f64(s::Slots, i) = reinterpret(Float64, s[2i - 1])
@inline set_i32!(s::Slots, i, v) = (s[2i - 1] = UInt64(reinterpret(UInt32, Int32(v))); s[2i] = 0)
@inline set_f64!(s::Slots, i, v) = (s[2i - 1] = reinterpret(UInt64, Float64(v)); s[2i] = 0)

# Host functions (paperboat_host.*): a C callback over a Julia object kept alive by the instance
const VALTYPE_I32 = 0x00
const VALTYPE_F64 = 0x03

function functype(params, results)
    ps = Ref((Csize_t(0), Ptr{Cvoid}(C_NULL)))
    rs = Ref((Csize_t(0), Ptr{Cvoid}(C_NULL)))
    mk(v, list) = isempty(list) ? @wt(wasm_valtype_vec_new_empty(Cvoid, (Ptr{Cvoid},), v)) :
        @wt(wasm_valtype_vec_new(Cvoid, (Ptr{Cvoid}, Csize_t, Ptr{Ptr{Cvoid}}), v, length(list),
            [@wt(wasm_valtype_new(Ptr{Cvoid}, (UInt8,), k)) for k in list]))
    GC.@preserve ps rs begin
        mk(Base.unsafe_convert(Ptr{Cvoid}, ps), params)
        mk(Base.unsafe_convert(Ptr{Cvoid}, rs), results)
        @wt wasm_functype_new(Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), Base.unsafe_convert(Ptr{Cvoid}, ps), Base.unsafe_convert(Ptr{Cvoid}, rs))
    end
end

"""
An instance of a station module in a store of its own: WASI with stderr, the clocks and, read only as `/`, `folder`
when one is given (no environment, arguments or network), the station host's imports from `paperboat_host`, the 1 GiB
limit. One thread.
"""
mutable struct Instance
    mod::WasmModule
    store::Ptr{Cvoid}
    context::Ptr{Cvoid}
    linker::Ptr{Cvoid}
    instance::Vector{UInt64}          # wasmtime_instance_t (16 bytes), with room
    memory::Vector{UInt64}            # the memory export's wasmtime_extern_t
    funcs::Dict{String, Vector{UInt64}}  # exports by name (wasmtime_extern_t, the func at offset 8)
    slots::Slots
    input::Any                        # paperboat_host.input's target: (run, input, t) -> u, or nothing
    error::Any                        # an exception the host's callback threw, rethrown after the call
end

# paperboat_host.input(run, input, t) -> f64: the run's callback (pb_run_callback), a Julia function
function host_input(env::Ptr{Cvoid}, ::Ptr{Cvoid}, args::Ptr{UInt64}, ::Csize_t)::Ptr{Cvoid}
    inst = unsafe_pointer_to_objref(env)::Instance
    run = unsafe_load(args, 1) % UInt32 % Int32
    input = unsafe_load(args, 3) % UInt32 % Int32
    t = reinterpret(Float64, unsafe_load(args, 5))
    try
        u = inst.input === nothing ? 0.0 : Float64(inst.input(run, input, t))
        unsafe_store!(args, reinterpret(UInt64, u), 1)
        unsafe_store!(args, UInt64(0), 2)
        return C_NULL
    catch err
        inst.error = err
        msg = "the Julia input function threw"
        return @wt wasmtime_trap_new(Ptr{Cvoid}, (Cstring, Csize_t), msg, sizeof(msg))
    end
end
# ABI 2's page imports, which JulixBase never runs: emit and records do nothing, poll never stops
host_nothing(::Ptr{Cvoid}, ::Ptr{Cvoid}, ::Ptr{UInt64}, ::Csize_t)::Ptr{Cvoid} = C_NULL
function host_poll(::Ptr{Cvoid}, ::Ptr{Cvoid}, args::Ptr{UInt64}, ::Csize_t)::Ptr{Cvoid}
    unsafe_store!(args, UInt64(0), 1)
    C_NULL
end

function define(linker, name, params, results, cb, env)
    t = functype(params, results)
    e = @wt wasmtime_linker_define_func_unchecked(Ptr{Cvoid},
        (Ptr{Cvoid}, Cstring, Csize_t, Cstring, Csize_t, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
        linker, "paperboat_host", 14, name, sizeof(name), t, cb, env, C_NULL)
    @wt wasm_functype_delete(Cvoid, (Ptr{Cvoid},), t)
    check(e, "define paperboat_host.$name")
end

# `limit = false` leaves the store Wasmtime's own limits (the tests' unlimited store); a station's is always limited
function Instance(m::WasmModule; limit::Bool = true, folder::Union{Nothing, String} = nothing)
    store = @wt wasmtime_store_new(Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), m.engine.ptr, C_NULL, C_NULL)
    context = @wt wasmtime_store_context(Ptr{Cvoid}, (Ptr{Cvoid},), store)
    limit && limit_memory!(store, STATION_MEMORY)
    wasi = @wt wasi_config_new(Ptr{Cvoid}, ())
    @wt wasi_config_inherit_stderr(Cvoid, (Ptr{Cvoid},), wasi)
    if folder !== nothing && !@wt(wasi_config_preopen_dir(Bool, (Ptr{Cvoid}, Cstring, Cstring, Bool), wasi, folder, "/", false))
        @wt wasi_config_delete(Cvoid, (Ptr{Cvoid},), wasi)
        throw(WasmtimeError("can't give the station's module its folder $folder"))
    end
    check(@wt(wasmtime_context_set_wasi(Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), context, wasi)), "wasi")
    linker = @wt wasmtime_linker_new(Ptr{Cvoid}, (Ptr{Cvoid},), m.engine.ptr)
    inst = Instance(m, store, context, linker, zeros(UInt64, 4), zeros(UInt64, 8), Dict{String, Vector{UInt64}}(),
                    zeros(UInt64, 64), nothing, nothing)
    finalizer(close, inst)  # the callbacks' env is inst itself: every call holds it (GC.@preserve)
    check(@wt(wasmtime_linker_define_wasi(Ptr{Cvoid}, (Ptr{Cvoid},), linker)), "define wasi")
    env = pointer_from_objref(inst)
    define(linker, "input", (VALTYPE_I32, VALTYPE_I32, VALTYPE_F64), (VALTYPE_F64,),
           @cfunction(host_input, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{UInt64}, Csize_t)), env)
    nothing_cb = @cfunction(host_nothing, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{UInt64}, Csize_t))
    define(linker, "emit", (VALTYPE_I32, VALTYPE_I32, VALTYPE_I32), (), nothing_cb, env)
    define(linker, "records", (VALTYPE_I32, VALTYPE_I32), (), nothing_cb, env)
    define(linker, "poll", (VALTYPE_I32,), (VALTYPE_I32,),
           @cfunction(host_poll, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{UInt64}, Csize_t)), env)
    trap = Ref{Ptr{Cvoid}}(C_NULL)
    check(@wt(wasmtime_linker_instantiate(Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{UInt64}, Ref{Ptr{Cvoid}}),
                                          linker, context, m.ptr, inst.instance, trap)), "instantiate")
    trap[] == C_NULL || throw(WasmtimeError("instantiate: " * trap_text(trap[])))
    export_get(inst, "memory", inst.memory) || throw(WasmtimeError("the module exports no memory"))
    call(inst, "_initialize")  # a reactor: its constructors, the station ABI's entry among them
    inst
end

function Base.close(inst::Instance)
    inst.store == C_NULL && return
    @wt wasmtime_linker_delete(Cvoid, (Ptr{Cvoid},), inst.linker)
    @wt wasmtime_store_delete(Cvoid, (Ptr{Cvoid},), inst.store)
    inst.store = C_NULL
    nothing
end

function export_get(inst::Instance, name::String, out::Vector{UInt64})
    GC.@preserve inst out @wt(wasmtime_instance_export_get(Bool, (Ptr{Cvoid}, Ptr{UInt64}, Cstring, Csize_t, Ptr{UInt64}),
                                                           inst.context, inst.instance, name, sizeof(name), out))
end

function func(inst::Instance, name::String)
    get!(inst.funcs, name) do
        f = zeros(UInt64, 8)
        export_get(inst, name, f) || throw(WasmtimeError("the module exports no $name"))
        f
    end
end

"""
    call(inst, name, args...; returns = :none | :i32 | :f64)

A call of the module's export `name`, its arguments Int32 (pointers, sizes, handles) or Float64.
"""
function call(inst::Instance, name::String, args...; returns::Symbol = :none)
    inst.store == C_NULL && throw(WasmtimeError("the station's module is closed"))
    f = func(inst, name)
    s = inst.slots
    for (i, a) in enumerate(args)
        a isa AbstractFloat ? set_f64!(s, i, a) : set_i32!(s, i, a)
    end
    trap = Ref{Ptr{Cvoid}}(C_NULL)
    inst.error = nothing
    e = GC.@preserve inst f s begin
        @wt wasmtime_func_call_unchecked(Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{UInt64}, Ptr{UInt64}, Csize_t, Ref{Ptr{Cvoid}}),
                                         inst.context, pointer(f, 2), s, max(length(args), returns === :none ? 0 : 1), trap)
    end
    if inst.error !== nothing  # the host's callback threw: its exception, not Wasmtime's report of it
        err, inst.error = inst.error, nothing
        e == C_NULL || error_text(e)
        trap[] == C_NULL || trap_text(trap[])
        throw(err)
    end
    check(e, name)
    trap[] == C_NULL || throw(WasmtimeError("$name trapped: $(trap_text(trap[]))"))
    returns === :i32 ? slot_i32(s, 1) : returns === :f64 ? slot_f64(s, 1) : nothing
end
i32(inst::Instance, name::String, args...) = call(inst, name, args...; returns = :i32)

# The module's memory, as it is now (a call may grow it, which moves it)
function memory(inst::Instance)
    GC.@preserve inst begin
        p = @wt wasmtime_memory_data(Ptr{UInt8}, (Ptr{Cvoid}, Ptr{UInt64}), inst.context, pointer(inst.memory, 2))
        n = @wt wasmtime_memory_data_size(Csize_t, (Ptr{Cvoid}, Ptr{UInt64}), inst.context, pointer(inst.memory, 2))
    end
    unsafe_wrap(Array, p, n)
end

"""`put(inst, bytes)`: the bytes copied into the module's memory (`pb_alloc`): their address there."""
function put(inst::Instance, bytes::AbstractVector{UInt8})
    at = i32(inst, "pb_alloc", Int32(length(bytes)))
    at == 0 && throw(WasmtimeError("the station's module is out of memory"))
    copyto!(memory(inst), at + 1, bytes, 1, length(bytes))
    at
end
put(inst::Instance, s::AbstractString) = put(inst, Vector{UInt8}(codeunits(String(s))))
put(inst::Instance, v::AbstractVector{Float64}) = put(inst, reinterpret(UInt8, collect(v)))
room(inst::Instance, n::Integer) = put(inst, zeros(UInt8, 8 * max(n, 1)))
free(inst::Instance, at::Integer) = (at == 0 || call(inst, "pb_free", Int32(at)); nothing)

"""Text the module owns (NUL-terminated) at `at`; `nothing` for a null pointer."""
function text(inst::Instance, at::Integer)
    at == 0 && return nothing
    mem = memory(inst)
    stop = findnext(==(0x00), mem, at + 1)
    String(mem[at + 1:something(stop, length(mem) + 1) - 1])
end

"""`n` doubles at `at`, every NaN made canonical as it leaves the module (the station ABI's NaN rule)."""
function doubles(inst::Instance, at::Integer, n::Integer)
    out = Vector{Float64}(undef, n)
    n == 0 && return out
    copyto!(reinterpret(UInt8, out), 1, memory(inst), at + 1, 8n)
    canonical!(out)
end
canonical!(v::AbstractVector{Float64}) = (for i in eachindex(v); isnan(v[i]) && (v[i] = NaN); end; v)
