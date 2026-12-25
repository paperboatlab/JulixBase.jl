# save_results of a station's run (SystemRun, FlowRun): the run read back bit for bit, with what made it. Needs the
# stations (test/stations.jl).

if HAVE_STATIONS

same_values(a, b) = length(a) == length(b) && all(same_bits(Float64(x), Float64(y)) for (x, y) in zip(a, b))

@testset "save_results of a system run" begin
    tank = Station(station_path("Tank"); p = (x0 = 0.2, tau = 1, d = 0.5))
    run = simulate(tank; u = 0.7, duration = 1, dt = 0.01, solver = :rk4)
    mktempdir() do dir
        path = joinpath(dir, "runs", "tank.pbr")
        mkpath(dirname(path))
        @test save_results(path, run; title = "Tank step", sources = [(path = "step.jl", text = "simulate(tank)\n", role = "script")]) == path
        r = load_results(path)
        @test all(==(:ok), values(r.hashes)) && isempty(r.unknown)
        @test r.title == "Tank step" && r.manifest["results"]["guaranteed"] === true
        @test r.manifest["results"]["model"] == tank.type
        @test keys(r) == tank.outputs
        for (j, name) in enumerate(tank.outputs)
            @test same_values(r[name].t, run.t) && same_values(r[name].value, run.y[:, j])
            @test r[name].unit == get(tank.units, name, nothing)
        end
        @test r.run["status"] == "finished" && r.run["stop"] == last(run.t) && r.solver["name"] == "rk4" && r.solver["dt"] == 0.01
        @test r.origin["app"] == "script" && r.origin["engine_version"] == "julia $VERSION"
        module_ = r.components[1]
        @test module_["kind"] == "module" && module_["sha256"] == "sha256:" * tank.station.module_sha256
        @test any(c -> c["name"] == "wasmtime", r.components) && any(c -> c["name"] == "JSON3", r.components)
        @test JulixBase.primary_source(r)["path"] == "step.jl"
        station = only(s for s in r.sources if s["path"] == JulixBase.source_path(station_path("Tank"), path))
        @test station["sha256"] == "sha256:" * tank.station.module_sha256 && !haskey(station, "copied")
        copies = [s for s in r.sources if get(s, "role", "") == "station" && haskey(s, "copied")]
        @test !isempty(copies) && all(s -> startswith(s["copied"], "sources/") && !occursin("..", s["copied"]), copies)
        # the station's text files are saved whole
        d = only(s for s in copies if endswith(s["path"], "/descriptor.toml"))
        @test d["bytes"] == sizeof(tank.station.descriptor) > 0
        @test [p.kind for p in r.parameters] == [fill("prop", length(tank.parameters)); fill("initial", length(tank.states))]
        @test same_values([parse(Float64, p.value) for p in r.parameters if p.kind == "initial"], tank.x0)
        if Sys.which("unzip") !== nothing
            @test success(`unzip -tq $path`)
        end
        # a Julia callback fed it: saved as not guaranteed
        fed = simulate(tank; u = t -> 2t, duration = 0.1, dt = 0.01)
        save_results(joinpath(dir, "fed.pbr"), fed)
        @test load_results(joinpath(dir, "fed.pbr")).manifest["results"]["guaranteed"] === false
        # no solver asked for: the station's own is named
        @test load_results(joinpath(dir, "fed.pbr")).solver["name"] == "rk4"
    end
end

@testset "save_results of a flow run" begin
    st = Station(station_path("MotorMSDLumped"))
    flow = joinpath(STATIONS_DIR, "pid-position.psf")
    run = simulate(st, flow; solver = :rk4, duration = 0.5)
    mktempdir() do dir
        @test JulixBase.source_path(joinpath(dir, "a", "f.psf"), joinpath(dir, "r.pbr")) == "a/f.psf"
        path = joinpath(dir, "pid.pbr")
        save_results(path, run; form = :folder)
        r = load_results(path)
        @test all(==(:ok), values(r.hashes)) && isempty(r.unknown) && r.manifest["results"]["guaranteed"] === true
        @test sort(keys(r)) == keys(run)
        for name in keys(run)
            @test same_values(r[name].t, run[name].t) && same_values(r[name].value, run[name].value)
        end
        primary = JulixBase.primary_source(r)
        @test primary["role"] == "flow" && primary["sha256"] == "sha256:" * bytes2hex(JulixBase.SHA.sha256(read(flow)))
        @test read(joinpath(path, split(primary["copied"], '/')...)) == read(flow)
        @test any(p -> p.kind == "prop", r.parameters)
    end
    # Stage 10 of the results format (simplicial#465) makes Simplicial's engine save a run as a .pbr. Then a guaranteed
    # bench flow's .pbr saved by Simplicial is kept here as a fixture, and the same run by simulate must give its
    # tables' hashes (JulixBase.jl#22's cross-check). Until stage 10 there is no such file.
    @test_skip "a bench run saved by Simplicial (stage 10) has these tables' hashes"
end

end
