# Time series operations (JulixBase.jl#28):
#   window, findtime, resample, synchronize, vcat, arithmetic & broadcasting with units,
#   addevent / addevent!, deleteevent / deleteevent!, events.

const _SYNC_MODES = (:union, :intersect, :uniform, :first)

_copy_labels(labels::Nothing) = nothing
_copy_labels(labels::Vector{String}) = copy(labels)

function _sort_events!(evs::Vector{Event})
    sort!(evs; by = e -> e.t, alg = Base.Sort.InsertionSort)
    evs
end

function _merge_events(series_list)
    evs = Event[]
    for s in series_list
        append!(evs, s.events)
    end
    _sort_events!(evs)
    unique!(evs)
    evs
end

# ---- events: events, addevent, addevent!, deleteevent, deleteevent! ----

"""
    events(s::Series) -> Vector{Event}

Return the events attached to `s`.
"""
events(s::Series) = s.events

"""
    addevent!(s::Series, e::Event) -> Series
    addevent!(s::Series, t::Real, name::AbstractString; kind = nothing, value = nothing, note = nothing) -> Series

Add event `e` to `s` in place (keeping `s.events` ordered by time) and return `s`.
"""
function addevent!(s::Series, e::Event)
    push!(s.events, e)
    _sort_events!(s.events)
    s
end

addevent!(s::Series, t::Real, name::AbstractString; kind = nothing, value = nothing, note = nothing) =
    addevent!(s, Event(t, name; kind, value, note))

"""
    addevent(s::Series, e::Event) -> Series
    addevent(s::Series, t::Real, name::AbstractString; kind = nothing, value = nothing, note = nothing) -> Series

Return a new [`Series`](@ref) with event `e` added (ordered by time), leaving `s` unchanged.
"""
function addevent(s::Series, e::Event)
    out = s[:]
    addevent!(out, e)
end

addevent(s::Series, t::Real, name::AbstractString; kind = nothing, value = nothing, note = nothing) =
    addevent(s, Event(t, name; kind, value, note))

"""
    deleteevent!(s::Series, name::AbstractString) -> Series
    deleteevent!(s::Series, e::Event) -> Series

Remove all events matching `name` (or equal to `e`) from `s` in place and return `s`.
"""
function deleteevent!(s::Series, name::AbstractString)
    filter!(e -> e.name != name, s.events)
    s
end

function deleteevent!(s::Series, e::Event)
    filter!(ev -> !isequal(ev, e), s.events)
    s
end

"""
    deleteevent(s::Series, name::AbstractString) -> Series
    deleteevent(s::Series, e::Event) -> Series

Return a new [`Series`](@ref) with all events matching `name` (or equal to `e`) removed, leaving `s` unchanged.
"""
function deleteevent(s::Series, name::AbstractString)
    out = s[:]
    deleteevent!(out, name)
end

function deleteevent(s::Series, e::Event)
    out = s[:]
    deleteevent!(out, e)
end

# ---- findtime ----

"""
    findtime(s::Series, t::Real; nearest = false, atol = 0.0, side = :right) -> Union{Int, Nothing}

Return the sample index in `s` for time `t`, or `nothing` when no match exists (or `s` is empty / `t` is `NaN`).

- By default (`nearest = false, atol = 0.0`), requires an exact match `s.t[i] == t`.
- With `atol > 0`, returns the closest sample within `|s.t[i] - t| ≤ atol` (or `nothing`).
- With `nearest = true`, returns the closest sample (subject to `atol` if `atol > 0`; equidistant ties pick the earlier sample).
- For equal-time event pairs, `side = :right` (default, matching `s(t)` and `table_at`) returns the last index at that time,
  and `side = :left` returns the first.
"""
function findtime(s::Series, t::Real; nearest::Bool = false, atol::Real = 0.0, side::Symbol = :right)
    side in (:left, :right) || throw(ArgumentError("side must be :left or :right, got $(repr(side))"))
    atol_f = Float64(atol)
    (isfinite(atol_f) && atol_f >= 0) || throw(ArgumentError("atol must be finite and non-negative, got $atol"))

    tf = Float64(t)
    ts = s.t
    n = length(ts)
    (n == 0 || isnan(tf)) && return nothing

    k = searchsortedfirst(ts, tf; lt = <)
    if k <= n && ts[k] == tf
        return side === :left ? k : searchsortedlast(ts, tf; lt = <)
    end
    (!nearest && atol_f == 0.0) && return nothing

    cand_t = if k == 1
        ts[1]
    elseif k > n
        ts[n]
    else
        d_left = tf - ts[k - 1]
        d_right = ts[k] - tf
        d_left <= d_right ? ts[k - 1] : ts[k]
    end
    if atol_f > 0.0 && !(abs(cand_t - tf) <= atol_f)
        return nothing
    end
    return side === :left ? searchsortedfirst(ts, cand_t; lt = <) : searchsortedlast(ts, cand_t; lt = <)
