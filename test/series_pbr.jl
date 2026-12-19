# Phase 4 tests: Series in .pbr (Results 1.1, save_results for Series & collections,
# bit-for-bit round-trips, table kind selection, 1.0 fallback, and PAPERBOAT_PBR service parity).

using Dates: DateTime
using OrderedCollections: OrderedDict
using Sockets: Sockets
using SHA: SHA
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

# ---- Mock paperboat-pbr/0 HTTP/1.1 service for PAPERBOAT_PBR parity tests ----

struct _MockWriteSession
    path::String
    writer::ResultsWriter
    tables::Dict{String, Any}  # table_id => TableRows
end

mutable struct _MockPbrServer
    root::String
    sock_path::String
    server::Any
    task::Union{Nothing, Task}
    readonly::Bool
    chunked_parts::Bool
    writes::Dict{String, _MockWriteSession}
    aborted::Vector{String}
    next_id::Int
    closed::Bool
end

function _url_decode(s::AbstractString)
    out = UInt8[]
    i = firstindex(s)
    cu = codeunits(String(s))
    k = 1
    while k <= length(cu)
        if cu[k] == UInt8('%') && k + 2 <= length(cu)
            push!(out, parse(UInt8, String(cu[k+1:k+2]); base = 16))
            k += 3
        elseif cu[k] == UInt8('+')
            push!(out, UInt8(' '))
            k += 1
        else
            push!(out, cu[k])
            k += 1
        end
    end
    String(out)
end

function _parse_query(qs::AbstractString)
    d = Dict{String, String}()
    isempty(qs) && return d
    for pair in split(qs, '&')
        eq = findfirst('=', pair)
        if eq === nothing
            d[_url_decode(pair)] = ""
        else
            d[_url_decode(pair[1:eq-1])] = _url_decode(pair[eq+1:end])
        end
    end
    d
end

function _send_http(io::IO, status::Int, body::Vector{UInt8}; content_type::String = "application/json",
                    chunked::Bool = false, extra_headers = Pair{String, String}[])
    reason = status == 200 ? "OK" : status == 400 ? "Bad Request" : status == 403 ? "Forbidden" :
             status == 404 ? "Not Found" : status == 422 ? "Unprocessable Entity" : "Error"
    hdr = IOBuffer()
    print(hdr, "HTTP/1.1 ", status, ' ', reason, "\r\n")
    print(hdr, "Content-Type: ", content_type, "\r\n")
    for (k, v) in extra_headers
        print(hdr, k, ": ", v, "\r\n")
    end
    if chunked
        print(hdr, "Transfer-Encoding: chunked\r\n")
        print(hdr, "Trailer: Paperboat-Hash\r\n")
        print(hdr, "Connection: close\r\n\r\n")
        write(io, take!(hdr))
        # Send in two small chunks to exercise chunked decoding
        mid = length(body) ÷ 2
        for chunk in (body[1:mid], body[mid+1:end])
            isempty(chunk) && continue
            write(io, string(length(chunk); base = 16), "\r\n")
            write(io, chunk)
            write(io, "\r\n")
        end
        write(io, "0\r\nPaperboat-Hash: sha256:", bytes2hex(SHA.sha256(body)), "\r\n\r\n")
    else
        print(hdr, "Content-Length: ", length(body), "\r\n")
        print(hdr, "Connection: close\r\n\r\n")
        write(io, take!(hdr))
        isempty(body) || write(io, body)
    end
    flush(io)
end

function _send_json_err(io::IO, status::Int, code::String, msg::String)
    body = Vector{UInt8}(codeunits(JSON3.write(Dict("error" => Dict("code" => code, "message" => msg)))))
    _send_http(io, status, body)
end

function _json_to_manifest_value(v)
    if v isa AbstractDict
        d = OrderedDict{String, Any}()
        for (k, val) in v
            ks = string(k)
            if ks in ("created", "started", "finished", "start_date", "at") && val isa AbstractString
                d[ks] = PbrTime(String(val))
            else
                d[ks] = _json_to_manifest_value(val)
            end
        end
        return d
    elseif v isa AbstractVector
        return Any[_json_to_manifest_value(x) for x in v]
    elseif v isa AbstractString
        return String(v)
    end
    v
end

