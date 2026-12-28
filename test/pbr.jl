# src/pbr.jl and src/results.jl against the conformance fixtures (test/pbr/README.md): every read/ case reads to its
# expected values (each double by its bits), every write/ case writes each part's exact bytes. test/pbr is the copy of
# paperboat's docs/pbr/conformance at the commit in test/pbr/PIN (CI's pbr-fixtures job checks it); PBR_FIXTURES
# names another.

using OrderedCollections: OrderedDict
using Dates: DateTime
using JulixBase: read_pbr, edit_marks, is_edited, csv_part, check_part, read_part, format_double, parse_double, CsvRows, PbrTime

const FIXTURES = get(ENV, "PBR_FIXTURES", joinpath(@__DIR__, "pbr"))

bits(x::Float64) = string(reinterpret(UInt64, x); base = 16, pad = 16)
double(b::AbstractString) = reinterpret(Float64, parse(UInt64, b; base = 16))

# a manifest's TOML values in the fixtures' JSON form: a double as its bits, a date and time as its text
as_json(v::AbstractDict) = OrderedDict{String, Any}(string(k) => as_json(x) for (k, x) in v)
as_json(v::AbstractVector) = Any[as_json(x) for x in v]
as_json(v::Float64) = Dict{String, Any}("f64" => bits(v))
as_json(v::PbrTime) = Dict{String, Any}("datetime" => v.text)
as_json(v) = v

# a decoded cell in the fixtures' form: a double as its bits, an i64 as its digits
cell_json(v::Float64) = bits(v)
cell_json(v::Int64) = string(v)
cell_json(::Missing) = nothing
cell_json(v) = v

function same_cells(got, want, where_)
    @test length(got) == length(want)
    for (g, w) in zip(got, want)
        if g isa Float64 && isnan(g)  # a NaN read compares equal to any NaN
            @test w !== nothing && isnan(double(w))
        else
            cell_json(g) == w || @error "$where_: $(repr(g)), expected $(repr(w))"
            @test cell_json(g) == w
        end
    end
end

# JSON as plain values, every object an OrderedDict in the file's order
plain(v::JSON3.Object) = OrderedDict{String, Any}(string(k) => plain(x) for (k, x) in v)
plain(v::JSON3.Array) = Any[plain(x) for x in v]
plain(v) = v
read_json(path) = plain(JSON3.read(read(path, String)))

function fixture_cases(kind)
    root = joinpath(FIXTURES, kind)
    out = Tuple{String, String}[]
    for group in sort(readdir(root))
        base = joinpath(root, group)
        if isfile(joinpath(base, "input.json")) || isfile(joinpath(base, "expected.json"))
            push!(out, (group, base))
            continue
        end
        for case in sort(readdir(base))
            push!(out, ("$group/$case", joinpath(base, case)))
        end
    end
    out
end

@testset "pbr: numbers.csv" begin
    rows = collect(CsvRows(IOBuffer(read(joinpath(FIXTURES, "numbers.csv"))), "numbers.csv"))
    n = 0
    for (b, _, text, use, note) in rows
        if use == "refuse"
            @test_throws PbrError parse_double(text)
            continue
        end
        got = parse_double(text)
        want = double(b)
        isnan(want) ? (@test isnan(got)) : (@test bits(got) == b)
        if use == "both"
            format_double(want) == text || @error "format_double($b): $(format_double(want)), expected $text"
            @test format_double(want) == text
        end
        n += 1
    end
    @test n > 30
    @test format_double(12345.678) == "12345.678" && format_double(1e21) == "1e+21" && format_double(123e-20) == "1.23e-18"
end

