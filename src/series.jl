# Time series (`Series` and `Event`): one representation for recorded signals, results files and flow/system runs.
#
#     s = Series(t, value; name = "u", unit = "V", interpolation = :hold, events = [Event(1.0, "step")])
#     s = Series(value; dt = 0.01, t0 = 0.0, name = "u")
#     s = Series(table; t = :t, value = :x)
#     s(0.5), s.(0:0.1:1), s[2:10], eachsample(s), timeinfo(s), isuniform(s)
#
# Time is always the first dimension of `value` (Vector for scalars, Matrix N×m for vectors, Array N×r×c for matrices)
# and `t` is non-decreasing seconds from `start`. Callable evaluation `s(t)` follows the same rule as the station
# module's `table_at` so Julia and a flow agree bit for bit.

const SERIES_INTERPOLATIONS = (:linear, :hold, :none)
const SERIES_EXTRAPOLATIONS = (:hold, :zero, :extrapolate, :repeat)

_opt_str(::Union{Nothing, Missing}) = nothing
_opt_str(x) = string(x)

"""
    Event(t, name; kind = nothing, value = nothing, note = nothing)

An event on a [`Series`](@ref) at time `t` (seconds): the columns of a `.pbr` file's `events.csv`.
"""
struct Event
    t::Float64
    name::String
    kind::Union{Nothing, String}
    value::Union{Nothing, String}
    note::Union{Nothing, String}
    function Event(t::Real, name::AbstractString, kind, value, note)
        tf = Float64(t)
        isnan(tf) && throw(ArgumentError("Event time must not be NaN"))
        new(tf, String(name), _opt_str(kind), _opt_str(value), _opt_str(note))
    end
end

Event(t::Real, name::AbstractString; kind = nothing, value = nothing, note = nothing) =
    Event(t, name, kind, value, note)

Base.:(==)(a::Event, b::Event) =
    a.t == b.t && a.name == b.name && a.kind == b.kind && a.value == b.value && a.note == b.note
Base.isequal(a::Event, b::Event) =
    isequal(a.t, b.t) && a.name == b.name && a.kind == b.kind && a.value == b.value && a.note == b.note
Base.hash(e::Event, h::UInt) = hash((e.t, e.name, e.kind, e.value, e.note), hash(:Event, h))

function Base.show(io::IO, e::Event)
    print(io, "Event(", e.t, ", ", repr(e.name))
    extras = Pair{Symbol, String}[]
    e.kind === nothing || push!(extras, :kind => e.kind)
    e.value === nothing || push!(extras, :value => e.value)
    e.note === nothing || push!(extras, :note => e.note)
    if !isempty(extras)
        print(io, "; ")
        for (i, (k, v)) in enumerate(extras)
            i > 1 && print(io, ", ")
            print(io, k, " = ", repr(v))
        end
    end
    print(io, ")")
end

# ---- value and time normalization ----

function _normalize_times(t::AbstractVector)
    ts = if t isa Vector{Float64}
        t
    else
        out = Vector{Float64}(undef, length(t))
        for (i, x) in enumerate(t)
            x isa Real || throw(ArgumentError("Series times must be real numbers, got $(typeof(x)) at index $i"))
            out[i] = Float64(x)
        end
        out
    end
    for i in eachindex(ts)
        isnan(ts[i]) && throw(ArgumentError("Series times must not contain NaN (index $i)"))
    end
    for i in 1:length(ts)-1
        ts[i] <= ts[i + 1] || throw(ArgumentError("Series times must be non-decreasing: t[$i] = $(ts[i]) > t[$(i + 1)] = $(ts[i + 1])"))
    end
    ts
end