function _handle_mock_request(srv::_MockPbrServer, io::IO)
    req_line = readline(io; keep = false)
    endswith(req_line, '\r') && (req_line = chop(req_line))
    isempty(req_line) && return
    parts = split(req_line, ' ')
    length(parts) >= 2 || return
    method, raw_target = String(parts[1]), String(parts[2])

    headers = Dict{String, String}()
    while !eof(io)
        line = readline(io; keep = false)
        endswith(line, '\r') && (line = chop(line))
        isempty(line) && break
        c = findfirst(':', line)
        c === nothing && continue
        headers[lowercase(strip(line[1:c-1]))] = strip(line[c+1:end])
    end

    clen = parse(Int, get(headers, "content-length", "0"))
    body = clen > 0 ? read(io, clen) : UInt8[]

    if method in ("POST", "PUT", "PATCH", "DELETE") && get(headers, "paperboat-pbr", "") != "0"
        _send_json_err(io, 403, "refused", "missing Paperboat-Pbr: 0 header")
        return
    end
    if method in ("POST", "PUT", "PATCH", "DELETE") && srv.readonly
        _send_json_err(io, 403, "refused", "root is read-only")
        return
    end

    qidx = findfirst('?', raw_target)
    path_part = qidx === nothing ? raw_target : raw_target[1:qidx-1]
    qs = qidx === nothing ? "" : raw_target[qidx+1:end]
    q = _parse_query(qs)

    startswith(path_part, "/pbr/0/") || return _send_json_err(io, 404, "missing", "unknown route")
    route = path_part[8:end]

    resolve(rel) = begin
        problem = JulixBase.path_problem(rel)
        problem === nothing || return nothing
        joinpath(srv.root, split(rel, '/')...)
    end

    try
        if method == "GET" && route == "manifest"
            full = resolve(get(q, "path", ""))
            full === nothing && return _send_json_err(io, 400, "path", "bad path")
            ispath(full) || return _send_json_err(io, 404, "missing", "no such file")
            c = read_pbr(full)
            raw = read_part(c, "manifest.toml")
            _send_http(io, 200, raw; content_type = "application/toml")
        elseif method == "GET" && route == "parts"
            full = resolve(get(q, "path", ""))
            full === nothing && return _send_json_err(io, 400, "path", "bad path")
            ispath(full) || return _send_json_err(io, 404, "missing", "no such file")
            c = read_pbr(full)
            plist = [OrderedDict(
                "path" => p, "type" => part.type, "role" => part.role,
                "bytes" => part.bytes, "sha256" => part.sha256,
                "listed" => part.listed, "hash" => string(JulixBase.check_part(c, p)),
            ) for (p, part) in c.parts]
            _send_http(io, 200, Vector{UInt8}(codeunits(JSON3.write(Dict("parts" => plist)))))
        elseif method == "GET" && route == "part"
            full = resolve(get(q, "path", ""))
            full === nothing && return _send_json_err(io, 400, "path", "bad path")
            ispath(full) || return _send_json_err(io, 404, "missing", "no such file")
            c = read_pbr(full)
            p = get(q, "part", "")
            haskey(c.parts, p) || return _send_json_err(io, 404, "missing", "no such part")
            raw = read_part(c, p)
            _send_http(io, 200, raw; content_type = something(c.parts[p].type, "application/octet-stream"),
                       chunked = srv.chunked_parts)
        elseif method == "POST" && route == "write"
            payload = JSON3.read(String(body))
            rel = string(payload[:path])
            full = resolve(rel)
            full === nothing && return _send_json_err(io, 400, "path", "bad path")
            mkpath(dirname(full))
            manifest = _json_to_manifest_value(payload[:manifest])
            w = ResultsWriter(full, manifest)
            srv.next_id += 1
            wid = "w$(srv.next_id)"
            srv.writes[wid] = _MockWriteSession(rel, w, Dict{String, Any}())
            _send_http(io, 200, Vector{UInt8}(codeunits(JSON3.write(Dict("id" => wid, "path" => rel, "root" => "lease")))))
        elseif startswith(route, "write/")
            rest = route[7:end]
            slash = findfirst('/', rest)
            wid = slash === nothing ? rest : rest[1:slash-1]
            sub = slash === nothing ? "" : rest[slash+1:end]
            sess = get(srv.writes, wid, nothing)
            sess === nothing && return _send_json_err(io, 404, "missing", "no such write $wid")
            if method == "DELETE" && isempty(sub)
                JulixBase.abort!(sess.writer)
                delete!(srv.writes, wid)
                push!(srv.aborted, wid)
                _send_http(io, 200, Vector{UInt8}(codeunits("{}")))
            elseif method == "PUT" && sub == "part"
                JulixBase.add_part!(sess.writer.w, q["part"], body; type = q["type"], role = get(q, "role", nothing))
                _send_http(io, 200, Vector{UInt8}(codeunits("{}")))
            elseif method == "POST" && sub == "results/table"
                payload = JSON3.read(String(body))
                tbl = _json_to_manifest_value(payload[:table])
                sigs = _json_to_manifest_value(payload[:signals])
                push!(sess.writer.manifest["results"]["table"], tbl)
                for s in sigs
                    push!(sess.writer.manifest["results"]["signal"], s)
                end
                JulixBase.results_doubles!(sess.writer.manifest)
                ids = ["t"; [e for s in sigs for e in JulixBase.element_ids(s)]]
                tr = JulixBase.open_table(sess.writer, tbl["id"], ids)
                sess.tables[tbl["id"]] = tr
                _send_http(io, 200, Vector{UInt8}(codeunits("{}")))
            elseif method == "POST" && sub == "results/rows"
                tid = q["table"]
                tr = sess.tables[tid]
                write(tr.io, body)
                tr.rows += count(==(UInt8('\n')), body)
                flush(tr)
                _send_http(io, 200, Vector{UInt8}(codeunits("{}")))
            elseif method == "POST" && sub == "results/events"
                payload = JSON3.read(String(body))
                rows = [_json_to_manifest_value(r) for r in payload[:rows]]
                write_events!(sess.writer, rows)
                _send_http(io, 200, Vector{UInt8}(codeunits("{}")))
            elseif method == "POST" && sub == "results/parameters"
                payload = JSON3.read(String(body))
                rows = [_json_to_manifest_value(r) for r in payload[:rows]]
                JulixBase.write_parameters!(sess.writer, rows)
                _send_http(io, 200, Vector{UInt8}(codeunits("{}")))
            elseif method == "POST" && sub == "results/log"
                payload = JSON3.read(String(body))
                rows = [_json_to_manifest_value(r) for r in payload[:rows]]
                JulixBase.write_log!(sess.writer, rows)
                _send_http(io, 200, Vector{UInt8}(codeunits("{}")))
            elseif method == "POST" && sub == "finish"
                payload = JSON3.read(String(body))
                if haskey(payload, :manifest)
                    for (k, v) in _json_to_manifest_value(payload[:manifest])
                        sess.writer.manifest[k] = v
                    end
                end
                close(sess.writer; form = :zip)
                delete!(srv.writes, wid)
                _send_http(io, 200, Vector{UInt8}(codeunits(JSON3.write(Dict("path" => sess.path, "state" => "complete")))))
            else
                _send_json_err(io, 404, "missing", "unknown write route $sub")
            end
        else
            _send_json_err(io, 404, "missing", "unknown route $route")
        end
    catch e
        if e isa PbrRefused
            _send_json_err(io, 422, string(e.reason), e.msg)
        elseif e isa PbrError
            _send_json_err(io, 422, "invalid", e.msg)
        else
            _send_json_err(io, 500, "io", sprint(showerror, e))
        end
    end
