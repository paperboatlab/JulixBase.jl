# Series and Event (JulixBase.jl#27): constructors, indexing, eachsample, callable s(t) with before/after,
# timeinfo, isuniform, show, Tables.jl both ways, ResultSeries alias, and Results/SystemRun/FlowRun integration.

using Dates: Date, DateTime

@testset "Series knot bits, signed zeros and repeat boundaries" begin
    payload = reinterpret(Float64, 0x7ff8000000000123)
    for (sample, neighbor) in ((-0.0, 2.0), (-1e308, 1e308), (2.0, NaN), (2.0, Inf), (payload, Inf))
        s = Series([0, 1, 2], [1.0, sample, neighbor])
        for q in (1, 3, -1)
            @test reinterpret(UInt64, s(q; before = :repeat, after = :repeat)) == reinterpret(UInt64, sample)
        end
    end
    for interp in (:linear, :hold, :none), z in (-0.0, 0.0)
        single = Series([-1, z, 1], [1.0, 2.0, 3.0]; interpolation = interp)
        event = Series([-1, z, -z, 1], [1.0, 2.0, 4.0, 8.0]; interpolation = interp)
        start = Series([z, z, 1], [1.0, 2.0, 3.0]; interpolation = interp)
        @test single(-z) === 2.0
        @test event(-z) === 4.0
        @test event(2; after = :repeat) === 4.0
        @test start(-z) === 2.0
        @test start(-1; before = :repeat) === 2.0
        @test start(2; after = :repeat) === 2.0
        if interp !== :none
            @test start(prevfloat(z)) === 1.0
            @test event(prevfloat(z)) === (interp === :hold ? 1.0 : 2.0)
            @test event(nextfloat(z)) === 4.0
        end
    end

    h = 0x1p1023
    for (a, b, q, knot, expected) in ((-h, -h/4, h, -h/2, 2/3), (h, 1.75h, -h, 1.25h, 1/3))
        @test Series([a, b], [0, 1])(q; before = :repeat, after = :repeat) === expected
        held = Series([a, knot, knot, b], [0, 1, 2, 3]; interpolation = :hold)
        @test held(prevfloat(q); before = :repeat, after = :repeat) == 0
        @test held(q; before = :repeat, after = :repeat) == 2
        @test held(nextfloat(q); before = :repeat, after = :repeat) == 2
        @test Series([a, b], [0, 1]; interpolation = :hold)(q; before = :repeat, after = :repeat) == 0
    end
    # q + a is exactly halfway between two times. Subtracting the small
    # right endpoint selects the upper one, which is an event here.
    a, q = -1.75h, nextfloat(h/2)
    knot = nextfloat(-1.25h)
    boundary = Series([a, knot, knot, -1.0], [1, 2, 4, 8]; interpolation = :hold)
    @test boundary(q; after = :repeat) == 4
    wide = Series([-h, h], [0, 1])
    @test wide(0) === 0.5
    @test wide(1.5h; after = :repeat) === 0.25
    @test wide(-1.5h; before = :repeat) === 0.75
    @test Series([-h, -h/2], [0, 1])(h; after = :repeat) === 0.0
    @test Series([h, 1.5h], [0, 1])(-h; before = :repeat) === 0.0
end

@testset "Finite linear interpolation and extrapolation across overflowing intermediates" begin
    h = 0x1p1023
    tiny = nextfloat(0.0)
    @test Series([-h, -h/4], [0, 4])(h; after = :repeat) === 8/3
    @test Series([h, 1.75h], [0, 8])(-h; before = :repeat) === 8/3
    wide = Series([-h, h], [0, 1])
    @test wide(1.5h; after = :extrapolate) === 1.25
    @test wide(-1.5h; before = :extrapolate) === -0.25
    @test Series([-h, -h/2], [0, 1])(1.5h; after = :extrapolate) === 5.0
    @test Series([h/2, h], [0, 1])(-1.5h; before = :extrapolate) === -4.0
    ramp = Series([0, 1], [-h, h])
    @test ramp(0.5) === 0.0
    @test ramp(nextfloat(0.5)) === 0x1p971
    @test ramp(1.25; after = :extrapolate) === 1.5h
    @test ramp(-0.25; before = :extrapolate) === -1.5h
    @test ramp(2; after = :extrapolate) === Inf
    @test Series([-h, h], [-h, h])(tiny) === tiny
    @test Series([-h, h], [-tiny, 0.0])(0) === -0.0
    @test Series([0, 2], [-h, -h/2])(6; after = :extrapolate) === h/2
    @test Series([-h, h], [0.0 1.0; 1.0 3.0])(1.5h; after = :extrapolate) == [1.25, 3.5]
    matrix = Series([-h, h], reshape([0., 1., -h, h], 2, 1, 2))
    @test matrix(-1.5h; before = :extrapolate) == [-0.25 -1.5h]
    @test Series([-h, h], [0., missing])(0) === missing
    @test Series([-h, h], [0., Inf])(0) === Inf
    @test isnan(Series([0, 1], [1., NaN])(0.5))
    @test Series([-h, -h/2, -h/2, -h/4], [0., 4., -0., Inf])(h; after = :repeat) === -0.0
