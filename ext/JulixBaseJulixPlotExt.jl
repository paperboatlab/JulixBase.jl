# JulixPlot recipes for station runs: `lines(r)` a figure with an axis per output (or series), `lines!(ax, r, name)`
# one of them in an axis of yours.
module JulixBaseJulixPlotExt

using JulixBase: JulixBase, SystemRun, FlowRun, Series, _series_channels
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

function series_ylabel(s::Series)
    name = isempty(s.name) ? "value" : s.name
    (s.unit === nothing || isempty(s.unit)) ? name : "$name ($(s.unit))"
end

function JulixPlot.lines!(ax::Axis, s::Series; kwargs...)
    names, columns = _series_channels(s)
    if ndims(s.value) == 1 && s.labels === nothing && !isempty(s.name)
        names = (s.name,)
    end
    plots = map(zip(names, columns)) do (name, column)
        if s.interpolation === :hold
            JulixPlot.stairs!(ax, s.t, column; label = name, kwargs..., step = :post)
        elseif s.interpolation === :none
            JulixPlot.scatter!(ax, s.t, column; label = name, kwargs...)
        else
            JulixPlot.lines!(ax, s.t, column; label = name, kwargs...)
        end
    end
    for event in s.events
        JulixPlot.vlines!(ax, [event.t]; ymax = 0.08, label = event.name)
    end
    JulixPlot.is_empty_text(ax.xlabel[]) && (ax.xlabel = "t [s]")
    JulixPlot.is_empty_text(ax.ylabel[]) && (ax.ylabel = series_ylabel(s))
    ndims(s.value) == 1 ? only(plots) : plots
end

function JulixPlot.lines(s::Series; figure = (;), axis = (;), kwargs...)
    fig = Figure(; figure...)
    ax = Axis(fig[1, 1]; axis...)
    JulixPlot.lines!(ax, s; kwargs...)
    # the y axis names one plain series; several channels and the events are named in the legend alone
    (ndims(s.value) == 1 && s.labels === nothing && isempty(s.events)) || JulixPlot.axislegend(ax)
    fig
end

end