end

# ---- sample packing & left-limit evaluation helpers ----

function _sample_eltype(sample, nd::Int)
    sample === missing && return Missing
    nd == 1 && return typeof(sample)
    isempty(sample) && return eltype(sample)
    mapreduce(typeof, promote_type, sample)
end

function _pack_samples(samples::Vector, template_val::AbstractArray)
    n = length(samples)
    nd = ndims(template_val)
    tail = size(template_val)[2:end]
    n == 0 && return Array{eltype(template_val)}(undef, 0, tail...)

    T = _sample_eltype(samples[1], nd)
    for i in 2:n
        T = promote_type(T, _sample_eltype(samples[i], nd))
    end
    if nd == 1
        out = Vector{T}(undef, n)
        for i in 1:n
            out[i] = samples[i]
        end
        return out
    elseif nd == 2
        m = tail[1]
        out = Matrix{T}(undef, n, m)
        for i in 1:n
            row = samples[i]
            if row === missing
                for j in 1:m
                    out[i, j] = missing
                end
            else
                for j in 1:m
                    out[i, j] = row[j]
                end
            end
        end
        return out
    else
        r, c = tail[1], tail[2]
        out = Array{T, 3}(undef, n, r, c)
        for i in 1:n
            mat = samples[i]
            if mat === missing
                for a in 1:r, b in 1:c
                    out[i, a, b] = missing
                end
            else
                for a in 1:r, b in 1:c
                    out[i, a, b] = mat[a, b]
                end
            end
        end
        return out
    end
end

_eval_at_index(s::Series, k::Int, interp::Symbol) =
    interp === :linear ? _as_linear_sample(s.value, k) : _sample_at(s.value, k)

# Left-limit evaluation lim_{τ -> t⁻} s(τ) used when resampling onto an equal-time event pair [..., t, t, ...].
function _eval_series_left(s::Series, tf::Float64, interp::Symbol, before::Symbol, after::Symbol)
    ts = s.t
    r = searchsorted(ts, tf; lt = <)
    if isempty(r)
        return _eval_series(s, tf, interp, before, after)
    elseif length(r) >= 2
        return _eval_at_index(s, first(r), interp)
    else
        k = first(r)
        if interp === :hold && k > 1
            return _sample_at(s.value, k - 1)
        end
        return _eval_at_index(s, k, interp)
    end
end

# ---- window ----