end

@testset "Only a repeat that wraps needs finite endpoints" begin
    for interp in (:linear, :hold, :none)
        left = Series([-Inf, 1.0], [2., 4.]; interpolation = interp)
        right = Series([0.0, Inf], [2., 4.]; interpolation = interp)
        @test_throws ArgumentError left(3; after = :repeat)
        @test_throws ArgumentError right(-1; before = :repeat)
        @test left(1; after = :repeat) === 4.0
        @test right(0; before = :repeat) === 2.0
        @test right(Inf; after = :repeat) === 4.0
        @test left(-Inf; before = :repeat) === 2.0
        @test Series([Inf], [2.]; interpolation = interp)(0; before = :repeat) === (interp === :none ? missing : 2.)
    end
end

@testset "Event" begin
    e1 = Event(1.0, "step")
    @test e1.t === 1.0 && e1.name == "step"
    @test e1.kind === nothing && e1.value === nothing && e1.note === nothing
    @test sprint(show, e1) == "Event(1.0, \"step\")"

    e2 = Event(2, "clutch"; kind = "mode", value = "locked", note = "was slipping")
    @test e2.t === 2.0 && e2.kind == "mode" && e2.value == "locked" && e2.note == "was slipping"
    @test sprint(show, e2) == "Event(2.0, \"clutch\"; kind = \"mode\", value = \"locked\", note = \"was slipping\")"

    e3 = Event(1.0, "step"; kind = missing, value = nothing, note = missing)
    @test e1 == e3 && isequal(e1, e3) && hash(e1) == hash(e3)

    e_neg0 = Event(-0.0, "z")
    e_pos0 = Event(0.0, "z")
    @test e_neg0 == e_pos0

    @test_throws ArgumentError Event(NaN, "bad")
end

