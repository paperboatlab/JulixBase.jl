# QA's stations simulated in this Julix session, each run's records against the module's own results
# (simplicial's engine/bench/identity.txt: FNV-1a 64 over every record, 3 s of each flow).
using JulixBase, JulixPlot

mutable struct FNV; h::UInt64; end
fnv!(d, bytes) = (for b in bytes; d.h = (d.h ⊻ b) * 0x00000100000001b3; end; d)
text!(d, s) = (fnv!(d, reinterpret(UInt8, [UInt64(sizeof(s))])); fnv!(d, codeunits(s)))
number!(d, v) = fnv!(d, reinterpret(UInt8, [isnan(v) ? 0x7ff8000000000000 : reinterpret(UInt64, v)]))
function digest(r)
    d = FNV(0xcbf29ce484222325)
    for x in r.records
        text!(d, x.node); text!(d, x.port); number!(d, x.t); fnv!(d, UInt8[x.index])
        x.value isa Float64 ? number!(d, x.value) : x.value isa String ? text!(d, x.value) : foreach(v -> number!(d, v), x.value)
    end
    "$(string(d.h; base = 16, pad = 16)) $(length(r.records))"
end

want = Dict(join(split(l)[1:2], " ") => join(split(l)[3:4], " ") for l in eachline("stations/identity.txt") if !startswith(l, "#"))
println("Julia ", VERSION, ", Wasmtime ", JulixBase.WASMTIME_VERSION, ", ", Sys.MACHINE)
same = 0
for (flow, name) in (("pid-position", "MotorMSDLumped"), ("modelica-pid", "MotorMSDPID")), solver in ("rk4", "rk45", "cvode")
    st = Station("stations/$name.pst")
    r = simulate(st, "stations/$flow.psf"; solver, duration = 3)
    got = digest(r)
    ok = got == want["$flow $solver"]
    global same += ok
    println(rpad("$flow $solver", 20), got, ok ? "  = identity.txt" : "  ≠ identity.txt $(want["$flow $solver"])")
end
println(same, " of 6 bit for bit")

st = Station("stations/MotorMSDLumped.pst")
r = simulate(st, "stations/pid-position.psf"; solver = :rk4, duration = 3)
display(lines(r; names = ["scope-x.a", "scope-x.b", "graph-u"]))