"""
    window(s::Series, t1::Real, t2::Real; exact = false, before = :hold, after = :hold) -> Series

Return the samples of `s` in `[t1, t2]` (ends included), preserving metadata, events in `[t1, t2]`, and `dt`
when no boundary samples are inserted. With `exact = true`, adds interpolated samples at `t1` and/or `t2`
when they are not already present in `s.t`.
"""
function window(s::Series, t1::Real, t2::Real; exact::Bool = false, before::Symbol = :hold, after::Symbol = :hold)
    t1f, t2f = Float64(t1), Float64(t2)
    (isnan(t1f) || isnan(t2f)) && throw(ArgumentError("window bounds must not be NaN"))
    t1f <= t2f || throw(ArgumentError("window start ($t1) must be ≤ end ($t2)"))
    before in SERIES_EXTRAPOLATIONS ||
        throw(ArgumentError("before must be :hold, :zero, :extrapolate, or :repeat, got $(repr(before))"))
    after in SERIES_EXTRAPOLATIONS ||
        throw(ArgumentError("after must be :hold, :zero, :extrapolate, or :repeat, got $(repr(after))"))

    i_start = searchsortedfirst(s.t, t1f; lt = <)
    i_stop = searchsortedlast(s.t, t2f; lt = <)
    evs = Event[e for e in s.events if t1f <= e.t <= t2f]

    if !exact
        ts = s.t[i_start:i_stop]
        vals = _slice_value(s.value, i_start:i_stop)
        return Series(ts, vals; name = s.name, unit = s.unit, interpolation = s.interpolation,
                      events = evs, start = s.start, labels = _copy_labels(s.labels),
                      dt = s.dt, description = s.description)
    end

    (isfinite(t1f) && isfinite(t2f)) ||
        throw(ArgumentError("window with exact = true requires finite bounds"))
    isempty(s.t) && throw(ArgumentError("cannot evaluate an empty Series"))

    inner_ts = s.t[i_start:i_stop]
    need_left = isempty(inner_ts) || inner_ts[1] != t1f
    need_right = (t2f > t1f) && (isempty(inner_ts) || inner_ts[end] != t2f)

    if !need_left && !need_right
        vals = _slice_value(s.value, i_start:i_stop)
        return Series(inner_ts, vals; name = s.name, unit = s.unit, interpolation = s.interpolation,
                      events = evs, start = s.start, labels = _copy_labels(s.labels),
                      dt = s.dt, description = s.description)
    end

    n_inner = length(inner_ts)
    n_total = n_inner + Int(need_left) + Int(need_right)
    ts = Vector{Float64}(undef, n_total)
    samples = Vector{Any}(undef, n_total)
    pos = 1
    if need_left
        ts[pos] = t1f
        samples[pos] = _eval_series(s, t1f, s.interpolation, before, after)
        pos += 1
    end
    for k in i_start:i_stop
        ts[pos] = s.t[k]
        samples[pos] = _sample_at(s.value, k)
        pos += 1
    end
    if need_right
        ts[pos] = t2f
        samples[pos] = _eval_series(s, t2f, s.interpolation, before, after)
    end

    vals = _pack_samples(samples, s.value)
    Series(ts, vals; name = s.name, unit = s.unit, interpolation = s.interpolation,
           events = evs, start = s.start, labels = _copy_labels(s.labels),
           dt = nothing, description = s.description)
end

# ---- resample ----

function _resample_with_dt(s::Series, ts::Vector{Float64}, interp::Symbol, before::Symbol, after::Symbol,
                           out_dt::Union{Nothing, Float64})
    interp in SERIES_INTERPOLATIONS ||
        throw(ArgumentError("interpolation must be :linear, :hold, or :none, got $(repr(interp))"))
    before in SERIES_EXTRAPOLATIONS ||
        throw(ArgumentError("before must be :hold, :zero, :extrapolate, or :repeat, got $(repr(before))"))
    after in SERIES_EXTRAPOLATIONS ||
        throw(ArgumentError("after must be :hold, :zero, :extrapolate, or :repeat, got $(repr(after))"))

    n = length(ts)
    if n == 0
        tail = size(s.value)[2:end]
        return Series(Float64[], Array{eltype(s.value)}(undef, 0, tail...);
                      name = s.name, unit = s.unit, interpolation = interp,
                      events = Event[], start = s.start, labels = _copy_labels(s.labels),
                      dt = out_dt, description = s.description)
    end
    isempty(s.t) && throw(ArgumentError("cannot resample an empty Series"))

    samples = Vector{Any}(undef, n)
    i = 1
    while i <= n
        j = i
        t_cur = ts[i]
        while j < n && ts[j + 1] == t_cur
            j += 1
        end
        m = j - i + 1
        if m == 1
            samples[i] = _eval_series(s, t_cur, interp, before, after)
        else
            r = searchsorted(s.t, t_cur; lt = <)
            if length(r) == m
                for off in 0:(m - 1)
                    samples[i + off] = _eval_at_index(s, first(r) + off, interp)
                end
            else
                left_val = _eval_series_left(s, t_cur, interp, before, after)
                for off in 0:(m - 2)
                    samples[i + off] = left_val
                end
                samples[j] = _eval_series(s, t_cur, interp, before, after)
            end
        end
        i = j + 1
    end

    vals = _pack_samples(samples, s.value)
    evs = _filter_events(s.events, ts)
    Series(copy(ts), vals; name = s.name, unit = s.unit, interpolation = interp,
           events = evs, start = s.start, labels = _copy_labels(s.labels),
           dt = out_dt, description = s.description)
end