@testset "Series constructors and validation" begin
    @test ResultSeries === Series

    # Scalar Float64 with full metadata
    t = [0.0, 0.5, 1.0, 1.5]
    v = [0.0, 1.0, 2.0, 3.0]
    ev = [Event(0.5, "half"; kind = "mark")]
    dt0 = DateTime(2026, 12, 14, 9, 0, 0)
    s = Series(t, v; name = "u", unit = "V", interpolation = :hold, events = ev,
               start = dt0, dt = 0.5, description = "command")
    @test s isa Series && s isa ResultSeries
    @test s.t == t && s.value == v && s.name == "u" && s.unit == "V"
    @test s.interpolation === :hold && s.events == ev && s.start == dt0
    @test s.labels === nothing && s.dt === 0.5 && s.description == "command"
    # Mutating original events vector does not mutate s.events
    push!(ev, Event(1.0, "extra"))
    @test length(s.events) == 1

    # Date converts to DateTime
    s_date = Series([0.0, 1.0], [1.0, 2.0]; start = Date(2026, 12, 14))
    @test s_date.start === DateTime(2026, 12, 14, 0, 0, 0)

    # Element types: Float64, Int64, Bool, String, missing, promotion from narrower types
    @test Series(0:2, Int32[1, 2, 3]).value isa Vector{Int64}
    @test Series([0, 1], Float32[1.5, 2.5]).value isa Vector{Float64}
    @test Series([0, 1], [true, false]).value isa Vector{Bool}
    @test Series([0, 1], BitVector([true, false])).value isa Vector{Bool}
    @test Series([0, 1], ["a", "b"]).value isa Vector{String}
    @test Series([0, 1], [1.0, missing]).value isa Vector{Union{Missing, Float64}}
    @test Series([0, 1], [1, missing]).value isa Vector{Union{Missing, Int64}}
    @test Series([0, 1], [true, missing]).value isa Vector{Union{Missing, Bool}}
    @test Series([0, 1], ["a", missing]).value isa Vector{Union{Missing, String}}
    @test Series([0, 1], Any[1, missing,][1:2]).value isa Vector{Union{Missing, Int64}}
    @test Series([0, 1], Any[1.0, 2]).value isa Vector{Float64}
    @test Series([0, 1], [missing, missing]).value isa Vector{Missing}

    # Shapes: Vector, Matrix (N×m), 3D Array (N×r×c)
    s_vec = Series([0.0, 1.0], [1.0 2.0 3.0; 4.0 5.0 6.0]; name = "pos", labels = ["x", "v", "a"])
    @test size(s_vec) == (2, 3) && size(s_vec, 1) == 2 && size(s_vec, 2) == 3 && length(s_vec) == 2
    @test s_vec.labels == ["x", "v", "a"]

    arr3 = reshape(collect(1.0:12.0), 3, 2, 2)
    s_mat = Series([0.0, 0.5, 1.0], arr3; name = "R")
    @test size(s_mat) == (3, 2, 2) && length(s_mat) == 3

    # Empty series
    s_empty = Series(Float64[], Float64[]; name = "empty", unit = "m")
    @test isempty(s_empty) && length(s_empty) == 0 && size(s_empty) == (0,)

    # Equal adjacent times allowed (event pair)
    s_ev = Series([0.0, 0.5, 0.5, 1.0], [0.0, 1.0, 5.0, 6.0])
    @test length(s_ev) == 4

    # Uniform dt constructor
    su = Series([10.0, 20.0, 30.0, 40.0]; dt = 0.25, t0 = 1.0, name = "u", unit = "V", interpolation = :hold)
    @test su.t == [1.0, 1.25, 1.5, 1.75]
    @test su.dt === 0.25 && isuniform(su) && su.name == "u" && su.unit == "V" && su.interpolation === :hold
    su0 = Series([1.0 2.0; 3.0 4.0]; dt = 0.1)
    @test su0.t == [0.0, 0.1] && size(su0) == (2, 2) && su0.dt === 0.1
    @test_throws ArgumentError Series([1.0, 2.0])
    @test_throws ArgumentError Series([1.0, 2.0]; dt = 0.0)
    @test_throws ArgumentError Series([1.0, 2.0]; dt = -0.1)
    @test_throws ArgumentError Series([1.0, 2.0]; dt = Inf)
    @test_throws ArgumentError Series([1.0, 2.0]; dt = 0.1, t0 = NaN)

    # Validation errors
    @test_throws ArgumentError Series([0.0, 1.0, 0.5], [1.0, 2.0, 3.0])
    @test_throws ArgumentError Series([0.0, NaN], [1.0, 2.0])
    @test_throws ArgumentError Series([0.0, missing], [1.0, 2.0])
    @test_throws DimensionMismatch Series([0.0, 1.0], [1.0, 2.0, 3.0])
    @test_throws ArgumentError Series([0.0, 1.0], [1.0, 2.0]; interpolation = :cubic)
    @test_throws DimensionMismatch Series([0.0, 1.0], [1.0 2.0; 3.0 4.0]; labels = ["only_one"])
    @test_throws ArgumentError Series([0.0, 1.0], [1.0, 2.0]; dt = -1.0)
    @test_throws ArgumentError Series([0.0, 1.0], zeros(2, 2, 2, 2))
    @test_throws ArgumentError Series([0.0, 1.0], [1.0 + 2.0im, 3.0 + 4.0im])

    # Equality and hashing
    a = Series([0.0, 1.0], [1.0, missing]; name = "x")
    b = Series([0.0, 1.0], [1.0, missing]; name = "x")
    @test isequal(a, b) && hash(a) == hash(b)
    @test ismissing(a == b)
    @test Series([0.0, 1.0], [1.0, 2.0]) == Series([0.0, 1.0], [1.0, 2.0])
    @test Series([0.0, 1.0], [1.0, 2.0]; name = "a") != Series([0.0, 1.0], [1.0, 2.0]; name = "b")
end

