# ODEProblem(st; …): a station's f for SciML's integrators. Not guaranteed: SciML's integrator computes the steps,
# so its results are Julia's, not the module's run (use simulate for Simplicial's bits).
module JulixBaseSciMLBaseExt

using JulixBase: JulixBase, StationSystem, rhs
using SciMLBase: SciMLBase

# u(t) as a function: a number or vector held, a table read linearly (or held), or the function itself
function input_function(s::StationSystem, u)
    m = length(s.inputs)
    u === nothing && return _ -> zeros(m)
    u isa Function && return t -> (v = u(t); v isa Real ? fill(Float64(v), m) : Vector{Float64}(v))
    u isa Real && return (c = fill(Float64(u), m); _ -> c)
    u isa AbstractVector && (JulixBase.check_length(u, m, "u"); c = Vector{Float64}(u); return _ -> c)
    if u isa NamedTuple && haskey(u, :t) && haskey(u, :u)
        times = Vector{Float64}(u.t)
        vals = u.u isa AbstractVector ? reshape(Vector{Float64}(u.u), :, 1) : Matrix{Float64}(u.u)
        hold = get(u, :interpolation, :linear) === :hold
        return t -> begin
            t <= times[1] && return vals[1, :]
            t >= times[end] && return vals[end, :]
            i = searchsortedlast(times, t)
            hold && return vals[i, :]
            w = (t - times[i]) / (times[i + 1] - times[i])
            vals[i, :] .+ w .* (vals[i + 1, :] .- vals[i, :])
        end
    end
    throw(ArgumentError("u is a number, a vector (one per input), a table (t = …, u = …) or a function u(t)"))
end

"""
    ODEProblem(st::StationSystem; u, p, tspan, x0 = st.x0)

The station's dx/dt = f(t, x, u(t)) as a SciML `ODEProblem` over `tspan`, f computed by the station's module
(`rhs`), its inputs `u` as `simulate` takes them. **Not guaranteed:** the integrator is SciML's, so the results are
not Simplicial's bits; `simulate` runs the engine's own.
"""
function SciMLBase.ODEProblem(s0::StationSystem; u = nothing, p = nothing, tspan, x0 = nothing)
    s = JulixBase.with_props(s0, p)
    uf = input_function(s, u)
    f!(dx, x, _, t) = (dx .= rhs(s, t, x, uf(t)); nothing)
    SciMLBase.ODEProblem(f!, x0 === nothing ? copy(s.x0) : Vector{Float64}(x0), (Float64(tspan[1]), Float64(tspan[2])))
end

end
