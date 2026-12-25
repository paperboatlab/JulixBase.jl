# Phase 4 tests: Series in .pbr (Results 1.1, save_results for Series & collections,
# bit-for-bit round-trips, table kind selection and the 1.0 fallback).

using Dates: DateTime
using OrderedCollections: OrderedDict
using JulixBase: read_pbr, read_part, ResultsWriter, write_table!, write_events!, PbrTime,
                 format_time, parse_double, format_double

function _same_bits_array(a::AbstractArray, b::AbstractArray)
    size(a) == size(b) || return false
    for (x, y) in zip(a, b)
        if x === missing || y === missing
            (x === missing && y === missing) || return false
        elseif x isa Float64 && y isa Float64
            if isnan(x)
                isnan(y) || return false
            else
                reinterpret(UInt64, x) == reinterpret(UInt64, y) || return false
            end
        else
            isequal(x, y) || return false
        end
    end
    true
end

function _same_series_bits(a::Series, b::Series)
    a.name == b.name &&
        a.unit == b.unit &&
        a.interpolation == b.interpolation &&
        isequal(a.events, b.events) &&
        a.start == b.start &&
        a.labels == b.labels &&
        isequal(a.dt, b.dt) &&
        a.description == b.description &&
        _same_bits_array(a.t, b.t) &&
        _same_bits_array(a.value, b.value)
end

@testset "series in .pbr: Results 1.1 rules & lowest kind_version" begin
    mktempdir() do tmp
        # Plain scalar Series (no labels, no start, no events) -> kind_version 1.0
        s_plain = Series([0.0, 0.25, 0.75], [1.0, -0.0, NaN];
                         name = "x", unit = "m", description = "Plain scalar")
        p10 = joinpath(tmp, "plain10.pbr")
        save_results(p10, s_plain)
        r10 = load_results(p10)
        @test r10.manifest["kind_version"] == "1.0"
        @test isempty(r10.unknown) && all(==(:ok), values(r10.hashes))
        @test r10.tables["main"]["kind"] == "variable"
        @test !haskey(r10.container.parts, "events.csv")
        @test _same_series_bits(r10["x"], s_plain)

        # Plain scalar Series with run-wide events only -> still 1.0 and 5-column events.csv
        p10_ev = joinpath(tmp, "plain10_ev.pbr")
        save_results(p10_ev, s_plain; events = [Event(0.5, "mark"; kind = "when", note = "global")])
        r10_ev = load_results(p10_ev)
        @test r10_ev.manifest["kind_version"] == "1.0"
        ev_text = String(read_part(r10_ev.container, "events.csv"))
        @test startswith(ev_text, "t,kind,name,value,note\n")
        @test !occursin(",signal", first(split(ev_text, '\n')))
        @test r10_ev["x"].events == [Event(0.5, "mark"; kind = "when", note = "global")]

        # Signal with labels -> kind_version 1.1, CSV headers stay id[1], id[2], ...
        s_vec = Series([0.0, 0.5, 1.0], [1.0 2.0 3.0; 4.0 5.0 6.0; 7.0 8.0 9.0];
                       name = "pos", unit = "m", labels = ["x", "y", "z"], dt = 0.5)
        p_lbl = joinpath(tmp, "labels.pbr")
        save_results(p_lbl, s_vec)
        r_lbl = load_results(p_lbl)
        @test r_lbl.manifest["kind_version"] == "1.1"
        @test r_lbl.tables["main"]["kind"] == "fixed" && r_lbl.tables["main"]["dt"] == 0.5
        @test r_lbl.signals["pos"]["shape"] == [3] && r_lbl.signals["pos"]["labels"] == ["x", "y", "z"]
        csv_hdr = first(split(String(read_part(r_lbl.container, "tables/main.csv")), '\n'))
        @test csv_hdr == "t,pos[1],pos[2],pos[3]"
        @test _same_series_bits(r_lbl["pos"], s_vec)

        # Signal with start_date -> kind_version 1.1, RFC 3339 UTC timestamp (whole seconds & ms)
        s_dated = Series([0.0, 1.0], [293.15, 294.5];
                         name = "temp", unit = "K", start = DateTime(2026, 12, 14, 9, 0, 0))
        p_dated = joinpath(tmp, "dated.pbr")
        save_results(p_dated, s_dated)
        r_dated = load_results(p_dated)
        @test r_dated.manifest["kind_version"] == "1.1"
        @test r_dated.signals["temp"]["start_date"] == PbrTime("2026-12-14T09:00:00Z")
        @test _same_series_bits(r_dated["temp"], s_dated)

        s_ms = Series([0.0, 0.1], [1.0, 2.0]; name = "fast", start = DateTime(2026, 12, 14, 9, 30, 15, 250), dt = 0.1)
        p_ms = joinpath(tmp, "dated_ms.pbr")
        save_results(p_ms, s_ms)
        r_ms = load_results(p_ms)
        @test r_ms.signals["fast"]["start_date"] == PbrTime("2026-12-14T09:30:15.250Z")
        @test _same_series_bits(r_ms["fast"], s_ms)

        # Single-pass iterator passed to write_events! must not lose rows
        p_iter = joinpath(tmp, "iter_events.pbr")
        w = ResultsWriter(p_iter)
        write_table!(w, "main", OrderedDict("t" => [0.0, 1.0], "u" => [0.0, 1.0]))
        ev_gen = (e for e in [
            (t = 0.25, kind = "mode", name = "a", value = "1", note = nothing, signal = "u"),
            (t = 0.75, kind = "stop", name = "end", value = nothing, note = "done", signal = nothing),
        ])
        write_events!(w, ev_gen)
        close(w)
        r_iter = load_results(p_iter)
        @test r_iter.manifest["kind_version"] == "1.1"
        @test length(r_iter.events) == 2
        @test r_iter.events[1].signal == "u" && r_iter.events[2].signal === missing

        # Explicit kind_version = "1.0" with 1.1 features must be refused
        @test_throws PbrError ResultsWriter(joinpath(tmp, "bad10_lbl.pbr"),
            (kind_version = "1.0", results = (signal = [(id = "p", table = "main", shape = [2], labels = ["a", "b"])],)))
        @test_throws PbrError ResultsWriter(joinpath(tmp, "bad10_sd.pbr"),
            (kind_version = "1.0", results = (signal = [(id = "t1", table = "main", start_date = PbrTime("2026-12-14T09:00:00Z"))],)))
        w_bad = ResultsWriter(joinpath(tmp, "bad10_ev.pbr"), (kind_version = "1.0",))
        try
            write_table!(w_bad, "main", OrderedDict("t" => [0.0], "u" => [1.0]))
            @test_throws PbrError write_events!(w_bad, [(t = 0.0, kind = "mode", name = "a", signal = "u")])
        finally
            JulixBase.abort!(w_bad)
        end
    end