@testset "Series indexing and eachsample" begin
    t = collect(0.0:0.5:2.5)
    v = [10.0, 20.0, 30.0, 40.0, 50.0, 60.0]
    evs = [Event(0.0, "start"), Event(1.0, "mid"), Event(2.5, "end")]
    s = Series(t, v; name = "y", unit = "m", interpolation = :hold, events = evs, dt = 0.5, description = "desc")

    # Single index returns a 1-sample Series
    s1 = s[3]
    @test s1 isa Series && length(s1) == 1 && s1.t == [1.0] && s1.value == [30.0]
    @test s1.name == "y" && s1.unit == "m" && s1.interpolation === :hold && s1.dt === 0.5
    @test s1.events == [Event(1.0, "mid")]
    @test s[begin].t == [0.0] && s[end].t == [2.5]
    @test_throws BoundsError s[0]
    @test_throws BoundsError s[7]

    # Range indexing
    sr = s[2:4]
    @test sr isa Series && sr.t == [0.5, 1.0, 1.5] && sr.value == [20.0, 30.0, 40.0]
    @test sr.dt === 0.5 && sr.events == [Event(1.0, "mid")]

    # Step range scales dt
    ss = s[1:2:5]
    @test ss.t == [0.0, 1.0, 2.0] && ss.value == [10.0, 30.0, 50.0] && ss.dt === 1.0

    # Boolean mask drops dt
    sm = s[s.t .>= 1.5]
    @test sm.t == [1.5, 2.0, 2.5] && sm.value == [40.0, 50.0, 60.0] && sm.dt === nothing
    @test sm.events == [Event(2.5, "end")]

    # Integer index vector (non-decreasing allowed, decreasing rejected)
    @test s[[1, 3, 6]].value == [10.0, 30.0, 60.0]
    @test_throws ArgumentError s[[3, 1]]

    # Colon returns an independent copy
    sc = s[:]
    @test sc == s && sc.t !== s.t && sc.value !== s.value

    # Vector and Matrix series preserve shape under indexing
    sv = Series([0.0, 1.0, 2.0], [1.0 2.0; 3.0 4.0; 5.0 6.0]; name = "v")
    @test size(sv[2]) == (1, 2) && sv[2].value == [3.0 4.0]
    @test size(sv[1:2]) == (2, 2) && sv[1:2].value == [1.0 2.0; 3.0 4.0]

    arr = reshape(collect(1.0:12.0), 3, 2, 2)
    s3 = Series([0.0, 1.0, 2.0], arr; name = "M")
    @test size(s3[2]) == (1, 2, 2) && s3[2].value[1, :, :] == arr[2, :, :]
    @test size(s3[2:3]) == (2, 2, 2)

    # eachsample
    pairs_scalar = collect(eachsample(s))
    @test length(eachsample(s)) == 6
    @test eltype(eachsample(s)) == Tuple{Float64, Float64}
    @test pairs_scalar == collect(zip(t, v))

    pairs_vec = collect(eachsample(sv))
    @test eltype(eachsample(sv)) == Tuple{Float64, Vector{Float64}}
    @test pairs_vec == [(0.0, [1.0, 2.0]), (1.0, [3.0, 4.0]), (2.0, [5.0, 6.0])]

    pairs_mat = collect(eachsample(s3))
    @test eltype(eachsample(s3)) == Tuple{Float64, Matrix{Float64}}
    @test pairs_mat[2] == (1.0, arr[2, :, :])

    @test isempty(collect(eachsample(Series(Float64[], Float64[]))))
end

