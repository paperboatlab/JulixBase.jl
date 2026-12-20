# JulixPlot recipes for station runs: `lines(r)` a figure with an axis per output (or series), `lines!(ax, r, name)`
# one of them in an axis of yours.
module JulixBaseJulixPlotExt

using JulixBase: JulixBase, SystemRun, FlowRun
using JulixPlot: JulixPlot, Figure, Axis

label(r::SystemRun, name) = (u = get(r.system.units, name, ""); isempty(u) ? name : "$name [$u]")
label(::FlowRun, name) = name

values_of(r::SystemRun, name) = (s = r[name]; (s.t, Vector{Float64}(s.value)))
function values_of(r::FlowRun, name)
    s = r[name]
    (s.value isa AbstractVector && all(v -> v isa Real, s.value)) ||
        throw(ArgumentError("$name isn't a series of numbers: plot its components"))
    (s.t, Vector{Float64}(s.value))
end

"""`lines!(ax, r, name)`: an output of a system run, or a series of a flow run, against time."""
JulixPlot.lines!(ax::JulixPlot.AbstractAxis, r::Union{SystemRun, FlowRun}, name::AbstractString; kwargs...) =
    JulixPlot.lines!(ax, values_of(r, name)...; label = label(r, name), kwargs...)

numeric(r::SystemRun) = r.system.outputs
numeric(r::FlowRun) = [k for k in keys(r) if (v = r[k].value; v isa AbstractVector && all(x -> x isa Real, v))]

"""
    lines(r; names) -> Figure

A station run's outputs (a system run) or series (a flow run), each against time in an axis of its own, stacked.
`names` picks them. A run fed a Julia callback says it isn't guaranteed in its title.
"""
function JulixPlot.lines(r::Union{SystemRun, FlowRun}; names = numeric(r), kwargs...)
    fig = Figure()
    for (i, name) in enumerate(names)
        title = i == 1 && !r.guaranteed ? "not guaranteed: a Julia callback fed its inputs" : ""
        ax = Axis(fig[i, 1]; ylabel = label(r, name), xlabel = i == length(names) ? "t [s]" : "", title)
        JulixPlot.lines!(ax, r, name; kwargs...)
    end
    fig
end

end