end

function _start_mock_server(root::String; readonly::Bool = false, chunked_parts::Bool = true)
    sock_path = Sys.iswindows() ?
        "\\\\.\\pipe\\julixbase-pbr-test-$(rand(UInt64))" :
        joinpath(root, "pbr.sock")
    server = Sockets.listen(sock_path)
    srv = _MockPbrServer(root, sock_path, server, nothing, readonly, chunked_parts,
                         Dict{String, _MockWriteSession}(), String[], 0, false)
    srv.task = @async begin
        while !srv.closed
            conn = try
                Sockets.accept(server)
            catch
                break
            end
            try
                _handle_mock_request(srv, conn)
            catch
            finally
                close(conn)
            end
        end
    end
    srv
end

function _stop_mock_server(srv::_MockPbrServer)
    srv.closed = true
    try
        close(srv.server)
    catch
    end
    srv.task === nothing || try
        wait(srv.task)
    catch
    end
    !Sys.iswindows() && ispath(srv.sock_path) && rm(srv.sock_path; force = true)
end

function _with_pbr_env(f, sock::Union{Nothing, String})
    had = haskey(ENV, "PAPERBOAT_PBR")
    prev = get(ENV, "PAPERBOAT_PBR", "")
    try
        if sock === nothing
            delete!(ENV, "PAPERBOAT_PBR")
        else
            ENV["PAPERBOAT_PBR"] = sock
        end
        return f()
    finally
        if had
            ENV["PAPERBOAT_PBR"] = prev
        else
            delete!(ENV, "PAPERBOAT_PBR")
        end
    end
end