function _narrow_any_array(value::AbstractArray)
    isempty(value) && return Array{Float64}(undef, size(value))
    has_missing = false
    all_bool = true
    all_int = true
    all_real = true
    all_str = true
    any_present = false
    for x in value
        if x === missing
            has_missing = true
            continue
        end
        any_present = true
        all_bool &= x isa Bool
        all_int &= x isa Integer && !(x isa Bool)
        all_real &= x isa Real
        all_str &= x isa AbstractString
    end
    if !any_present
        return Array{Missing}(value)
    elseif all_bool
        return has_missing ? Array{Union{Missing, Bool}}(value) : Array{Bool}(value)
    elseif all_int
        return has_missing ? Array{Union{Missing, Int64}}(value) : Array{Int64}(value)
    elseif all_real
        return has_missing ? Array{Union{Missing, Float64}}(value) : Array{Float64}(value)
    elseif all_str
        return has_missing ? Array{Union{Missing, String}}(value) : Array{String}(value)
    end
    throw(ArgumentError("Series value elements must be Float64, Int64, Bool, String, or missing"))
end

function _normalize_value(value::AbstractArray)
    1 <= ndims(value) <= 3 || throw(ArgumentError("Series value must be a Vector, Matrix, or 3D Array (time first), got $(ndims(value))D"))
    T = eltype(value)
    if T === Float64 || T === Int64 || T === Bool || T === String || T === Missing ||
       T === Union{Missing, Float64} || T === Union{Missing, Int64} ||
       T === Union{Missing, Bool} || T === Union{Missing, String}
        return value isa Array{T} ? value : Array{T}(value)
    elseif T <: Bool
        return Array{Bool}(value)
    elseif T <: Integer
        return Array{Int64}(value)
    elseif T <: Real
        return Array{Float64}(value)
    elseif T <: AbstractString
        return Array{String}(value)
    elseif T >: Missing
        U = nonmissingtype(T)
        if U <: Bool
            return Array{Union{Missing, Bool}}(value)
        elseif U <: Integer
            return Array{Union{Missing, Int64}}(value)
        elseif U <: Real
            return Array{Union{Missing, Float64}}(value)
        elseif U <: AbstractString
            return Array{Union{Missing, String}}(value)
        elseif U === Any
            return _narrow_any_array(value)
        end
        throw(ArgumentError("Series value elements must be Float64, Int64, Bool, String, or missing; got $T"))
    elseif T === Any
        return _narrow_any_array(value)
    end
    throw(ArgumentError("Series value elements must be Float64, Int64, Bool, String, or missing; got $T"))
end

_element_count(v::AbstractArray) = ndims(v) == 1 ? 1 : prod(size(v)[2:end])

"""
    Series(t, value; name = "", unit = nothing, interpolation = :linear, events = Event[],
           start = nothing, labels = nothing, dt = nothing, description = nothing)
    Series(value; dt, t0 = 0.0, ...)
    Series(table; t = :t, value = nothing, ...)

A time series: non-decreasing times `t` (seconds from `start`) and time-first `value` (a `Vector` of scalars,
an `N×m` `Matrix` of vectors, or an `N×r×c` `Array` of matrices; elements `Float64`, `Int64`, `Bool`, `String`,
or with `missing`). `interpolation` is `:linear`, `:hold` (zero-order hold) or `:none` (samples only).

Index with `s[i]` or `s[2:10]` (returns a `Series`), iterate `(t, sample)` pairs with [`eachsample`](@ref),
evaluate at a time with `s(t; before = :hold, after = :hold)` and `s.(ts)`, inspect time metadata with
[`timeinfo`](@ref) and [`isuniform`](@ref), and convert to/from any Tables.jl table.
"""
struct Series{A<:AbstractArray}
    t::Vector{Float64}
    value::A
    name::String
    unit::Union{Nothing, String}
    interpolation::Symbol
    events::Vector{Event}
    start::Union{Nothing, DateTime}
    labels::Union{Nothing, Vector{String}}
    dt::Union{Nothing, Float64}
    description::Union{Nothing, String}
end

"""Deprecated alias for [`Series`](@ref), kept for one minor release."""
const ResultSeries = Series