"""
    resample(s::Series, ts::AbstractVector; interpolation = s.interpolation, before = :hold, after = :hold) -> Series
    resample(s::Series; dt::Real, interpolation = s.interpolation, before = :hold, after = :hold) -> Series

Resample `s` onto new times `ts` (or onto a uniform grid with step `dt` spanning `[first(s.t), last(s.t)]`).
Uniform results preserve `dt`; events inside the resampled time span are kept.
"""
function resample(s::Series, ts::AbstractVector;
                  interpolation::Symbol = s.interpolation,
                  before::Symbol = :hold,
                  after::Symbol = :hold)
    out_dt = if ts isa AbstractRange
        st = Float64(step(ts))
        (isfinite(st) && st > 0) ? st : nothing
    else
        nothing
    end
    tvec = _normalize_times(ts)
    _resample_with_dt(s, tvec, interpolation, before, after, out_dt)
end

function resample(s::Series;
                  dt::Real,
                  interpolation::Symbol = s.interpolation,
                  before::Symbol = :hold,
                  after::Symbol = :hold)
    dt_f = Float64(dt)
    (isfinite(dt_f) && dt_f > 0) || throw(ArgumentError("dt must be positive and finite, got $dt"))
    if isempty(s.t)
        return _resample_with_dt(s, Float64[], interpolation, before, after, dt_f)
    end
    t0, t1 = first(s.t), last(s.t)
    (isfinite(t0) && isfinite(t1)) ||
        throw(ArgumentError("cannot resample uniformly over non-finite times [$t0, $t1]"))
    ts = t0 == t1 ? Float64[t0] : collect(Float64, t0:dt_f:t1)
    _resample_with_dt(s, ts, interpolation, before, after, dt_f)
end

# ---- synchronize ----

function _time_multiplicities(t::Vector{Float64})
    counts = OrderedDict{Float64, Int}()
    for x in t
        # Dict uses isequal, which distinguishes the signs of zero.
        key = iszero(x) ? 0.0 : x
        counts[key] = get(counts, key, 0) + 1
    end
    counts
end

function _union_times(series_list)
    merged = Dict{Float64, Int}()
    for s in series_list
        for (t, c) in _time_multiplicities(s.t)
            merged[t] = max(get(merged, t, 0), c)
        end
    end
    keys_sorted = sort!(collect(keys(merged)))
    out = Float64[]
    for t in keys_sorted
        for _ in 1:merged[t]
            push!(out, t)
        end
    end
    out
end

function _intersect_times(series_list)
    any(isempty, series_list) && return Float64[]
    common = _time_multiplicities(series_list[1].t)
    for idx in 2:length(series_list)
        cur = _time_multiplicities(series_list[idx].t)
        for t in collect(keys(common))
            if haskey(cur, t)
                common[t] = min(common[t], cur[t])
            else
                delete!(common, t)
            end
        end
        isempty(common) && return Float64[]
    end
    keys_sorted = sort!(collect(keys(common)))
    out = Float64[]
    for t in keys_sorted
        for _ in 1:common[t]
            push!(out, t)
        end
    end
    out
end

