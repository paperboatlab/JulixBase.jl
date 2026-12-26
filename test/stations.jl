# Stations through Wasmtime: the stations test/make_stations.sh packs (CI's `stations` job), from
# JULIXBASE_STATIONS or test/stations. Without them these tests are skipped, except on CI.

const STATIONS_DIR = get(ENV, "JULIXBASE_STATIONS", joinpath(@__DIR__, "stations"))
const HAVE_STATIONS = isfile(joinpath(STATIONS_DIR, "Tank.pst"))
haskey(ENV, "CI") && !HAVE_STATIONS && error("no stations in $STATIONS_DIR: test/make_stations.sh makes them")
station_path(name) = joinpath(STATIONS_DIR, name * ".pst")
same_bits(a::Float64, b::Float64) = reinterpret(UInt64, a) == reinterpret(UInt64, b)

# A station that runs an FMU (Articula 0.1's FMU path, gone in articula#186): refused as Simplicial refuses it, naming
# the command that exports it again on the equations path. No module or Wasmtime needed.
@testset "a package that runs an FMU" begin
    Z = JulixBase.ZipArchives
    function pack(path, files)
        meta = Dict("format" => 0, "name" => "motor-msd-viz", "version" => "0.1.0",
                    "files" => [Dict("path" => n, "size" => sizeof(d), "sha256" => bytes2hex(JulixBase.SHA.sha256(d))) for (n, d) in files])
        Z.ZipWriter(path) do w
            Z.zip_writefile(w, "PACKAGE.json", codeunits(JSON3.write(meta)))
            for (n, d) in files
                Z.zip_writefile(w, n, codeunits(d))
            end
        end
        path
    end
    dir = mktempdir()
    viz = pack(joinpath(dir, "MotorMSDViz.pst"), ["main.cpp" => "int main() {}\n", "fmu/MotorMSDViz.fmu" => "PK",
                                                 "descriptor.toml" => "[station]\n"])
    write(joinpath(dir, "io.txt"), "x = 1\n")
    @test_throws "is not a station package" JulixBase.read_pst(joinpath(dir, "io.txt"))
    e = try JulixBase.read_pst(viz); nothing catch err; err end
    @test e isa StationError
    @test startswith(e.msg, "It runs an FMU (fmu/MotorMSDViz.fmu), which JulixBase doesn't run: a station runs from its " *
                            "WebAssembly module, and an FMU is native code. Export it again on the equations path, with " *
                            "Articula 0.4.0 or newer: articula export --from-pst ")
    Sys.iswindows() || @test endswith(e.msg, "--from-pst $viz")  # a Windows path has a backslash, so it is quoted
    @test_throws StationError Station(viz)
    # its sources load the FMU, with no fmu/ folder; a path a shell must have quoted
    odd = pack(joinpath(dir, "it's here.pst"), ["main.cpp" => "int main() {}\n",
                                                "domain/viz.cpp" => "auto d = std::getenv(\"PAPERBOAT_FMU_DIR\");\n"])
    e = try JulixBase.read_pst(odd); nothing catch err; err end
    @test e isa StationError
    @test occursin("It runs an FMU (the one its sources load from PAPERBOAT_FMU_DIR), which JulixBase doesn't run", e.msg)
    @test endswith(e.msg, "articula export --from-pst '" * replace(odd, "'" => "'\\''") * "'")
    # no FMU: the package's own error, as before
    plain = pack(joinpath(dir, "Plain.pst"), ["main.cpp" => "int main() {}\n"])
    e = try JulixBase.read_pst(plain); nothing catch err; err end
    @test e isa StationError && occursin("carries no station module", e.msg)
end

if !HAVE_STATIONS
    @info "No stations in $STATIONS_DIR (test/make_stations.sh): the station tests are skipped"
else

# A precompile cache of the tests' own
ENV["PAPERBOAT_HOME"] = mktempdir()