function Series(t::AbstractVector, value::AbstractArray;
                name::AbstractString = "",
                unit::Union{Nothing, AbstractString} = nothing,
                interpolation::Symbol = :linear,
                events = Event[],
                start::Union{Nothing, Date, DateTime} = nothing,
                labels = nothing,
                dt::Union{Nothing, Real} = nothing,
                description::Union{Nothing, AbstractString} = nothing)
    ts = _normalize_times(t)
    val = _normalize_value(value)
    size(val, 1) == length(ts) ||
        throw(DimensionMismatch("t has $(length(ts)) samples, but value has $(size(val, 1)) along dimension 1"))
    interpolation in SERIES_INTERPOLATIONS ||
        throw(ArgumentError("interpolation must be :linear, :hold, or :none, got $(repr(interpolation))"))
    evs = Event[e for e in events]
    lbls = if labels === nothing
        nothing
    else
        v = String[string(l) for l in labels]
        n_elem = _element_count(val)
        length(v) == n_elem ||
            throw(DimensionMismatch("labels has $(length(v)) entries, expected $n_elem"))
        v
    end
    dt_f = if dt === nothing
        nothing
    else
        d = Float64(dt)
        (isfinite(d) && d > 0) || throw(ArgumentError("dt must be positive and finite, got $dt"))
        d
    end
    st = start isa Date ? DateTime(start) : start
    Series{typeof(val)}(ts, val, String(name), unit === nothing ? nothing : String(unit),
                        interpolation, evs, st, lbls, dt_f,
                        description === nothing ? nothing : String(description))
end

# Detect default .pbr/Tables.jl element column names (`u[1]`, `u[2]` or `R[1,1]`, `R[1,2]`, ...)
function _parse_indexed_columns(names::Vector{String})
    isempty(names) && return nothing
    # Try 1D: base[1], base[2], ...
    m1 = match(r"^(.*)\[1\]$", names[1])
    if m1 !== nothing
        base = String(m1.captures[1])
        if all(i -> names[i] == "$base[$i]", eachindex(names))
            return (base, (length(names),))
        end
    end
    # Try 2D row-major: base[1,1], base[1,2], ..., base[r,c]
    m2 = match(r"^(.*)\[1,1\]$", names[1])
    if m2 !== nothing
        base = String(m2.captures[1])
        pairs_2d = Tuple{Int, Int}[]
        ok = true
        for nm in names
            mm = match(r"^(.*)\[(\d+),(\d+)\]$", nm)
            if mm === nothing || mm.captures[1] != base
                ok = false
                break
            end
            push!(pairs_2d, (parse(Int, mm.captures[2]), parse(Int, mm.captures[3])))
        end
        if ok && !isempty(pairs_2d)
            rmax = maximum(first, pairs_2d)
            cmax = maximum(last, pairs_2d)
            expected = [(i, j) for i in 1:rmax for j in 1:cmax]
            if pairs_2d == expected
                return (base, (rmax, cmax))
            end
        end
    end
    return nothing
end

function _combine_columns(col_vecs::Vector)
    n = length(col_vecs[1])
    T = reduce(promote_type, (eltype(c) for c in col_vecs))
    mat = Matrix{T}(undef, n, length(col_vecs))
    for (j, c) in enumerate(col_vecs)
        length(c) == n || throw(DimensionMismatch("table columns have differing lengths"))
        for i in 1:n
            mat[i, j] = c[i]
        end
    end
    mat
end

function _combine_columns_3d(col_vecs::Vector, r::Int, c::Int)
    n = length(col_vecs[1])
    T = reduce(promote_type, (eltype(v) for v in col_vecs))
    arr = Array{T, 3}(undef, n, r, c)
    idx = 0
    for i in 1:r, j in 1:c
        idx += 1
        col = col_vecs[idx]
        length(col) == n || throw(DimensionMismatch("table columns have differing lengths"))
        for k in 1:n
            arr[k, i, j] = col[k]
        end
    end
    arr
end