"""
    synchronize(a::Series, b::Series...; on = :union, dt = nothing, before = :hold, after = :hold) -> Tuple

Resample one or more [`Series`](@ref) onto a single shared time base and return them as a `Tuple`:

- `on = :union`: union of all timestamps (preserving equal-time event multiplicity).
- `on = :intersect`: timestamps common to every series.
- `on = :uniform`: uniform grid with step `dt` over the overlapping span `[max(starts), min(stops)]` (requires `dt`).
- `on = :first`: the first series' times (preserving its `dt` when set).
"""
function synchronize(s1::Series, rest::Series...;
                     on::Symbol = :union,
                     dt::Union{Nothing, Real} = nothing,
                     before::Symbol = :hold,
                     after::Symbol = :hold)
    on in _SYNC_MODES ||
        throw(ArgumentError("on must be :union, :intersect, :uniform, or :first, got $(repr(on))"))
    before in SERIES_EXTRAPOLATIONS ||
        throw(ArgumentError("before must be :hold, :zero, :extrapolate, or :repeat, got $(repr(before))"))
    after in SERIES_EXTRAPOLATIONS ||
        throw(ArgumentError("after must be :hold, :zero, :extrapolate, or :repeat, got $(repr(after))"))

    series = (s1, rest...)
    dt_f = if on === :uniform
        dt === nothing && throw(ArgumentError("synchronize with on = :uniform requires the dt keyword"))
        d = Float64(dt)
        (isfinite(d) && d > 0) || throw(ArgumentError("dt must be positive and finite, got $dt"))
        d
    else
        dt === nothing || throw(ArgumentError("dt keyword is only valid with on = :uniform"))
        nothing
    end

    if on === :first
        ts = copy(s1.t)
        out_dt = s1.dt
        return (s1[:], map(s -> _resample_with_dt(s, ts, s.interpolation, before, after, out_dt), rest)...)
    elseif on === :union
        ts = _union_times(series)
        return map(s -> _resample_with_dt(s, ts, s.interpolation, before, after, nothing), series)
    elseif on === :intersect
        ts = _intersect_times(series)
        return map(s -> _resample_with_dt(s, ts, s.interpolation, before, after, nothing), series)
    else  # :uniform
        if any(isempty, series)
            ts = Float64[]
        else
            t0 = maximum(s -> first(s.t), series)
            t1 = minimum(s -> last(s.t), series)
            (isfinite(t0) && isfinite(t1)) ||
                throw(ArgumentError("cannot synchronize uniformly over non-finite times [$t0, $t1]"))
            ts = if t0 > t1
                Float64[]
            elseif t0 == t1
                Float64[t0]
            else
                collect(Float64, t0:dt_f:t1)
            end
        end
        return map(s -> _resample_with_dt(s, ts, s.interpolation, before, after, dt_f), series)
    end
end

# ---- vcat (append) ----

function _vcat_values(series_list)
    nd = ndims(series_list[1].value)
    tail = size(series_list[1].value)[2:end]
    T = mapreduce(s -> eltype(s.value), promote_type, series_list)
    total_n = sum(s -> size(s.value, 1), series_list)
    if nd == 1
        out = Vector{T}(undef, total_n)
        pos = 1
        for s in series_list
            n = length(s.value)
            if n > 0
                out[pos:(pos + n - 1)] .= s.value
                pos += n
            end
        end
        return out
    elseif nd == 2
        out = Matrix{T}(undef, total_n, tail[1])
        pos = 1
        for s in series_list
            n = size(s.value, 1)
            if n > 0
                out[pos:(pos + n - 1), :] .= s.value
                pos += n
            end
        end
        return out
    else
        out = Array{T, 3}(undef, total_n, tail[1], tail[2])
        pos = 1
        for s in series_list
            n = size(s.value, 1)
            if n > 0
                out[pos:(pos + n - 1), :, :] .= s.value
                pos += n
            end
        end
        return out
    end
end

"""
    vcat(a::Series, b::Series...) -> Series

Append series in time order. Each subsequent non-empty series must start at or after the previous series' end,
and all series must share the same `name`, `unit`, and element shape. Merges events and preserves `dt` when
the concatenated series remains uniformly spaced with the same step.
"""
function Base.vcat(s1::Series, rest::Series...)
    isempty(rest) && return s1[:]
    ss = (s1, rest...)
    shape1 = size(s1.value)[2:end]
    for s in rest
        s.name == s1.name ||
            throw(ArgumentError("cannot concatenate Series with different names: $(repr(s1.name)) and $(repr(s.name))"))
        _norm_unit(s.unit) == _norm_unit(s1.unit) ||
            throw(ArgumentError("cannot concatenate Series with different units: $(repr(s1.unit)) and $(repr(s.unit))"))
        size(s.value)[2:end] == shape1 ||
            throw(DimensionMismatch("cannot concatenate Series with different element shapes: $shape1 and $(size(s.value)[2:end])"))
    end
    start_dt = _compatible_start(ss)

    # Check non-decreasing seam times across consecutive non-empty series
    nonempty = Series[s for s in ss if !isempty(s)]
    for i in 1:(length(nonempty) - 1)
        t_prev = last(nonempty[i].t)
        t_next = first(nonempty[i + 1].t)
        t_next >= t_prev ||
            throw(ArgumentError("cannot concatenate Series: next series starts at $t_next before previous ends at $t_prev"))
    end

    ts = vcat((s.t for s in ss)...)
    vals = _vcat_values(ss)
    evs = _merge_events(ss)

    # Preserve dt when all non-empty series share the same dt and every seam gap equals dt (within 1e-12 relative)
    new_dt = if isempty(nonempty)
        all(s -> s.dt == s1.dt, ss) ? s1.dt : nothing
    elseif length(nonempty) == 1
        nonempty[1].dt
    else
        d0 = nonempty[1].dt
        if d0 !== nothing && all(s -> s.dt == d0, nonempty) &&
           all(i -> abs((first(nonempty[i + 1].t) - last(nonempty[i].t)) - d0) <= 1e-12 * d0, 1:(length(nonempty) - 1))
            d0
        else
            nothing
        end
    end

    lbls = all(s -> s.labels == s1.labels, ss) ? _copy_labels(s1.labels) : nothing
    desc = all(s -> s.description == s1.description, ss) ? s1.description : nothing

    Series(ts, vals; name = s1.name, unit = _norm_unit(s1.unit), interpolation = s1.interpolation,
           events = evs, start = start_dt, labels = lbls, dt = new_dt, description = desc)
