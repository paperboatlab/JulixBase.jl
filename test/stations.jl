# Stations through Wasmtime: the stations test/make_stations.sh packs (CI's `stations` job), from
# JULIXBASE_STATIONS or test/stations. Without them these tests are skipped, except on CI.

const STATIONS_DIR = get(ENV, "JULIXBASE_STATIONS", joinpath(@__DIR__, "stations"))
const HAVE_STATIONS = isfile(joinpath(STATIONS_DIR, "Tank.pst"))
haskey(ENV, "CI") && !HAVE_STATIONS && error("no stations in $STATIONS_DIR: test/make_stations.sh makes them")
station_path(name) = joinpath(STATIONS_DIR, name * ".pst")
same_bits(a::Float64, b::Float64) = reinterpret(UInt64, a) == reinterpret(UInt64, b)

if !HAVE_STATIONS
    @info "No stations in $STATIONS_DIR (test/make_stations.sh): the station tests are skipped"
else

# A precompile cache of the tests' own
ENV["PAPERBOAT_HOME"] = mktempdir()

@testset "the station engine" begin
    @test JulixBase.WASMTIME_VERSION == "48.0.11"
    JulixBase.load_wasmtime()
    @test occursin("48.0.11", JulixBase.LIBWASMTIME[])
    # the CPU key, as docs/runtime.md gives it
    @test JulixBase.cpu_key("x86_64", "fpu sse2 avx2") == "x86_64-bf17f8520e471888"
    @test JulixBase.cpu_key("x86_64", " avx2  fpu sse2 fpu ") == "x86_64-bf17f8520e471888"
    @test occursin(r"^(x86_64|aarch64)-[0-9a-f]{16}$", JulixBase.cpu())
    # a module using threads (shared memory) doesn't compile: the engine's settings hold
    shared = UInt8[0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,  # \0asm, version 1
                   0x05, 0x04, 0x01, 0x03, 0x01, 0x01]               # memory section: one shared memory, 1..1 pages
    @test_throws JulixBase.WasmtimeError JulixBase.load_module(shared; cache = nothing)
end

@testset "the precompile cache" begin
    root = mktempdir()
    wasm = JulixBase.read_pst(station_path("Tank")).wasm
    k = JulixBase.cache_key(wasm)
    @test JulixBase.load_module(wasm; cache = root).from === :compiled
    f = JulixBase.cache_file(root, k)
    @test f == joinpath(root, "48.0.11", JulixBase.cpu(), k.sha256 * ".cwasm")
    @test isfile(f)
    if !Sys.iswindows()
        @test filemode(f) & 0o777 == 0o600
        @test filemode(dirname(f)) & 0o777 == 0o700
    end
    bytes = read(f)
    header = String(bytes[1:findfirst(codeunits("\n\n"), bytes)[end]])
    @test startswith(header, "paperboat-cwasm 1\nwasmtime 48.0.11\ncpu $(k.cpu)\nmodule $(k.sha256)\npayload ")
    @test JulixBase.load_module(wasm; cache = root).from === :cache
    # a flipped byte: refused, compiled again and replaced
    bytes[end] ⊻= 0xff
    write(f, bytes)
    @test JulixBase.load_module(wasm; cache = root).from === :recompiled
    @test JulixBase.load_module(wasm; cache = root).from === :cache
    # another module's file under this name: refused
    other = JulixBase.read_pst(station_path("MotorMSDLumped")).wasm
    JulixBase.load_module(other; cache = root)
    cp(JulixBase.cache_file(root, JulixBase.cache_key(other)), f; force = true)
    @test JulixBase.load_module(wasm; cache = root).from === :recompiled
    if !Sys.iswindows()
        # a file others may write is never loaded
        chmod(f, 0o666)
        @test JulixBase.load_module(wasm; cache = root).from === :compiled
    end
end

@testset "a linear station (the test tank)" begin
    st = Station(station_path("Tank"); p = (x0 = 0.2, tau = 1, d = 0.5))
    @test st isa StationSystem
    @test st.type == "tank"
    @test st.states == ["level"] && st.units["level"] == "m"
    @test length(st.outputs) == 3 && st.outputs[2] == "y"
    @test st.parameters[2] == "tau"
    @test st.kind === :linear
    @test st.x0 == [0.2]
    A, B, C, D = matrices(st)
    @test A == fill(-1.0, 1, 1) && B == fill(1.0, 1, 1) && D[2, 1] == 0.5
    @test size(C) == (3, 1) && size(D) == (3, 1)
    # f and g: one subtraction and division, one multiply and add, each correctly rounded: the same bits here
    x, u = 0.3, 0.9
    @test same_bits(only(rhs(st, 0.1, [x], [u])), (u - x) / 1.0)
    @test same_bits(output(st, 0.1, [x], [u])[2], x + 0.5 * u)
    @test_throws DimensionMismatch rhs(st, 0.0, [1.0, 2.0], [u])
    # the same file is loaded once; another system of it shares its module
    st2 = Station(station_path("Tank"))
    @test st2.station === st.station
    @test st2.handle != st.handle
    @test_throws StationError Station(station_path("Tank"); type = "no_such")
    @test occursin("tank", sprint(show, MIME("text/plain"), st))
end

@testset "QA's stations" begin
    lumped = Station(station_path("MotorMSDLumped"))
    @test lumped.type == "motor-msd-lumped"
    @test lumped.states == ["x1", "x2", "x3"] && lumped.kind === :ode
    @test lumped.inputs == ["u"] && lumped.units["u"] == "V"
    @test lumped.outputs == ["x", "v"] && lumped.units["v"] == "m/s"
    @test lumped.parameters[1:2] == ["R", "L"]
    @test length(rhs(lumped, 0.0, lumped.x0, [1.0])) == 3
    @test length(output(lumped, 0.0, lumped.x0, [1.0])) == 2
    pid = Station(station_path("MotorMSDPID"))
    @test pid.type == "motor-msdpid"
end

end
