# Series operations (JulixBase.jl#28):
# events / addevent / deleteevent, findtime, window, resample, synchronize, vcat,
# arithmetic & broadcasting with units (preserving callable s.(ts)), and bit-for-bit s(t) vs table_at.

using Dates: DateTime

@testset "events, addevent, deleteevent" begin
    e1 = Event(0.5, "start"; kind = "mark")
    e2 = Event(2.0, "stop"; note = "done")
    s = Series([0.0, 1.0, 2.0], [10.0, 20.0, 30.0]; name = "u", unit = "V", events = [e1, e2])

    @test events(s) == [e1, e2]

    # Non-mutating addevent keeps chronological order and does not mutate original
    e_mid = Event(1.0, "mid"; value = "1")
    s2 = addevent(s, e_mid)
    @test events(s) == [e1, e2]
    @test events(s2) == [e1, e_mid, e2]
    @test s2.t !== s.t && s2.value !== s.value

    # Convenience (t, name; ...) form and stability at equal times
    s3 = addevent(s2, 1.0, "mid2"; kind = "crossing")
    @test [e.name for e in events(s3)] == ["start", "mid", "mid2", "stop"]
    @test events(s3)[3] == Event(1.0, "mid2"; kind = "crossing")
    @test length(events(s2)) == 3

    # In-place addevent!
    s_mut = s[:]
    ret = addevent!(s_mut, Event(0.25, "early"))
    @test ret === s_mut
    @test [e.name for e in events(s_mut)] == ["early", "start", "stop"]
    @test addevent!(s_mut, 1.5, "late") === s_mut
    @test [e.name for e in events(s_mut)] == ["early", "start", "late", "stop"]

    # Non-mutating deleteevent by name (removes all matching) and by Event
    s_dup = addevent(s2, Event(1.5, "mid"))
    s_del = deleteevent(s_dup, "mid")
    @test [e.name for e in events(s_del)] == ["start", "stop"]
    @test length(events(s_dup)) == 4  # unchanged

    s_del_one = deleteevent(s_dup, Event(1.5, "mid"))
    @test events(s_del_one) == [e1, e_mid, e2]

    # Deleting non-existent name is a no-op
    @test events(deleteevent(s, "nope")) == [e1, e2]

    # In-place deleteevent!
    ret2 = deleteevent!(s_mut, "start")
    @test ret2 === s_mut
    @test [e.name for e in events(s_mut)] == ["early", "late", "stop"]
    @test deleteevent!(s_mut, Event(1.5, "late")) === s_mut
    @test [e.name for e in events(s_mut)] == ["early", "stop"]
end

@testset "findtime" begin
    s = Series([0.0, 0.5, 1.0, 2.0], [10.0, 20.0, 30.0, 40.0])

    # Exact lookup (default)
    @test findtime(s, 0.0) == 1
    @test findtime(s, 0.5) == 2
    @test findtime(s, 1.0) == 3
    @test findtime(s, 2.0) == 4
    @test findtime(s, 0.4) === nothing
    @test findtime(s, -1.0) === nothing
    @test findtime(s, 3.0) === nothing
    @test findtime(s, NaN) === nothing

    # Nearest lookup
    @test findtime(s, 0.4; nearest = true) == 2
    @test findtime(s, 0.2; nearest = true) == 1
    @test findtime(s, 0.25; nearest = true) == 1  # equidistant tie picks earlier
    @test findtime(s, 1.5; nearest = true) == 3   # equidistant tie between 1.0 and 2.0
    @test findtime(s, 1.51; nearest = true) == 4
    @test findtime(s, -10.0; nearest = true) == 1
    @test findtime(s, 10.0; nearest = true) == 4
    @test findtime(s, -Inf; nearest = true) == 1
    @test findtime(s, Inf; nearest = true) == 4
    @test findtime(s, NaN; nearest = true) === nothing

    # Tolerance lookup (atol)
    @test findtime(s, 0.5 + 1e-13; atol = 1e-12) == 2
    @test findtime(s, 0.5 - 1e-13; atol = 1e-12) == 2
    @test findtime(s, 0.6; atol = 0.05) === nothing
    @test findtime(s, 0.6; nearest = true, atol = 0.05) === nothing
    @test findtime(s, 0.6; nearest = true, atol = 0.15) == 2
    @test findtime(s, Inf; atol = 1.0) === nothing

    # Equal-time event pair: :right (default, matches s(t)) vs :left
    se = Series([0.0, 0.5, 0.5, 1.0], [0.0, 1.0, 5.0, 7.0])
    @test findtime(se, 0.5) == 3
    @test se.value[findtime(se, 0.5)] == se(0.5)
    @test findtime(se, 0.5; side = :right) == 3
    @test findtime(se, 0.5; side = :left) == 2
    @test findtime(se, 0.49; nearest = true) == 3
    @test findtime(se, 0.49; nearest = true, side = :left) == 2
    @test findtime(se, 0.5 + 1e-9; atol = 1e-6) == 3
    @test findtime(se, 0.5 + 1e-9; atol = 1e-6, side = :left) == 2

    # Empty series
    s_empty = Series(Float64[], Float64[])
    @test findtime(s_empty, 0.0) === nothing
    @test findtime(s_empty, 0.0; nearest = true) === nothing

    # Invalid kwargs
    @test_throws ArgumentError findtime(s, 0.5; side = :both)
    @test_throws ArgumentError findtime(s, 0.5; atol = -0.1)
    @test_throws ArgumentError findtime(s, 0.5; atol = NaN)
    @test_throws ArgumentError findtime(s, 0.5; atol = Inf)