function check_read(path, expected)
    if expected["opens"] === false
        e = try
            read_pbr(path)
            nothing
        catch e
            e
        end
        @test e isa PbrRefused
        e isa PbrRefused || return
        @test string(e.reason) == replace(expected["refusal"], "-" => "_")
        haskey(expected, "needs") && @test e.needs == expected["needs"]
        return
    end
    c = read_pbr(path)
    @test string(c.opens) == expected["opens"]
    @test c.state == expected["state"]
    @test as_json(c.manifest) == expected["manifest"]
    @test Dict(p => Dict("listed" => part.listed, "hash" => string(check_part(c, p))) for (p, part) in c.parts) == expected["parts"]
    @test sort(c.unknown) == sort(expected["unknown"])
    @test c.stopped == get(expected, "stopped", false)
    edits = edit_marks(c.manifest)
    @test [Dict{String, Any}(k => get(m, k, nothing) for k in ("n", "what", "in_force", "undoable")) for m in edits] == get(expected, "edits", [])
    @test is_edited(edits) == get(expected, "edited", false)
    if expected["opens"] != "kind"
        @test_throws PbrError load_results(path)
        return
    end
    r = load_results(path)
    @test sort(r.unknown) == sort(expected["unknown"])
    @test r.stopped == get(expected, "stopped", false)
    for (table_id, columns) in get(expected, "tables", Dict())
        got = r.columns[table_id]
        @test collect(keys(got)) == collect(keys(columns))  # the columns, in their order
        for (col, want) in columns
            same_cells(got[col], want, "$table_id/$col")
        end
    end
    for part in ("events", "parameters", "log")
        want = get(expected, part, [])
        got = [Dict{String, Any}(string(k) => (v isa Float64 ? bits(v) : v === missing ? nothing : v) for (k, v) in pairs(row))
               for row in getfield(r, Symbol(part))]
        @test got == want
    end
    for (id, s) in r.signals  # every signal reads as a series of its table's rows
        @test length(r[id]) == length(r.columns[s["table"]]["t"])
    end
end

@testset "pbr: read $name ($form)" for (name, case) in fixture_cases("read"),
                                       form in read_json(joinpath(case, "expected.json"))["forms"]
    expected = read_json(joinpath(case, "expected.json"))
    check_read(joinpath(case, form == "folder" ? "folder" : "file.pbr"), expected)
end

@testset "pbr: what save_results refuses" begin
    mktempdir() do dir
        # times that go backwards; equal times are an event's two sides
        @test_throws "don't go backwards" save_results(joinpath(dir, "a.pbr"), (t = [0.0, 1.0, 0.5], y = [1, 2, 3]))
        @test !ispath(joinpath(dir, "a.pbr"))
        save_results(joinpath(dir, "b.pbr"), (t = [0.0, 1.0, 1.0], y = [1, 2, 3]))
        @test_throws "parameters are rows" save_results(joinpath(dir, "c.pbr"), (t = [0.0], y = [1]); parameters = Dict("m" => 1))
    end
end

@testset "pbr: a results file's API" begin
    r = load_results(joinpath(FIXTURES, "read", "results", "made-of", "file.pbr"))
    @test occursin("2 signals", sprint(show, r)) && keys(r) == ["motor.w", "ctrl.u"] && haskey(r, "ctrl.u")
    w = r["motor.w"]
    @test w.unit == "rad/s" && w.t == [0.0, 0.5, 1.0] && w.value isa Vector{Float64} && length(w) == 3
    @test Tables.columntable(w) == (t = w.t, value = w.value)
    @test r.title == "Motor step, pole-placed gain" && r.origin["app"] == "simplicial" && r.environment["cores"] == 16
    @test r.run["status"] == "finished" && r.solver["name"] == "rk45" && length(r.views) == 2
    @test JulixBase.primary_source(r)["path"] == "flows/motor-control.psf"
    @test r.parameters[1].name == "J" && JulixBase.decode_cell(r.parameters[1].value, r.parameters[1].type) == 0.01
    @test r.parameters[2].description === missing && r.log[1].t === missing && r.log[2].t == 1.0
    @test r.seeds[2]["value"] == "18446744073709551615" && r.manifest["created"] == PbrTime("2026-12-09T14:42:09Z")
    @test DateTime(r.manifest["created"]) == DateTime(2026, 12, 9, 14, 42, 9)
    @test Tables.columnnames(Tables.columns(r)) == (:t, Symbol("motor.w"), Symbol("ctrl.u"))
    @test_throws KeyError r["nope"]
    v = load_results(joinpath(FIXTURES, "read", "results", "types", "file.pbr"))
    for (id, s) in v.signals
        haskey(s, "shape") || continue
        @test size(v[id].value) == (length(v[id].t), s["shape"]...)
    end
    c = read_pbr(joinpath(FIXTURES, "read", "container", "binary-part", "file.pbr"))
    @test c.opens == :container && c.kind == "screenshot" && c.parts["light.webp"].type == "image/webp"
    @test !JulixBase.is_text_part(c.parts["light.webp"]) && length(read_part(c, "light.webp")) == c.parts["light.webp"].bytes

    # Stage 1 Results 1.1 series fixture: start_date, labels, per-signal + run-wide events, changes & fixed tables
    rs = load_results(joinpath(FIXTURES, "read", "results", "series", "file.pbr"))
    @test rs.manifest["kind_version"] == "1.1" && isempty(rs.unknown) && all(==(:ok), values(rs.hashes))
    @test keys(rs) == ["u", "pos", "temp"]
    u = rs["u"]
    @test u.name == "u" && u.unit == "V" && u.interpolation == :hold && u.dt === nothing && u.start === nothing && u.labels === nothing
    @test bits.(u.t) == bits.([0.0, 1.0, 2.5]) && bits.(u.value) == bits.([0.0, 12.0, 6.0])
    @test u.events == [
        Event(1.0, "step"; kind = "mode", value = "high", note = "command step"),
        Event(2.5, "settle"; kind = "when"),
        Event(3.0, "stop"; kind = "stop", note = "stop time reached"),
    ]
    pos = rs["pos"]
    @test pos.name == "pos" && pos.unit == "m" && pos.interpolation == :linear && pos.dt == 0.5
    @test pos.labels == ["x", "y", "z"] && pos.start === nothing && size(pos.value) == (4, 3)
    @test pos.events == [Event(3.0, "stop"; kind = "stop", note = "stop time reached")]
    temp = rs["temp"]
    @test temp.name == "temp" && temp.unit == "K" && temp.interpolation == :linear && temp.dt == 0.5
    @test temp.start == DateTime(2026, 12, 14, 9, 0, 0) && temp.labels === nothing
    @test bits.(temp.value) == bits.([293.15, 294.5, 296.25, 295.75])
    @test temp.events == [
        Event(1.5, "peak"; kind = "crossing", note = "above limit"),
        Event(3.0, "stop"; kind = "stop", note = "stop time reached"),
    ]
