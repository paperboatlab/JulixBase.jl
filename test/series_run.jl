# What a flow's From series blocks are given (stage 12): the rows the module takes, from a session series or a file
using JulixBase: series_rows, played_series, container_bytes, StationError
using SHA: SHA

@testset "From series: the rows a module takes" begin
    values, columns, interpolation = series_rows(Series([0.0, 1.0], [1.5, 2.5]))
    @test values == [1.5, 2.5] && columns == 1 && interpolation == JulixBase.PB_TABLE_LINEAR
    values, columns, interpolation = series_rows(Series([0.0, 1.0], [1.0 2.0; 3.0 4.0]; interpolation = :hold))
    @test values == [1.0, 2.0, 3.0, 4.0] && columns == 2 && interpolation == JulixBase.PB_TABLE_HOLD
    matrices = Array{Float64}(undef, 2, 2, 3)  # two 2×3 samples
    for t in 1:2, i in 1:2, j in 1:3
        matrices[t, i, j] = 100t + 10i + j
    end
    values, columns, _ = series_rows(Series([0.0, 1.0], matrices))
    @test columns == 6 && values == [111, 112, 113, 121, 122, 123, 211, 212, 213, 221, 222, 223]
    @test series_rows(Series([0.0], [true]))[1] == [1.0]
    @test_throws ArgumentError series_rows(Series([0.0, 1.0], [1.0, missing]))
    @test_throws ArgumentError series_rows(Series([0.0], [1.0]; interpolation = :none))
end

@testset "From series: a session series or the block's file" begin
    mktempdir() do dir
        saved = Series([0.0, 0.5, 1.0], [0.0, 0.1, 1 / 3]; name = "u")
        save_results(joinpath(dir, "earlier.pbr"), saved)
        block(id; kw...) = Dict{String, Any}("id" => id, "type" => "from_series",
                                             "params" => Dict{String, Any}(string(k) => v for (k, v) in kw))
        graph = Dict{String, Any}("nodes" => Any[block("a"; file = "earlier.pbr", signal = "u"), block("b")])
        session = Series([0.0], [2.0])

        played = played_series(graph, Dict("b" => session), dir)
        @test [p.node for p in played] == ["a", "b"]
        bytes = read(joinpath(dir, "earlier.pbr"))
        @test played[1].bytes == length(bytes) && played[1].sha256 == "sha256:" * bytes2hex(SHA.sha256(bytes))
        @test played[1].times == saved.t && reinterpret(UInt64, played[1].values) == reinterpret(UInt64, saved.value)
        @test played[2].values == [2.0] && played[2].series !== nothing && isempty(played[2].file)
        @test played_series(graph, nothing, dir)[1].node == "a"  # b has no file and says so itself when it runs

        # a table's rows where only its other signals were sampled are not the signal's
        save_results(joinpath(dir, "rates.pbr"),
                     Dict("main" => (t = [0.0, 0.5, 1.0], fast = [1.0, 2.0, 3.0], slow = [4.0, missing, 5.0])))
        rates = Dict{String, Any}("nodes" => Any[block("s"; file = "rates.pbr", signal = "slow")])
        slow = only(played_series(rates, nothing, dir))
        @test slow.times == [0.0, 1.0] && slow.values == [4.0, 5.0]

        message(f) = try
            f(); ""
        catch e
            e isa StationError ? e.msg : rethrow()
        end
        graph["nodes"][1]["params"]["signal"] = "w"
        @test message(() -> played_series(graph, nothing, dir)) == "From series a: signal 'w' of earlier.pbr has no such signal"
        graph["nodes"][1]["params"]["file"] = "gone.pbr"
        @test message(() -> played_series(graph, nothing, dir)) == "From series a: the file gone.pbr is not there"
        # only a regular file or a results folder is read: a device would never end
        mkdir(joinpath(dir, "no.pbr"))
        for file in (Sys.isunix() ? ["no.pbr", "/dev/zero"] : ["no.pbr"])
            graph["nodes"][1]["params"]["file"] = file
            @test message(() -> played_series(graph, nothing, dir)) ==
                  "From series a: the file $(basename(file)) is not a results file"
        end
        graph["nodes"][1]["params"]["file"] = "gone.pbr"
        graph["nodes"][1]["commented"] = true
        @test isempty(played_series(graph, nothing, dir))
        @test_throws ArgumentError played_series(graph, Dict("c" => session), dir)
        @test message(() -> played_series(graph, Dict("b" => [1.0]), dir)) == "From series b: data[\"b\"] is a Vector{Float64}, not a Series"
    end
end

# The whole way, on a station CI builds (stations.jl; a module of station ABI 3): pb_run_data on every platform
HAVE_STATIONS && @testset "From series: a run plays the block's file and a session series alike" begin
    mktempdir() do dir
        u = Series([0.0, 0.3, 0.3, 1.0], [0.0, 1.0, -1.0, 1 / 3]; name = "u", interpolation = :hold)
        save_results(joinpath(dir, "in.pbr"), u)
        flow = joinpath(dir, "p.psf")
        write(flow, """
            {"paperboat":1,"station":{"name":"tank"},"flow":{
              "nodes":[{"id":"src","type":"from_series","params":{"file":"in.pbr","signal":"u"}},
                       {"id":"integ","type":"integrator","params":{}},
                       {"id":"shown","type":"display","params":{}}],
              "edges":[{"from":["src","y"],"to":["integ","u"]},{"from":["integ","y"],"to":["shown","in"]}]},
             "run":{"duration":1.5,"dt":0.01,"solver":"rk45"}}
            """)
        st = Station(station_path("Tank"))
        read_back, given = simulate(st, flow), simulate(st, flow; data = Dict("src" => u))
        rows(r) = [(x.node, x.port, x.t, x.value) for x in r.records]
        @test any(x -> x.value isa Float64 && !iszero(x.value), read_back.records)
        @test isequal(rows(read_back), rows(given))
        @test only(read_back.inputs).sha256 == "sha256:" * bytes2hex(SHA.sha256(read(joinpath(dir, "in.pbr"))))
    end