end

@testset "window" begin
    dt0 = DateTime(2026, 12, 14, 9, 0, 0)
    evs = [Event(0.0, "e0"), Event(0.25, "e_between"), Event(1.0, "e1"), Event(2.0, "e2")]
    s = Series([0.0, 0.5, 1.0, 1.5, 2.0], [0.0, 10.0, 20.0, 30.0, 40.0];
               name = "x", unit = "m", interpolation = :linear, events = evs,
               start = dt0, dt = 0.5, description = "pos")

    # Standard window: ends included, preserves metadata, events in [t1, t2], and dt
    w = window(s, 0.5, 1.5)
    @test w.t == [0.5, 1.0, 1.5] && w.value == [10.0, 20.0, 30.0]
    @test w.name == "x" && w.unit == "m" && w.interpolation === :linear
    @test w.start == dt0 && w.dt === 0.5 && w.description == "pos"
    @test events(w) == [Event(1.0, "e1")]

    # Events strictly inside [t1, t2] preserved even if no sample sits at e.t
    w_ev = window(s, 0.1, 1.2)
    @test w_ev.t == [0.5, 1.0] && events(w_ev) == [Event(0.25, "e_between"), Event(1.0, "e1")]

    # Open-ended bounds (e.g. window(s, e.t, Inf) from design note)
    w_after = window(s, 1.0, Inf)
    @test w_after.t == [1.0, 1.5, 2.0] && w_after.value == [20.0, 30.0, 40.0] && w_after.dt === 0.5
    @test events(w_after) == [Event(1.0, "e1"), Event(2.0, "e2")]
    w_before = window(s, -Inf, 0.5)
    @test w_before.t == [0.0, 0.5] && w_before.value == [0.0, 10.0]

    # Empty window
    w_empty = window(s, 0.6, 0.9)
    @test isempty(w_empty) && isempty(events(w_empty))

    # exact = true when both ends already present -> preserves dt, no duplicates
    w_ex_present = window(s, 0.5, 1.5; exact = true)
    @test w_ex_present == w && w_ex_present.dt === 0.5

    # exact = true inserts interpolated samples at missing boundaries and drops dt
    w_ex = window(s, 0.25, 1.25; exact = true)
    @test w_ex.t == [0.25, 0.5, 1.0, 1.25]
    @test w_ex.value == [5.0, 10.0, 20.0, 25.0]
    @test w_ex.dt === nothing
    @test events(w_ex) == [Event(0.25, "e_between"), Event(1.0, "e1")]

    # exact = true with only one end missing
    w_ex_l = window(s, 0.25, 1.0; exact = true)
    @test w_ex_l.t == [0.25, 0.5, 1.0] && w_ex_l.value == [5.0, 10.0, 20.0] && w_ex_l.dt === nothing
    w_ex_r = window(s, 0.5, 1.25; exact = true)
    @test w_ex_r.t == [0.5, 1.0, 1.25] && w_ex_r.value == [10.0, 20.0, 25.0] && w_ex_r.dt === nothing

    # exact = true with no interior samples
    w_ex_none = window(s, 0.1, 0.4; exact = true)
    @test w_ex_none.t == [0.1, 0.4] && w_ex_none.value ≈ [2.0, 8.0]

    # Zero-width window with exact = true
    w_pt = window(s, 0.25, 0.25; exact = true)
    @test w_pt.t == [0.25] && w_pt.value == [5.0]

    # exact = true outside bounds respects before/after
    w_out = window(s, -0.5, 2.5; exact = true, before = :zero, after = :extrapolate)
    @test w_out.t == [-0.5, 0.0, 0.5, 1.0, 1.5, 2.0, 2.5]
    @test w_out.value == [0.0, 0.0, 10.0, 20.0, 30.0, 40.0, 50.0]

    # Held series with exact = true
    sh = Series([0.0, 1.0, 2.0], [10.0, 20.0, 30.0]; interpolation = :hold)
    wh = window(sh, 0.5, 1.5; exact = true)
    @test wh.t == [0.5, 1.0, 1.5] && wh.value == [10.0, 20.0, 20.0]

    # Equal-time event pair preserved
    se = Series([0.0, 0.5, 0.5, 1.0], [0.0, 1.0, 5.0, 7.0]; interpolation = :linear)
    we = window(se, 0.25, 0.75; exact = true)
    @test we.t == [0.25, 0.5, 0.5, 0.75] && we.value == [0.5, 1.0, 5.0, 6.0]
    @test window(se, 0.5, 0.5; exact = true).value == [1.0, 5.0]

    # Vector & Matrix series, missing values, :none interpolation with exact = true
    sv = Series([0.0, 2.0], [0.0 10.0; 2.0 20.0]; labels = ["a", "b"])
    wv = window(sv, 0.5, 1.5; exact = true)
    @test wv.t == [0.5, 1.5] && wv.value == [0.5 12.5; 1.5 17.5] && wv.labels == ["a", "b"]

    sv_none = Series([0.0, 1.0, 2.0], [1.0 2.0; 3.0 4.0; 5.0 6.0]; interpolation = :none)
    wv_none = window(sv_none, 0.5, 1.5; exact = true)
    @test wv_none.t == [0.5, 1.0, 1.5] && size(wv_none) == (3, 2)
    @test isequal(wv_none.value, [missing missing; 3.0 4.0; missing missing])

    arr3 = zeros(2, 2, 2)
    arr3[1, :, :] = [1.0 2.0; 3.0 4.0]
    arr3[2, :, :] = [3.0 6.0; 9.0 12.0]
    s3 = Series([0.0, 2.0], arr3)
    w3 = window(s3, 1.0, 2.0; exact = true)
    @test size(w3) == (2, 2, 2) && w3.value[1, :, :] == [2.0 4.0; 6.0 8.0] && w3.value[2, :, :] == [3.0 6.0; 9.0 12.0]

    # Int64 series promoted to Float64 when linear boundary inserted
    si = Series([0.0, 2.0], [0, 10]; interpolation = :linear)
    wi = window(si, 0.5, 2.0; exact = true)
    @test wi.value isa Vector{Float64} && wi.value == [2.5, 10.0]

    # Error cases
    @test_throws ArgumentError window(s, 1.5, 0.5)
    @test_throws ArgumentError window(s, NaN, 1.0)
    @test_throws ArgumentError window(s, 0.0, NaN)
    @test_throws ArgumentError window(s, -Inf, 1.0; exact = true)
    @test_throws ArgumentError window(s, 0.0, Inf; exact = true)
    @test_throws ArgumentError window(Series(Float64[], Float64[]), 0.0, 1.0; exact = true)
    @test_throws ArgumentError window(s, 0.0, 1.0; before = :clamp)