end

using JulixBase: PbrWriter, add_part!, ResultsWriter, add_source!, write_table!, write_events!, write_parameters!,
    write_log!, rewrite_results, rewrite_pbr, element_ids, abort!
using Base64: base64decode

# The fixtures' JSON form to the values a caller gives
from_json(v::AbstractDict) =
    keys(v) == Set(["f64"]) || collect(keys(v)) == ["f64"] ? double(v["f64"]) :
    collect(keys(v)) == ["datetime"] ? PbrTime(v["datetime"]) :
    OrderedDict{String, Any}(k => from_json(x) for (k, x) in v)
from_json(v::AbstractVector) = Any[from_json(x) for x in v]
from_json(v) = v

function files_of(folder)
    found = Dict{String, Vector{UInt8}}()
    for (base, _, names) in walkdir(folder), n in names
        found[replace(relpath(joinpath(base, n), folder), '\\' => '/')] = read(joinpath(base, n))
    end
    found
end

cell_value(v, type) = v === nothing ? missing : type == "f64" ? double(v) : type == "i64" ? parse(Int64, v) : v

function write_case(case, out, form)
    given = read_json(joinpath(case, "input.json"))
    source = joinpath(case, form == :folder ? "source" : "source.pbr")
    if haskey(given, "patch")  # a change that leaves a mark
        who, patch = from_json(given["writer"]), from_json(given["patch"])
        stamp = JulixBase.EDIT_STAMP[]
        JulixBase.EDIT_STAMP[] = () -> (at = who["at"], via = who["via"], by = who["by"])
        try
            rewrite_results(source, out; form, (Symbol(k) => v for (k, v) in patch)...)
        finally
            JulixBase.EDIT_STAMP[] = stamp
        end
        return
    elseif ispath(source)  # a rewrite that leaves none
        rewrite_pbr(source, out; form, edit = m -> begin
            m["title"] = given["title"]
            push!(get!(() -> Any[], m["results"], "view"), from_json(given["add_view"]))
        end)
        return
    end
    manifest = from_json(given["manifest"])
    if haskey(given, "parts")  # a container writer
        w = PbrWriter(out, manifest)
        for p in given["parts"]
            data = haskey(p, "base64") ? base64decode(p["base64"]) : p["text"]
            add_part!(w, p["path"], data; type = p["type"], role = get(p, "role", nothing),
                      (Symbol(k) => from_json(v) for (k, v) in get(p, "extra", Dict()))...)
        end
        close(w; form)
        return
    end
    w = ResultsWriter(out, manifest)
    for s in get(given, "sources", [])
        add_source!(w, s["path"], s["text"]; copied = get(s, "copied", nothing))
    end
    types = Dict{String, String}()
    for s in manifest["results"]["signal"], e in element_ids(s)
        types[e] = get(s, "type", "f64")
    end
    for (table_id, columns) in get(given, "tables", Dict())
        write_table!(w, table_id, OrderedDict(c => [cell_value(v, c == "t" ? "f64" : types[c]) for v in vs] for (c, vs) in columns))
    end
    haskey(given, "events") && write_events!(w, [merge(e, Dict("t" => double(e["t"]))) for e in given["events"]])
    haskey(given, "parameters") && write_parameters!(w, given["parameters"])
    haskey(given, "log") && write_log!(w, [merge(e, Dict("t" => e["t"] === nothing ? nothing : double(e["t"]))) for e in given["log"]])
    close(w; form)