function _series_from_table(table; t = :t, value = nothing, name = nothing, unit = nothing,
                            interpolation::Symbol = :linear, events = Event[],
                            start = nothing, labels = nothing, dt = nothing, description = nothing)
    cols = Tables.columns(table)
    colnames = collect(Symbol, Tables.columnnames(cols))
    t_sym = Symbol(t)
    t_sym in colnames || throw(ArgumentError("table has no time column $(repr(t_sym))"))
    ts = collect(Tables.getcolumn(cols, t_sym))

    if value !== nothing
        if value isa Union{Symbol, AbstractString}
            v_sym = Symbol(value)
            v_sym in colnames || throw(ArgumentError("table has no value column $(repr(v_sym))"))
            vals = collect(Tables.getcolumn(cols, v_sym))
            s_name = name === nothing ? String(v_sym) : String(name)
            return Series(ts, vals; name = s_name, unit, interpolation, events, start, labels, dt, description)
        else
            v_syms = Symbol[Symbol(v) for v in value]
            isempty(v_syms) && throw(ArgumentError("value column list must not be empty"))
            for v_sym in v_syms
                v_sym in colnames || throw(ArgumentError("table has no value column $(repr(v_sym))"))
            end
            col_vecs = [collect(Tables.getcolumn(cols, v_sym)) for v_sym in v_syms]
            mat = _combine_columns(col_vecs)
            s_labels = labels === nothing ? String[String(v) for v in v_syms] : labels
            s_name = name === nothing ? "" : String(name)
            return Series(ts, mat; name = s_name, unit, interpolation, events, start, labels = s_labels, dt, description)
        end
    end

    other = Symbol[c for c in colnames if c != t_sym]
    isempty(other) && throw(ArgumentError("table has no value columns besides $(repr(t_sym))"))
    # A single indexed column still carries the sample shape, e.g. u[1] or R[1,1].
    other_names = String[String(c) for c in other]
    col_vecs = [collect(Tables.getcolumn(cols, c)) for c in other]
    parsed = _parse_indexed_columns(other_names)
    if parsed !== nothing
        base, shape = parsed
        s_name = name === nothing ? (base == "value" ? "" : base) : String(name)
        if length(shape) == 1
            return Series(ts, _combine_columns(col_vecs); name = s_name, unit, interpolation,
                          events, start, labels, dt, description)
        else
            return Series(ts, _combine_columns_3d(col_vecs, shape[1], shape[2]); name = s_name, unit,
                          interpolation, events, start, labels, dt, description)
        end
    elseif length(other) == 1
        v_sym = only(other)
        s_name = name === nothing ? (v_sym === :value ? "" : String(v_sym)) : String(name)
        return Series(ts, only(col_vecs); name = s_name, unit, interpolation, events, start, labels, dt, description)
    end
    mat = _combine_columns(col_vecs)
    s_labels = labels === nothing ? other_names : labels
    s_name = name === nothing ? "" : String(name)
    Series(ts, mat; name = s_name, unit, interpolation, events, start, labels = s_labels, dt, description)
end

function Series(x;
                dt::Union{Nothing, Real} = nothing,
                t0::Real = 0.0,
                t = :t,
                value = nothing,
                name::Union{Nothing, AbstractString} = nothing,
                unit::Union{Nothing, AbstractString} = nothing,
                interpolation::Symbol = :linear,
                events = Event[],
                start::Union{Nothing, Date, DateTime} = nothing,
                labels = nothing,
                description::Union{Nothing, AbstractString} = nothing)
    if x isa AbstractArray && !Tables.istable(x)
        dt === nothing && throw(ArgumentError("Series(value; dt) requires the dt keyword"))
        dt_f = Float64(dt)
        (isfinite(dt_f) && dt_f > 0) || throw(ArgumentError("dt must be positive and finite, got $dt"))
        t0_f = Float64(t0)
        isfinite(t0_f) || throw(ArgumentError("t0 must be finite, got $t0"))
        n = size(x, 1)
        ts = Float64[t0_f + (i - 1) * dt_f for i in 1:n]
        return Series(ts, x; name = something(name, ""), unit, interpolation, events, start, labels,
                      dt = dt_f, description)
    elseif Tables.istable(x)
        return _series_from_table(x; t, value, name, unit, interpolation, events, start, labels, dt, description)
    end
    throw(ArgumentError("Series expects (t, value), (value; dt = …), or a Tables.jl table; got $(typeof(x))"))