end

@testset "resample" begin
    evs = [Event(0.2, "a"), Event(0.8, "b"), Event(1.5, "c")]
    s = Series([0.0, 1.0, 2.0], [0.0, 2.0, 6.0]; name = "y", unit = "m",
               interpolation = :linear, events = evs, description = "traj")

    # Resample onto explicit time vector
    r = resample(s, [0.0, 0.5, 1.0, 1.5, 2.0])
    @test r.t == [0.0, 0.5, 1.0, 1.5, 2.0] && r.value == [0.0, 1.0, 2.0, 4.0, 6.0]
    @test r.name == "y" && r.unit == "m" && r.interpolation === :linear && r.dt === nothing
    @test events(r) == evs && r.description == "traj"

    # Resample onto sub-span filters events
    r_sub = resample(s, [0.5, 1.0])
    @test events(r_sub) == [Event(0.8, "b")]

    # Resample onto range preserves dt
    r_rng = resample(s, 0.0:0.5:2.0)
    @test r_rng.dt === 0.5 && isuniform(r_rng) && r_rng.value == [0.0, 1.0, 2.0, 4.0, 6.0]

    # Resample by uniform dt keyword
    r_dt = resample(s; dt = 0.5)
    @test r_dt.t == [0.0, 0.5, 1.0, 1.5, 2.0] && r_dt.value == [0.0, 1.0, 2.0, 4.0, 6.0]
    @test r_dt.dt === 0.5 && isuniform(r_dt)

    # Floating-point endpoint precision (0.0 to 0.3 step 0.1)
    s_fp = Series([0.0, 0.3], [0.0, 3.0])
    r_fp = resample(s_fp; dt = 0.1)
    @test length(r_fp) == 4 && first(r_fp.t) === 0.0 && last(r_fp.t) === 0.3 && r_fp.dt === 0.1
    @test r_fp.value ≈ [0.0, 1.0, 2.0, 3.0]

    # Interpolation override and before/after modes
    r_hold = resample(s, [0.0, 0.5, 1.0, 1.5, 2.0]; interpolation = :hold)
    @test r_hold.interpolation === :hold && r_hold.value == [0.0, 0.0, 2.0, 2.0, 6.0]
    r_ext = resample(s, [-1.0, 0.0, 2.0, 3.0]; before = :extrapolate, after = :extrapolate)
    @test r_ext.value == [-2.0, 0.0, 6.0, 10.0]
    r_zero = resample(s, [-0.5, 0.0, 2.0, 2.5]; before = :zero, after = :zero)
    @test r_zero.value == [0.0, 0.0, 6.0, 0.0]

    # Held series
    sh = Series([0.0, 1.0, 2.0], [10.0, 20.0, 30.0]; interpolation = :hold)
    rh = resample(sh; dt = 0.5)
    @test rh.t == [0.0, 0.5, 1.0, 1.5, 2.0] && rh.value == [10.0, 10.0, 20.0, 20.0, 30.0] && rh.dt === 0.5

    # Equal-time event pairs: resampling onto own times is exact identity; onto single time takes right limit
    se = Series([0.0, 0.5, 0.5, 1.0], [0.0, 1.0, 5.0, 7.0]; interpolation = :linear)
    @test resample(se, se.t).value == [0.0, 1.0, 5.0, 7.0]
    @test resample(se, [0.0, 0.25, 0.5, 0.75, 1.0]).value == [0.0, 0.5, 5.0, 6.0, 7.0]

    # Held series resampled onto an equal-time event pair captures left-held then right-held
    sh_ev = resample(Series([0.0, 0.5, 1.0], [10.0, 20.0, 30.0]; interpolation = :hold), [0.0, 0.5, 0.5, 1.0])
    @test sh_ev.value == [10.0, 10.0, 20.0, 30.0]

    # Missing values, vector, matrix, String (:hold), empty targets
    smis = Series([0.0, 1.0, 2.0], [1.0, missing, 5.0])
    rmis = resample(smis; dt = 0.5)
    @test isequal(rmis.value, [1.0, missing, missing, missing, 5.0])

    sv = Series([0.0, 2.0], [0.0 10.0; 4.0 20.0]; labels = ["x", "y"])
    rv = resample(sv; dt = 1.0)
    @test rv.value == [0.0 10.0; 2.0 15.0; 4.0 20.0] && rv.labels == ["x", "y"] && rv.dt === 1.0

    arr3 = zeros(2, 2, 2)
    arr3[1, :, :] = [1.0 2.0; 3.0 4.0]
    arr3[2, :, :] = [5.0 6.0; 7.0 8.0]
    r3 = resample(Series([0.0, 2.0], arr3); dt = 1.0)
    @test size(r3) == (3, 2, 2) && r3.value[2, :, :] == [3.0 4.0; 5.0 6.0]

    sstr = Series([0.0, 1.0], ["idle", "run"]; interpolation = :hold)
    @test resample(sstr, [0.0, 0.5, 1.0]).value == ["idle", "idle", "run"]

    r_empty = resample(sv, Float64[])
    @test isempty(r_empty) && size(r_empty) == (0, 2)
    r_empty_dt = resample(Series(Float64[], Float64[]); dt = 0.1)
    @test isempty(r_empty_dt) && r_empty_dt.dt === 0.1
    r_single = resample(Series([1.0], [7.0]); dt = 0.5)
    @test r_single.t == [1.0] && r_single.value == [7.0] && r_single.dt === 0.5

    # Error cases
    @test_throws ArgumentError resample(Series(Float64[], Float64[]), [0.0, 1.0])
    @test_throws ArgumentError resample(s, [1.0, 0.5])
    @test_throws ArgumentError resample(s, [0.0, NaN])
    @test_throws ArgumentError resample(s; dt = 0.0)
    @test_throws ArgumentError resample(s; dt = -0.1)
    @test_throws ArgumentError resample(s; dt = Inf)
    @test_throws ArgumentError resample(s, [0.0, 1.0]; interpolation = :cubic)