end

# What only the service and the C++ library make (api.md 2.4): a change of the data, its undo, a subset
const NOT_WRITTEN = ("edit-data", "edit-twice", "edit-whole", "subset", "undo", "undo-whole")

@testset "pbr: write $name" for (name, case) in filter(c -> !(first(c) in NOT_WRITTEN), fixture_cases("write"))
    want = files_of(joinpath(case, "folder"))
    mktempdir() do tmp
        for form in (:folder, :zip)
            out = joinpath(tmp, "$(replace(name, '/' => '-'))-$form.pbr")
            write_case(case, out, form)
            if form == :folder
                got = files_of(out)
                @test sort(collect(keys(got))) == sort(collect(keys(want)))
                for (p, bytes) in want
                    haskey(got, p) || continue
                    got[p] == bytes || @error "$name: $p differs" got = String(copy(got[p])) want = String(copy(bytes))
                    @test got[p] == bytes
                end
            else
                c = read_pbr(out)
                @test sort(collect(keys(c.parts))) == sort([p for p in keys(want) if p != "manifest.toml"])
                @test read_part(c, "manifest.toml") == want["manifest.toml"]
                for p in keys(c.parts)
                    @test read_part(c, p) == want[p]
                    @test check_part(c, p) == :ok
                end
                z = JulixBase.ZipArchives.ZipReader(read(out))
                first_entry = argmin(i -> z.entries[i].offset, 1:length(z.entries))
                @test JulixBase.ZipArchives.zip_name(z, first_entry) == "manifest.toml"
                @test JulixBase.ZipArchives.zip_compression_method(z, first_entry) == 0
                for e in z.entries  # dated 1980-01-01 00:00, the UTF-8 flag
                    @test (e.dos_date, e.dos_time, e.bit_flags & 0x0800) == (0x0021, 0x0000, 0x0800)
                end
                if Sys.which("unzip") !== nothing
                    @test success(`unzip -tq $out`)
                end
            end
            @test isempty(filter(f -> startswith(f, '.'), readdir(tmp)))  # nothing left beside
        end
    end
end

