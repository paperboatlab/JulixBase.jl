using Dates: Date, DateTime, Day, Millisecond
using DataFrames: DataFrame
using TimeSeries: TimeSeries, TimeArray

@testset "TimeArray conversion" begin
    origin = DateTime(2026, 1, 2, 3, 4, 5)
    timestamps = origin .+ Millisecond.([0, 7, 7, 250])
    samples = Union{Int64, Missing}[1 missing; 2 3; 4 5; 6 7]
    ta = TimeArray(timestamps, samples, [:a, :b])
    s = Series(ta)
    @test s.start == origin
    @test s.t == [0.0, 0.007, 0.007, 0.25]
    @test s.labels == ["a", "b"]
    @test isequal(s.value, samples)
    @test isequal(s, Series(TimeArray(s)))
    restored = TimeArray(s)
    @test TimeSeries.timestamp(restored) == timestamps
    @test TimeSeries.colnames(restored) == [:a, :b]
    @test isequal(TimeSeries.values(restored), samples)

    date = Date(origin)
    daily = Series(TimeArray([date, date + Day(1)], [true, false], [:on]))
    @test daily.start == DateTime(date)
    @test daily.t == [0.0, 86400.0]
    @test daily.value == [true, false]

    v = [1.0, NaN, -0.0, 4.0]
    for dims in ((4,), (4, 1), (4, 1, 1), (1, 4), (1, 2, 2))
        value = reshape(v, dims)
        t = [i / 1000 for i in 0:dims[1]-1]
        labels = ["channel $i" for i in 1:prod(dims[2:end])]
        s = Series(t, value; name = "signal", unit = "V", start = origin, interpolation = :hold,
                   events = [Event(0, "Start"; kind = "trigger", value = "1", note = "manual")],
                   labels, dt = 0.001, description = "test signal")
        ta = TimeArray(s)
        @test size(Series(ta)) == dims
        @test isequal(Series(ta), s)
    end
    matrix = Series([0], reshape([1, 2, 3, 4], 1, 2, 2); start = origin, name = "m")
    ta = TimeArray(matrix)
    @test TimeSeries.colnames(ta) == [Symbol("m[1,1]"), Symbol("m[1,2]"), Symbol("m[2,1]"), Symbol("m[2,2]")]
    @test TimeSeries.values(ta) == [1 3 2 4]
    @test isequal(Series(ta), matrix)

    sub_ms = Series([-0.0024, -0.0006, 0.0004, 0.0016], [1, 2, 3, 4];
                    start = origin, events = [Event(0, "origin")])
    ta = TimeArray(sub_ms)
    @test TimeSeries.timestamp(ta) == origin .+ Millisecond.([-2, -1, 0, 2])
    @test Series(ta).start == origin - Millisecond(2)
    @test Series(ta).t == [0, 0.001, 0.002, 0.004]
    @test Series(ta).events == [Event(0.002, "origin")]
    empty_series = Series(Float64[], Array{Bool}(undef, 0, 1, 1); start = origin)
    @test isequal(Series(TimeArray(empty_series)), empty_series)
    @test Series(TimeArray(DateTime[], Int[], [:count])).start === nothing
    @test_throws ArgumentError TimeArray(Series([0], [1]))
    @test_throws ArgumentError TimeArray(Series([Inf], [1]; start = origin))
    @test_throws ArgumentError TimeArray(Series([0], [1 2]; start = origin, labels = ["a", "a"]))
    @test_throws ArgumentError Series(TimeArray(timestamps, samples, [:a, :b], "external metadata"))
end