@testset "the station engine" begin
    @test JulixBase.WASMTIME_VERSION == "48.0.11"
    JulixBase.load_wasmtime()
    @test occursin("48.0.11", JulixBase.LIBWASMTIME[])
    # the CPU key, as docs/runtime.md gives it
    @test JulixBase.cpu_key("x86_64", "fpu sse2 avx2") == "x86_64-bf17f8520e471888"
    @test JulixBase.cpu_key("x86_64", " avx2  fpu sse2 fpu ") == "x86_64-bf17f8520e471888"
    @test occursin(r"^(x86_64|aarch64)-[0-9a-f]{16}$", JulixBase.cpu())
    # a module using threads (shared memory) doesn't compile: the engine's settings hold
    shared = UInt8[0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,  # \0asm, version 1
                   0x05, 0x04, 0x01, 0x03, 0x01, 0x01]               # memory section: one shared memory, 1..1 pages
    @test_throws JulixBase.WasmtimeError JulixBase.load_module(shared; cache = nothing)
end

# Modules made by hand, as paperboat's tests/module_host_test.cpp makes them, so both hosts are shown the same
leb(n) = (out = UInt8[]; while true; b = UInt8(n & 0x7f); n >>= 7; n == 0 ? (push!(out, b); return out) : push!(out, b | 0x80); end)
wvec(items) = vcat(leb(length(items)), items...)
section(id, items) = (body = wvec(items); vcat(UInt8(id), leb(length(body)), body))
wname(s) = vcat(leb(sizeof(s)), codeunits(s))
code(ops...) = (body = vcat(0x00, ops..., 0x0b); vcat(leb(length(body)), body))  # no locals
wasm(sections...) = vcat(UInt8[0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00], sections...)
f64(bits::UInt64) = vcat(0x44, reinterpret(UInt8, [bits]))

@testset "the station engine, as Paperboat's station host" begin
    # relaxed SIMD (f32x4.relaxed_madd) is refused: its results differ between CPUs
    zero128 = vcat(0xfd, 0x0c, zeros(UInt8, 16))
    relaxed = wasm(section(1, [UInt8[0x60, 0x00, 0x01, 0x7b]]), section(3, [0x00]),
                   section(10, [code(zero128, zero128, zero128, UInt8[0xfd, 0x85, 0x02])]))
    err = try JulixBase.load_module(relaxed; cache = nothing); nothing catch e; e end
    @test err isa JulixBase.WasmtimeError && occursin("relaxed", err.msg)

    # () -> (); (i32) -> i32: _initialize, grow (memory.grow) and nan (a payload NaN stored, one computed)
    m = JulixBase.load_module(wasm(
        section(1, [UInt8[0x60, 0x00, 0x00], UInt8[0x60, 0x01, 0x7f, 0x01, 0x7f]]),
        section(3, [0x00, 0x01, 0x00]),
        section(5, [UInt8[0x00, 0x01]]),  # a memory of 1 page, no maximum
        section(7, [vcat(wname("memory"), 0x02, 0x00), vcat(wname("_initialize"), 0x00, 0x00),
                    vcat(wname("grow"), 0x00, 0x01), vcat(wname("nan"), 0x00, 0x02)]),
        section(10, [code(),
                     code(UInt8[0x20, 0x00, 0x40, 0x00]),
                     code(UInt8[0x41, 0x00], f64(0x7ff8000000000001), UInt8[0x39, 0x03, 0x00],
                          UInt8[0x41, 0x08], f64(0x7ff4000000000001), f64(0x0000000000000000), UInt8[0xa0, 0x39, 0x03, 0x00])])))
    # a station's store grows to 1 GiB (16384 pages) and no further; one without the limit goes past
    inst = JulixBase.Instance(m)
    @test JulixBase.i32(inst, "grow", Int32(16383)) == 1
    @test JulixBase.i32(inst, "grow", Int32(1)) == -1
    close(inst)
    inst = JulixBase.Instance(m)
    @test JulixBase.i32(inst, "grow", Int32(16384)) == -1
    close(inst)
    inst = JulixBase.Instance(m; limit = false)
    @test JulixBase.i32(inst, "grow", Int32(16384)) == 1
    close(inst)
    # a NaN with a payload comes out of the module as the canonical NaN
    inst = JulixBase.Instance(m)
    JulixBase.call(inst, "nan")
    @test reinterpret(UInt64, JulixBase.memory(inst)[1:8])[1] == 0x7ff8000000000001  # the module's own bits
    @test reinterpret(UInt64, JulixBase.doubles(inst, 0, 2)) == [0x7ff8000000000000, 0x7ff8000000000000]
    close(inst)
end