end

@testset "synchronize" begin
    a = Series([0.0, 1.0, 2.0], [0.0, 2.0, 4.0]; name = "a", unit = "m", events = [Event(1.0, "ea")])
    b = Series([0.5, 1.0, 1.5, 2.5], [10.0, 20.0, 30.0, 50.0]; name = "b", unit = "s",
               interpolation = :hold, events = [Event(1.5, "eb")])

    # :union (default)
    au, bu = synchronize(a, b)
    @test au.t == bu.t == [0.0, 0.5, 1.0, 1.5, 2.0, 2.5]
    @test au.value == [0.0, 1.0, 2.0, 3.0, 4.0, 4.0]  # held after 2.0
    @test bu.value == [10.0, 10.0, 20.0, 30.0, 30.0, 50.0]  # held before 0.5 and ZOH
    @test au.name == "a" && au.unit == "m" && events(au) == [Event(1.0, "ea")]
    @test bu.name == "b" && bu.unit == "s" && bu.interpolation === :hold && events(bu) == [Event(1.5, "eb")]

    # :union with before/after override
    au_z, bu_z = synchronize(a, b; on = :union, before = :zero, after = :zero)
    @test au_z.value == [0.0, 1.0, 2.0, 3.0, 4.0, 0.0]
    @test bu_z.value == [0.0, 10.0, 20.0, 30.0, 30.0, 50.0]

    # :intersect (common timestamps)
    ai, bi = synchronize(a, b; on = :intersect)
    @test ai.t == bi.t == [1.0]
    @test ai.value == [2.0] && bi.value == [20.0]

    # Disjoint timestamps in :intersect -> empty
    d1, d2 = synchronize(Series([0.0, 1.0], [1.0, 2.0]), Series([0.5, 1.5], [3.0, 4.0]); on = :intersect)
    @test isempty(d1) && isempty(d2)

    # :uniform over overlapping span [max(starts), min(stops)] = [0.5, 2.0]
    af, bf = synchronize(a, b; on = :uniform, dt = 0.5)
    @test af.t == bf.t == [0.5, 1.0, 1.5, 2.0]
    @test af.dt === 0.5 && bf.dt === 0.5 && isuniform(af) && isuniform(bf)
    @test af.value == [1.0, 2.0, 3.0, 4.0]
    @test bf.value == [10.0, 20.0, 30.0, 30.0]

    # :uniform with non-overlapping spans -> empty with dt
    u_dis1, u_dis2 = synchronize(Series([0.0, 1.0], [1.0, 2.0]), Series([2.0, 3.0], [3.0, 4.0]);
                                 on = :uniform, dt = 0.5)
    @test isempty(u_dis1) && isempty(u_dis2) && u_dis1.dt === 0.5 && u_dis2.dt === 0.5

    # :first puts all others on first series' times (and preserves first's dt)
    s1 = Series([1.0, 2.0, 3.0]; dt = 0.5, t0 = 0.0, name = "s1")
    s2 = Series([0.0, 1.0], [0.0, 10.0]; name = "s2")
    s3 = Series([0.0, 0.5, 1.0], [100.0, 200.0, 300.0]; interpolation = :hold, name = "s3")
    f1, f2, f3 = synchronize(s1, s2, s3; on = :first)
    @test f1.t == f2.t == f3.t == [0.0, 0.5, 1.0]
    @test f1.dt === 0.5 && f2.dt === 0.5 && f3.dt === 0.5
    @test f1 == s1 && f2.value == [0.0, 5.0, 10.0] && f3.value == [100.0, 200.0, 300.0]

    # 3-series :union and :intersect
    c = Series([0.0, 1.0, 3.0], [100.0, 200.0, 400.0]; name = "c")
    tu1, tu2, tu3 = synchronize(a, b, c; on = :union)
    @test tu1.t == tu2.t == tu3.t == [0.0, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0]
    ti1, ti2, ti3 = synchronize(a, b, c; on = :intersect)
    @test ti1.t == ti2.t == ti3.t == [1.0]

    # Equal-time event pair preserved through :union and :intersect
    se = Series([0.0, 0.5, 0.5, 1.0], [0.0, 1.0, 5.0, 7.0]; interpolation = :linear)
    sc = Series([0.0, 1.0], [10.0, 20.0]; interpolation = :linear)
    sh = Series([0.0, 0.5, 1.0], [100.0, 200.0, 300.0]; interpolation = :hold)
    eu, cu, hu = synchronize(se, sc, sh; on = :union)
    @test eu.t == cu.t == hu.t == [0.0, 0.5, 0.5, 1.0]
    @test eu.value == [0.0, 1.0, 5.0, 7.0]
    @test cu.value == [10.0, 15.0, 15.0, 20.0]
    @test hu.value == [100.0, 100.0, 200.0, 300.0]

    se2 = Series([0.0, 0.5, 0.5, 1.0], [2.0, 3.0, 4.0, 8.0])
    ei1, ei2 = synchronize(se, se2; on = :intersect)
    @test ei1.t == [0.0, 0.5, 0.5, 1.0] && ei1.value == [0.0, 1.0, 5.0, 7.0] && ei2.value == [2.0, 3.0, 4.0, 8.0]

    # Single series
    (only_a,) = synchronize(a)
    @test only_a == a && only_a.t !== a.t

    # Error cases
    @test_throws ArgumentError synchronize(a, b; on = :outer)
    @test_throws ArgumentError synchronize(a, b; on = :uniform)
    @test_throws ArgumentError synchronize(a, b; on = :union, dt = 0.5)
    @test_throws ArgumentError synchronize(a, b; on = :uniform, dt = -0.1)
    @test_throws ArgumentError synchronize(a, Series(Float64[], Float64[]); on = :union)
