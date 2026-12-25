# A session's own way to the pbr service (paperboat's docs/pbr/api.md 1.1): the socket PAPERBOAT_PBR names, which reaches
# the session's project and its work folder with the session's rights. Where there is none, or it has no service behind
# it, or a file is elsewhere, the library reads and writes by itself.

"""No service answers on the session's socket."""
struct ServiceGone <: Exception
    msg::String
end
Base.showerror(io::IO, e::ServiceGone) = print(io, "ServiceGone: ", e.msg)

"""A file the session's socket reaches: its `root` there and its `path` in it; `given` is as the caller has it."""
struct ServiceFile
    socket::String
    root::String
    path::String
    given::String
end

function url_encoded(s::AbstractString)
    kept(b) = b < 0x80 && (isletter(Char(b)) || isdigit(Char(b)) || Char(b) in "-._~")
    join(kept(b) ? Char(b) : "%" * uppercase(string(b; base = 16, pad = 2)) for b in codeunits(s))
end

"""
`ask(file, method, route; query, body, type, headers) -> Vector{UInt8}`: the service's answer; its error is the one the
library alone would throw for it.
"""
function ask(file::ServiceFile, method, route; query = (), body = nothing, type = "application/json", headers = ())
    query = isempty(file.root) ? collect(query) : ["root" => file.root; query...]
    body = body isa AbstractDict ? JSON3.write(body) : body
    status, answer = try
        io = Sockets.connect(file.socket)
        try
            ask_http(io, method, "/pbr/0/$route?" * join(("$k=$(url_encoded(v))" for (k, v) in query), '&'), body, type, headers)
        finally
            close(io)
        end
    catch e
        e isa Union{Base.IOError, EOFError, SystemError} || rethrow()
        throw(ServiceGone("the pbr service went away: $(sprint(showerror, e))"))
    end
    status == 200 && return answer
    code, message = try
        error = JSON3.read(answer).error
        String(error.code), String(error.message)
    catch
        "io", "the pbr service answered $status"
    end
    status == 503 && throw(ServiceGone(message))
    code == "refused" && throw(Base.IOError("$(file.given): $message", Base.UV_EACCES))
    code == "missing" && throw(SystemError("$(file.given): $message", Libc.ENOENT))
    code == "io" && throw(Base.IOError("$(file.given): $message", Base.UV_EIO))
    throw(PbrError("$(file.given): $message"))
end

"""A route that takes the file's path."""
ask_of(file::ServiceFile, method, route; query = (), rest...) = ask(file, method, route; query = ["path" => file.path; query...], rest...)

# One request and its answer, on a connection of its own; an answer that breaks off is an EOFError, never a short one
function ask_http(io, method, target, body, type, headers)
    bytes = body === nothing ? UInt8[] : codeunits_of(body)
    lines = ["$method $target HTTP/1.1", "Host: localhost", "Connection: close", "Paperboat-Pbr: 0", "Content-Length: $(length(bytes))"]
    body === nothing || push!(lines, "Content-Type: $type")
    append!(lines, ["$k: $v" for (k, v) in headers])
    write(io, join(lines, "\r\n"), "\r\n\r\n", bytes)
    line() = eof(io) ? throw(EOFError()) : readuntil(io, "\r\n")
    said = match(r"^HTTP/1\.[01] ([0-9]{3})", line())
    said === nothing && throw(EOFError())
    fields = Dict{String, String}()
    while (field = line()) != ""
        name, value = split(field, ':'; limit = 2)
        fields[lowercase(name)] = strip(value)
    end
    whole(n) = (part = read(io, n); length(part) == n ? part : throw(EOFError()))
    answer = UInt8[]
    if lowercase(get(fields, "transfer-encoding", "")) == "chunked"
        while (n = parse(Int, first(split(line(), ';')); base = 16)) > 0
            append!(answer, whole(n))
            line()
        end
    else
        answer = whole(parse(Int, get(fields, "content-length", "0")))
    end
    parse(Int, said[1]), answer
end
codeunits_of(body::AbstractString) = Vector{UInt8}(codeunits(body))
codeunits_of(body) = body

const APPS_OWN = (".paperboat", ".malachite")  # in a project: the service refuses a file there
const SERVICE_ROOTS = Dict{String, Tuple{Any, Vector{NTuple{2, String}}}}()  # by socket: (which one is there, its roots)
const SERVICE_ROOTS_LOCK = ReentrantLock()

# The socket's roots, (folder, name), a folder in another one first: the work folder may be in the project
function service_roots(socket::String)
    lock(SERVICE_ROOTS_LOCK) do
        at = stat(socket)
        there = (at.inode, at.ctime)
        if get(SERVICE_ROOTS, socket, (nothing,))[1] != there
            hello = JSON3.read(ask(ServiceFile(socket, "", "", socket), "GET", "hello"))
            roots = [(realpath(String(r.dir)), String(r.root)) for r in get(hello, :roots, ()) if haskey(r, :dir) && isdir(String(r.dir))]
            SERVICE_ROOTS[socket] = there, sort!(roots; by = r -> -ncodeunits(r[1]))
        end
        SERVICE_ROOTS[socket][2]
    end