@testset "Series callable s(t) and s.(ts)" begin
    # Linear interpolation
    s = Series([0.0, 1.0, 3.0], [2.0, 4.0, 10.0]; name = "x", interpolation = :linear)
    @test s(0.0) === 2.0 && s(1.0) === 4.0 && s(3.0) === 10.0
    @test s(0.5) === 3.0 && s(2.0) === 7.0
    # Default before/after is :hold
    @test s(-5.0) === 2.0 && s(10.0) === 10.0
    # NaN time matches table_at (returns first row)
    @test s(NaN) === 2.0
    # Broadcasting s.(ts)
    @test s.([-1.0, 0.0, 0.5, 2.0, 5.0]) == [2.0, 2.0, 3.0, 7.0, 10.0]

    # before / after modes: :zero, :extrapolate, :repeat
    @test s(-0.1; before = :zero) === 0.0
    @test s(0.0; before = :zero) === 2.0   # endpoint is in series, not before
    @test s(3.1; after = :zero) === 0.0
    @test s(3.0; after = :zero) === 10.0   # endpoint is in series, not after

    @test s(-1.0; before = :extrapolate) === 0.0    # slope (4-2)/(1-0) = 2
    @test s(-2.5; before = :extrapolate) === -3.0
    @test s(4.0; after = :extrapolate) === 13.0     # slope (10-4)/(3-1) = 3
    @test s(5.0; after = :extrapolate) === 16.0

    # :repeat over span [0, 3]
    @test s(3.5; after = :repeat) === s(0.5)
    @test s(6.0; after = :repeat) === s(0.0)
    @test s(7.0; after = :repeat) === s(1.0)
    @test s(-1.0; before = :repeat) === s(2.0)
    @test s(-3.0; before = :repeat) === s(0.0)
    @test_throws ArgumentError s(Inf; after = :repeat)
    @test_throws ArgumentError s(-Inf; before = :repeat)

    # :repeat with non-zero start time [1.0, 3.0]
    s_shift = Series([1.0, 2.0, 3.0], [10.0, 20.0, 30.0])
    @test s_shift(3.5; after = :repeat) === 15.0
    @test s_shift(0.5; before = :repeat) === 25.0

    # Zero-order hold (:hold)
    sh = Series([0.0, 1.0, 2.0], [10.0, 20.0, 30.0]; interpolation = :hold)
    @test sh(0.0) === 10.0 && sh(0.999) === 10.0 && sh(1.0) === 20.0 && sh(1.5) === 20.0 && sh(2.0) === 30.0
    @test sh(-1.0) === 10.0 && sh(5.0) === 30.0
    @test sh(-1.0; before = :zero) === 0.0 && sh(5.0; after = :zero) === 0.0
    @test sh(-1.0; before = :extrapolate) === 10.0 && sh(5.0; after = :extrapolate) === 30.0
    @test sh(2.5; after = :repeat) === 10.0 && sh(3.5; after = :repeat) === 20.0

    # :hold with Int64, Bool, String
    sh_i = Series([0.0, 1.0], [1, 5]; interpolation = :hold)
    @test sh_i(0.5) === 1 && sh_i(-1.0; before = :zero) === 0
    sh_b = Series([0.0, 1.0], [false, true]; interpolation = :hold)
    @test sh_b(0.5) === false && sh_b(1.0) === true && sh_b(2.0; after = :zero) === false
    sh_s = Series([0.0, 1.0], ["idle", "run"]; interpolation = :hold)
    @test sh_s(0.5) == "idle" && sh_s(1.0) == "run" && sh_s(2.0) == "run"
    @test_throws ArgumentError sh_s(-1.0; before = :zero)

    # :linear with Int64 converts to Float64; :linear on String throws
    sl_i = Series([0.0, 1.0], [0, 10]; interpolation = :linear)
    @test sl_i(0.0) === 0.0 && sl_i(0.5) === 5.0 && sl_i(-1.0; before = :zero) === 0.0
    sl_s = Series([0.0, 1.0], ["a", "b"]; interpolation = :linear)
    @test_throws ArgumentError sl_s(0.5)

    # :none (samples only)
    sn = Series([0.0, 1.0, 2.0], [10.0, 20.0, 30.0]; interpolation = :none)
    @test sn(0.0) === 10.0 && sn(1.0) === 20.0 && sn(2.0) === 30.0
    @test sn(0.5) === missing && sn(-1.0) === missing && sn(3.0) === missing && sn(NaN) === missing
    @test sn(-1.0; before = :zero) === 0.0 && sn(3.0; after = :zero) === 0.0
    @test sn(3.0; after = :repeat) === 20.0 && sn(2.5; after = :repeat) === missing

    # Equal-time event pairs (left limit approaching, right limit at/after; matches table_at)
    se_lin = Series([0.0, 0.5, 0.5, 1.0], [0.0, 1.0, 5.0, 7.0]; interpolation = :linear)
    @test se_lin(0.0) === 0.0
    @test se_lin(0.25) === 0.5
    @test se_lin(0.5) === 5.0
    @test se_lin(0.75) === 6.0
    @test se_lin(1.0) === 7.0

    se_hold = Series([0.0, 0.5, 0.5, 1.0], [0.0, 1.0, 5.0, 7.0]; interpolation = :hold)
    @test se_hold(0.25) === 0.0 && se_hold(0.5) === 5.0 && se_hold(0.75) === 5.0 && se_hold(1.0) === 7.0

    # Bit-for-bit agreement with simplicial's table_at formula
    function ref_table_at(ts, vs, interp, t)
        (isnan(t) || t < ts[1]) && return vs[1]
        t >= ts[end] && return vs[end]
        k = searchsortedlast(ts, t; lt = <)
        (interp === :hold || t == ts[k]) && return vs[k]
        vs[k] + (t - ts[k]) * (vs[k + 1] - vs[k]) / (ts[k + 1] - ts[k])
    end
    ts_bit = [0.0, 0.1, 0.3, 0.3, 0.7, 1.0]
    vs_bit = [0.1, -2.3, 4.7, -1.1, 3.3, 9.9]
    for interp in (:linear, :hold)
        sb = Series(ts_bit, vs_bit; interpolation = interp)
        for q in [-0.5, 0.0, 0.05, 0.1, 0.2, 0.3, 0.45, 0.7, 0.85, 1.0, 1.5, NaN]
            @test reinterpret(UInt64, sb(q)) == reinterpret(UInt64, ref_table_at(ts_bit, vs_bit, interp, q))
        end
    end

    # Vector and Matrix samples
    sv = Series([0.0, 2.0], [0.0 10.0; 2.0 20.0])
    @test sv(1.0) == [1.0, 15.0]
    @test sv(-1.0; before = :zero) == [0.0, 0.0]
    @test sv(3.0; after = :extrapolate) == [3.0, 25.0]

    arr = zeros(2, 2, 2)
    arr[1, :, :] = [1.0 2.0; 3.0 4.0]
    arr[2, :, :] = [3.0 6.0; 9.0 12.0]
    sm = Series([0.0, 2.0], arr)
    @test sm(1.0) == [2.0 4.0; 6.0 8.0]
    @test sm(-1.0; before = :zero) == zeros(2, 2)

    # Missing values in linear interpolation
    smis = Series([0.0, 1.0, 2.0], [1.0, missing, 5.0])
    @test smis(0.0) === 1.0 && smis(0.5) === missing && smis(1.0) === missing && smis(2.0) === 5.0

    # Single-sample series
    s1 = Series([2.0], [7.0])
    @test s1(0.0) === 7.0 && s1(2.0) === 7.0 && s1(5.0) === 7.0
    @test s1(0.0; before = :extrapolate) === 7.0 && s1(5.0; after = :extrapolate) === 7.0
    @test s1(0.0; before = :repeat) === 7.0 && s1(5.0; after = :repeat) === 7.0

    # Errors
    @test_throws ArgumentError Series(Float64[], Float64[])(0.0)
    @test_throws ArgumentError s(0.5; before = :clamp)
    @test_throws ArgumentError s(0.5; after = :wrap)
