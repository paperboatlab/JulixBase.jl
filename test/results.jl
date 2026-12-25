# What the fixtures can't hold of a results file: the marks a change leaves, a log written as the run goes on, the
# secrets left out, and events and parameters that come in several calls.

using Dates: Dates, DateTime
using JulixBase: ResultsWriter, PbrTime, abort!, add_source!, check_part, edit_marks, is_edited, read_part, read_pbr,
    rewrite_results, write_events!, write_log!, write_parameters!, write_table!

const MADE = (created = PbrTime("2026-12-09T14:42:09Z"), origin = (app = "script", engine_version = "julia 1.11"))

@testset "results: a change leaves a mark" begin
    mktempdir() do tmp
        path = joinpath(tmp, "run.pbr")
        save_results(path, (t = [0.0, 1.0], x = [1.0, 2.0]); manifest = MADE, title = "Run")
        r = load_results(path)
        @test isempty(r.edits) && !r.edited && r.manifest["version"] == "1.0"
        table, view = read_part(read_pbr(path), "tables/main.csv"), (name = "All", mode = "time", signals = ["x"], x = [0, 1])

        rewrite_results(path, path; title = "Renamed", note = "a better name")
        rewrite_results(path, path; add_view = view, title = "Again", app_version = "2")
        r = load_results(path)
        @test r.title == "Again" && r.views[1]["x"] == [0.0, 1.0] && !r.edited && isempty(r.unknown) && r.manifest["version"] == "1.1"
        mark = only(r.edits)  # changes in a row by one app and one person are one mark, which keeps the oldest values
        @test [mark[k] for k in ("app", "app_version", "what", "summary", "note", "undo", "undoable")] ==
              ["script", "2", "meta", "Changed title, views", "a better name", "edits/1.ndjson", true]
        @test occursin(r"^(unknown|[^@]+@[^@]+)$", mark["by"]) && startswith(mark["via"], haskey(ENV, "PAPERBOAT_PBR") ? "paperboatd " : "JulixBase $(pkgversion(JulixBase))")
        @test abs(Dates.now(Dates.UTC) - DateTime(mark["at"])) < Dates.Minute(5)
        c = read_pbr(path)
        @test String(read_part(c, "edits/1/manifest.toml")) == "absent = [\"results.view\"]\ntitle = \"Run\"\n"
        @test read_part(c, "tables/main.csv") == table

        rewrite_results(path, path; views = [], description = "", app = "julix")  # another app's is a mark of its own
        r = load_results(path)
        @test isempty(r.views) && !haskey(r.manifest["results"], "view")
        @test [(m["n"], m["app"], m["summary"]) for m in r.edits] == [(1, "script", "Changed title, views"), (2, "julix", "Changed views")]
        @test all(==(:ok), values(r.hashes))

        before = read(path)
        rewrite_results(path, path; title = "Again", description = "", views = [])  # nothing changes: nothing is written
        @test read(path) == before
        rewrite_results(path, joinpath(tmp, "copy.pbr"); title = "Again")
        @test length(load_results(joinpath(tmp, "copy.pbr")).edits) == 2

        w = ResultsWriter(joinpath(tmp, "live.pbr"), MADE)
        @test_throws "still being written" rewrite_results(joinpath(tmp, ".live.pbr.writing"), joinpath(tmp, "b.pbr"); title = "x")
        abort!(w)
    end
end

@testset "results: which marks count" begin
    function marks(edits...)
        found = edit_marks(Dict("edit" => [e["what"] == "subset" ? e : merge(e, Dict("undo" => "u")) for e in edits]))
        [(m["in_force"], m["undoable"]) for m in found], is_edited(found)
    end
    what(w) = Dict{String, Any}("what" => w)
    undo(n) = Dict{String, Any}("what" => "undo", "undoes" => n)
    data, meta, subset = what("data"), what("meta"), what("subset")
    @test marks() == ([], false)
    @test marks(data) == ([(true, true)], true)
    @test marks(subset) == ([(true, false)], true)
    @test marks(what("something newer")) == ([(true, true)], true)
    @test marks(data, meta) == ([(true, false), (true, true)], true)
    @test marks(data, undo(1)) == ([(false, false), (true, true)], false)
    @test marks(data, undo(1), undo(2)) == ([(true, true), (false, false), (true, true)], true)
    @test marks(meta, data, undo(2)) == ([(true, true), (false, false), (true, true)], false)
    @test isempty(edit_marks(Dict("edit" => "x")))