end

# ---- unit algebra (label-based, owner-approved option 8a) ----

_norm_unit(::Nothing) = nothing
_norm_unit(u::AbstractString) = isempty(u) ? nothing : String(u)

function _unit_same(u1, u2)
    a, b = _norm_unit(u1), _norm_unit(u2)
    a == b && return a
    throw(ArgumentError("unit mismatch: cannot combine $(repr(a)) and $(repr(b))"))
end

function _parse_unit_factors(u::Union{Nothing, String})
    (u === nothing || isempty(u) || u == "1") && return (String[], String[])
    parts = split(u, '/')
    length(parts) > 2 && return (String[u], String[])
    num_str = strip(parts[1])
    den_str = length(parts) == 2 ? strip(parts[2]) : ""
    if startswith(den_str, "(") && endswith(den_str, ")") &&
       count(==('('), den_str) == 1 && count(==(')'), den_str) == 1
        den_str = strip(den_str[2:end-1])
    end
    if startswith(num_str, "(") && endswith(num_str, ")") &&
       count(==('('), num_str) == 1 && count(==(')'), num_str) == 1
        num_str = strip(num_str[2:end-1])
    end
    if occursin('(', num_str) || occursin(')', num_str) || occursin('(', den_str) || occursin(')', den_str)
        return (String[u], String[])
    end
    num = String[String(strip(s)) for s in split(num_str, r"[·*]") if !isempty(strip(s)) && strip(s) != "1"]
    den = isempty(den_str) ? String[] :
          String[String(strip(s)) for s in split(den_str, r"[·*]") if !isempty(strip(s)) && strip(s) != "1"]
    (num, den)
end

function _cancel_and_format_unit(num_in::Vector{String}, den_in::Vector{String})
    num = copy(num_in)
    den = copy(den_in)
    i = 1
    while i <= length(num)
        j = findfirst(==(num[i]), den)
        if j !== nothing
            deleteat!(num, i)
            deleteat!(den, j)
        else
            i += 1
        end
    end
    isempty(num) && isempty(den) && return nothing
    den_s = length(den) == 1 ? den[1] : "(" * join(den, "·") * ")"
    isempty(den) && return join(num, "·")
    isempty(num) && return "1/" * den_s
    join(num, "·") * "/" * den_s
end

function _unit_mul(u1, u2)
    a, b = _norm_unit(u1), _norm_unit(u2)
    a === nothing && return b
    b === nothing && return a
    n1, d1 = _parse_unit_factors(a)
    n2, d2 = _parse_unit_factors(b)
    _cancel_and_format_unit(vcat(n1, n2), vcat(d1, d2))
end

function _unit_div(u1, u2)
    a, b = _norm_unit(u1), _norm_unit(u2)
    b === nothing && return a
    n1, d1 = _parse_unit_factors(a)
    n2, d2 = _parse_unit_factors(b)
    _cancel_and_format_unit(vcat(n1, d2), vcat(d1, n2))
end

function _unit_pow(u, p::Integer)
    a = _norm_unit(u)
    (a === nothing || p == 0) && return nothing
    p == 1 && return a
    abs(p) > 10 && return nothing
    n1, d1 = _parse_unit_factors(a)
    if p > 0
        _cancel_and_format_unit(repeat(n1, p), repeat(d1, p))
    else
        _cancel_and_format_unit(repeat(d1, -p), repeat(n1, -p))
    end