end

@testset "timeinfo, isuniform, show" begin
    # Uniform series from dt
    dt0 = DateTime(2026, 12, 14, 9, 0, 0)
    su = Series(zeros(5001); dt = 0.001, name = "u", unit = "V", interpolation = :hold, start = dt0)
    @test isuniform(su)
    ti = timeinfo(su)
    @test keys(ti) == (:start, :stop, :length, :dt, :isuniform, :start_date)
    @test ti.start === 0.0 && ti.stop === 5.0 && ti.length == 5001
    @test ti.dt === 0.001 && ti.isuniform === true && ti.start_date === dt0
    @test sprint(show, su) == "Series(u: 5001 samples, V, hold, 0–5 s)"

    # Uniform within 1e-12 relative, without dt hint
    s_near = Series([0.0, 1.0, 2.0 + 5e-13, 3.0], [1.0, 2.0, 3.0, 4.0])
    @test isuniform(s_near) && timeinfo(s_near).dt === nothing

    # Outside 1e-12 relative tolerance -> not uniform
    s_non = Series([0.0, 1.0, 2.0 + 1e-10, 3.0], [1.0, 2.0, 3.0, 4.0])
    @test !isuniform(s_non)

    # Event pair (zero step) -> not uniform
    @test !isuniform(Series([0.0, 0.5, 0.5, 1.0], [0.0, 1.0, 2.0, 3.0]))

    # 0- and 1-sample series
    s_empty = Series(Float64[], Float64[]; name = "e", unit = "m", interpolation = :none)
    @test !isuniform(s_empty)
    tie = timeinfo(s_empty)
    @test tie.start === nothing && tie.stop === nothing && tie.length == 0 && tie.dt === nothing && !tie.isuniform
    @test sprint(show, s_empty) == "Series(e: 0 samples, m, none)"
    @test !isuniform(Series([0.0], [1.0]))
    @test isuniform(Series([1.0]; dt = 0.1))

    # Unnamed / unitless show
    @test sprint(show, Series([0.0, 2.5], [1.0, 2.0])) == "Series(2 samples, linear, 0–2.5 s)"
    @test sprint(show, Series([0.0, 5.0], [1.0, 2.0]; name = "w")) == "Series(w: 2 samples, linear, 0–5 s)"
