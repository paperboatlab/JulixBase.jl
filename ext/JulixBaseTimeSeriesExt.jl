module JulixBaseTimeSeriesExt

using Dates: Date, DateTime, Millisecond, value
import JulixBase: Series
using JulixBase: Event, _combine_columns_3d, _series_channels
using TimeSeries: TimeSeries, TimeArray

# TimeArray has a flat column axis. Its metadata carries the Series shape and
# fields that are independent of its sample values and column names.
struct SeriesMetadata
    start::DateTime
    shape::Tuple{Vararg{Int}}
    columns::Vector{Symbol}
    labels::Union{Nothing, Vector{String}}
    name::String
    unit::Union{Nothing, String}
    interpolation::Symbol
    events::Vector{Event}
    dt::Union{Nothing, Float64}
    description::Union{Nothing, String}
end

seconds_between(t::DateTime, start::DateTime) = (Int128(value(t)) - value(start)) / 1000

function timestamp_at(start::DateTime, t::Float64)
    isfinite(t) || throw(ArgumentError("TimeArray requires finite Series times, got $t"))
    ms = round(Int64, 1000 * t)
    Base.Checked.checked_add(value(start), ms)
    start + Millisecond(ms)
end

function TimeSeries.TimeArray(s::Series)
    start = s.start
    start === nothing && throw(ArgumentError("TimeArray requires a calendar start. Construct the Series with start = DateTime(…)."))
    timestamps = [timestamp_at(start, t) for t in s.t]
    names, columns = _series_channels(s)
    colnames = Symbol[Symbol(n) for n in names]
    if ndims(s.value) == 1 && s.labels === nothing && !isempty(s.name)
        colnames[1] = Symbol(s.name)
    end
    allunique(colnames) || throw(ArgumentError("TimeArray requires unique Series column names"))
    vals = if ndims(s.value) < 3
        copy(s.value)
    else
        flat = Matrix{eltype(s.value)}(undef, length(s), length(colnames))
        for (i, column) in enumerate(columns)
            flat[:, i] = column
        end
        flat
    end
    labels = s.labels === nothing ? nothing : copy(s.labels)
    meta = SeriesMetadata(start, size(s.value)[2:end], copy(colnames), labels, s.name, s.unit,
                          s.interpolation, copy(s.events), s.dt, s.description)
    TimeArray(timestamps, vals, colnames, meta)
end

function Series(ta::TimeArray)
    timestamps = TimeSeries.timestamp(ta)
    eltype(timestamps) <: Union{Date, DateTime} ||
        throw(ArgumentError("Series requires TimeArray timestamps of type Date or DateTime"))
    vals = TimeSeries.values(ta)
    ndims(vals) in (1, 2) || throw(ArgumentError("Series requires vector or matrix TimeArray values"))
    cols = TimeSeries.colnames(ta)
    meta = TimeSeries.meta(ta)
    if meta !== nothing && !(meta isa SeriesMetadata)
        throw(ArgumentError("Series cannot store arbitrary TimeArray metadata. Pass TimeArray(ta; meta = nothing) to omit it explicitly."))
    end
    start = isempty(timestamps) ? (meta === nothing ? nothing : meta.start) : DateTime(first(timestamps))
    ts = Float64[seconds_between(DateTime(t), start) for t in timestamps]
    if meta === nothing
        return Series(ts, copy(vals); start, labels = String.(cols))
    end

    cols == meta.columns || throw(ArgumentError("TimeArray columns differ from the stored Series columns"))
    data = if length(meta.shape) == 2 && !isempty(cols)
        _combine_columns_3d(collect(eachcol(vals)), meta.shape...)
    else
        copy(reshape(vals, length(ts), meta.shape...))
    end
    offset = seconds_between(start, meta.start)
    events = [Event(e.t - offset, e.name; e.kind, e.value, e.note) for e in meta.events]
    Series(ts, data; start, meta.labels, meta.name, meta.unit, meta.interpolation, events,
           meta.dt, meta.description)
end

end