end

"""
`service_file(path; last_link = false)`: the `ServiceFile` at `path` when the session's socket reaches it, else `nothing`.
`last_link`: a link at `path` itself is followed, as reading a file does; one that is written over is replaced.
"""
function service_file(path::AbstractString; last_link = false)
    socket = String(strip(get(ENV, "PAPERBOAT_PBR", "")))
    isempty(socket) && return nothing
    given = joinpath(splitpath(abspath(path)))  # without a slash at its end
    at = last_link ? resolved_path(given) : joinpath(resolved_path(dirname(given)), basename(given))
    (endswith(at, ".pbr") || endswith(at, ".pbr.writing")) || return nothing
    roots = try
        service_roots(socket)
    catch e
        e isa Union{ServiceGone, PbrError, SystemError, Base.IOError, ArgumentError} || rethrow()
        return nothing  # no service behind it: alone
    end
    for (folder, root) in roots
        startswith(at, joinpath(folder, "")) || continue
        names = splitpath(relpath(at, folder))
        hidden = any(startswith("."), names[1:end-1]) || startswith(names[end], '.') && !endswith(names[end], ".writing")
        hidden && !(lowercase(names[1]) in APPS_OWN) && return nothing  # a hidden folder of the person's own is nothing to the service
        return ServiceFile(socket, root, join(names, '/'), String(path))
    end
    nothing
end

# `path` with its links resolved, as far as it is there
function resolved_path(path)
    ispath(path) && return realpath(path)
    up = dirname(path)
    up == path ? path : joinpath(resolved_path(up), basename(path))
end

# ---- reading ----

# A part the service reads when it is asked for, with what it says of its hash
struct ServicePart
    file::ServiceFile
    path::String
    hash::Symbol
    at::String  # the file's whole path
    was::Any
end

# Which file is there; a folder's own say nothing of its parts
file_mark(at) = (s = stat(at); isdir(s) ? nothing : (s.inode, s.size, s.mtime))

function part_bytes(p::ServicePart)
    data = ask_of(p.file, "GET", "part"; query = ["part" => p.path])
    file_mark(p.at) == p.was ||  # the service opens the file again for each part
        throw(PbrError("$(p.file.given) has changed since it was opened: open it again"))
    data
end

# A container's entries through the session's socket, or nothing: the socket doesn't reach it, or the service refuses it,
# and the library then refuses it itself, with its own reason
function service_entries(source::String, at::String)
    file = service_file(source; last_link = true)
    file === nothing && return nothing
    try
        was = file_mark(at)
        entries = Dict{String, Any}(PBR_MANIFEST => ask_of(file, "GET", "manifest"; query = ["as" => "toml"]))
        for p in JSON3.read(ask_of(file, "GET", "parts")).parts
            entries[String(p.path)] = ServicePart(file, String(p.path), Symbol(p.hash), at, was)
        end
        isdir(at) && delete!(entries, PBR_MARK)  # a paperboatd older than the mark lists it as a part
        entries
    catch e
        e isa Union{ServiceGone, PbrError, SystemError, Base.IOError} || rethrow()
        nothing
    end
end

# ---- what a writer tells the service ----

"""A value of a manifest that JSON can't carry to the service as it is."""
struct Unsaid <: Exception end

const SERVICE_TIMES = (("created",), ("results", "run", "started"), ("results", "run", "finished"), ("results", "signal", "start_date"))

"""
`said(value, path = ())`: a manifest's values as JSON carries them, each double one that reads back to its bits. The service
makes a time of the keys it knows as one (`SERVICE_TIMES`); a time anywhere else would come out as text there.
"""
said(v::AbstractDict, path::Tuple = ()) = OrderedDict{String, Any}(String(k) => said(x, (path..., String(k))) for (k, x) in v)
said(v::AbstractVector, path::Tuple = ()) = Any[said(x, path) for x in v]
said(v::Union{PbrTime, DateTime}, path::Tuple = ()) = path in SERVICE_TIMES ? format_time(v) : throw(Unsaid())
said(v::AbstractString, path::Tuple = ()) = path in SERVICE_TIMES ? throw(Unsaid()) : String(v)
said(v::Bool, path::Tuple = ()) = v
said(v::Integer, path::Tuple = ()) = typemin(Int64) <= v <= typemax(Int64) ? Int64(v) : throw(Unsaid())
said(v::Real, path::Tuple = ()) = isfinite(Float64(v)) ? Float64(v) : throw(Unsaid())
said(v, path::Tuple = ()) = throw(Unsaid())