end

@testset "Tables.jl integration both ways" begin
    # Scalar: default column name is :value; round trip preserves t and value
    s = Series([0.0, 0.5, 1.0], [1.0, 2.0, 3.0]; name = "u")
    @test Tables.istable(s) && Tables.istable(typeof(s)) && Tables.columnaccess(typeof(s))
    cols = Tables.columns(s)
    @test Tables.columnnames(cols) == (:t, :value)
    @test cols.t === s.t && cols.value === s.value
    s_rt = Series(cols; name = "u")
    @test s_rt == s
    @test size(s_rt.value) == (3,)
    @test isequal(s_rt.value, s.value)

    # Indexed headers distinguish singleton vector and matrix samples from scalars.
    for shape in ((3, 1), (3, 1, 1)), name in ("", "u")
        values = reshape([1.0, -0.0, 3.0], shape)
        table = Tables.columns(Series(s.t, values; name))
        restored = Series(table)
        @test size(restored.value) == shape
        @test isequal(restored.value, values)
        @test restored.name == name
        @test restored.t == s.t
        @test Series(table; value = last(keys(table))).value == vec(values)
    end

    # Scalar with explicit label
    sl = Series([0.0, 1.0], [4.0, 5.0]; name = "u", labels = ["voltage"])
    @test Tables.columnnames(Tables.columns(sl)) == (:t, :voltage)
    @test Series(Tables.columns(sl)).name == "voltage"

    # Vector series without labels -> name[1], name[2]
    sv = Series([0.0, 1.0], [1.0 3.0; 2.0 4.0]; name = "pos")
    cv = Tables.columns(sv)
    @test Tables.columnnames(cv) == (:t, Symbol("pos[1]"), Symbol("pos[2]"))
    @test collect(cv[Symbol("pos[1]")]) == [1.0, 2.0] && collect(cv[Symbol("pos[2]")]) == [3.0, 4.0]
    sv_rt = Series(cv)
    @test sv_rt.name == "pos" && sv_rt.labels === nothing && sv_rt.value == sv.value && sv_rt.t == sv.t

    # Vector series with labels
    svl = Series([0.0, 1.0], [1.0 2.0 3.0; 4.0 5.0 6.0]; name = "state", labels = ["x", "v", "a"])
    cvl = Tables.columns(svl)
    @test Tables.columnnames(cvl) == (:t, :x, :v, :a)
    svl_rt = Series(cvl; name = "state")
    @test size(svl_rt.value) == (2, 3)
    @test svl_rt.labels == ["x", "v", "a"] && svl_rt.value == svl.value

    # Matrix series (N×r×c) -> row-major name[i,j] columns and round trip back to 3D Array
    arr = zeros(2, 2, 3)
    for k in 1:2, i in 1:2, j in 1:3
        arr[k, i, j] = 100k + 10i + j
    end
    sm = Series([0.0, 1.0], arr; name = "R")
    cm = Tables.columns(sm)
    @test Tables.columnnames(cm) == (:t, Symbol("R[1,1]"), Symbol("R[1,2]"), Symbol("R[1,3]"),
                                     Symbol("R[2,1]"), Symbol("R[2,2]"), Symbol("R[2,3]"))
    @test collect(cm[Symbol("R[1,2]")]) == [112.0, 212.0]
    @test collect(cm[Symbol("R[2,1]")]) == [121.0, 221.0]
    sm_rt = Series(cm)
    @test sm_rt.name == "R" && size(sm_rt) == (2, 2, 3) && sm_rt.value == arr

    # Constructing from arbitrary Tables.jl tables (column table & row table)
    tbl = (time = [0.0, 1.0, 2.0], x = [1.0, 2.0, 3.0], y = [4.0, 5.0, 6.0])
    s_one = Series(tbl; t = :time, value = :x, unit = "m")
    @test s_one.name == "x" && s_one.unit == "m" && s_one.t == [0.0, 1.0, 2.0] && s_one.value == [1.0, 2.0, 3.0]
    s_two = Series(tbl; t = :time, value = [:x, :y])
    @test size(s_two) == (3, 2) && s_two.labels == ["x", "y"] && s_two.value == [1.0 4.0; 2.0 5.0; 3.0 6.0]
    s_all = Series((t = [0.0, 1.0], a = [1.0, 2.0], b = [3.0, 4.0]))
    @test size(s_all) == (2, 2) && s_all.labels == ["a", "b"]

    row_tbl = [(t = 0.0, x = 1.0), (t = 0.5, x = 2.0), (t = 1.0, x = 4.0)]
    s_rows = Series(row_tbl; value = :x)
    @test s_rows.t == [0.0, 0.5, 1.0] && s_rows.value == [1.0, 2.0, 4.0] && s_rows.name == "x"

    # Errors
    @test_throws ArgumentError Series((a = [1.0], b = [2.0]))
    @test_throws ArgumentError Series((t = [0.0], x = [1.0]); value = :missing_col)
    @test_throws ArgumentError Series((t = [0.0],))
    @test_throws ArgumentError Series(42)