end

@testset "results: a log written as the run goes on" begin
    mktempdir() do tmp
        function written(lines)
            path, most = joinpath(tmp, "$lines.pbr"), 0
            w = ResultsWriter(path, MADE)
            for i in 0:700:lines-1
                write_log!(w, [(wall = "2026-12-09T14:42:$(10 + n ÷ 1000)Z", level = "info", text = "line $n") for n in i:min(lines, i + 700)-1])
                most = max(most, countlines(joinpath(tmp, ".$lines.pbr.writing", "log.csv")))
            end
            close(w)
            @test most <= 1 + 10_000 + 2_001  # its file stays near its final size
            load_results(path).log
        end
        whole = written(11_000)
        @test length(whole) == 11_000 && whole[10_001].text == "line 10000"
        cut = written(14_500)
        @test length(cut) == 11_001
        @test isequal(cut[10_001], (wall = "2026-12-09T14:42:20Z", t = missing, level = "info", source = "log", text = "3500 lines left out"))
        @test [cut[i].text for i in (10_000, 10_002, 11_001)] == ["line 9999", "line 13500", "line 14499"]
    end
end

@testset "results: secrets are left out" begin
    # made of pieces, so that no scanner takes this file for a leak; the cases of the C++ library (paperboat's tests/pbr_test.cpp)
    token, model = "ghp_" * "Example0Example0Example0", "sk-" * "proj-Example0Example0Example0"
    head, tail = "-----BEGIN " * "PRIVATE KEY-----", "-----END " * "PRIVATE KEY-----"
    body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASC"
    kept = ["a task-scheduler-of-the-controller-model ran", "token=3 of 8", "if password == nil", "Bearer of news",
            "see https://example.org:8080/a@b", "secret=false", "é = \"password\"",
            "the npm_config_registry_and_some_other_long_setting_name is set", "class sk-spinner-wave-rect-1-animation"]
    removed = ["cloning with $token now" => "cloning with [removed] now",
               "PGPASSWORD=\"two words\" psql" => "PGPASSWORD=\"[removed]\" psql",
               "git clone https://someone:letmein@example.org/x.git" => "git clone https://someone:[removed]@example.org/x.git",
               "Authorization: Bearer abcdefghij0123456789.xyz" => "Authorization: Bearer [removed]"]
    said(second, text) = (wall = "2026-12-09T14:42:1$(second)Z", level = "info", source = "script", text = text)
    mktempdir() do tmp
        path = joinpath(tmp, "a.pbr")
        w = ResultsWriter(path, merge(MADE, (results = (solver = (name = "Dopri5", options = "password=hunter2 verbose"),),)))
        write_log!(w, [[said(0, t) for t in kept]; [said(1, t) for t in first.(removed)];
                       said(3, head); said(3, body); said(3, "another block's output, in between")])
        write_log!(w, [said(4, body), said(4, tail), said(4, "after the key")])  # the key goes on into the next call
        write_parameters!(w, [(kind = "setting", name = "llm.api_key", value = "anything at all"),
                              (kind = "setting", name = "note", value = "use $model")])
        write_parameters!(w, [(kind = "variable", name = "k", value = 2.0)])
        add_source!(w, "models/run.jl", "key = \"$token\"\n"; role = "script")
        add_source!(w, "models/clean.jl", "password = readline()\n")
        close(w; form = :folder)

        for (base, _, names) in walkdir(path), name in names
            text = read(joinpath(base, name), String)
            for secret in (token, model, body, "two words", "letmein", "hunter2", "abcdefghij0123456789", "anything at all")
                @test !occursin(secret, text)
            end
        end
        r = load_results(path)
        @test [e.text for e in r.log] ==
              [kept; last.(removed); "[removed]"; "[removed]"; "another block's output, in between"; "[removed]"; "[removed]";
               "after the key"; "models/run.jl not copied: it holds what looks like a secret";
               "8 secrets removed"]  # the solver's, five in the log, two parameters
        @test r.log[end].wall == "2026-12-09T14:42:11Z" && r.log[end].source == "log"
        @test [p.value for p in r.parameters] == ["[removed]", "use [removed]", "2"]
        @test r.solver["options"] == "password=[removed] verbose"
        @test [get(s, "copied", nothing) for s in r.sources] == [nothing, "sources/models/clean.jl"]
    end