end

@testset "series in .pbr: round-trips, table kinds & shared time bases" begin
    mktempdir() do tmp
        # Matrix series (N×2×2) with labels, missing values, special doubles, dated, dt
        arr = Array{Union{Missing, Float64}, 3}(undef, 3, 2, 2)
        arr[1, :, :] = [1.0 -0.0; 1e-7 1e21]
        arr[2, :, :] = [missing 2.5; Inf -Inf]
        arr[3, :, :] = [NaN 0.1; -3.25 missing]
        s_mat = Series([0.0, 0.25, 0.5], arr;
                       name = "R", unit = "1", interpolation = :linear,
                       start = DateTime(2026, 12, 14, 9, 0, 0),
                       labels = ["r11", "r12", "r21", "r22"],
                       dt = 0.25, description = "Rotation matrix")
        p_mat = joinpath(tmp, "mat.pbr")
        save_results(p_mat, s_mat)
        r_mat = load_results(p_mat)
        @test r_mat.manifest["kind_version"] == "1.1"
        @test r_mat.signals["R"]["shape"] == [2, 2]
        @test r_mat.signals["R"]["labels"] == ["r11", "r12", "r21", "r22"]
        mat_hdr = first(split(String(read_part(r_mat.container, "tables/main.csv")), '\n'))
        @test mat_hdr == "t,\"R[1,1]\",\"R[1,2]\",\"R[2,1]\",\"R[2,2]\""
        @test _same_series_bits(r_mat["R"], s_mat)

        # Held series (changes vs variable vs fixed) & :none interpolation
        s_changes = Series([0.0, 1.0, 2.5], [0.0, 12.0, 6.0];
                           name = "u", unit = "V", interpolation = :hold,
                           events = [
                               Event(1.0, "step"; kind = "mode", value = "high", note = "command step"),
                               Event(2.5, "settle"; kind = "when"),
                           ])
        p_chg = joinpath(tmp, "changes.pbr")
        save_results(p_chg, s_changes)
        r_chg = load_results(p_chg)
        @test r_chg.tables["main"]["kind"] == "changes"
        @test r_chg.signals["u"]["interpolation"] == "hold"
        @test _same_series_bits(r_chg["u"], s_changes)

        # Held series with repeated consecutive values and no dt -> variable
        s_hold_rep = Series([0.0, 0.1, 0.25, 0.5], [1.0, 1.0, 2.0, 2.0];
                            name = "h", interpolation = :hold)
        p_hrep = joinpath(tmp, "hold_var.pbr")
        save_results(p_hrep, s_hold_rep)
        r_hrep = load_results(p_hrep)
        @test r_hrep.tables["main"]["kind"] == "variable"
        @test _same_series_bits(r_hrep["h"], s_hold_rep)

        # :none interpolation + Int64, Bool, String series
        s_int = Series([0.0, 1.0, 2.0], Int64[10, typemax(Int64), -5]; name = "cnt", interpolation = :none)
        s_bool = Series([0.0, 1.0, 2.0], Bool[true, false, true]; name = "ok", interpolation = :hold)
        s_str = Series([0.0, 1.0, 2.0], ["a,b", "", "say \"hi\""]; name = "mode", interpolation = :hold)
        p_types = joinpath(tmp, "typed_series.pbr")
        save_results(p_types, [s_int, s_bool, s_str])
        r_types = load_results(p_types)
        @test length(r_types.tables) == 1  # shared timebase
        @test r_types.tables["main"]["kind"] == "variable"  # mixed :none + :hold
        @test _same_series_bits(r_types["cnt"], s_int)
        @test _same_series_bits(r_types["ok"], s_bool)
        @test _same_series_bits(r_types["mode"], s_str)

        # Multi-series collection matching Stage 1 read/results/series (shared timebase + changes + events)
        s_pos = Series([0.0, 0.5, 1.0, 1.5], [0.0 1.0 2.0; 0.25 1.1 2.05; 0.5 1.2 2.1; 0.75 1.3 2.15];
                       name = "pos", unit = "m", labels = ["x", "y", "z"], dt = 0.5)
        s_temp = Series([0.0, 0.5, 1.0, 1.5], [293.15, 294.5, 296.25, 295.75];
                        name = "temp", unit = "K", start = DateTime(2026, 12, 14, 9, 0, 0), dt = 0.5,
                        events = [Event(1.5, "peak"; kind = "crossing", note = "above limit")])
        run_ev = [Event(3.0, "stop"; kind = "stop", note = "stop time reached")]

        for (label, coll) in [
            ("vector", [s_changes, s_pos, s_temp]),
            ("namedtuple", (; u = s_changes, pos = s_pos, temp = s_temp)),
            ("dict", OrderedDict("u" => s_changes, "pos" => s_pos, "temp" => s_temp)),
            ("pairs", ["u" => s_changes, "pos" => s_pos, "temp" => s_temp]),
            ("tuple", (s_changes, s_pos, s_temp)),
        ]
            p = joinpath(tmp, "coll_$label.pbr")
            save_results(p, coll; events = run_ev)
            r = load_results(p)
            @test r.manifest["kind_version"] == "1.1"
            @test length(r.tables) == 2
            @test r.tables["main"]["kind"] == "changes"
            @test r.tables["main2"]["kind"] == "fixed" && r.tables["main2"]["dt"] == 0.5
            @test r.signals["pos"]["table"] == "main2" && r.signals["temp"]["table"] == "main2"
            # Verify CSV parts match Stage 1 write/series fixture byte-for-byte
            stage1 = joinpath(FIXTURES, "write", "series", "folder")
            @test read_part(r.container, "tables/main.csv") == read(joinpath(stage1, "tables", "cmd.csv"))
            @test read_part(r.container, "tables/main2.csv") == read(joinpath(stage1, "tables", "main.csv"))
            @test read_part(r.container, "events.csv") == read(joinpath(stage1, "events.csv"))
            @test r["u"].events == [s_changes.events; run_ev]
            @test r["pos"].events == run_ev
            @test r["temp"].events == [s_temp.events; run_ev]
            @test _same_bits_array(r["u"].value, s_changes.value)
            @test _same_bits_array(r["pos"].value, s_pos.value)
            @test _same_bits_array(r["temp"].value, s_temp.value)
            @test r["pos"].labels == ["x", "y", "z"]
            @test r["temp"].start == DateTime(2026, 12, 14, 9, 0, 0)
        end

        # Unnamed single series falls back to id = "value"
        s_anon = Series([0.0, 1.0], [3.0, 4.0])
        p_anon = joinpath(tmp, "anon.pbr")
        save_results(p_anon, s_anon)
        @test keys(load_results(p_anon)) == ["value"]

        # Validation errors
        @test_throws PbrError save_results(joinpath(tmp, "empty.pbr"), Series[])
        @test_throws PbrError save_results(joinpath(tmp, "dup.pbr"), [s_changes, s_changes])
        @test_throws PbrError save_results(joinpath(tmp, "bad_t.pbr"), Series([0.0], [1.0]; name = "t"))
        @test_throws PbrError save_results(joinpath(tmp, "bad_brk.pbr"), Series([0.0], [1.0]; name = "a[1]"))
        @test_throws PbrError save_results(joinpath(tmp, "bad_sc_lbl.pbr"), Series([0.0], [1.0]; name = "x", labels = ["x"]))
        @test_throws PbrError save_results(joinpath(tmp, "bad_empty_lbl.pbr"), Series([0.0], [1.0 2.0]; name = "v", labels = ["x", ""]))
        @test_throws PbrError save_results(joinpath(tmp, "anon_multi.pbr"), [s_anon, s_anon])
    end
end
