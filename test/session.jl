# Results files in a session: the fixtures and the tests of the library alone (pbr.jl, results.jl, series_pbr.jl) again
# through a session's socket to the pbr service (paperboat's docs/pbr/api.md 1.1), then what only a session has: the
# same code's file in one and alone, a folder that is only read, an app's own folder, a service that goes.
#
#     JULIXBASE_PBR_BIN=<paperboat>/build julia --project=. -e 'using Pkg; Pkg.test()'
#
# The session is a lease of a paperboatd of the test's own, from that build. Without JULIXBASE_PBR_BIN they are skipped.

module InSession

using Test, JSON3, JulixBase, Tables
using Sockets: Sockets
using Dates: DateTime
using OrderedCollections: OrderedDict
using JulixBase: PbrTime, ResultsWriter, SentFile, ServicePart, add_source!, edit_marks, open_table, read_part, read_pbr,
    rewrite_results, write_events!, write_log!, write_parameters!, write_table!

const BIN = get(ENV, "JULIXBASE_PBR_BIN", "")
const RUNTIME = """
name = "waits"
version = "0.1.0"
protocol = "paperboat-runtime/0"
modes = ["exec"]
[native]
requires = "sh"
"""
const MADE = (created = PbrTime("2026-12-09T14:42:09Z"), origin = (app = "script", engine_version = "julia 1.11"))
const TABLE = (t = [0.0], x = [1.0])

struct Session
    project::String
    work::String
    socket::String
    daemon::Base.Process
end

function until(is_so, log)
    timedwait(is_so, 15; pollint = 0.05) == :ok || error("paperboatd: " * read(log, String))
end

# A lease on a project and a work folder of its own, in `f(session)`
function with_session(f; readonly = false)
    dir = realpath(mktempdir())
    project, work, home, run_, log = joinpath.(dir, ("project", "work", "home", "run", "log"))
    foreach(mkpath, (project, work, run_, joinpath(home, "runtimes")))
    write(joinpath(home, "runtimes", "waits.runtime.toml"), RUNTIME)
    control = joinpath(run_, "control.sock")
    env = ("PAPERBOAT_PBR" => nothing, "PAPERBOAT_HOME" => home, "PAPERBOAT_BACKENDS" => "native")
    daemon = run(pipeline(addenv(`$(joinpath(BIN, "paperboatd")) --socket $control --state $(joinpath(dir, "state")) --idle-exit 0`, env...);
                          stdin = devnull, stdout = log, stderr = log); wait = false)
    wire = nothing
    try
        until(() -> ispath(joinpath(run_, "pbr.sock")), log)
        wire = Sockets.connect(control)
        lease = Dict("runtime" => "waits", "mode" => "exec", "project" => project, "work" => work, "readonly" => readonly,
                     "command" => ["sh", "-c", "printf %s \"\$PAPERBOAT_PBR\" >pbr.tmp; mv pbr.tmp pbr; exec sleep 600"])
        println(wire, JSON3.write(Dict("id" => 1, "op" => "acquire", "args" => lease)))
        while (said = JSON3.read(readline(wire)); get(said, :id, nothing) != 1) end
        said.ok || error(said.error)
        until(() -> ispath(joinpath(work, "pbr")), log)
        f(Session(project, work, read(joinpath(work, "pbr"), String), daemon))
    finally
        wire === nothing || close(wire)
        kill(daemon)
        wait(daemon)
        rm(dir; recursive = true, force = true)
    end
end

in_session(f, s::Session) = withenv(f, "PAPERBOAT_PBR" => s.socket)
alone(f) = withenv(f, "PAPERBOAT_PBR" => nothing)
through_service(path) = any(e -> e isa ServicePart, values(read_pbr(path).entries))

# The parts of a file, its marks' time and writer left out: they alone say which way it was written
function parts_of(path)
    c = read_pbr(path)
    text = String(read_part(c, "manifest.toml"))
    for m in edit_marks(c.manifest)
        text = replace(text, "at = $(m["at"].text)" => "at =", "via = \"$(m["via"])\"" => "via =")
    end
    OrderedDict("manifest.toml" => text, (p => String(read_part(c, p)) for p in keys(c.parts))...)
end

