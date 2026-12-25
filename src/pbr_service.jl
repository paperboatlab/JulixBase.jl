# Client for the paperboat-pbr/0 service over a Unix domain socket (or Windows named pipe),
# activated when `PAPERBOAT_PBR` is set in the environment (paperboat docs/pbr/api.md).
#
# Standalone reading and writing (src/pbr.jl, src/results.jl) stay unchanged when `PAPERBOAT_PBR`
# is unset; both paths produce identical bytes.

pbr_socket() = strip(get(ENV, "PAPERBOAT_PBR", ""))
has_pbr_service() = !isempty(pbr_socket())

# Convert a caller's path into a root-relative path with '/' separators for the pbr service.
function service_relpath(path::AbstractString)
    p = replace(String(path), '\\' => '/')
    if isabspath(path)
        rel = try
            relpath(abspath(path), pwd())
        catch
            String(path)
        end
        rel = replace(rel, '\\' => '/')
        if !startswith(rel, "../") && rel != ".." && !isabspath(rel)
            p = rel
        end
    end
    while startswith(p, "./")
        p = p[3:end]
    end
    p
end

function _url_encode(s::AbstractString)
    io = IOBuffer()
    for b in codeunits(String(s))
        if (UInt8('A') <= b <= UInt8('Z')) || (UInt8('a') <= b <= UInt8('z')) ||
           (UInt8('0') <= b <= UInt8('9')) || b in (UInt8('-'), UInt8('.'), UInt8('_'), UInt8('~'))
            write(io, b)
        else
            print(io, '%', uppercase(string(b; base = 16, pad = 2)))
        end
    end
    String(take!(io))
end

function _query_string(params)
    join(("$(_url_encode(string(k)))=$(_url_encode(string(v)))" for (k, v) in params), '&')
end

function _read_line_crlf(io::IO)
    line = readline(io; keep = false)
    endswith(line, '\r') ? chop(line) : line
end

function _read_chunked_body(io::IO)
    out = IOBuffer()
    while true
        line = _read_line_crlf(io)
        semi = findfirst(';', line)
        hex = strip(semi === nothing ? line : line[1:semi-1])
        n = parse(Int, hex; base = 16)
        if n == 0
            # consume trailing headers until the blank line
            while !eof(io)
                isempty(_read_line_crlf(io)) && break
            end
            break
        end
        chunk = read(io, n)
        length(chunk) == n || throw(PbrError("pbr service: truncated chunked response"))
        write(out, chunk)
        # consume CRLF terminating the chunk
        _read_line_crlf(io)
    end
    take!(out)
end

function pbr_http_request(sock::AbstractString, method::AbstractString, route::AbstractString;
                          query = Pair{String, String}[],
                          body::Union{Nothing, Vector{UInt8}, AbstractString} = nothing,
                          content_type::Union{Nothing, AbstractString} = nothing,
                          extra_headers = Pair{String, String}[])
    target = "/pbr/0/" * route * (isempty(query) ? "" : "?" * _query_string(query))
    bytes = body === nothing ? UInt8[] : body isa AbstractString ? Vector{UInt8}(codeunits(body)) : body
    io = Sockets.connect(sock)
    try
        hdr = IOBuffer()
        print(hdr, method, ' ', target, " HTTP/1.1\r\n")
        print(hdr, "Host: localhost\r\n")
        print(hdr, "Connection: close\r\n")
        if method in ("POST", "PUT", "PATCH", "DELETE")
            print(hdr, "Paperboat-Pbr: 0\r\n")
        end
        if content_type !== nothing
            print(hdr, "Content-Type: ", content_type, "\r\n")
        end
        if !isempty(bytes) || method in ("POST", "PUT", "PATCH")
            print(hdr, "Content-Length: ", length(bytes), "\r\n")
        end
        for (k, v) in extra_headers
            print(hdr, k, ": ", v, "\r\n")
        end
        print(hdr, "\r\n")
        write(io, take!(hdr))
        isempty(bytes) || write(io, bytes)
        flush(io)

        status_line = _read_line_crlf(io)
        m = match(r"^HTTP/\d+\.\d+\s+(\d{3})", status_line)
        m === nothing && throw(PbrError("pbr service: bad HTTP response: $(repr(status_line))"))
        status = parse(Int, m.captures[1])

        headers = Dict{String, String}()
        while !eof(io)
            line = _read_line_crlf(io)
            isempty(line) && break
            colon = findfirst(':', line)
            colon === nothing && continue
            k = lowercase(strip(line[1:colon-1]))
            v = strip(line[colon+1:end])
            headers[k] = v
        end

        resp_body = if occursin("chunked", lowercase(get(headers, "transfer-encoding", "")))
            _read_chunked_body(io)
        elseif haskey(headers, "content-length")
            n = parse(Int, strip(headers["content-length"]))
            n == 0 ? UInt8[] : read(io, n)
        else
            read(io)
        end
        return (status = status, headers = headers, body = resp_body)
    finally
        close(io)
    end