end

@testset "vcat" begin
    dt0 = DateTime(2026, 12, 14, 9, 0, 0)
    a = Series([1.0, 2.0]; dt = 0.5, t0 = 0.0, name = "u", unit = "V",
               events = [Event(0.0, "e0"), Event(0.5, "seam")], start = dt0)
    b = Series([3.0, 4.0]; dt = 0.5, t0 = 1.0, name = "u", unit = "V",
               events = [Event(0.5, "seam"), Event(1.5, "e1")], start = dt0)
    c = Series([5.0, 6.0]; dt = 0.5, t0 = 2.0, name = "u", unit = "V",
               events = [Event(2.0, "e2")], start = dt0)

    # Uniform continuation preserves dt and merges/deduplicates events
    ab = vcat(a, b)
    @test ab.t == [0.0, 0.5, 1.0, 1.5] && ab.value == [1.0, 2.0, 3.0, 4.0]
    @test ab.dt === 0.5 && isuniform(ab) && ab.name == "u" && ab.unit == "V" && ab.start == dt0
    @test events(ab) == [Event(0.0, "e0"), Event(0.5, "seam"), Event(1.5, "e1")]

    # Three series and [a; b; c] syntax
    abc = [a; b; c]
    @test abc.t == [0.0, 0.5, 1.0, 1.5, 2.0, 2.5] && abc.value == [1.0, 2.0, 3.0, 4.0, 5.0, 6.0]
    @test abc.dt === 0.5 && [e.name for e in events(abc)] == ["e0", "seam", "e1", "e2"]

    # Single-argument vcat copies
    ac = vcat(a)
    @test ac == a && ac.t !== a.t

    # Equal seam time allowed (event jump), drops dt
    b_eq = Series([10.0, 20.0]; dt = 0.5, t0 = 0.5, name = "u", unit = "V", start = dt0)
    ab_eq = vcat(a, b_eq)
    @test ab_eq.t == [0.0, 0.5, 0.5, 1.0] && ab_eq.value == [1.0, 2.0, 10.0, 20.0]
    @test ab_eq.dt === nothing && !isuniform(ab_eq)

    # Gap != dt drops dt
    b_gap = Series([3.0, 4.0]; dt = 0.5, t0 = 2.0, name = "u", unit = "V", start = dt0)
    @test vcat(a, b_gap).dt === nothing

    # Empty series concatenated with non-empty preserves dt
    emp = Series(Float64[], Float64[]; name = "u", unit = "V")
    @test vcat(emp, a) == a
    @test vcat(a, emp) == a
    @test isempty(vcat(emp, emp))

    # Element type promotion (Int64 + Float64, Float64 + missing)
    s_int = Series([0.0, 1.0], [1, 2]; name = "x")
    s_flt = Series([2.0, 3.0], [3.5, 4.5]; name = "x")
    s_mis = Series([4.0, 5.0], [5.0, missing]; name = "x")
    @test vcat(s_int, s_flt).value == [1.0, 2.0, 3.5, 4.5]
    @test isequal(vcat(s_int, s_mis).value, [1.0, 2.0, 5.0, missing])

    # Vector (N×m) and Matrix (N×r×c) series
    sv1 = Series([0.0, 1.0], [1.0 2.0; 3.0 4.0]; name = "v", labels = ["x", "y"])
    sv2 = Series([2.0, 3.0], [5.0 6.0; 7.0 8.0]; name = "v", labels = ["x", "y"])
    sv_cat = vcat(sv1, sv2)
    @test size(sv_cat) == (4, 2) && sv_cat.value == [1.0 2.0; 3.0 4.0; 5.0 6.0; 7.0 8.0] && sv_cat.labels == ["x", "y"]
    sv2_nolbl = Series([2.0, 3.0], [5.0 6.0; 7.0 8.0]; name = "v")
    @test vcat(sv1, sv2_nolbl).labels === nothing

    m1 = reshape(collect(1.0:8.0), 2, 2, 2)
    m2 = reshape(collect(9.0:16.0), 2, 2, 2)
    sm_cat = vcat(Series([0.0, 1.0], m1; name = "M"), Series([2.0, 3.0], m2; name = "M"))
    @test size(sm_cat) == (4, 2, 2) && sm_cat.value[1:2, :, :] == m1 && sm_cat.value[3:4, :, :] == m2

    # Error cases
    b_early = Series([0.25, 1.0], [3.0, 4.0]; name = "u", unit = "V")
    @test_throws ArgumentError vcat(a, b_early)                                                # overlaps earlier
    @test_throws ArgumentError vcat(a, Series([1.0, 1.5], [3.0, 4.0]; name = "w", unit = "V")) # name mismatch
    @test_throws ArgumentError vcat(a, Series([1.0, 1.5], [3.0, 4.0]; name = "u", unit = "A")) # unit mismatch
    @test_throws ArgumentError vcat(a, Series([1.0, 1.5], [3.0, 4.0]; name = "u"))             # unit vs nothing
    @test_throws DimensionMismatch vcat(a, Series([1.0, 1.5], [3.0 4.0; 5.0 6.0]; name = "u", unit = "V"))
    @test_throws ArgumentError vcat(a, Series([1.0, 1.5], [3.0, 4.0]; name = "u", unit = "V",
                                              start = DateTime(2026, 12, 15, 0, 0, 0)))
    @test_throws ArgumentError vcat(Series([0.0], ["a"]; name = "x", interpolation = :hold),
                                    Series([1.0], [1.0]; name = "x", interpolation = :hold))
