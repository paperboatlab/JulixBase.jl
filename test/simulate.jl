# simulate: the parity fixtures give the module's own results bit for bit (J1's Done when, JulixBase.jl#12, and J2's,
# JulixBase.jl#13), and the
# station's system run with constant, table and callback inputs.

if HAVE_STATIONS

# paperboat_bench's digest (simplicial engine/bench/bench.cpp, Digest): FNV-1a 64 over every record's node, port,
# time, index and value, a NaN canonical. identity.txt holds it for each fixture and solver, over 3 s.
mutable struct Digest
    h::UInt64
end
fnv!(d::Digest, bytes) = (for b in bytes; d.h = (d.h ⊻ b) * 0x00000100000001b3; end; d)
fnv_text!(d, s) = (fnv!(d, reinterpret(UInt8, [UInt64(sizeof(s))])); fnv!(d, codeunits(s)))
fnv_number!(d, v) = fnv!(d, reinterpret(UInt8, [isnan(v) ? 0x7ff8000000000000 : reinterpret(UInt64, v)]))
function digest(r::JulixBase.FlowRun)
    d = Digest(0xcbf29ce484222325)
    for x in r.records
        fnv_text!(d, x.node); fnv_text!(d, x.port); fnv_number!(d, x.t); fnv!(d, UInt8[x.index])
        x.value isa Float64 ? fnv_number!(d, x.value) : x.value isa String ? fnv_text!(d, x.value) : foreach(v -> fnv_number!(d, v), x.value)
    end
    "$(string(d.h; base = 16, pad = 16)) $(length(r.records))"
end

# The parity proof (J2, JulixBase.jl#13): every fixture of simplicial's six-platform proof (W5, simplicial#257), its
# module run through simulate as Simplicial's station host runs it there, on each solver, bit for bit identity.txt's
# digests, which paperboat-station gives on every platform. With JULIXBASE_DIGESTS, the digests are written there for
# simplicial's parity_compare.py to set against every other platform's (JULIXBASE_PLATFORM names this one).
@testset "the parity fixtures, bit for bit (simplicial's engine/bench/identity.txt)" begin
    want = Dict(join(split(l)[1:2], " ") => join(split(l)[3:4], " ")
                for l in eachline(joinpath(STATIONS_DIR, "identity.txt")) if !startswith(l, "#"))
    platform = get(ENV, "JULIXBASE_PLATFORM", lowercase("$(Sys.KERNEL)-$(Sys.ARCH)"))
    lines = ["# $platform: parity fixtures in JulixBase (3 s of each): fixture solver fnv1a64 records"]
    runs = [split(l) for l in eachline(joinpath(STATIONS_DIR, "fixtures.txt")) if !isempty(l)]
    @test length(runs) >= 17  # every fixture and solver W5 runs (simplicial's parity_run.py --fixtures)
    for (fixture, name, flow, solver) in runs
        st = JulixBase.load_station(station_path(name))  # the module as the flow takes it: its objects, the flow's props
        r = simulate(st, joinpath(STATIONS_DIR, flow); solver = String(solver), duration = 3)
        @test r.guaranteed
        got = digest(r)
        push!(lines, "$fixture $solver $got")
        got == want["$fixture $solver"] || @info "$fixture $solver: $got, identity.txt $(want["$fixture $solver"])"
        @test got == want["$fixture $solver"]
    end
    out = get(ENV, "JULIXBASE_DIGESTS", "")
    isempty(out) || write(out, join(lines, "\n") * "\n")
end

@testset "a flow run's results" begin
    st = Station(station_path("MotorMSDLumped"))
    r = simulate(st, joinpath(STATIONS_DIR, "pid-position.psf"); solver = :rk4, duration = 0.5)
    @test keys(r) == ["graph-u", "graph-x", "scope-x.a", "scope-x.b"]
    @test r["graph-x"].value isa Vector{Float64}  # a monitor with one input: by its own name
    @test_throws KeyError r["scope-x"]          # two inputs: name one
    x = r["scope-x.a"]
    @test Tables.istable(x)
    cols = Tables.columntable(x)
    @test cols.t[1] == 0.0 && length(cols.t) == length(cols.value) == 501
    @test occursin("samples", sprint(show, r))
    # the flow's text works as its path does, and props over the station's change the results
    text = read(joinpath(STATIONS_DIR, "pid-position.psf"), String)
    @test simulate(st, text; solver = :rk4, duration = 0.5)["scope-x.a"].value == x.value
    # (the reference steps at 1 s)
    light = simulate(st, text; solver = :rk4, duration = 2)
    heavy = simulate(st, text; solver = :rk4, duration = 2, p = (m = 2 * st.p[findfirst(==("m"), st.parameters)],))
    @test heavy["graph-x"].value[end] != light["graph-x"].value[end]
    @test_throws ArgumentError simulate(st, text; solver = :magic)
    @test_throws "there is no flow file at" simulate(st, "missing.psf")
end