end

function _pbr_service_error(status::Int, body::Vector{UInt8})
    code = ""
    msg = String(copy(body))
    part = nothing
    try
        parsed = JSON3.read(msg)
        if parsed isa AbstractDict && haskey(parsed, :error)
            err = parsed[:error]
            code = string(get(err, :code, ""))
            msg = string(get(err, :message, msg))
            p = get(err, :part, nothing)
            part = p === nothing ? nothing : string(p)
        end
    catch
    end
    if code == "path"
        throw(PbrRefused(:path, msg; path = part))
    elseif code == "version" && occursin("container", lowercase(msg))
        throw(PbrRefused(:version, msg))
    elseif code == "refused"
        throw(PbrRefused(:refused, msg; path = part))
    elseif code == "invalid" && occursin("not a zip", lowercase(msg))
        throw(PbrRefused(:not_container, msg))
    end
    throw(PbrError(isempty(code) ? "pbr service error ($status): $msg" : "$code: $msg"))
end

function _pbr_service_ok(resp)
    200 <= resp.status < 300 || _pbr_service_error(resp.status, resp.body)
    resp
end

# Convert manifest / record values to paperboat-pbr/0 JSON values (api.md 1.3).
const _PBR_SAFE_INT = Int64(1) << 53

function _pbr_json_value(v)
    v === nothing && return nothing
    v === missing && return nothing
    v isa Bool && return v
    if v isa Integer
        i = Int64(v)
        return (-_PBR_SAFE_INT <= i <= _PBR_SAFE_INT) ? i : string(i)
    end
    if v isa AbstractFloat
        x = Float64(v)
        isnan(x) && return "NaN"
        isinf(x) && return x > 0 ? "Inf" : "-Inf"
        return x
    end
    (v isa PbrTime || v isa DateTime) && return format_time(v)
    v isa Date && return Dates.format(v, dateformat"yyyy-mm-dd")
    v isa Symbol && return String(v)
    v isa AbstractString && return String(v)
    if v isa AbstractDict
        return OrderedDict{String, Any}(string(k) => _pbr_json_value(val) for (k, val) in v)
    end
    if v isa NamedTuple
        return OrderedDict{String, Any}(string(k) => _pbr_json_value(val) for (k, val) in pairs(v))
    end
    if v isa AbstractVector || v isa Tuple
        return Any[_pbr_json_value(x) for x in v]
    end
    string(v)
end

function _pbr_service_post_json(sock::AbstractString, route::AbstractString, payload;
                                query = Pair{String, String}[])
    resp = pbr_http_request(sock, "POST", route; query,
                            body = JSON3.write(_pbr_json_value(payload)),
                            content_type = "application/json")
    _pbr_service_ok(resp)
    isempty(resp.body) ? OrderedDict{String, Any}() : JSON3.read(String(resp.body))