@testset "pbr: save_results of a table, read back" begin
    mktempdir() do tmp
        t = [0.0, 1e-7, 0.1, 0.2]
        table = (t = t, x = [1.0, -0.0, NaN, 1e21], n = [1, 2, typemax(Int64), -3], on = [true, false, true, true],
                 label = ["a,b", "", "say \"hi\"", " lead"], late = [missing, missing, 2.5, 3.0])
        path = joinpath(tmp, "run.pbr")
        @test save_results(path, table; units = Dict("x" => "m"), title = "A run", description = "two\nlines") == path
        r = load_results(path)
        @test r.title == "A run" && r.description == "two\nlines"
        @test r.origin["app"] == "script" && startswith(r.origin["engine_version"], "julia ")
        @test haskey(r.manifest, "environment") && r.manifest["environment"]["cores"] > 0
        @test keys(r) == ["x", "n", "on", "label", "late"]
        x = r["x"]
        @test x.unit == "m" && bits.(x.t) == bits.(t) && isequal(x.value, table.x) && signbit(x.value[2])
        @test r["n"].value == table.n && r.signals["n"]["type"] == "i64"
        @test r["on"].value == table.on && r.signals["on"]["type"] == "bool"
        @test r["label"].value == table.label && r.signals["label"]["type"] == "text"
        @test isequal(r["late"].value, table.late)
        @test all(==(:ok), values(r.hashes))
        @test Tables.columntable(r["x"]).value === x.value
        @test Tables.columnnames(Tables.columns(r)) == (:t, :x, :n, :on, :label, :late)
        @test occursin("1e-7", String(read_part(read_pbr(path), "tables/main.csv")))
        @test sprint(show, x) == "Series(x: 4 samples, m, linear, 0–0.2 s)"

        # several tables, the folder form, t moved first; then a title changed in place, the rest kept
        folder = joinpath(tmp, "two.pbr")
        save_results(folder, Dict("main" => (y = [2.0, 3.0], t = [0.0, 1.0]), "ctrl" => (t = [0.0], u = [1.0])); form = :folder)
        @test isdir(folder) && isfile(joinpath(folder, "tables", "ctrl.csv"))
        @test String(read(joinpath(folder, "tables", "main.csv"))) == "t,y\n0,2\n1,3\n"
        before = files_of(folder)
        rewrite_results(folder, folder; title = "Renamed", add_view = (name = "y", signals = ["y"], x = [0, 1]), form = :folder)
        after = files_of(folder)
        @test all(after[p] == before[p] for p in keys(before) if p != "manifest.toml")
        r2 = load_results(folder)
        @test r2.title == "Renamed" && r2.views[1]["x"] == [0.0, 1.0] && r2.views[1]["x"][1] isa Float64
        @test r2["u"].t == [0.0] && r2["y"].value == [2.0, 3.0]

        # a vector signal: a column per element, its value a matrix
        w = ResultsWriter(joinpath(tmp, "vec.pbr"), (results = (signal = [(id = "pos", table = "main", shape = [2])],),))
        write_table!(w, "main", OrderedDict("t" => [0.0, 1.0], "pos[1]" => [1.0, 2.0], "pos[2]" => [3.0, 4.0]))
        close(w)
        pos = load_results(joinpath(tmp, "vec.pbr"))["pos"]
        @test pos.value == [1.0 3.0; 2.0 4.0]

        # the log: the first 10 000 lines and the last 1 000, a line between them; times in UTC to the millisecond
        many = [(wall = "2026-12-09T15:42:08.2509+01:00", t = Float64(i), level = "info", source = "run", text = "line $i") for i in 1:11_005]
        save_results(joinpath(tmp, "log.pbr"), (t = [0.0],); log = many,
                     manifest = (created = PbrTime("2026-12-09T14:42:09.5Z"), results = (run = (started = DateTime(2026, 12, 9, 14, 42, 7),),)))
        lr = load_results(joinpath(tmp, "log.pbr"))
        @test length(lr.log) == 11_001 && lr.log[10_000].text == "line 10000" && lr.log[11_001].text == "line 11005"
        @test isequal(lr.log[10_001], (wall = "2026-12-09T14:42:08.250Z", t = missing, level = "info", source = "log", text = "5 lines left out"))
        @test lr.manifest["created"] == PbrTime("2026-12-09T14:42:09.500Z") && lr.run["started"] == PbrTime("2026-12-09T14:42:07Z")
        # a source with a NUL byte is not plain text: listed, not copied
        save_results(joinpath(tmp, "zero.pbr"), (t = [0.0],); sources = [(path = "a.txt", text = "a\0b")])
        @test !haskey(only(load_results(joinpath(tmp, "zero.pbr")).sources), "copied")

        @test_throws PbrError save_results(joinpath(tmp, "no-t.pbr"), (x = [1.0],))
        @test !ispath(joinpath(tmp, ".no-t.pbr.writing"))
        @test_throws PbrError load_results(joinpath(FIXTURES, "read", "container", "unknown-kind", "file.pbr"))
        @test_throws PbrRefused load_results(joinpath(FIXTURES, "read", "container", "newer-major", "file.pbr"))
    end
end