# A module by hand that reaches for files: `read(path)` is a file's first four bytes (-1: it doesn't open), `open(path,
# oflags, rights)` and `unlink(path)` are WASI's errno, on folder 3, the first the module is given. As a station, its
# pb_open succeeds only if it can read model.json beside its descriptor, as an Articula station does.
sleb(n) = (out = UInt8[]; while true; b = UInt8(n & 0x7f); n >>= 7
    (n == 0 && b & 0x40 == 0) || (n == -1 && b & 0x40 != 0) ? (push!(out, b); return out) : push!(out, b | 0x80); end)
int(n) = vcat(0x41, sleb(n))
const I32, I64 = 0x7f, 0x7e
ftype(params, results) = vcat(0x60, wvec([[p] for p in params]), wvec([[r] for r in results]))
function file_module()
    types = [ftype([], []), ftype([], [I32]), ftype([I32], [I32]), ftype([I32], []), ftype([I32, I32], [I32]),
             ftype([I32, I32, I32, I32, I32, I64, I64, I32, I32], [I32]), ftype([I32, I32, I32, I32], [I32]),
             ftype([I32, I32, I32], [I32])]
    imported = ["path_open" => 5, "fd_read" => 6, "path_unlink_file" => 7]  # functions 0, 1, 2
    get(i) = UInt8[0x20, i]
    store = UInt8[0x36, 0x02, 0x00]
    load = UInt8[0x28, 0x02, 0x00]
    own = [  # functions 3, 4, ...: name, type, body
        ("_initialize", 0, UInt8[]),
        ("open", 6, vcat(int(3), int(1), get(0), get(1), get(2), get(3), 0xad, 0x42, 0x00, int(0), int(8), 0x10, 0x00)),
        ("read", 4, vcat(get(0), get(1), int(0), int(2), 0x10, 0x04,  # open, to read
                         0x04, I32, int(-1), 0x05,
                         int(16), int(32), store, int(20), int(4), store,  # one buffer of 4 bytes at 32
                         int(8), load, int(16), int(1), int(24), 0x10, 0x01, 0x1a, int(32), load, 0x0b)),
        ("unlink", 4, vcat(int(3), get(0), get(1), 0x10, 0x02)),
        ("pb_abi", 1, int(3)),
        ("pb_alloc", 2, int(4096)),
        ("pb_free", 3, UInt8[]),
        ("pb_open", 4, vcat(int(100), int(10), 0x10, 0x05, int(-1), 0x46, 0x04, I32, int(-4), 0x05, int(0), 0x0b)),
        ("pb_error", 1, int(0)),
    ]
    wasm(section(1, types),
         section(2, [vcat(wname("wasi_snapshot_preview1"), wname(n), 0x00, UInt8(t)) for (n, t) in imported]),
         section(3, [[UInt8(t)] for (_, t, _) in own]),
         section(5, [UInt8[0x00, 0x01]]),
         section(7, vcat([vcat(wname("memory"), 0x02, 0x00)],
                         [vcat(wname(n), 0x00, UInt8(i + 2)) for (i, (n, _, _)) in enumerate(own)])),
         section(10, [code(body) for (_, _, body) in own]),
         section(11, [vcat(0x00, int(100), 0x0b, leb(10), codeunits("model.json"))]))
end

