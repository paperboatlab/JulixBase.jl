# The precompile cache of station modules, shared with Paperboat's station host: its layout, key, header and writers'
# rules are paperboat's docs/runtime.md ("The precompile cache: station modules"), implemented as its
# src/lib/module_cache.cpp does, so either host loads what the other compiled.
#
#   <PAPERBOAT_HOME>/cache/modules/<wasmtime version>/<cpu>/<sha256>.cwasm

"""The cache's root: `<PAPERBOAT_HOME>/cache/modules` (paperboat's `paths::home()`)."""
function module_cache_root()
    home = get(ENV, "PAPERBOAT_HOME", "")
    if isempty(home)
        if Sys.iswindows() && !isempty(get(ENV, "LOCALAPPDATA", ""))
            home = joinpath(ENV["LOCALAPPDATA"], "paperboat")
        elseif !isempty(get(ENV, "XDG_DATA_HOME", ""))
            home = joinpath(ENV["XDG_DATA_HOME"], "paperboat")
        else
            home = joinpath(get(ENV, "HOME", homedir()), ".local", "share", "paperboat")
        end
    end
    joinpath(home, "cache", "modules")
end

"""What this CPU offers, as the key reads it: Linux's first processor's `flags` (x86) or `Features` (arm64) in
`/proc/cpuinfo`; elsewhere the CPU's name."""
function cpu_features()
    Sys.islinux() || return Sys.cpu_info()[1].model
    for line in eachline("/proc/cpuinfo")
        isempty(strip(line)) && break  # the first processor's block only
        colon = findfirst(':', line)
        colon === nothing && continue
        strip(line[1:colon - 1]) in ("flags", "Features") && return String(strip(line[colon + 1:end]))
    end
    ""
end

"""`<arch>-<16 hex>`: the first 16 hex of the SHA-256 of the CPU's words, sorted, each once, one space between."""
cpu_key(arch::AbstractString, features::AbstractString) =
    string(arch, "-", bytes2hex(SHA.sha256(join(sort(unique(split(features))), " ")))[1:16])

const CPU = Ref{String}("")
cpu() = isempty(CPU[]) ? (CPU[] = cpu_key(string(Sys.ARCH), cpu_features())) : CPU[]

struct CacheKey
    wasmtime::String
    cpu::String
    sha256::String
end
cache_key(wasm::AbstractVector{UInt8}) = CacheKey(WASMTIME_VERSION, cpu(), bytes2hex(SHA.sha256(wasm)))

function check_key(k::CacheKey)
    ok = occursin(r"^[0-9A-Za-z.+-]{1,64}$", k.wasmtime) && !occursin("..", k.wasmtime) &&
         occursin(r"^[a-z0-9_]{1,16}-[0-9a-f]{16}$", k.cpu) && occursin(r"^[0-9a-f]{64}$", k.sha256)
    ok || throw(ArgumentError("not a module cache key: $(k.wasmtime)/$(k.cpu)/$(k.sha256)"))
end

cache_file(root, k::CacheKey) = (check_key(k); joinpath(root, k.wasmtime, k.cpu, k.sha256 * ".cwasm"))

"""The header that ties a `.cwasm` to its name (docs/runtime.md): every line ASCII, the last one empty."""
cache_header(k::CacheKey, payload::AbstractVector{UInt8}) =
    "paperboat-cwasm 1\nwasmtime $(k.wasmtime)\ncpu $(k.cpu)\nmodule $(k.sha256)\npayload $(bytes2hex(SHA.sha256(payload)))\nbytes $(length(payload))\n\n"

geteuid() = Sys.iswindows() ? UInt32(0) : ccall(:geteuid, UInt32, ())

# The cache trusts its writers, so only this user may be one: the .cwasm and its folders up to the root must each be
# this user's, not symlinks, and writable by no one else (Windows: %LOCALAPPDATA% is the user's own)
function trusted(root, f)
    Sys.iswindows() && return true
    own(p, dir) = (s = lstat(p); (dir ? isdir(s) : isfile(s)) && !islink(s) && s.uid == geteuid() && (s.mode & 0o022) == 0)
    cpu_dir = dirname(f)
    own(f, false) && own(cpu_dir, true) && own(dirname(cpu_dir), true) && own(root, true)
end

"""The payload of a matching, trusted `.cwasm`, else `nothing`; `refused[]` when a file was there but didn't match."""
function cache_load(root, k::CacheKey, refused::Ref{Bool})
    refused[] = false
    f = cache_file(root, k)
    (isfile(f) && trusted(root, f)) || return nothing
    try touch(f) catch end  # used now; a read-only cache still loads
    bytes = try read(f) catch; return nothing end
    head_end = findfirst(codeunits("\n\n"), bytes)
    if head_end === nothing || last(head_end) > 512
        refused[] = true
        return nothing
    end
    payload = bytes[last(head_end) + 1:end]
    head = String(bytes[1:last(head_end)])
    # its size first (cheap: a torn file stops here), then exactly the header this payload would have
    if !endswith(head, "\nbytes $(length(payload))\n\n") || head != cache_header(k, payload)
        refused[] = true
        return nothing
    end
    payload
end

function private_dirs(root, dir)
    mkpath(dir)
    d = dir
    while true
        Sys.iswindows() || chmod(d, 0o700)
        (d == root || dirname(d) == d) && break
        d = dirname(d)
    end
end

const O_CREAT_EXCL_WRONLY = Base.Filesystem.JL_O_CREAT | Base.Filesystem.JL_O_EXCL | Base.Filesystem.JL_O_WRONLY

"""Stores a `.cwasm`: header and payload to a new temp file in its folder (0600, exclusive), synced, renamed over."""
function cache_store(root, k::CacheKey, payload::Vector{UInt8})
    f = cache_file(root, k)
    private_dirs(root, dirname(f))
    tmp = joinpath(dirname(f), "." * basename(f) * ".tmp-" * string(rand(UInt32)))
    io = Base.Filesystem.open(tmp, O_CREAT_EXCL_WRONLY | (Sys.iswindows() ? 0 : Base.Filesystem.JL_O_NOFOLLOW), 0o600)
    try
        try
            write(io, codeunits(cache_header(k, payload)))
            write(io, payload)
            fd = Base.Filesystem.fd(io)
            # Windows: the file's OS handle (a WindowsRawSocket), flushed by FlushFileBuffers
            ok = @static Sys.iswindows() ? ccall((:FlushFileBuffers, "kernel32"), stdcall, Cint, (Base.Libc.WindowsRawSocket,), fd) != 0 :
                                           ccall(:fsync, Cint, (Cint,), fd) == 0
            ok || error("can't sync $tmp")
        finally
            close(io)
        end
        # atomic: a reader sees the old file or the new one
        r = ccall(:jl_fs_rename, Int32, (Cstring, Cstring), tmp, f)
        r == 0 || error("can't rename $tmp to $f")
    catch
        rm(tmp; force = true)
        rethrow()
    end
    f
end

cache_forget(root, k::CacheKey) = rm(cache_file(root, k); force = true)