end

# ---- equality, size, indexing, iteration ----

function Base.:(==)(a::Series, b::Series)
    a.name == b.name && a.unit == b.unit && a.interpolation == b.interpolation &&
        a.events == b.events && a.start == b.start && a.labels == b.labels &&
        a.dt == b.dt && a.description == b.description && a.t == b.t && a.value == b.value
end

function Base.isequal(a::Series, b::Series)
    a.name == b.name && a.unit == b.unit && a.interpolation == b.interpolation &&
        isequal(a.events, b.events) && a.start == b.start && a.labels == b.labels &&
        isequal(a.dt, b.dt) && a.description == b.description &&
        isequal(a.t, b.t) && isequal(a.value, b.value)
end

function Base.hash(s::Series, h::UInt)
    hash((s.t, s.value, s.name, s.unit, s.interpolation, s.events, s.start, s.labels, s.dt, s.description),
         hash(:Series, h))
end

Base.length(s::Series) = length(s.t)
Base.size(s::Series) = size(s.value)
Base.size(s::Series, d::Integer) = size(s.value, d)
Base.isempty(s::Series) = isempty(s.t)
Base.firstindex(::Series) = 1
Base.lastindex(s::Series) = length(s.t)

_slice_value(v::AbstractVector, idx) = v[idx]
_slice_value(v::AbstractMatrix, idx) = v[idx, :]
_slice_value(v::AbstractArray{<:Any, 3}, idx) = v[idx, :, :]

_sample_at(v::AbstractVector, k::Int) = v[k]
_sample_at(v::AbstractMatrix, k::Int) = v[k, :]
_sample_at(v::AbstractArray{<:Any, 3}, k::Int) = v[k, :, :]

function _filter_events(events::Vector{Event}, ts::Vector{Float64})
    (isempty(events) || isempty(ts)) && return Event[]
    t0, t1 = first(ts), last(ts)
    Event[e for e in events if t0 <= e.t <= t1]
end

function Base.getindex(s::Series, i::Integer)
    checkbounds(s.t, i)
    idx = Int(i)
    s[idx:idx]
end

function Base.getindex(s::Series, idx::AbstractVector)
    ts = s.t[idx]
    vals = _slice_value(s.value, idx)
    new_dt = if s.dt === nothing
        nothing
    elseif idx isa AbstractUnitRange && eltype(idx) !== Bool
        s.dt
    elseif idx isa StepRange && eltype(idx) !== Bool && step(idx) > 0
        s.dt * step(idx)
    else
        nothing
    end
    Series(ts, vals; name = s.name, unit = s.unit, interpolation = s.interpolation,
           events = _filter_events(s.events, ts), start = s.start,
           labels = s.labels === nothing ? nothing : copy(s.labels),
           dt = new_dt, description = s.description)
end

function Base.getindex(s::Series, ::Colon)
    Series(copy(s.t), copy(s.value); name = s.name, unit = s.unit, interpolation = s.interpolation,
           events = copy(s.events), start = s.start,
           labels = s.labels === nothing ? nothing : copy(s.labels),
           dt = s.dt, description = s.description)
end

"""Iterator over `(t, sample)` pairs of a [`Series`](@ref); see [`eachsample`](@ref)."""
struct EachSample{S<:Series}
    series::S
end

"""`eachsample(s::Series)`: iterate `(t, sample)` pairs over the samples of `s`."""
eachsample(s::Series) = EachSample(s)

Base.length(e::EachSample) = length(e.series)
Base.IteratorSize(::Type{<:EachSample}) = Base.HasLength()
function Base.eltype(::Type{EachSample{Series{A}}}) where {A<:AbstractArray}
    T = eltype(A)
    N = ndims(A)
    N == 1 ? Tuple{Float64, T} : N == 2 ? Tuple{Float64, Vector{T}} : Tuple{Float64, Matrix{T}}