@testset "a station's module reads its package's files, and nothing else" begin
    Z = JulixBase.ZipArchives
    with_path(f, inst, path) = (at = 200; copyto!(JulixBase.memory(inst), at + 1, codeunits(path));
                                f(Int32(at), Int32(sizeof(path))))
    read4(inst, path) = with_path((a, n) -> JulixBase.i32(inst, "read", a, n), inst, path)
    open_(inst, path, oflags, rights) =
        with_path((a, n) -> JulixBase.i32(inst, "open", a, n, Int32(oflags), Int32(rights)), inst, path)
    unlink(inst, path) = with_path((a, n) -> JulixBase.i32(inst, "unlink", a, n), inst, path)
    four(s) = reinterpret(Int32, Vector{UInt8}(codeunits(s))[1:4])[1]
    creat, trunc, to_read, to_write = 1, 8, 2, 64  # WASI's oflags and rights

    bytes = file_module()
    function pack(path, files; link = nothing)
        all = vcat(["station.wasm" => bytes], [n => Vector{UInt8}(codeunits(d)) for (n, d) in files])
        listed = link === nothing ? all : vcat(all, [first(link) => Vector{UInt8}(codeunits(last(link)))])
        hex(d) = bytes2hex(JulixBase.SHA.sha256(d))
        meta = Dict("format" => 0, "name" => "reads", "module" => Dict("path" => "station.wasm", "sha256" => hex(bytes), "abi" => 3),
                    "files" => [Dict("path" => n, "sha256" => hex(d)) for (n, d) in listed])
        Z.ZipWriter(open(path, "w"); own_io = true, check_names = false) do w  # it writes no link otherwise
            Z.zip_writefile(w, "PACKAGE.json", codeunits(JSON3.write(meta)))
            for (n, d) in all
                Z.zip_writefile(w, n, d)
            end
            link === nothing || Z.zip_symlink(w, last(link), first(link))
        end
        path
    end

    dir = mktempdir()
    files = ["descriptor.toml" => "[station]\n", "model.json" => "{\"m\": 1}\n", "data/in.txt" => "data\n"]
    st = JulixBase.load_station(pack(joinpath(dir, "reads.pst"), files))
    @test read4(st.instance, "model.json") == four("{\"m\"")
    @test read4(st.instance, "data/in.txt") == four("data")
    @test open_(st.instance, "model.json", 0, to_read) == 0
    # it can't write: not into a file, not a new one, not by emptying or removing one
    @test open_(st.instance, "model.json", 0, to_write) != 0
    @test open_(st.instance, "new.txt", creat, to_write) != 0
    @test open_(st.instance, "model.json", trunc, to_write) != 0
    @test unlink(st.instance, "model.json") != 0
    @test read4(st.instance, "model.json") == four("{\"m\"")
    @test read4(st.instance, "new.txt") == -1
    # without the file it needs, it doesn't open
    @test_throws "pb_open: failed" JulixBase.load_station(pack(joinpath(dir, "bare.pst"), ["descriptor.toml" => "[station]\n"]))

    # nothing outside its folder: not above it, not by an absolute path, not through a link
    root = mktempdir()
    write(joinpath(root, "secret.txt"), "secret")
    folder = mkdir(joinpath(root, "station"))
    write(joinpath(folder, "here.txt"), "here")
    inst = JulixBase.Instance(JulixBase.load_module(bytes; cache = nothing); folder)
    @test read4(inst, "here.txt") == four("here")
    @test read4(inst, "../secret.txt") == -1
    @test read4(inst, joinpath(root, "secret.txt")) == -1
    if !Sys.iswindows()
        symlink("../secret.txt", joinpath(folder, "up"))
        symlink(joinpath(root, "secret.txt"), joinpath(folder, "abs"))
        @test read4(inst, "up") == -1
        @test read4(inst, "abs") == -1
    end
    close(inst)
    # without a folder it is given none
    inst = JulixBase.Instance(JulixBase.load_module(bytes; cache = nothing))
    @test read4(inst, "here.txt") == -1
    close(inst)

    # the folder is private, a link in the package is a plain file in it, and no name leads out of it
    linked = JulixBase.read_pst(pack(joinpath(dir, "linked.pst"), files; link = "link" => "../secret.txt"))
    made = JulixBase.station_folder(linked.files, "linked.pst")
    @test !islink(joinpath(made, "link")) && read(joinpath(made, "link"), String) == "../secret.txt"
    @test read(joinpath(made, "data", "in.txt"), String) == "data\n"
    Sys.iswindows() || @test filemode(made) & 0o777 == 0o700
    for name in ("../out", "a/../../out", "/tmp/out", "a//b", "./a", "a/")
        @test_throws "has no name inside the package" JulixBase.station_folder(Dict(name => UInt8[]), "x.pst")
    end
end