end

@testset "results: a value removed for its name is followed" begin
    key = "k3y-" * "7f2a9c1e4b"  # made of pieces, so that no scanner takes this file for a leak
    mktempdir() do tmp
        path = joinpath(tmp, "a.pbr")
        signals = [(id = i, table = "main", type = "text") for i in ("state", "api_token")]
        w = ResultsWriter(path, merge(MADE, (results = (table = [(id = "main", kind = "changes")], signal = signals),)))
        # a cell looked at before the value was known is looked at again, though it is the same
        write_table!(w, "main", (t = [0.0, 1.0, 2.0], state = fill("x $key", 3), api_token = ["letters-only", key, key]))
        close(w; form = :folder)
        @test readlines(joinpath(path, "tables", "main.csv")) ==
              ["t,state,api_token", "0,x $key,[removed]", "1,x $key,[removed]", "2,x [removed],[removed]"]
    end
    followed = JulixBase.Followed()
    for value in [["tok-$(lpad(i, 4, '0'))-abc" for i in 0:39]; "abc12345"; "abc12345xyz"; "letters-only"; "12345678"; "a1b2c3"]
        JulixBase.note!(followed, value)
    end
    @test followed.count == 42  # from 8 characters, with a letter and a digit
    text, n = JulixBase.take_followed(followed, Vector{UInt8}("x abc12345xyz abc12345 tok-0031-abc letters-only 12345678 a1b2c3"))
    @test (String(text), n) == ("x [removed] [removed] [removed] letters-only 12345678 a1b2c3", 3)  # the longest first
end

@testset "results: events that name a signal after some that do not" begin
    mktempdir() do tmp
        path = joinpath(tmp, "a.pbr")
        w = ResultsWriter(path, MADE)
        write_table!(w, "main", (t = [0.0], x = [2.0]))
        write_events!(w, [(t = 0.0, kind = "mode", name = "a, b")])
        write_events!(w, (e for e in [(t = 0.5, kind = "when", name = "step", signal = "x")]))
        @test read_pbr(joinpath(tmp, ".a.pbr.writing")).kind_version == "1.1"  # said before the column is there
        write_events!(w, [Event(1.0, "stop"; kind = "stop")])
        close(w)
        r = load_results(path)
        @test r.manifest["kind_version"] == "1.1"
        @test isequal([(e.name, e.signal) for e in r.events], [("a, b", missing), ("step", "x"), ("stop", missing)])
    end
end

@testset "results: a number given as text is spelt as its type" begin
    mktempdir() do tmp
        path = joinpath(tmp, "a.pbr")
        save_results(path, (t = [0.0],); manifest = MADE, parameters = [
            (kind = "parameter", name = "a", value = "1.50", type = "f64"), (kind = "parameter", name = "b", value = 3),
            (kind = "parameter", name = "c", value = true), (kind = "parameter", name = "d", value = nothing)])
        @test isequal([(p.value, p.type) for p in load_results(path).parameters], [("1.5", "f64"), ("3", "i64"), ("1", "bool"), (missing, "text")])
    end
end