end
function Base.iterate(e::EachSample, i::Int = 1)
    s = e.series
    i > length(s.t) && return nothing
    ((s.t[i], _sample_at(s.value, i)), i + 1)
end

# ---- callable evaluation s(t) ----

# Only used if the usual floating-point calculation overflows. Divide
# in units of the least subnormal and round once, even after cancellation.
@noinline function _large_linear(a, b, y0, y1, t)
    left, right, query = Rational{BigInt}(a), Rational{BigInt}(b), Rational{BigInt}(t)
    value = ((query - left) * Rational{BigInt}(y1) - (query - right) * Rational{BigInt}(y0)) / (right - left)
    n, d = abs(numerator(value)) << 1074, denominator(value)
    shift = max(0, ndigits(n; base = 2) - ndigits(d; base = 2) - precision(Float64))
    n >= d << (shift + precision(Float64)) && (shift += 1)
    significand = div(n, d << shift, RoundNearest)
    rounded = ldexp(Float64(significand), shift - 1074)
    value < 0 ? -rounded : rounded
end

@inline function _interp_elem(x, y, a::Float64, b::Float64, t::Float64, after::Bool)
    (x === missing || y === missing) && return missing
    if x isa AbstractString || y isa AbstractString
        op = after ? "extrapolation" : "interpolation"
        throw(ArgumentError("linear $op is not supported for String series; use interpolation = :hold or :none"))
    end
    y0, y1 = Float64(x), Float64(y)
    span = b - a
    result = (after ? y1 : y0) + (t - (after ? b : a)) * (y1 - y0) / span
    (isfinite(result) & isfinite(span)) && return result
    _linear_nonfinite(a, b, y0, y1, t, span, result)
end

@noinline function _linear_nonfinite(a, b, y0, y1, t, span, result)
    if isfinite(a) && isfinite(b) && isfinite(t)
        isfinite(y0) && isfinite(y1) && return _large_linear(a, b, y0, y1, t)
        if isinf(span) && a < t < b
            fraction = (t / 2 - a / 2) / (b / 2 - a / 2)
            return y0 + fraction * (y1 - y0)
        end
    end
    result
end

@inline _interp_sample(v::AbstractVector, i::Int, a, b, t, after = false) =
    _interp_elem(v[i], v[i + 1], a, b, t, after)
_interp_sample(v::AbstractMatrix, i::Int, a, b, t, after = false) =
    [_interp_elem(v[i, j], v[i + 1, j], a, b, t, after) for j in axes(v, 2)]
_interp_sample(v::AbstractArray{<:Any, 3}, i::Int, a, b, t, after = false) =
    [_interp_elem(v[i, r, c], v[i + 1, r, c], a, b, t, after) for r in axes(v, 2), c in axes(v, 3)]

function _as_linear_elem(x)
    x === missing && return missing
    x isa AbstractString &&
        throw(ArgumentError("linear interpolation is not supported for String series; use interpolation = :hold or :none"))
    Float64(x)
end

function _as_linear_sample(v::AbstractArray, k::Int)
    U = nonmissingtype(eltype(v))
    U === String &&
        throw(ArgumentError("linear interpolation is not supported for String series; use interpolation = :hold or :none"))
    (U === Float64 || U === Union{}) && return _sample_at(v, k)
    ndims(v) == 1 && return _as_linear_elem(v[k])
    ndims(v) == 2 && return [_as_linear_elem(v[k, j]) for j in axes(v, 2)]
    [_as_linear_elem(v[k, r, c]) for r in axes(v, 2), c in axes(v, 3)]
end

function _zero_sample(v::AbstractArray, linear::Bool)
    U = nonmissingtype(eltype(v))
    U === String && throw(ArgumentError(":zero mode is not supported for String series"))
    if U === Union{}
        return ndims(v) == 1 ? missing : fill(missing, size(v)[2:end]...)
    end
    Z = linear ? Float64 : U
    ndims(v) == 1 ? zero(Z) : zeros(Z, size(v)[2:end]...)