end

@testset "Arithmetic, broadcasting, and units" begin
    t = [0.0, 0.5, 1.0]
    a = Series(t, [1.0, 2.0, 3.0]; name = "a", unit = "V", dt = 0.5, events = [Event(0.5, "ea")])
    b = Series(t, [4.0, 5.0, 6.0]; name = "b", unit = "V", dt = 0.5, events = [Event(1.0, "eb")])

    # Direct arithmetic
    @test (+a).value == [1.0, 2.0, 3.0] && (+a).unit == "V" && (+a).name == "a"
    @test (-a).value == [-1.0, -2.0, -3.0] && (-a).unit == "V" && (-a).name == "a"
    @test (2a).value == [2.0, 4.0, 6.0] && (2a).unit == "V" && (2a).name == "a" && (2a).dt === 0.5
    @test (a * 3).value == [3.0, 6.0, 9.0] && (a * 3).unit == "V"
    @test (a / 2).value == [0.5, 1.0, 1.5] && (a / 2).unit == "V"
    @test (2 \ a).value == [0.5, 1.0, 1.5] && (2 \ a).unit == "V"

    apb = a + b
    @test apb.value == [5.0, 7.0, 9.0] && apb.unit == "V" && apb.name == "" && apb.dt === 0.5
    @test events(apb) == [Event(0.5, "ea"), Event(1.0, "eb")]
    @test (a - b).value == [-3.0, -3.0, -3.0] && (a - b).unit == "V"
    @test (a + a).name == "a" && (a + a).value == [2.0, 4.0, 6.0]
    @test (a + b + a).value == [6.0, 9.0, 12.0] && (a + b + a).unit == "V"

    # Callable broadcasting s.(ts) keeps working alongside elementwise broadcasting
    @test a.([0.0, 0.25, 0.5, 1.0]) == [1.0, 1.5, 2.0, 3.0]
    @test a.(0.0:0.5:1.0) == [1.0, 2.0, 3.0]
    @test a.((0.0, 0.5, 1.0)) == (1.0, 2.0, 3.0)
    @test a.(0.25) === 1.5

    # Elementwise broadcasting
    sa = sin.(a)
    @test sa isa Series && sa.value == sin.([1.0, 2.0, 3.0]) && sa.unit === nothing && sa.name == "a"
    ab = abs.(a .- 2)
    @test ab isa Series && ab.value == [1.0, 0.0, 1.0] && ab.unit == "V" && ab.name == "a"
    @test (.-a).value == [-1.0, -2.0, -3.0] && (.-a).unit == "V"
    @test (2 .* a .+ 3 .* b).value == [14.0, 19.0, 24.0] && (2 .* a .+ 3 .* b).unit == "V"
    @test (a .> 1.5).value == [false, true, true] && (a .> 1.5).unit === nothing
    @test clamp.(a, 1.5, 2.5).value == [1.5, 2.0, 2.5] && clamp.(a, 1.5, 2.5).unit == "V"
    @test ifelse.(a .> 1.5, a, b).value == [4.0, 2.0, 3.0] && ifelse.(a .> 1.5, a, b).unit == "V"
    @test max.(a, b).value == [4.0, 5.0, 6.0] && max.(a, b).unit == "V"
    @test min.(a, 2.0).value == [1.0, 2.0, 2.0] && min.(a, 2.0).unit == "V"

    # Unit rules: * and / combine and cancel cleanly
    f_N = Series(t, [2.0, 4.0, 6.0]; unit = "N")
    d_m = Series(t, [3.0, 2.0, 1.0]; unit = "m")
    dt_s = Series(t, [1.0, 2.0, 4.0]; unit = "s")
    u_none = Series(t, [10.0, 20.0, 30.0])

    work = f_N .* d_m
    @test work.value == [6.0, 8.0, 6.0] && work.unit == "N·m"
    vel = d_m ./ dt_s
    @test vel.value == [3.0, 1.0, 0.25] && vel.unit == "m/s"
    @test (d_m ./ d_m).unit === nothing
    @test (vel .* dt_s).unit == "m"
    @test (dt_s .* vel).unit == "m"
    @test (work ./ d_m).unit == "N"
    @test (work ./ f_N).unit == "m"
    @test (work ./ work).unit === nothing
    freq = 1 ./ dt_s
    @test freq.value == [1.0, 0.5, 0.25] && freq.unit == "1/s"
    @test (freq .* dt_s).unit === nothing
    acc = vel ./ dt_s
    @test acc.unit == "m/(s·s)"
    @test (acc .* dt_s).unit == "m/s"
    @test (f_N .* u_none).unit == "N"
    @test (u_none .* f_N).unit == "N"
    @test (d_m ./ u_none).unit == "m"
    @test (u_none ./ dt_s).unit == "1/s"
    @test (d_m .^ 2).unit == "m·m" && (d_m .^ 2).value == [9.0, 4.0, 1.0]
    @test (d_m .^ 1).unit == "m"
    @test (d_m .^ 0).unit === nothing
    @test (dt_s .^ -1).unit == "1/s"
    @test (vel .^ -1).unit == "s/m"
    @test ((f_N .* d_m) .+ Series(t, [1.0, 1.0, 1.0]; unit = "N·m")).unit == "N·m"

    # Unit mismatch errors on + and - (both direct and broadcasted)
    @test_throws ArgumentError f_N + d_m
    @test_throws ArgumentError f_N - d_m
    @test_throws ArgumentError f_N .+ d_m
    @test_throws ArgumentError f_N .- d_m
    @test_throws ArgumentError f_N + u_none
    @test_throws ArgumentError u_none - f_N
    @test_throws ArgumentError 2 .* f_N .+ d_m
    @test_throws ArgumentError max.(f_N, d_m)
    @test_throws ArgumentError ifelse.(f_N .> 0, f_N, d_m)

    # Time mismatch errors mention synchronize
    s_other_len = Series([0.0, 1.0], [1.0, 2.0]; unit = "V")
    s_other_t = Series([0.0, 0.4, 1.0], [1.0, 2.0, 3.0]; unit = "V")
    for op in (
        () -> a + s_other_len,
        () -> a - s_other_t,
        () -> a .+ s_other_len,
        () -> a .* s_other_t,
        () -> a ./ s_other_len,
        () -> sin.(a .+ s_other_t),
    )
        err = try op(); nothing catch e; e end
        @test err isa ArgumentError
        @test occursin("synchronize", err.msg)
    end

    # Synchronize then add workflow
    a_sync, o_sync = synchronize(a, s_other_t; on = :union)
    sum_sync = a_sync + o_sync
    @test sum_sync.t == [0.0, 0.4, 0.5, 1.0] && sum_sync.unit == "V"

    # Missing values, held series, vector and matrix series
    smis = Series(t, [1.0, missing, 3.0]; unit = "V")
    @test isequal((smis + a).value, [2.0, missing, 6.0])
    @test isequal((2 * smis).value, [2.0, missing, 6.0])
    @test isequal(sin.(smis).value, [sin(1.0), missing, sin(3.0)])

    sv = Series(t, [1.0 2.0; 3.0 4.0; 5.0 6.0]; unit = "m", labels = ["x", "y"])
    @test (2sv).value == [2.0 4.0; 6.0 8.0; 10.0 12.0] && (2sv).labels == ["x", "y"]
    @test (sv .+ sv).value == [2.0 4.0; 6.0 8.0; 10.0 12.0] && (sv .+ sv).labels == ["x", "y"]
    @test (sv .* u_none).value == [10.0 20.0; 60.0 80.0; 150.0 180.0] && (sv .* u_none).unit == "m"
    @test (sv .* [1.0 10.0]).value == [1.0 20.0; 3.0 40.0; 5.0 60.0] && (sv .* [1.0 10.0]).unit == "m"

    arr3 = reshape(collect(1.0:12.0), 3, 2, 2)
    s3 = Series(t, arr3; unit = "N")
    @test (s3 + s3).value == 2 .* arr3 && (s3 + s3).unit == "N"
    @test abs.(s3 .- 5).value == abs.(arr3 .- 5) && abs.(s3 .- 5).unit == "N"

    # Incompatible start dates error
    s_d1 = Series(t, [1.0, 2.0, 3.0]; start = DateTime(2026, 12, 14, 9))
    s_d2 = Series(t, [1.0, 2.0, 3.0]; start = DateTime(2026, 12, 15, 9))
    @test_throws ArgumentError s_d1 + s_d2
    @test_throws ArgumentError s_d1 .+ s_d2