# What a person's script may do with a results file
function script(folder)
    path, started = joinpath(folder, "a.pbr"), DateTime(2026, 12, 9, 14, 42, 9, 250)
    w = ResultsWriter(path, (title = "A pendulum, twice", created = started, origin = (app = "script", app_version = "2"),
        results = (signal = [(id = "q", name = "Angle", table = "main", unit = "rad"), (id = "n", table = "main", type = "i64"),
                             (id = "on", table = "main", type = "bool"), (id = "said", table = "main", type = "text"),
                             (id = "p", table = "main", shape = [2])],
                   solver = (name = "rk4", tolerance = 1e-6, steps = 3),
                   run = (status = "ok", started = started, finished = started), x_mine = (c = [0.1, 2, "three"],))))
    rows = open_table(w, "main", ["t", "n", "q", "on", "p[1]", "p[2]", "said"])
    for i in 0:2999
        push!(rows, Any[i / 100, i, sin(i / 100), iseven(i), NaN, -0.0, i == 0 ? missing : "a \"b\", c"])
    end
    write_table!(w, "late", (t = [0.0, 1e300], e = [5e-324, -Inf]))
    add_source!(w, "model.jl", "println(\"a model\")\n"; role = "model")
    add_source!(w, "data.bin", UInt8.(0:255))
    add_source!(w, ".env", "TOKEN=" * "ghp" * "_" * "a1B2"^9 * "\n")
    write_events!(w, [(t = 1.5, kind = "state", name = "on", value = "yes"), (t = Inf, kind = "mark", name = "end")])
    write_parameters!(w, [(name = "k", type = "f64", value = 1.0), (name = "n", value = 3), (name = "g", type = "f64", value = "9.810")])
    write_log!(w, [(wall = started, t = 0.5, level = "info", source = "print", text = "half-way, \"there\"")])
    push!(w.manifest["results"]["signal"], OrderedDict{String, Any}("id" => "never", "table" => "after"))  # it stopped before its table
    w.manifest["results"]["signal"][1]["unit"] = "deg"
    reverse!(w.manifest["results"]["signal"])
    close(w)
    rewrite_results(path, path; title = "The pendulum", add_view = (id = "v1", name = "Both", signals = ["q", "n"]), note = "a \"note\"")
    rewrite_results(path, path; description = "Twice\nover")

    u = Series([0.0, 1.0, 2.5], [0.0, 12.0, 6.0]; name = "u", unit = "V", interpolation = :hold,
               events = [Event(1.0, "step"; kind = "mode", value = "high", note = "a command"), Event(2.5, "settle"; kind = "when")])
    pos = Series([0.0, 0.5, 1.0, 1.5], [0.0 1.0 2.0; 0.25 1.1 2.05; 0.5 1.2 2.1; 0.75 1.3 2.15];
                 name = "pos", unit = "m", labels = ["x", "y", "z"], dt = 0.5)
    temp = Series([0.0, 0.5, 1.0, 1.5], [293.15, 294.5, 296.25, 295.75]; name = "temp", unit = "K", start = DateTime(2026, 12, 14, 9), dt = 0.5)
    save_results(joinpath(folder, "b.pbr"), [u, pos, temp]; title = "Series", description = "Three", manifest = MADE,
                 sources = [(path = "script.jl", text = "save_results(…)\n", role = "script")], events = [Event(3.0, "stop"; kind = "stop")],
                 parameters = [(kind = "parameter", name = "kp", value = 2.5, unit = "1")])
    save_results(joinpath(folder, "c.pbr"), (t = [0.0, 0.5], x = [1.0, missing], ok = [true, false]); units = Dict("x" => "m"), manifest = MADE)
    save_results(joinpath(folder, "d.pbr"), TABLE; manifest = MADE, events = [], form = :folder)
    readdir(folder)
end

if isempty(BIN)
    @info "results files in a session: skipped, JULIXBASE_PBR_BIN names no build of paperboatd"
