# The state-space model of a station's system at an operating point: exact for a linear station, central differences
# through the module's f and g otherwise. The differences are taken in a fixed order with + − × ÷ only, each
# correctly rounded, so A, B, C, D are the same bits on every platform.

"""
    linearize(st; x = st.x0, u = zeros, p = nothing, t = 0.0) -> (A, B, C, D)

The system's state-space model at state `x`, inputs `u` and time `t` (`p`: props over the system's own):

    dx/dt ≈ A Δx + B Δu,    y ≈ C Δx + D Δu   (around f(t, x, u) and g(t, x, u))

A linear station (`st.kind == :linear`) gives its exact matrices. Otherwise each column is a central difference
through f and g (`rhs`, `output`), the states' columns first, then the inputs', each with the step
`h = sqrt(eps()) * max(1, |v|)` on its own variable `v`, divided by the step as it was taken (`(v + h) - (v - h)`).
"""
function linearize(s0::StationSystem; x = nothing, u = nothing, p = nothing, t::Real = 0.0)
    s = with_props(s0, p)
    n, m, q = length(s.states), length(s.inputs), length(s.outputs)
    xs = x === nothing ? copy(s.x0) : Vector{Float64}(x)
    us = u === nothing ? zeros(m) : Vector{Float64}(u isa Real ? [u] : u)
    check_length(xs, n, "x")
    check_length(us, m, "u")
    s.kind === :linear && return matrices(s)  # exact, at every operating point
    A, B = zeros(n, n), zeros(n, m)
    C, D = zeros(q, n), zeros(q, m)
    column(v, j) = begin
        h = sqrt(eps()) * max(1.0, abs(v[j]))
        hi, lo = copy(v), copy(v)
        hi[j] = v[j] + h
        lo[j] = v[j] - h
        hi, lo, hi[j] - lo[j]
    end
    for j in 1:n
        hi, lo, step = column(xs, j)
        A[:, j] = (rhs(s, t, hi, us) .- rhs(s, t, lo, us)) ./ step
        C[:, j] = (output(s, t, hi, us) .- output(s, t, lo, us)) ./ step
    end
    for j in 1:m
        hi, lo, step = column(us, j)
        B[:, j] = (rhs(s, t, xs, hi) .- rhs(s, t, xs, lo)) ./ step
        D[:, j] = (output(s, t, xs, hi) .- output(s, t, xs, lo)) ./ step
    end
    A, B, C, D
end