end

# Read a PbrContainer + per-part hashes via paperboat-pbr/0 (GET manifest?as=toml, parts, part).
function read_pbr_service(sock::AbstractString, path::AbstractString)
    rel = service_relpath(path)
    m_resp = _pbr_service_ok(pbr_http_request(sock, "GET", "manifest";
                                              query = ["path" => rel, "as" => "toml"]))
    raw_manifest = m_resp.body
    length(raw_manifest) > PBR_MANIFEST_LIMIT && throw(PbrRefused(:not_container, "$PBR_MANIFEST is over 1 MiB"))
    m = try
        read_toml(String(copy(raw_manifest)))
    catch e
        e isa PbrError || rethrow()
        throw(PbrRefused(:not_container, "$PBR_MANIFEST is not TOML: $(e.msg)"))
    end
    get(m, "format", nothing) == "paperboat" ||
        throw(PbrRefused(:not_container, "$PBR_MANIFEST does not say format = \"paperboat\""))
    major, _ = major_minor(get(m, "version", nothing), "version")
    major > PBR_MAJOR &&
        throw(PbrRefused(:version, "container $(m["version"]): this reader knows $PBR_VERSION_READ; a newer Paperboat reads it";
                         needs = m["version"]))
    get(m, "kind", nothing) isa String || throw(PbrRefused(:not_container, "$PBR_MANIFEST has no kind"))
    kind, state, kind_version = m["kind"], get(m, "state", nothing), get(m, "kind_version", nothing)
    known = get(PBR_KINDS, kind, nothing)
    kind_major = major_minor(kind_version, "kind_version")[1]
    spec = known !== nothing && kind_major == known.major ? known : nothing

    p_resp = _pbr_service_ok(pbr_http_request(sock, "GET", "parts"; query = ["path" => rel]))
    p_json = JSON3.read(String(p_resp.body))

    listed_map = Dict{String, TomlTable}()
    for p in get(m, "part", Any[])
        p isa AbstractDict && get(p, "path", nothing) isa String && (listed_map[p["path"]] = p)
    end

    parts = OrderedDict{String, PbrPart}()
    hashes = OrderedDict{String, Symbol}()
    entries = Dict{String, Any}(PBR_MANIFEST => raw_manifest)

    part_items = get(p_json, :parts, Any[])
    part_paths = String[string(item[:path]) for item in part_items]
    by_path = Dict{String, Any}(string(item[:path]) => item for item in part_items)
    sort!(part_paths; by = codeunits)
    for n in part_paths
        item = by_path[n]
        is_listed = Bool(get(item, :listed, haskey(listed_map, n)))
        entry = get(listed_map, n, TomlTable())
        parts[n] = PbrPart(n, is_listed, entry)
        h_str = string(get(item, :hash, "unchecked"))
        hashes[n] = h_str == "ok" ? :ok : h_str == "wrong" ? :wrong : :unchecked
    end

    # Fetch CSV parts needed for results tables, events, parameters, log.
    needed = Set{String}()
    if spec !== nothing && kind == "results"
        sec = get(m, "results", nothing)
        if sec isa AbstractDict
            for t in get(sec, "table", Any[])
                t isa AbstractDict && haskey(t, "part") && push!(needed, string(t["part"]))
            end
        end
        for aux in ("events.csv", "parameters.csv", "log.csv")
            haskey(parts, aux) && push!(needed, aux)
        end
    end
    for p in needed
        haskey(parts, p) || continue
        resp = _pbr_service_ok(pbr_http_request(sock, "GET", "part"; query = ["path" => rel, "part" => p]))
        entries[p] = resp.body
    end

    c = PbrContainer(String(path), :service, nothing, entries, m, kind, m["version"], kind_version, state,
                     state == "writing", spec === nothing ? :container : :kind, spec, parts, String[])
    append!(c.unknown, container_unknown(c))
    c, hashes
end