end

@testset "Results returns unified Series" begin
    fix_root = get(ENV, "PBR_FIXTURES", joinpath(@__DIR__, "pbr"))

    # Fixed-rate table with typed signals, vector and 2×2 matrix
    r = load_results(joinpath(fix_root, "read", "results", "types", "file.pbr"))
    pos = r["pos"]
    @test pos isa Series && pos isa ResultSeries
    @test pos.unit == "m" && pos.interpolation === :linear && pos.dt === 1.0 && isuniform(pos)
    @test size(pos) == (3, 3)

    R = r["R"]
    @test R isa Series && size(R) == (3, 2, 2) && R.unit == "1" && R.dt === 1.0
    @test R.value[1, :, :] == [1.0 0.0; 0.0 1.0]
    @test R.value[2, :, :] == [0.0 -1.0; 1.0 0.0]
    @test R.value[3, :, :] == [-1.0 0.0; 0.0 -1.0]

    @test r["count"].interpolation === :hold && r["count"].value isa Vector{Int64}
    @test r["on"].interpolation === :hold && r["on"].value isa Vector{Bool}
    @test r["mode"].interpolation === :hold && r["mode"].value isa Vector{String}

    # Events from events.csv carried onto Series
    re = load_results(joinpath(fix_root, "read", "results", "events", "file.pbr"))
    v = re["v"]
    @test v isa Series && length(v.events) == 4
    @test v.events[1] == Event(0.5, "ball.hit"; kind = "crossing", note = "h = 0")
    @test v.events[3] == Event(1.0, "clutch"; kind = "mode", value = "locked", note = "was slipping")
    @test v(0.5) === v.value[3]  # right limit at equal-time event pair
end

if HAVE_STATIONS
    @testset "SystemRun and FlowRun return unified Series" begin
        tank = Station(station_path("Tank"); p = (x0 = 0.2, tau = 1, d = 0.5))
        sr = simulate(tank; u = 0.7, duration = 1, dt = 0.01)
        sy = sr["y"]
        @test sy isa Series && sy isa ResultSeries
        @test sy.name == "y" && sy.t == sr.t && sy.value == sr.y[:, 2]
        @test sy(0.5) ≈ sy.value[51]
        @test isuniform(sy)
        sl = sr[first(tank.outputs)]
        @test sl isa Series && sl.unit == get(tank.units, first(tank.outputs), nothing)

        st = Station(station_path("MotorMSDLumped"))
        sr_m = simulate(st; u = 1.0, duration = 0.2, dt = 0.01)
        sv_m = sr_m["v"]
        @test sv_m isa Series && sv_m.name == "v" && sv_m.unit == "m/s" && isuniform(sv_m)

        fr = simulate(st, joinpath(STATIONS_DIR, "pid-position.psf"); solver = :rk4, duration = 0.5)
        sx = fr["scope-x.a"]
        @test sx isa Series && sx isa ResultSeries
        @test sx.name == "scope-x.a" && length(sx) == 501
        @test sx(0.25) ≈ sx.value[251]
        @test fr["graph-x"] isa Series
    end
end