end

@testset "Signed zero is one time in Series operations" begin
    for z in (-0.0, 0.0)
        s = Series([-1, z, z, 1], [1, 2, 4, 8])
        other = Series([-1, -z, 1], [10, 20, 30])
        @test findtime(s, -z; side = :left) == 2
        @test findtime(s, -z) == 3
        @test window(s, -z, -z).value == [2, 4]
        @test resample(s, [-z]).value == [4]
        @test resample(s, [-z, -z]).value == [2, 4]
        @test resample(s, [-z, -z, -z]).value == [2, 2, 4]
        a, b = synchronize(s, other; on = :union)
        @test a.t == b.t == [-1, 0, 0, 1]
        @test a.value == [1, 2, 4, 8] && b.value == [10, 20, 20, 30]
        a, b = synchronize(s, other; on = :intersect)
        @test a.t == b.t == [-1, 0, 1]
        @test a.value == [1, 4, 8] && b.value == [10, 20, 30]
    end
end

@testset "Bit-for-bit s(t) against table_at" begin
    # Series path of the shared toolkit lookup, with held endpoints.
    function cpp_table_at(ts::Vector{Float64}, vs::Vector{Float64}, interp::Symbol, t::Float64)
        isempty(ts) && return 0.0
        (isnan(t) || t < ts[1]) && return vs[1]
        t >= ts[end] && return vs[end]
        k = searchsortedlast(ts, t; lt = <)
        (interp === :hold || t == ts[k]) && return vs[k]
        vs[k] + (t - ts[k]) * (vs[k + 1] - vs[k]) / (ts[k + 1] - ts[k])
    end

    # Linear, held, equal-time events (start, interior, end), outside bounds, NaN, ±Inf
    cases = [
        ("interior event pair", [0.13, 0.37, 0.37, 0.61, 0.83], [0.1, -2.3, 4.7, -1.1, 3.3]),
        ("start & end event pairs", [0.0, 0.0, 0.5, 1.0, 1.0], [1.25, -3.5, 2.75, 4.125, -0.875]),
        ("single row", [0.5], [3.141592653589793]),
    ]
    queries = Float64[-Inf, -1.0, 0.0, 0.05, 0.13, 0.25, 0.37, 0.49, 0.5, 0.61, 0.72, 0.83, 1.0, 2.5, Inf, NaN]
    for (_, ts, vs) in cases, interp in (:linear, :hold)
        s = Series(ts, vs; interpolation = interp)
        for q in queries
            @test reinterpret(UInt64, s(q)) == reinterpret(UInt64, cpp_table_at(ts, vs, interp, q))
        end
    end

    # Live station.wasm module's table_at (Tank.pst echoes its table input on output 3, C[3,1]=0, D[3,1]=1)
    if HAVE_STATIONS
        tank = Station(station_path("Tank"); p = (x0 = 0.2, tau = 1, d = 0.5))
        _, _, C, D = matrices(tank)
        @test C[3, 1] == 0.0 && D[3, 1] == 1.0

        # Non-trivial decimal rows starting after t=0 and ending before duration=1 to cover before, interior, and after
        for (rows_t, rows_v) in [
            ([0.13, 0.37, 0.61, 0.83], [0.1, -2.3, 4.7, 3.3]),
            ([0.5], [3.141592653589793]),
        ]
            for interp in (:linear, :hold)
                r = simulate(tank; u = (t = rows_t, u = rows_v, interpolation = interp), duration = 1.0, dt = 0.03)
                s = Series(rows_t, rows_v; interpolation = interp)
                @test all(i -> reinterpret(UInt64, r.y[i, 3]) == reinterpret(UInt64, s(r.t[i])), eachindex(r.t))
            end
        end
    end
end