end

function _wrap_time(tf::Float64, t_first::Float64, t_last::Float64)
    isfinite(tf) || throw(ArgumentError("cannot wrap non-finite time $tf with :repeat"))
    isfinite(t_first) && isfinite(t_last) || throw(ArgumentError("repeat requires finite time endpoints"))
    span = t_last - t_first
    offset = tf - t_first
    # Keep ordinary rounding. For overflowing differences, reduce the exact
    # dyadic times before rounding back to a sample time.
    w = if isinf(offset) || isinf(span)
        a = Rational{BigInt}(t_first)
        wrapped = a + mod(Rational{BigInt}(tf) - a, Rational{BigInt}(t_last) - a)
        # Round the integer significand once. Converting a large rational via
        # BigFloat can discard a low bit that decides a halfway case.
        n = numerator(wrapped)
        shift = max(0, ndigits(n; base = 2) - precision(Float64))
        significand = div(n, big(1) << shift, RoundNearest)
        ldexp(Float64(significand), shift - trailing_zeros(denominator(wrapped)))
    else
        t_first + mod(offset, span)
    end
    w >= t_last ? t_first : w
end

"""
    (s::Series)(t; before = :hold, after = :hold)

Evaluate `s` at time `t` (seconds) according to `s.interpolation` (`:linear`, `:hold`, or `:none`).
`before` and `after` control evaluation outside `[first(s.t), last(s.t)]`: `:hold` (default), `:zero`,
`:extrapolate`, or `:repeat`. Follows the same rule as the station module's `table_at`, including
equal-time event pairs (left limit approaching the event, right limit at and after it).
"""
(s::Series)(t::Real; before::Symbol = :hold, after::Symbol = :hold) =
    _eval_series(s, t, s.interpolation, before, after)

function _eval_series(s::Series, t::Real, interp::Symbol, before::Symbol, after::Symbol)
    isempty(s.t) && throw(ArgumentError("cannot evaluate an empty Series"))
    interp in SERIES_INTERPOLATIONS ||
        throw(ArgumentError("interpolation must be :linear, :hold, or :none, got $(repr(interp))"))
    before in SERIES_EXTRAPOLATIONS ||
        throw(ArgumentError("before must be :hold, :zero, :extrapolate, or :repeat, got $(repr(before))"))
    after in SERIES_EXTRAPOLATIONS ||
        throw(ArgumentError("after must be :hold, :zero, :extrapolate, or :repeat, got $(repr(after))"))

    tf = Float64(t)
    ts = s.t
    n = length(ts)
    t_first, t_last = ts[1], ts[n]

    if interp === :none
        if isnan(tf)
            return missing
        elseif tf < t_first
            if before === :zero
                return _zero_sample(s.value, false)
            elseif before === :repeat && t_last > t_first
                tf = _wrap_time(tf, t_first, t_last)
            else
                return missing
            end
        elseif tf > t_last
            if after === :zero
                return _zero_sample(s.value, false)
            elseif after === :repeat && t_last > t_first
                tf = _wrap_time(tf, t_first, t_last)
            else
                return missing
            end
        end
        k = searchsortedlast(ts, tf; lt = <)
        return (k >= 1 && ts[k] == tf) ? _sample_at(s.value, k) : missing
    end

    is_linear = interp === :linear
    # NaN time matches table_at (`if (!(t > ts.front())) return in.values.front();`)
    if isnan(tf)
        return is_linear ? _as_linear_sample(s.value, 1) : _sample_at(s.value, 1)
    end

    if tf < t_first
        if before === :hold
            return is_linear ? _as_linear_sample(s.value, 1) : _sample_at(s.value, 1)
        elseif before === :zero
            return _zero_sample(s.value, is_linear)
        elseif before === :extrapolate
            if is_linear && n >= 2 && ts[2] > ts[1]
                return _interp_sample(s.value, 1, ts[1], ts[2], tf)
            end
            return is_linear ? _as_linear_sample(s.value, 1) : _sample_at(s.value, 1)
        else  # :repeat
            t_last == t_first && return (is_linear ? _as_linear_sample(s.value, 1) : _sample_at(s.value, 1))
            tf = _wrap_time(tf, t_first, t_last)
        end
    elseif tf > t_last
        if after === :hold
            return is_linear ? _as_linear_sample(s.value, n) : _sample_at(s.value, n)
        elseif after === :zero
            return _zero_sample(s.value, is_linear)
        elseif after === :extrapolate
            if is_linear && n >= 2 && ts[n] > ts[n - 1]
                return _interp_sample(s.value, n - 1, ts[n - 1], ts[n], tf, true)
            end
            return is_linear ? _as_linear_sample(s.value, n) : _sample_at(s.value, n)
        else  # :repeat
            t_last == t_first && return (is_linear ? _as_linear_sample(s.value, n) : _sample_at(s.value, n))
            tf = _wrap_time(tf, t_first, t_last)
        end
    end

    # Numeric order treats both signs of zero as one event time.
    k = searchsortedlast(ts, tf; lt = <)
    if !is_linear
        return _sample_at(s.value, k)
    end
    if tf == ts[k]
        return _as_linear_sample(s.value, k)
    end
    return _interp_sample(s.value, k, ts[k], ts[k + 1], tf)