@testset "series in .pbr: PAPERBOAT_PBR service parity (identical bytes)" begin
    mktempdir() do tmp
        srv = _start_mock_server(tmp; chunked_parts = true)
        try
            fixed_manifest = (
                created = PbrTime("2026-12-14T09:00:00Z"),
                origin = (app = "julix", app_version = "0.6.0", engine_version = "julia 1.11.2"),
            )
            u = Series([0.0, 1.0, 2.5], [0.0, 12.0, 6.0];
                       name = "u", unit = "V", interpolation = :hold,
                       events = [
                           Event(1.0, "step"; kind = "mode", value = "high", note = "command step"),
                           Event(2.5, "settle"; kind = "when"),
                       ])
            pos = Series([0.0, 0.5, 1.0, 1.5], [0.0 1.0 2.0; 0.25 1.1 2.05; 0.5 1.2 2.1; 0.75 1.3 2.15];
                         name = "pos", unit = "m", labels = ["x", "y", "z"], dt = 0.5)
            temp = Series([0.0, 0.5, 1.0, 1.5], [293.15, 294.5, 296.25, 295.75];
                          name = "temp", unit = "K", start = DateTime(2026, 12, 14, 9, 0, 0), dt = 0.5,
                          events = [Event(1.5, "peak"; kind = "crossing", note = "above limit")])
            run_ev = [Event(3.0, "stop"; kind = "stop", note = "stop time reached")]
            srcs = [(path = "script.jl", text = "save_results(\"runs/s.pbr\", [u, pos, temp])\n", role = "script")]
            params = [(kind = "parameter", name = "kp", value = 2.5, unit = "1")]
            logs = [(wall = DateTime(2026, 12, 14, 9, 0, 1), t = 0.0, level = "info", source = "julix", text = "ok")]

            standalone_path = joinpath(tmp, "standalone.pbr")
            service_rel = "runs/service.pbr"
            service_disk = joinpath(tmp, "runs", "service.pbr")

            # Write standalone
            _with_pbr_env(nothing) do
                save_results(standalone_path, [u, pos, temp];
                             title = "Series parity", description = "Same bytes",
                             manifest = fixed_manifest, sources = srcs,
                             events = run_ev, parameters = params, log = logs)
            end

            # Write through PAPERBOAT_PBR service
            _with_pbr_env(srv.sock_path) do
                save_results(service_rel, [u, pos, temp];
                             title = "Series parity", description = "Same bytes",
                             manifest = fixed_manifest, sources = srcs,
                             events = run_ev, parameters = params, log = logs)
            end

            # Compare every part AND the full .pbr zip file byte-for-byte
            c_local = read_pbr(standalone_path)
            c_svc_disk = read_pbr(service_disk)
            @test collect(keys(c_local.parts)) == collect(keys(c_svc_disk.parts))
            @test read_part(c_local, "manifest.toml") == read_part(c_svc_disk, "manifest.toml")
            for p in keys(c_local.parts)
                @test read_part(c_local, p) == read_part(c_svc_disk, p)
            end
            @test read(standalone_path) == read(service_disk)

            # Also verify 1.0 plain series parity (standalone vs service)
            s_plain = Series([0.0, 0.5, 1.0], [1.0, -0.0, NaN]; name = "x", unit = "m")
            p10_local = joinpath(tmp, "plain_local.pbr")
            p10_svc = joinpath(tmp, "plain_svc.pbr")
            _with_pbr_env(nothing) do
                save_results(p10_local, s_plain; manifest = fixed_manifest)
            end
            _with_pbr_env(srv.sock_path) do
                save_results("plain_svc.pbr", s_plain; manifest = fixed_manifest)
            end
            @test read(p10_local) == read(p10_svc)
            @test load_results(p10_local).manifest["kind_version"] == "1.0"

            # Also verify table save_results parity (standalone vs service)
            tbl = (t = [0.0, 0.5, 1.0], x = [1.0, 2.0, 3.0], ok = [true, false, true])
            pt_local = joinpath(tmp, "tbl_local.pbr")
            pt_svc = joinpath(tmp, "tbl_svc.pbr")
            _with_pbr_env(nothing) do
                save_results(pt_local, tbl; units = Dict("x" => "m"), manifest = fixed_manifest)
            end
            _with_pbr_env(srv.sock_path) do
                save_results("tbl_svc.pbr", tbl; units = Dict("x" => "m"), manifest = fixed_manifest)
            end
            @test read(pt_local) == read(pt_svc)

            # Read through PAPERBOAT_PBR service (chunked part streaming!) and compare bit-for-bit with standalone
            r_local = _with_pbr_env(nothing) do
                load_results(standalone_path)
            end
            r_svc = _with_pbr_env(srv.sock_path) do
                load_results(service_rel)
            end
            @test r_svc.container.form == :service
            @test r_svc.manifest == r_local.manifest
            @test r_svc.hashes == r_local.hashes
            @test r_svc.unknown == r_local.unknown
            @test isequal(r_svc.events, r_local.events)
            @test isequal(r_svc.parameters, r_local.parameters)
            @test isequal(r_svc.log, r_local.log)
            for k in keys(r_local)
                @test _same_series_bits(r_svc[k], r_local[k])
            end

            # Error propagation through service
            _with_pbr_env(srv.sock_path) do
                @test_throws PbrError load_results("does/not/exist.pbr")
                @test_throws PbrRefused load_results("../escape.pbr")
            end

            # Read-only service refuses writes
            srv.readonly = true
            _with_pbr_env(srv.sock_path) do
                @test_throws PbrRefused save_results("ro.pbr", s_plain; manifest = fixed_manifest)
            end
            srv.readonly = false
        finally
            _stop_mock_server(srv)
        end
    end
end
