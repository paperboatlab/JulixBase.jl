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