end

# ---- shared alignment & metadata helpers for arithmetic/broadcasting ----

function _check_same_times(series_list)
    s1 = series_list[1]
    for i in 2:length(series_list)
        si = series_list[i]
        if s1.t != si.t
            if length(s1.t) != length(si.t)
                throw(ArgumentError("Series times do not match ($(length(s1.t)) vs $(length(si.t)) samples); call synchronize first"))
            else
                throw(ArgumentError("Series times do not match; call synchronize first"))
            end
        end
    end
    nothing
end

function _compatible_start(series_list)
    st = nothing
    for s in series_list
        if s.start !== nothing
            if st !== nothing && st != s.start
                throw(ArgumentError("Series start dates do not match: $st and $(s.start)"))
            end
            st = s.start
        end
    end
    st
end

function _combine_interpolation(series_list)
    interp1 = series_list[1].interpolation
    all(s -> s.interpolation === interp1, series_list) && return interp1
    any(s -> s.interpolation === :none, series_list) && return :none
    :linear
end

function _combine_dt(series_list)
    for s in series_list
        s.dt !== nothing && return s.dt
    end
    nothing
end

function _combine_labels(series_list, val::AbstractArray)
    length(series_list) == 1 || begin
        lbl1 = series_list[1].labels
        all(s -> s.labels == lbl1, series_list) || return nothing
    end
    lbl = series_list[1].labels
    lbl === nothing && return nothing
    length(lbl) == _element_count(val) ? copy(lbl) : nothing
end

function _result_series(series_list, val::AbstractArray, unit::Union{Nothing, String})
    s1 = series_list[1]
    name = all(s -> s.name == s1.name, series_list) ? s1.name : ""
    desc = all(s -> s.description == s1.description, series_list) ? s1.description : nothing
    evs = length(series_list) == 1 ? copy(s1.events) : _merge_events(series_list)
    Series(copy(s1.t), val;
           name = name,
           unit = unit,
           interpolation = _combine_interpolation(series_list),
           events = evs,
           start = _compatible_start(series_list),
           labels = _combine_labels(series_list, val),
           dt = _combine_dt(series_list),
           description = desc)
end

# ---- direct arithmetic operators ----

Base.:+(s::Series) = _result_series((s,), +(s.value), _norm_unit(s.unit))
Base.:-(s::Series) = _result_series((s,), -(s.value), _norm_unit(s.unit))

function Base.:+(a::Series, b::Series)
    ss = (a, b)
    _check_same_times(ss)
    u = _unit_same(a.unit, b.unit)
    _result_series(ss, a.value + b.value, u)
end

function Base.:-(a::Series, b::Series)
    ss = (a, b)
    _check_same_times(ss)
    u = _unit_same(a.unit, b.unit)
    _result_series(ss, a.value - b.value, u)
end

Base.:*(a::Series, c::Number) = _result_series((a,), a.value * c, _norm_unit(a.unit))
Base.:*(c::Number, a::Series) = _result_series((a,), c * a.value, _norm_unit(a.unit))
Base.:/(a::Series, c::Number) = _result_series((a,), a.value / c, _norm_unit(a.unit))
Base.:\(c::Number, a::Series) = _result_series((a,), c \ a.value, _norm_unit(a.unit))

# ---- broadcasting (SeriesStyle) ----
# Note: callable broadcasting `s.(ts)` puts `s` in the function position `bc.f`, so `combine_styles(ts)`
# selects `ts`'s style and never triggers `SeriesStyle`; `sin.(s)` and `a .+ b` put `s` in `bc.args`
# and trigger `SeriesStyle`.

"""Broadcast style for elementwise operations on [`Series`](@ref)."""
struct SeriesStyle <: Base.Broadcast.BroadcastStyle end

Base.broadcastable(s::Series) = s
Base.Broadcast.BroadcastStyle(::Type{<:Series}) = SeriesStyle()
Base.Broadcast.BroadcastStyle(::SeriesStyle, ::Base.Broadcast.DefaultArrayStyle) = SeriesStyle()
Base.Broadcast.BroadcastStyle(::SeriesStyle, ::Base.Broadcast.Style{Tuple}) = SeriesStyle()
Base.Broadcast.instantiate(bc::Base.Broadcast.Broadcasted{SeriesStyle}) = bc