else
    with_session() do s
        tmp = mkpath(joinpath(s.project, "tmp"))
        fixtures = joinpath(s.project, "fixtures")
        cp(get(ENV, "PBR_FIXTURES", joinpath(@__DIR__, "pbr")), fixtures)
        for (base, dirs, _) in collect(walkdir(joinpath(fixtures, "read"))), d in dirs
            d == "folder" || continue  # the service's files have the ending
            mv(joinpath(base, d), joinpath(base, "folder.pbr"))
            symlink("folder.pbr", joinpath(base, d))
        end

        @testset "in a session: $file" for file in ("pbr.jl", "results.jl", "series_pbr.jl")
            withenv("PAPERBOAT_PBR" => s.socket, "PBR_FIXTURES" => fixtures, "TMPDIR" => tmp) do
                @test through_service(joinpath(fixtures, "read", "results", "made-of", "folder"))
                @test ResultsWriter(joinpath(tmp, "x-$file.pbr"), MADE).w isa SentFile
                include(file)
            end
        end

        @testset "in a session: the same code writes the same bytes in one and alone" begin
            inside, outside = mkpath(joinpath(s.project, "one")), mktempdir()
            @test in_session(() -> script(inside), s) == alone(() -> script(outside)) == ["a.pbr", "b.pbr", "c.pbr", "d.pbr"]
            for (name, writer) in ("a.pbr" => "paperboatd", "b.pbr" => nothing, "c.pbr" => nothing, "d.pbr" => nothing)
                got, want = alone(() -> parts_of(joinpath(inside, name))), alone(() -> parts_of(joinpath(outside, name)))
                @test collect(keys(got)) == collect(keys(want))
                for part in keys(want)
                    @test got[part] == want[part]
                end
                edits = alone(() -> load_results(joinpath(inside, name)).edits)
                @test unique(first(split(m["via"])) for m in edits) == (writer === nothing ? [] : [writer])
            end
        end

        in_session(s) do
            @testset "in a session: a run is shown as it goes" begin
                path = joinpath(tmp, "live.pbr")
                w = ResultsWriter(path, MADE)
                rows = open_table(w, "main", ["t", "x"])
                push!(rows, [0.0, 1.5])
                flush(rows)
                r = load_results(joinpath(tmp, ".live.pbr.writing"))
                @test r.state == "writing" && r["x"].value == [1.5]
                close(w)
                @test isfile(path) && !ispath(joinpath(tmp, ".live.pbr.writing"))
            end

            @testset "in a session: what JSON can't carry is written alone" begin
                for (key, v) in ("x_when" => PbrTime("2026-01-01T00:00:00Z"), "x_bound" => Inf, "kind_version" => "1.0", "created" => "some day")
                    m = JulixBase.as_table(MADE)
                    m[key] = v
                    path = joinpath(tmp, "odd.pbr")
                    w = ResultsWriter(path, m)
                    @test !(w.w isa SentFile)
                    write_table!(w, "main", TABLE)
                    close(w)
                    @test load_results(path).manifest[key] == v
                end
            end

            @testset "in a session: a file elsewhere, or in a hidden folder of one's own" begin
                hidden = mkpath(joinpath(tmp, ".cache"))
                for path in (joinpath(mktempdir(), "a.pbr"), joinpath(hidden, "a.pbr"), joinpath(tmp, ".b.pbr"))
                    save_results(path, TABLE; manifest = MADE)
                    @test load_results(path)["x"].value == [1.0] && !through_service(path)
                end
            end

            @testset "in a session: the work folder, and a folder that isn't there yet" begin
                for path in (joinpath(s.work, "w.pbr"), joinpath(tmp, "new", "deep", "w.pbr"))
                    save_results(path, TABLE; manifest = MADE)
                    @test load_results(path)["x"].value == [1.0] && through_service(path)
                end
            end

            @testset "in a session: an app's own folder is refused" begin
                for folder in (".malachite", ".paperboat"), form in (:zip, :folder)
                    at = mkpath(joinpath(s.project, folder))
                    @test_throws "a hidden name" save_results(joinpath(at, "a.pbr"), TABLE; manifest = MADE, form)
                    @test isempty(readdir(at))
                end
            end

            @testset "in a session: a file that changed since it was opened" begin
                path = joinpath(tmp, "changes.pbr")
                save_results(path, TABLE; manifest = MADE)
                c = read_pbr(path)
                save_results(path, (t = [0.0, 1.0], x = [1.0, 2.0]); manifest = MADE)
                @test_throws "has changed since" read_part(c, "tables/main.csv")
            end

            @testset "in a session: no service there" begin
                for there in (joinpath(tmp, "nobody.sock"), s.project)
                    withenv("PAPERBOAT_PBR" => there) do
                        path = joinpath(tmp, "a.pbr")
                        save_results(path, TABLE; manifest = MADE)
                        @test load_results(path)["x"].value == [1.0]
                    end
                end
            end

            @testset "in a session: a service that goes" begin  # the last one here
                path = joinpath(tmp, "half.pbr")
                w = ResultsWriter(path, MADE)
                rows = open_table(w, "main", ["t", "x"])
                push!(rows, [0.0, 1.5])
                flush(rows)
                for pid in eachline(`pgrep -P $(getpid(s.daemon)) -f paperboat-pbr`)  # paperboatd starts another
                    run(`kill -9 $pid`)
                end
                # never a file that lacks what was written
                @test_throws Union{JulixBase.ServiceGone, PbrError, SystemError} (push!(rows, [1.0, 2.5]); close(w))
                @test !ispath(path) && load_results(joinpath(tmp, ".half.pbr.writing"))["x"].value == [1.5]
                save_results(joinpath(tmp, "a.pbr"), TABLE; manifest = MADE)  # at once, by whichever
                @test load_results(joinpath(tmp, "a.pbr"))["x"].value == [1.0]
            end
        end
    end

    with_session(; readonly = true) do s
        @testset "in a session: a folder that is only read" begin
            path = joinpath(s.project, "kept.pbr")
            alone(() -> save_results(path, TABLE; manifest = MADE))
            was = read(path)
            in_session(s) do
                @test load_results(path)["x"].value == [1.0] && through_service(path)
                @test_throws Base.IOError rewrite_results(path, path; title = "Other")
                @test_throws Base.IOError save_results(joinpath(s.project, "new.pbr"), TABLE; manifest = MADE)
                @test_throws Base.IOError save_results(path, (t = [0.0], x = [2.0]); manifest = MADE)
            end
            @test readdir(s.project) == ["kept.pbr"] && read(path) == was
        end
    end
end

end # module