end

# ---- timeinfo, isuniform, show ----

"""
    isuniform(s::Series) -> Bool

Whether `s`'s time steps are uniform within `1e-12` relative tolerance (positive finite step).
"""
function isuniform(s::Series)
    n = length(s.t)
    n < 2 && return s.dt !== nothing
    d = (s.t[n] - s.t[1]) / (n - 1)
    (isfinite(d) && d > 0) || return false
    tol = 1e-12 * d
    for i in 1:n-1
        abs((s.t[i + 1] - s.t[i]) - d) <= tol || return false
    end
    true
end

"""
    timeinfo(s::Series)

Time metadata of `s` as a `NamedTuple`: `(start, stop, length, dt, isuniform, start_date)`.
"""
function timeinfo(s::Series)
    (
        start = isempty(s.t) ? nothing : first(s.t),
        stop = isempty(s.t) ? nothing : last(s.t),
        length = length(s.t),
        dt = s.dt,
        isuniform = isuniform(s),
        start_date = s.start,
    )
end

function Base.show(io::IO, s::Series)
    print(io, "Series(")
    isempty(s.name) || print(io, s.name, ": ")
    print(io, length(s.t), " samples")
    (s.unit === nothing || isempty(s.unit)) || print(io, ", ", s.unit)
    print(io, ", ", s.interpolation)
    if !isempty(s.t)
        print(io, ", ", format_double(first(s.t)), "–", format_double(last(s.t)), " s")
    end
    print(io, ")")
end

# ---- Tables.jl ----

Tables.istable(::Type{<:Series}) = true
Tables.columnaccess(::Type{<:Series}) = true

# Labels and channel views in row-major sample order, shared by the table and optional adapters.
function _series_channels(s::Series)
    if ndims(s.value) == 1
        names = s.labels === nothing ? ("value",) : s.labels
        columns = (s.value,)
    elseif ndims(s.value) == 2
        m = size(s.value, 2)
        base = isempty(s.name) ? "value" : s.name
        names = s.labels === nothing ? ["$base[$j]" for j in 1:m] : s.labels
        columns = (view(s.value, :, j) for j in 1:m)
    else
        r, c = size(s.value, 2), size(s.value, 3)
        base = isempty(s.name) ? "value" : s.name
        names = s.labels === nothing ? ["$base[$i,$j]" for i in 1:r for j in 1:c] : s.labels
        columns = (view(s.value, :, i, j) for i in 1:r for j in 1:c)
    end
    names, columns
end

function Tables.columns(s::Series)
    names, columns = _series_channels(s)
    NamedTuple{(:t, Symbol.(names)...)}((s.t, columns...))
end