function _collect_series!(out::Vector{Series}, x)
    if x isa Series
        push!(out, x)
    elseif x isa Base.Broadcast.Broadcasted
        for arg in x.args
            _collect_series!(out, arg)
        end
    end
    out
end

_unwrap_bc(x) = x
_unwrap_bc(s::Series) = s.value
_unwrap_bc(bc::Base.Broadcast.Broadcasted) = Base.Broadcast.broadcasted(bc.f, map(_unwrap_bc, bc.args)...)

const _UNIT_PRESERVING_UNARY = (+, -, abs, real, imag, conj, round, floor, ceil, trunc)

function _infer_bc_unit(x)
    x isa Series && return (true, _norm_unit(x.unit))
    !(x isa Base.Broadcast.Broadcasted) && return (false, nothing)

    f = x.f
    sub = map(_infer_bc_unit, x.args)
    any(first, sub) || return (false, nothing)

    n = length(sub)
    if n == 1
        _, u = sub[1]
        return any(g -> f === g, _UNIT_PRESERVING_UNARY) ? (true, u) : (true, nothing)
    elseif n == 2
        (hs1, u1), (hs2, u2) = sub[1], sub[2]
        if f === (+) || f === (-) || f === min || f === max
            if hs1 && hs2
                return (true, _unit_same(u1, u2))
            end
            return (true, hs1 ? u1 : u2)
        elseif f === (*)
            if hs1 && hs2
                return (true, _unit_mul(u1, u2))
            end
            return (true, hs1 ? u1 : u2)
        elseif f === (/)
            if hs1 && hs2
                return (true, _unit_div(u1, u2))
            elseif hs1
                return (true, u1)
            else
                return (true, _unit_div(nothing, u2))
            end
        elseif f === (\)
            if hs1 && hs2
                return (true, _unit_div(u2, u1))
            elseif hs2
                return (true, u2)
            else
                return (true, _unit_div(nothing, u1))
            end
        elseif f === (^)
            if hs1 && !hs2 && x.args[2] isa Integer
                return (true, _unit_pow(u1, Int(x.args[2])))
            end
            return (true, nothing)
        end
        return (true, nothing)
    elseif n == 3
        if f === Base.literal_pow
            hs_base, u_base = sub[2]
            val_arg = x.args[3] isa Ref ? x.args[3][] : x.args[3]
            if hs_base && val_arg isa Val
                p = first(typeof(val_arg).parameters)
                p isa Integer && return (true, _unit_pow(u_base, Int(p)))
            end
            return (true, nothing)
        elseif f === clamp
            (hs1, u1), (hs2, u2), (hs3, u3) = sub[1], sub[2], sub[3]
            u = hs1 ? u1 : (hs2 ? u2 : u3)
            hs1 && hs2 && (u = _unit_same(u1, u2))
            hs1 && hs3 && (u = _unit_same(u, u3))
            hs2 && hs3 && (u = _unit_same(u2, u3))
            return (true, u)
        elseif f === ifelse
            (hs2, u2), (hs3, u3) = sub[2], sub[3]
            if hs2 && hs3
                return (true, _unit_same(u2, u3))
            elseif hs2
                return (true, u2)
            elseif hs3
                return (true, u3)
            end
            return (true, nothing)
        end
    end

    # Variadic + or *
    if f === (+)
        series_subs = [u for (hs, u) in sub if hs]
        u = series_subs[1]
        for k in 2:length(series_subs)
            u = _unit_same(u, series_subs[k])
        end
        return (true, u)
    elseif f === (*)
        u = nothing
        for (hs, uk) in sub
            hs && (u = _unit_mul(u, uk))
        end
        return (true, u)
    end

    (true, nothing)
end

function Base.copy(bc::Base.Broadcast.Broadcasted{SeriesStyle})
    ss = Series[]
    _collect_series!(ss, bc)
    _check_same_times(ss)
    _compatible_start(ss)
    _, unit = _infer_bc_unit(bc)
    vals = Base.Broadcast.materialize(_unwrap_bc(bc))
    vals isa AbstractArray ||
        throw(ArgumentError("broadcasting over Series must produce an array, got $(typeof(vals))"))
    _result_series(ss, vals, unit)
end
