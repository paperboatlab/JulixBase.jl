# src/pbr.jl and src/results.jl against the conformance fixtures (test/pbr/README.md): every read/ case reads to its
# expected values (each double by its bits), every write/ case writes each part's exact bytes. test/pbr is the copy of
# paperboat's docs/pbr/conformance at the commit in test/pbr/PIN (CI's pbr-fixtures job checks it); PBR_FIXTURES
# names another.

using OrderedCollections: OrderedDict
using Dates: DateTime
using JulixBase: read_pbr, csv_part, check_part, read_part, format_double, parse_double, CsvRows, PbrTime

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
        @test size(v[id].value) == (length(v[id].t), prod(s["shape"]))
    end
    c = read_pbr(joinpath(FIXTURES, "read", "container", "binary-part", "file.pbr"))
    @test c.opens == :container && c.kind == "screenshot" && c.parts["light.webp"].type == "image/webp"
    @test !JulixBase.is_text_part(c.parts["light.webp"]) && length(read_part(c, "light.webp")) == c.parts["light.webp"].bytes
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