@testset "the precompile cache" begin
    root = mktempdir()
    wasm = JulixBase.read_pst(station_path("Tank")).wasm
    k = JulixBase.cache_key(wasm)
    @test JulixBase.load_module(wasm; cache = root).from === :compiled
    f = JulixBase.cache_file(root, k)
    @test f == joinpath(root, "48.0.11", JulixBase.cpu(), k.sha256 * ".cwasm")
    isfile(f) || @info "the cache's store failed" JulixBase.CACHE_ERROR[]
    @test isfile(f)
    if !Sys.iswindows()
        @test filemode(f) & 0o777 == 0o600
        @test filemode(dirname(f)) & 0o777 == 0o700
    end
    bytes = read(f)
    header = String(bytes[1:findfirst(codeunits("\n\n"), bytes)[end]])
    @test startswith(header, "paperboat-cwasm 1\nwasmtime 48.0.11\ncpu $(k.cpu)\nmodule $(k.sha256)\npayload ")
    @test JulixBase.load_module(wasm; cache = root).from === :cache
    # a flipped byte: refused, compiled again and replaced
    bytes[end] ⊻= 0xff
    write(f, bytes)
    @test JulixBase.load_module(wasm; cache = root).from === :recompiled
    @test JulixBase.load_module(wasm; cache = root).from === :cache
    # another module's file under this name: refused
    other = JulixBase.read_pst(station_path("MotorMSDLumped")).wasm
    JulixBase.load_module(other; cache = root)
    cp(JulixBase.cache_file(root, JulixBase.cache_key(other)), f; force = true)
    @test JulixBase.load_module(wasm; cache = root).from === :recompiled
    if !Sys.iswindows()
        # a file others may write is never loaded
        chmod(f, 0o666)
        @test JulixBase.load_module(wasm; cache = root).from === :compiled
    end
end

@testset "the declared station ABI must match the module" begin
    Z = JulixBase.ZipArchives
    tank = JulixBase.read_pst(station_path("Tank"))
    @test JulixBase.load_station(station_path("Tank")).abi == tank.abi
    mktempdir() do dir
        # Change only the declaration, keeping the packaged module and its hashes intact.
        zip = Z.ZipReader(tank.bytes)
        meta = copy(tank.meta)
        for abi in (1, 2, 3, 99)
            abi == tank.abi && continue
            meta[:module][:abi] = abi
            path = joinpath(dir, "tank-$abi.pst")
            Z.ZipWriter(path) do w
                Z.zip_writefile(w, "PACKAGE.json", codeunits(JSON3.write(meta)))
                for name in Z.zip_names(zip)
                    name == "PACKAGE.json" || Z.zip_writefile(w, name, Z.zip_readentry(zip, name))
                end
            end
            if abi == 99
                @test_throws StationError JulixBase.read_pst(path)
            else
                @test JulixBase.read_pst(path).abi == abi
            end
            @test_throws StationError JulixBase.load_station(path)
        end
    end
end

@testset "a linear station (the test tank)" begin
    st = Station(station_path("Tank"); p = (x0 = 0.2, tau = 1, d = 0.5))
    @test st isa StationSystem
    @test st.type == "tank"
    @test st.states == ["level"] && st.units["level"] == "m"
    @test length(st.outputs) == 3 && st.outputs[2] == "y"
    @test st.parameters[2] == "tau"
    @test st.kind === :linear
    @test st.x0 == [0.2]
    A, B, C, D = matrices(st)
    @test A == fill(-1.0, 1, 1) && B == fill(1.0, 1, 1) && D[2, 1] == 0.5
    @test size(C) == (3, 1) && size(D) == (3, 1)
    # f and g: one subtraction and division, one multiply and add, each correctly rounded: the same bits here
    x, u = 0.3, 0.9
    @test same_bits(only(rhs(st, 0.1, [x], [u])), (u - x) / 1.0)
    @test same_bits(output(st, 0.1, [x], [u])[2], x + 0.5 * u)
    @test_throws DimensionMismatch rhs(st, 0.0, [1.0, 2.0], [u])
    # the same file is loaded once; another system of it shares its module
    st2 = Station(station_path("Tank"))
    @test st2.station === st.station
    @test st2.handle != st.handle
    @test_throws StationError Station(station_path("Tank"); type = "no_such")
    @test occursin("tank", sprint(show, MIME("text/plain"), st))
end

@testset "QA's stations" begin
    lumped = Station(station_path("MotorMSDLumped"))
    @test lumped.type == "motor-msd-lumped"
    @test lumped.states == ["x1", "x2", "x3"] && lumped.kind === :ode
    @test lumped.inputs == ["u"] && lumped.units["u"] == "V"
    @test lumped.outputs == ["x", "v"] && lumped.units["v"] == "m/s"
    @test lumped.parameters[1:2] == ["R", "L"]
    @test length(rhs(lumped, 0.0, lumped.x0, [1.0])) == 3
    @test length(output(lumped, 0.0, lumped.x0, [1.0])) == 2
    pid = Station(station_path("MotorMSDPID"))
    @test pid.type == "motor-msdpid"
end

end