@testset "set_variable! on a station's formula variable" begin
    # the Tank with two variables, ki = 3 and kp = 2ki, as a station may hold them
    pst = JulixBase.read_pst(station_path("Tank"))
    Z = JulixBase.ZipArchives
    zip = Z.ZipReader(pst.bytes)
    descriptor = pst.descriptor * "\n[[variables]]\nname = \"ki\"\nvalue = 3\n\n[[variables]]\nname = \"kp\"\nexpr = \"2*ki\"\n"
    meta = copy(pst.meta)
    listed = only(f for f in meta[:files] if f[:path] == "descriptor.toml")
    listed[:sha256] = bytes2hex(JulixBase.SHA.sha256(descriptor))
    haskey(listed, :size) && (listed[:size] = sizeof(descriptor))
    dir = mktempdir()
    path = joinpath(dir, "formula.pst")
    Z.ZipWriter(path) do w
        for name in Z.zip_names(zip)
            data = name == "PACKAGE.json" ? Vector{UInt8}(codeunits(JSON3.write(meta))) :
                   name == "descriptor.toml" ? Vector{UInt8}(codeunits(descriptor)) : Z.zip_readentry(zip, name)
            Z.zip_writefile(w, name, data)
        end
    end
    flow = joinpath(dir, "f.psf")
    write(flow, """{"paperboat":1,"station":{"name":"tank"},"flow":{"nodes":[],"edges":[]},"run":{"duration":0.05,"dt":0.01}}""")
    set_variable!(flow, "kp", 5; station = true)
    run = simulate(Station(path), flow)
    @test only(v for v in run.variables if v["name"] == "kp")["value"] == 5
end

@testset "a system run" begin
    tank = Station(station_path("Tank"); p = (x0 = 0.2, tau = 1, d = 0.5))
    r = simulate(tank; u = 0.7, duration = 1, dt = 0.01)
    @test r.guaranteed
    @test length(r.t) == 101 && r.t[1] == 0.0
    @test Tables.istable(r)
    @test collect(Tables.columnnames(Tables.columns(r))) == Symbol.(["t"; tank.outputs])
    # y is g at each step, the level holding toward 0.7
    @test r["y"] isa Series && r["y"].value ≈ r.y[:, 2]
    @test r.y[1, 1] == 0.2 && 0.2 < r.y[end, 1] < 0.7
    # the same as a table of one row, as a vector, and as the flow of a Number into the tank (simplicial's module test)
    @test simulate(tank; u = [0.7], duration = 1, dt = 0.01).y == r.y
    @test simulate(tank; u = (t = [0.0, 5.0], u = [0.7, 0.7]), duration = 1, dt = 0.01).y == r.y
    # a table read linearly: u ramps
    ramp = simulate(tank; u = (t = [0.0, 1.0], u = [0.0, 1.0]), duration = 1, dt = 0.01)
    @test ramp.y[:, 3] ≈ ramp.t
    # a callback: Julia's u(t), not guaranteed, and the show says so
    fed = simulate(tank; u = t -> 2t, duration = 1, dt = 0.01)
    @test !fed.guaranteed
    @test occursin("not guaranteed", sprint(show, fed))
    @test all(fed.y[i, 3] == 2 * fed.t[i] for i in eachindex(fed.t))
    @test_throws ErrorException simulate(tank; u = t -> error("no"), duration = 1, dt = 0.01)
    @test_throws DimensionMismatch simulate(tank; u = [1.0, 2.0])
    @test_throws ArgumentError simulate(tank; u = "a")
    # a run needs an end, asked for in the call or by the flow's own run settings
    for d in (0, -1, Inf, NaN)
        @test_throws "a run needs an end" simulate(tank; u = 0.7, duration = d)
    end
    endless = """{"paperboat":1,"station":{"name":"tank"},"flow":{"nodes":[],"edges":[]},"run":{"duration":0,"dt":0.01}}"""
    @test_throws "a run needs an end" simulate(tank, endless)
    # a run the module refuses says why, the system's own as a flow's
    @test_throws "clock steps" simulate(tank; u = 0.7, duration = 300000, dt = 0.01)
    # one that fills the station's memory says so, and what needs less of it. A copy of its own: here its store gets
    # 4 MiB more than it holds, in place of the 1 GiB. The level keeps rising, so the tank is drawn anew at every step,
    # which the module keeps until the run ends
    full = Station(cp(station_path("Tank"), joinpath(mktempdir(), "tank.pst")))
    inst = full.station.instance
    JulixBase.limit_memory!(inst.store, length(JulixBase.memory(inst)) + 4 << 20)
    said = "StationError: pb_run_step: failed: out of memory: the run needs more than the 1 GiB a station gets; " *
           "use a larger dt or a shorter duration"
    rising = (t = [0.0, 1e4], u = [0.0, 1e3])
    @test_throws said simulate(full; u = rising, duration = 1e4, dt = 0.01)
    # a name in p that the station's type doesn't have is named, with the nearest one it has
    @test_throws "has no prop \"taau\" (did you mean tau?)" Station(station_path("Tank"); p = (taau = 2,))
    @test_throws "has no prop \"nope\"; it has" simulate(tank; p = (nope = 1,), duration = 0.1)
    # p: props over the system's own
    @test simulate(tank; u = 0.7, p = (x0 = 0.5,), duration = 1, dt = 0.01).y[1, 1] == 0.5
end

end