end

# What a flow's To series blocks record (stage 14): the run's series of their names, and their files
using JulixBase: Record, Recording, recording, name_recordings!, recorded_series, flow_layout, save_series_files, OrderedDict
using Dates: DateTime

@testset "To series: the recordings of a run" begin
    heard = recording(Dict{String, Any}("node" => "n2", "name" => "w", "unit" => "rad/s", "interpolation" => "hold",
                                        "file" => "runs/w.pbr"))
    @test (heard.name, heard.unit, heard.interpolation, heard.shape, heard.labels) == ("w", "rad/s", :hold, Int[], nothing)
    matrix = recording(Dict{String, Any}("node" => "n3", "name" => "R", "interpolation" => "linear", "shape" => Any[2, 2]))

    records = [Record("scope", "u", 0.0, false, 1.0), Record("n2", "u", 0.0, false, 2.0),
               Record("scope", "u", 0.1, false, 3.0), Record("n2", "u", 0.2, false, 4.0),
               Record("scope", "u", 0.2, false, 5.0), Record("n3", "", 0.0, false, [1.0, 2.0, 3.0, 4.0])]
    series = Dict("scope.u" => [1, 3, 5], "n2.u" => [2, 4], "n3" => [6])
    recordings = OrderedDict("w" => heard, "R" => matrix, "none" => Recording("n4", "none", nothing, :linear, Int[], nothing, ""))
    name_recordings!(series, records, recordings)
    @test sort(collect(keys(series))) == ["R", "scope.u", "w"] && !haskey(recordings, "none")
    w = recorded_series(recordings["w"], records, series["w"])
    @test w.t == [0.0, 0.2] && w.value == [2.0, 4.0] && w.unit == "rad/s" && w.interpolation === :hold
    @test recorded_series(recordings["R"], records, series["R"]).value[1, :, :] == [1.0 2.0; 3.0 4.0]

    # sampled together at first: one table, in their names' order; a time a series skips is a row it is missing from
    names = ["scope.u", "w", "scope.u", "w", "scope.u", "R"]
    tables = flow_layout(records, names)
    @test [t.names for t in tables] == [["scope.u", "w"], ["R"]]
    @test [first(row) for row in tables[1].rows] == [0.0, 0.1, 0.2]
    @test !haskey(last(tables[1].rows[2]), "w") && haskey(last(tables[1].rows[3]), "w")

    mktempdir() do dir
        mkpath(joinpath(dir, ".paperboat")); write(joinpath(dir, ".paperboat", "hub.toml"), "")
        flows = mkpath(joinpath(dir, "flows"))
        @test isempty(save_series_files(recordings, records, series, flows, DateTime(2026, 1, 1)))
        written = load_results(joinpath(flows, "runs", "w.pbr"))
        @test written["w"].t == [0.0, 0.2] && written["w"].value == [2.0, 4.0] && written["w"].unit == "rad/s"
        refused(file, folder) = save_series_files(OrderedDict("w" => Recording("n2", "w", nothing, :linear, Int[], nothing, file)),
                                                  records, series, folder, DateTime(2026, 1, 1))
        @test refused("w.csv", flows) == ["n2: w.csv was not written: its name must end in .pbr"]
        @test refused("../../w.pbr", flows) == ["n2: ../../w.pbr was not written: it is outside the hub"]
        @test refused("w.pbr", nothing) == ["n2: w.pbr was not written: the flow is not saved, so it has no folder"]
        if !Sys.iswindows()
            mktempdir() do out
                symlink(out, joinpath(flows, "out"))
                @test refused("out/w.pbr", flows) == ["n2: out/w.pbr was not written: it is outside the hub"]
                @test isempty(readdir(out))
            end
        end
    end
end

# The whole way for To series, on a station CI builds: the module records, the host names the series and writes the file
HAVE_STATIONS && @testset "To series: a run's recording by its name, and its file" begin
    mktempdir() do dir
        flow = joinpath(dir, "p.psf")
        write(flow, """
            {"paperboat":1,"station":{"name":"tank"},"flow":{
              "nodes":[{"id":"one","type":"constant","params":{"value":1}},
                       {"id":"integ","type":"integrator","params":{}},
                       {"id":"rec","type":"to_series","params":{"name":"level","unit":"m","file":"out/level.pbr"}}],
              "edges":[{"from":["one","y"],"to":["integ","u"]},{"from":["integ","y"],"to":["rec","u"]}]},
             "run":{"duration":1.0,"dt":0.01,"solver":"rk4"}}
            """)
        r = simulate(Station(station_path("Tank")), flow)
        @test collect(keys(recorded(r))) == ["level"]
        @test r.level.unit == "m" && length(r.level.t) == 101 && r.level.value[end] ≈ 1.0
        written = load_results(joinpath(dir, "out", "level.pbr"))["level"]
        bits(x) = reinterpret.(UInt64, x)
        @test bits(written.t) == bits(r.level.t) && bits(written.value) == bits(r.level.value)
    end
end