@testset "pbr: a run's writer holds its mark while it writes, and the mark is no part (container.md 1.6)" begin
    mktempdir() do tmp
        out = joinpath(tmp, "run.pbr")
        folder = joinpath(tmp, ".run.pbr.writing")
        manifest = (kind = "results", kind_version = "1.0", created = PbrTime("2026-12-09T14:42:09Z"))
        w = PbrWriter(out, manifest)
        add_part!(w, "note.txt", "hello"; type = "text/plain")
        if !Sys.iswindows()
            @test read(joinpath(folder, ".writer"), String) == gethostname()
            # LOCK_SH | LOCK_NB (5) is refused while it is held: what tells `pbr find` that the run is being written
            @test open(f -> ccall(:flock, Cint, (Cint, Cint), fd(f), 5), joinpath(folder, ".writer")) != 0
        end
        @test collect(keys(read_pbr(folder).parts)) == ["note.txt"]
        # a run that stopped leaves its mark behind: a reader skips it, and so does a rewrite of what is there
        left = joinpath(tmp, "left")
        cp(folder, left)
        write(joinpath(left, ".writer"), "another-computer")
        @test collect(keys(read_pbr(left).parts)) == ["note.txt"]
        close(w; form = :folder)
        @test readdir(out) == ["manifest.toml", "note.txt"]
        abort!(PbrWriter(joinpath(tmp, "gone.pbr"), manifest))
        @test !ispath(joinpath(tmp, ".gone.pbr.writing"))
        if !Sys.iswindows()
            # thrown away without close, in a session that goes on: once it is collected, nobody holds its mark
            made(out) = Ref{Any}(PbrWriter(out, manifest))  # held by the Ref alone
            free(mark) = open(f -> ccall(:flock, Cint, (Cint, Cint), fd(f), 5), mark) == 0
            mark = joinpath(tmp, ".thrown.pbr.writing", ".writer")
            held = made(joinpath(tmp, "thrown.pbr"))
            @test !free(mark)
            held[] = nothing
            GC.gc()
            @test free(mark)
        end
    end
end

@testset "pbr: a file is read on after the session has gone to another folder ($form)" for form in (:zip, :folder)
    mktempdir() do tmp
        mkpath(joinpath(tmp, "runs"))
        cd(tmp) do
            save_results("runs/a.pbr", (t = [0.0], x = [1.0]); form)
        end
        c = cd(() -> read_pbr("runs/a.pbr"), tmp)
        @test c.source == "runs/a.pbr" && isabspath(c.path) && ispath(c.path)
        @test realpath(c.path) == realpath(joinpath(tmp, "runs", "a.pbr"))
        @test startswith(String(read_part(c, "tables/main.csv")), "t,x\n")
    end
end

@testset "pbr: a manifest holds up to 16 MiB" begin
    mktempdir() do tmp
        manifest(n) = (kind = "results", kind_version = "1.0", created = PbrTime("2026-12-09T14:42:09Z"), note = "x"^n)
        out = joinpath(tmp, "large.pbr")
        close(PbrWriter(out, manifest(2 << 20)))
        @test length(read_pbr(out).manifest["note"]) == 2 << 20
        @test_throws PbrError("the manifest is over 16 MiB") PbrWriter(joinpath(tmp, "too-large.pbr"), manifest(16 << 20))
        folder = mkpath(joinpath(tmp, "by-hand"))
        write(joinpath(folder, "manifest.toml"), "#"^((16 << 20) + 1))
        @test_throws "manifest.toml is over 16 MiB" read_pbr(folder)
    end
end

@testset "pbr: the manifest's TOML" begin
    m = JulixBase.read_toml("""
        # a comment
        b = 1_000
        a = "x\\u00e9\\ty"
        c = 'lit\\'
        d = \"\"\"
        one \\
          two\"\"\"
        e = 2026-12-09 14:42:09+02:00
        f = [1, 2,
             3,]  # trailing comma
        g = { z = 1, y.x = 2 }
        h = -inf
        [t.u]
        k = 0x1f
        [t]
        v = 1.5e3
        [[arr]]
        n = 1
        [[arr]]
        n = 2
        """)
    @test collect(keys(m)) == ["b", "a", "c", "d", "e", "f", "g", "h", "t", "arr"]
    @test m["b"] == 1000 && m["a"] == "xé\ty" && m["c"] == "lit\\" && m["d"] == "one two"
    @test m["e"] == PbrTime("2026-12-09T14:42:09+02:00") && DateTime(m["e"]) == DateTime(2026, 12, 9, 12, 42, 9)
    @test m["f"] == [1, 2, 3] && collect(keys(m["g"])) == ["z", "y"] && m["g"]["y"]["x"] == 2 && m["h"] == -Inf
    @test m["t"]["u"]["k"] == 31 && m["t"]["v"] == 1500.0 && [a["n"] for a in m["arr"]] == [1, 2]
    for bad in ("a = 1\na = 2", "[t]\n[t]", "a = ", "a = 1 b = 2", "a = \"open", "a = {x = 1}\n[a]", "a = 99999999999999999999")
        @test_throws PbrError JulixBase.read_toml(bad)
    end
end