@testset "DataFrame and Series through Tables" begin
    df = DataFrame(seconds = [0.0, 0.1, 0.1], voltage = [1.0, missing, -0.0])
    s = Series(df; t = :seconds, value = :voltage, labels = ["voltage"])
    restored = DataFrame(s)
    @test names(restored) == ["t", "voltage"]
    @test isequal(restored.t, df.seconds)
    @test isequal(restored.voltage, df.voltage)
    @test isequal(Series(restored; labels = ["voltage"]), s)

    for shape in ((3,), (3, 1), (3, 1, 1), (3, 2), (3, 2, 2))
        value = reshape(1:prod(shape), shape)
        s = Series(df.seconds, value; name = length(shape) == 1 ? "" : "signal")
        restored = Series(DataFrame(s))
        @test size(restored) == shape
        @test isequal(restored.value, value)
        @test isequal(restored, s)
    end

    labeled = Series(df.seconds, [1.0 2.0; 3.0 -0.0; 4.0 5.0]; labels = ["x", "y"])
    restored = Series(DataFrame(labeled))
    @test size(restored.value) == (3, 2)
    @test isequal(restored.value, labeled.value)
    @test restored.labels == labeled.labels
end

function series_scene_axis(fig)
    spec, _ = JulixPlot.scene_spec(fig)
    only(JSON3.read(JSON3.write(spec)).layout.items).block
end

@testset "JulixPlot Series legends" begin
    # a viewer draws only the legends a figure asks for, so `lines(s)` asks where the y axis can't name them
    legend(s) = [String(e.label) for l in series_scene_axis(JulixPlot.lines(s)).legends for e in l.entries]
    @test legend(Series([0, 1], [1 2; 3 4]; name = "pos")) == ["pos[1]", "pos[2]"]
    @test legend(Series([0, 1], [1, 2]; name = "speed", events = [Event(1, "Shift")])) == ["speed", "Shift"]
    @test isempty(legend(Series([0, 1], [1, 2]; name = "speed")))
end

@testset "JulixPlot Series scenes" begin
    s = Series([0, 1, 1, 2], [4, 4, 7, 8]; name = "speed", unit = "m/s", interpolation = :hold,
               events = [Event(1, "Shift"), Event(1.5, "Limit")])
    scene = series_scene_axis(JulixPlot.lines(s))
    @test scene.xlabel == "t [s]"
    @test scene.ylabel == "speed (m/s)"
    stairs, shift, limit = scene.plots
    @test stairs.kind == "stairs"
    @test stairs.x == [0, 1, 1, 1, 1, 2, 2]
    @test stairs.y == [4, 4, 4, 4, 7, 7, 8]
    @test [e.kind for e in (shift, limit)] == ["vlines", "vlines"]
    @test [e.label for e in (shift, limit)] == ["Shift", "Limit"]
    @test [e.values for e in (shift, limit)] == [[1], [1.5]]
    @test shift.min == [0] && shift.max == [0.08]

    f = JulixPlot.Figure()
    ax = JulixPlot.Axis(f[1, 1]; xlabel = "Seconds", ylabel = "Output")
    JulixPlot.lines!(ax, Series([0, 1, 2], [3, missing, 5]); label = "continuous")
    JulixPlot.lines!(ax, Series([0, 1, 2], [true, missing, false]; interpolation = :none); markersize = 11)
    scene = series_scene_axis(f)
    @test scene.xlabel == "Seconds" && scene.ylabel == "Output"
    line, markers = scene.plots
    @test line.kind == "lines" && line.label == "continuous"
    @test isequal(line.y, [3, nothing, 5])
    @test markers.kind == "scatter" && markers.markersize == 11
    @test isequal(markers.y, [1, nothing, 0])

    matrix = Series([0, 1], reshape(1:8, 2, 2, 2); name = "R")
    scene = series_scene_axis(JulixPlot.lines(matrix))
    @test [p.label for p in scene.plots] == ["R[1,1]", "R[1,2]", "R[2,1]", "R[2,2]"]
    @test [p.y for p in scene.plots] == [[1, 2], [5, 6], [3, 4], [7, 8]]
    @test_throws ArgumentError JulixPlot.lines(Series([0, 1], ["on", "off"]))
end
