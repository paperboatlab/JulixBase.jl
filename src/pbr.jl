# The Paperboat container, `.pbr` (paperboat's docs/pbr/container.md): read and write it, as a zip or a folder.
#
#     c = read_pbr("runs/motor-step.pbr")        # the zip form or the folder form
#     c.kind, c.manifest["title"], c.parts       # what it is, the manifest (ordered, as read), every part
#     header, rows = csv_part(c, "tables/main.csv")
#     check_part(c, "tables/main.csv")           # :ok, :wrong or :unchecked
#
# Held byte for byte to the conformance fixtures (test/pbr, paperboat's docs/pbr/conformance). The manifest is read by
# this file's own TOML reader, which keeps every table's keys in the order they were read (a rewrite writes the keys
# it doesn't know in that order, container.md 2.7) and takes offset date-times, which the TOML standard library
# refuses; it is written by its own canonical writer (container.md 2.7), never a general TOML library.

const PBR_VERSION = "1.0"   # the container's spec this library writes
const PBR_MAJOR = 1
const PBR_MANIFEST = "manifest.toml"
const PBR_MANIFEST_LIMIT = 1 << 20

"""A container, a part or a value that breaks the container's rules (container.md)."""
struct PbrError <: Exception
    msg::String
end
Base.showerror(io::IO, e::PbrError) = print(io, "PbrError: ", e.msg)

"""
A reader refuses the file. `reason`: `:not_container`, `:path`, `:link`, `:method` or `:version` (with `needs`, the
container version it names); the conformance fixtures' words with `-` as `_`.
"""
struct PbrRefused <: Exception
    reason::Symbol
    msg::String
    path::Union{Nothing, String}
    needs::Union{Nothing, String}
end
PbrRefused(reason, msg; path = nothing, needs = nothing) = PbrRefused(reason, msg, path, needs)
Base.showerror(io::IO, e::PbrRefused) = print(io, "PbrRefused (", e.reason, "): ", e.msg)

"""A TOML date, time or date-time as its RFC 3339 text (`2026-12-09T14:42:09Z`), kept exactly as read."""
struct PbrTime
    text::String
end
Base.show(io::IO, t::PbrTime) = print(io, "PbrTime(\"", t.text, "\")")
Base.string(t::PbrTime) = t.text
"""`Dates.DateTime(t::PbrTime)`: the instant in UTC (to the millisecond)."""
function Dates.DateTime(t::PbrTime)
    m = match(r"^(\d{4})-(\d\d)-(\d\d)(?:T(\d\d):(\d\d):(\d\d)(?:\.(\d+))?(Z|[+-]\d\d:\d\d)?)?$", t.text)
    m === nothing && throw(ArgumentError("$(t.text) is not a date and time"))
    y, mo, d = parse.(Int, m.captures[1:3])
    m.captures[4] === nothing && return DateTime(y, mo, d)
    h, mi, s = parse.(Int, m.captures[4:6])
    ms = m.captures[7] === nothing ? 0 : parse(Int, rpad(first(m.captures[7], 3), 3, '0'))
    dt = DateTime(y, mo, d, h, mi, s, ms)
    off = m.captures[8]
    if off !== nothing && off != "Z"
        sign = off[1] == '-' ? -1 : 1
        dt -= Minute(sign * (60 * parse(Int, off[2:3]) + parse(Int, off[5:6])))
    end
    dt
end

# ---- numbers (container.md 3.3) ----

"""
    format_double(x) -> String

A double in the one spelling every writer gives it: the shortest round trip (`Base.Ryu`'s digits), laid out as
ECMAScript's `Number.prototype.toString` lays it out, with `-0`, `NaN`, `Inf` and `-Inf`: `0.1`, `1e-7`, `1e+21`.
"""
function format_double(x::Real)
    x = Float64(x)
    isnan(x) && return "NaN"
    isinf(x) && return x > 0 ? "Inf" : "-Inf"
    sign = signbit(x) ? "-" : ""
    x == 0 && return sign * "0"
    m, e = Base.Ryu.reduce_shortest(abs(x))  # abs(x) == m * 10^e, m the shortest digits
    digits = string(m)
    while endswith(digits, '0')  # reduce_shortest may leave trailing zeros in m
        digits = chop(digits)
        e += 1
    end
    k = length(digits)
    n = k + e  # the value is 0.digits × 10^n
    s = if k <= n <= 21
        digits * "0"^(n - k)
    elseif 0 < n <= 21
        digits[1:n] * "." * digits[n+1:end]
    elseif -6 < n <= 0
        "0." * "0"^(-n) * digits
    else
        ex = n - 1
        digits[1:1] * (k > 1 ? "." * digits[2:end] : "") * "e" * (ex >= 0 ? "+" : "-") * string(abs(ex))
    end
    sign * s
end

const PBR_NUMBER = r"^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?$"
const PBR_SPECIAL = r"^[+-]?(nan|inf|infinity)$"i

"""
    parse_double(text) -> Float64

A cell's text to a double, correctly rounded (past the largest double `Inf`, below the smallest subnormal `0` or
`-0`); also `nan`, `inf`, `infinity` in any case with a sign, a leading `+`, `E`, `.5` and `5.`. A `PbrError` for
what a reader refuses: a space, a hex float, an underscore, an empty cell, `nothing`.
"""
function parse_double(text)
    text isa AbstractString || throw(PbrError("not a number: missing"))
    if occursin(PBR_SPECIAL, text)
        lowercase(lstrip(text, ('+', '-'))) == "nan" && return NaN
        return startswith(text, '-') ? -Inf : Inf
    end
    occursin(PBR_NUMBER, text) || throw(PbrError("not a number: $(repr(text))"))
    x = tryparse(Float64, text)
    # Julia's parser gives nothing past the range (and below it): round as the spec says, by a wider float
    x === nothing ? Float64(parse(BigFloat, text; base = 10)) : x
end

const PBR_INTEGER = r"^-?[0-9]+$"

"""`parse_i64(text)`: an `i64` cell (digits, an optional `-`) as an `Int64`; a `PbrError` past its range."""
function parse_i64(text)
    (text isa AbstractString && occursin(PBR_INTEGER, text)) || throw(PbrError("not an i64: $(repr(text))"))
    v = tryparse(Int64, text)
    v === nothing && throw(PbrError("not an i64: $(repr(text)) is past its range"))
    v
end

"""`parse_bool(text)`: a `bool` cell, `0` or `1`."""
function parse_bool(text)
    text == "0" && return false
    text == "1" && return true
    throw(PbrError("not a bool (0 or 1): $(repr(text))"))
end

"""`format_time(t)`: a date and time as RFC 3339 with `Z` (a `DateTime` is UTC); text and `PbrTime` as they are."""
format_time(t::AbstractString) = String(t)
format_time(t::PbrTime) = t.text
function format_time(t::DateTime)
    s = Dates.format(t, dateformat"yyyy-mm-ddTHH:MM:SS")
    ms = Dates.millisecond(t)
    ms == 0 ? s * "Z" : s * rstrip("." * lpad(ms, 3, '0'), '0') * "Z"
end

# ---- the CSV dialect (container.md 3.1, 3.4) ----

"""`format_cell(v)`: one cell; `nothing` or `missing` is missing (empty), the empty string `""`, quoted when it must be."""
format_cell(::Union{Nothing, Missing}) = ""
function format_cell(v::AbstractString)
    if isempty(v) || any(c -> c in (',', '"', '\r', '\n'), v) || first(v) == ' ' || last(v) == ' '
        return "\"" * replace(v, "\"" => "\"\"") * "\""
    end
    String(v)
end
format_row(cells) = join((format_cell(c) for c in cells), ',') * "\n"

"""
Rows of cells from a CSV text, read a line at a time from `io`: a missing (empty unquoted) cell is `nothing`, `\\r\\n`
is `\\n`. Iterate it; `header` is its first row.
"""
mutable struct CsvRows
    io::IO
    path::String
    header::Vector{Union{Nothing, String}}
    row::Int
end

function CsvRows(io::IO, path::AbstractString)
    r = CsvRows(io, String(path), Union{Nothing, String}[], 0)
    h = next_csv_row(r)
    h === nothing && throw(PbrError("$path: no header"))
    r.header = h
    r
end

Base.IteratorSize(::Type{CsvRows}) = Base.SizeUnknown()
Base.eltype(::Type{CsvRows}) = Vector{Union{Nothing, String}}
function Base.iterate(r::CsvRows, _ = nothing)
    row = next_csv_row(r)
    row === nothing && return nothing
    length(row) == length(r.header) ||
        throw(PbrError("$(r.path), row $(r.row): $(length(row)) cells, the header has $(length(r.header))"))
    (row, nothing)
end

function next_csv_row(r::CsvRows)
    eof(r.io) && return nothing
    r.row += 1
    row = Union{Nothing, String}[]
    cell = IOBuffer()
    quoted = false
    state = 0  # 0 a cell's start, 1 in a bare cell, 2 in quotes, 3 a quote in quotes
    fail(what) = throw(PbrError("$(r.path), row $(r.row): $what"))
    while true
        line = readline(r.io; keep = true)
        if isempty(line)  # the end of the text
            state == 2 && fail("a quoted cell is not closed")
            push!(row, quoted || position(cell) > 0 ? String(take!(cell)) : nothing)
            return row
        end
        endswith(line, "\r\n") && (line = line[1:end-2] * "\n")
        if state == 0 && isempty(row) && !occursin('"', line)  # the fast path: a whole row with no quote
            body = endswith(line, '\n') ? chop(line) : line
            return Union{Nothing, String}[isempty(c) ? nothing : String(c) for c in split(body, ',')]
        end
        for ch in line
            if state <= 1
                if ch == ',' || ch == '\n'
                    push!(row, quoted || position(cell) > 0 ? String(take!(cell)) : nothing)
                    quoted, state = false, 0
                    ch == '\n' && return row
                elseif ch == '"'
                    state == 1 && fail("a quote inside a bare cell")
                    quoted, state = true, 2
                else
                    print(cell, ch)
                    state = 1
                end
            elseif state == 2
                ch == '"' ? (state = 3) : print(cell, ch)
            elseif ch == '"'  # state 3: a doubled quote
                print(cell, '"')
                state = 2
            elseif ch == ',' || ch == '\n'
                push!(row, String(take!(cell)))
                quoted, state = false, 0
                ch == '\n' && return row
            else
                fail("text after a closing quote")
            end
        end
        if eof(r.io)  # a last line without a newline
            state == 2 && fail("a quoted cell is not closed")
            push!(row, quoted || position(cell) > 0 ? String(take!(cell)) : nothing)
            return row
        end
    end
end

# ---- paths (container.md 1.2) ----

const PBR_RESERVED = r"^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\..*)?$"i
const PBR_BAD_CHARS = r"[\\:<>\"|?*\x00-\x1f\x7f]"

"""`path_problem(path)`: why a part's path breaks the container's rules, or `nothing`."""
function path_problem(path::AbstractString)
    (isempty(path) || startswith(path, '/')) && return "an absolute or empty path"
    isvalid(String, path) || return "not UTF-8"
    Base.Unicode.normalize(path, :NFC) == path || return "not in Unicode NFC"
    ncodeunits(path) > 255 && return "longer than 255 bytes"
    occursin(PBR_BAD_CHARS, path) && return "a character a path may not hold"
    for name in split(path, '/')
        name in ("", ".", "..") && return "a name $(repr(name))"
        occursin(PBR_RESERVED, name) && return "a name Windows reserves, $(repr(name))"
        last(name) in (' ', '.') && return "a name ending in a space or a dot, $(repr(name))"
    end
    nothing
end

"""Refuse a path that breaks the rules, or two that differ only by case (Julia's `lowercase`)."""
function check_paths(paths)
    seen = Dict{String, String}()
    for p in paths
        problem = path_problem(p)
        problem === nothing || throw(PbrRefused(:path, "$p: $problem"; path = p))
        low = lowercase(p)
        haskey(seen, low) && throw(PbrRefused(:path, "$p and $(seen[low]) differ only by case"; path = p))
        seen[low] = p
    end
end

# ---- media types (container.md 1.3, 4.1) ----

const PBR_TEXT_TYPE = r"^(text/.*|application/(toml|json|x-ndjson)|image/svg\+xml|.*\+(json|xml))$"

"""`is_text_type(media_type)`: a part of this media type is text (container.md 1.3)."""
is_text_type(t) = t isa AbstractString && occursin(PBR_TEXT_TYPE, t)

const PBR_TYPES = Dict(".csv" => "text/csv", ".toml" => "application/toml", ".json" => "application/json",
                       ".ndjson" => "application/x-ndjson", ".svg" => "image/svg+xml")

"""`media_type(path)`: the media type a writer gives a copied source, by its extension; `text/plain` for any other."""
media_type(path::AbstractString) = get(PBR_TYPES, lowercase(splitext(path)[2]), "text/plain")

# ---- the manifest's TOML, read (TOML 1.0, any valid file) ----

const TomlTable = OrderedDict{String, Any}

mutable struct TomlReader
    s::Vector{UInt8}
    i::Int
    line::Int
    explicit::IdDict{Any, Nothing}  # tables a [header] defined
    dotted::IdDict{Any, Nothing}    # tables dotted keys made
    fixed::IdDict{Any, Nothing}     # inline tables and arrays: nothing may add to them
    aot::IdDict{Any, Nothing}       # arrays of tables made by [[headers]]
end

toml_error(p::TomlReader, what) = throw(PbrError("$PBR_MANIFEST, line $(p.line): $what"))
peek_byte(p::TomlReader, k = 0) = p.i + k <= length(p.s) ? p.s[p.i+k] : 0x00
at_end(p::TomlReader) = p.i > length(p.s)

function skip_ws!(p::TomlReader)
    while !at_end(p) && peek_byte(p) in (UInt8(' '), UInt8('\t'))
        p.i += 1
    end
end

function skip_comment!(p::TomlReader)
    if peek_byte(p) == UInt8('#')
        while !at_end(p) && peek_byte(p) != UInt8('\n')
            b = peek_byte(p)
            (b < 0x20 && b != UInt8('\t') && !(b == UInt8('\r') && peek_byte(p, 1) == UInt8('\n')) || b == 0x7f) &&
                toml_error(p, "a control character in a comment")
            p.i += 1
        end
    end
end

function skip_newline!(p::TomlReader)
    if peek_byte(p) == UInt8('\n')
        p.i += 1; p.line += 1
        return true
    elseif peek_byte(p) == UInt8('\r') && peek_byte(p, 1) == UInt8('\n')
        p.i += 2; p.line += 1
        return true
    end
    false
end

# whitespace, comments and newlines (in arrays, and between expressions)
function skip_all!(p::TomlReader)
    while true
        skip_ws!(p)
        skip_comment!(p)
        skip_newline!(p) || return
    end
end

function end_of_line!(p::TomlReader)
    skip_ws!(p)
    skip_comment!(p)
    at_end(p) || skip_newline!(p) || toml_error(p, "more on a line after its value")
end

is_bare(b::UInt8) = UInt8('A') <= b <= UInt8('Z') || UInt8('a') <= b <= UInt8('z') || UInt8('0') <= b <= UInt8('9') ||
                    b == UInt8('_') || b == UInt8('-')

function read_key(p::TomlReader)
    keys = String[]
    while true
        skip_ws!(p)
        b = peek_byte(p)
        if b == UInt8('"')
            peek_byte(p, 1) == UInt8('"') && peek_byte(p, 2) == UInt8('"') && toml_error(p, "a multi-line string as a key")
            push!(keys, read_basic_string(p))
        elseif b == UInt8('\'')
            peek_byte(p, 1) == UInt8('\'') && peek_byte(p, 2) == UInt8('\'') && toml_error(p, "a multi-line string as a key")
            push!(keys, read_literal_string(p))
        elseif is_bare(b)
            start = p.i
            while !at_end(p) && is_bare(peek_byte(p))
                p.i += 1
            end
            push!(keys, String(p.s[start:p.i-1]))
        else
            toml_error(p, "a key expected")
        end
        skip_ws!(p)
        peek_byte(p) == UInt8('.') || return keys
        p.i += 1
    end
end

function read_escape!(p::TomlReader, out::IOBuffer)
    p.i += 1  # the backslash
    b = peek_byte(p)
    p.i += 1
    simple = Dict(UInt8('b') => '\b', UInt8('t') => '\t', UInt8('n') => '\n', UInt8('f') => '\f', UInt8('r') => '\r',
                  UInt8('"') => '"', UInt8('\\') => '\\')
    if haskey(simple, b)
        print(out, simple[b])
    elseif b == UInt8('u') || b == UInt8('U')
        n = b == UInt8('u') ? 4 : 8
        p.i + n - 1 <= length(p.s) || toml_error(p, "a short \\u escape")
        hex = String(p.s[p.i:p.i+n-1])
        all(c -> isxdigit(c), hex) || toml_error(p, "a bad \\u escape")
        code = parse(UInt32, hex; base = 16)
        (code > 0x10ffff || 0xd800 <= code <= 0xdfff) && toml_error(p, "\\u$hex is not a Unicode scalar value")
        print(out, Char(code))
        p.i += n
    else
        toml_error(p, "an unknown escape")
    end
end

control_in_string(b::UInt8) = (b < 0x20 && b != UInt8('\t')) || b == 0x7f

function read_basic_string(p::TomlReader)
    p.i += 1
    out = IOBuffer()
    while true
        at_end(p) && toml_error(p, "a string is not closed")
        b = peek_byte(p)
        if b == UInt8('"')
            p.i += 1
            break
        elseif b == UInt8('\\')
            read_escape!(p, out)
        else
            control_in_string(b) && toml_error(p, "a control character in a string")
            write(out, b)
            p.i += 1
        end
    end
    s = String(take!(out))
    isvalid(s) || toml_error(p, "a string is not UTF-8")
    s
end

function read_literal_string(p::TomlReader)
    p.i += 1
    start = p.i
    while true
        at_end(p) && toml_error(p, "a string is not closed")
        b = peek_byte(p)
        b == UInt8('\'') && break
        control_in_string(b) && toml_error(p, "a control character in a string")
        p.i += 1
    end
    s = String(p.s[start:p.i-1])
    p.i += 1
    isvalid(s) || toml_error(p, "a string is not UTF-8")
    s
end

function read_multiline_string(p::TomlReader, q::UInt8)
    p.i += 3
    skip_newline!(p)  # a newline right after the opening quotes is trimmed
    out = IOBuffer()
    while true
        at_end(p) && toml_error(p, "a string is not closed")
        b = peek_byte(p)
        if b == q && peek_byte(p, 1) == q && peek_byte(p, 2) == q
            n = 3
            while peek_byte(p, n) == q && n < 5
                n += 1
            end
            for _ in 1:n-3
                write(out, q)
            end
            p.i += n
            break
        elseif q == UInt8('"') && b == UInt8('\\')
            # a line-ending backslash trims the whitespace and newlines after it
            j = p.i + 1
            while j <= length(p.s) && p.s[j] in (UInt8(' '), UInt8('\t'))
                j += 1
            end
            if j <= length(p.s) && (p.s[j] == UInt8('\n') || (p.s[j] == UInt8('\r') && j < length(p.s) && p.s[j+1] == UInt8('\n')))
                p.i = j
                while true
                    skip_ws!(p)
                    skip_newline!(p) || break
                end
            else
                read_escape!(p, out)
            end
        elseif skip_newline!(p)
            write(out, UInt8('\n'))
        else
            control_in_string(b) && toml_error(p, "a control character in a string")
            write(out, b)
            p.i += 1
        end
    end
    s = String(take!(out))
    isvalid(s) || toml_error(p, "a string is not UTF-8")
    s
end

const TOML_DEC = r"^[+-]?(0|[1-9](_?[0-9])*)$"
const TOML_HEX = r"^0x[0-9A-Fa-f](_?[0-9A-Fa-f])*$"
const TOML_OCT = r"^0o[0-7](_?[0-7])*$"
const TOML_BIN = r"^0b[01](_?[01])*$"
const TOML_FLOAT = r"^[+-]?(0|[1-9](_?[0-9])*)(\.[0-9](_?[0-9])*)?([eE][+-]?[0-9](_?[0-9])*)?$"
const TOML_SPECIAL = r"^[+-]?(inf|nan)$"
const TOML_DATETIME = r"^(\d{4})-(\d\d)-(\d\d)(?:[Tt ](\d\d):(\d\d):(\d\d)(\.\d+)?([Zz]|[+-]\d\d:\d\d)?)?$"
const TOML_TIME = r"^(\d\d):(\d\d):(\d\d)(\.\d+)?$"

function read_scalar(p::TomlReader)
    start = p.i
    while !at_end(p)
        b = peek_byte(p)
        if is_bare(b) || b in (UInt8('+'), UInt8('.'), UInt8(':'))
            p.i += 1
        elseif b == UInt8(' ') && p.i - start == 10 && UInt8('0') <= peek_byte(p, 1) <= UInt8('9') &&
               peek_byte(p, -3) == UInt8('-')  # a date, a space, a time
            p.i += 1
        else
            break
        end
    end
    t = String(p.s[start:p.i-1])
    isempty(t) && toml_error(p, "a value expected")
    t == "true" && return true
    t == "false" && return false
    if occursin(TOML_SPECIAL, t)
        endswith(t, "nan") && return NaN
        return startswith(t, '-') ? -Inf : Inf
    end
    if occursin(TOML_DEC, t)
        v = tryparse(Int64, replace(t, "_" => ""))
        v === nothing && toml_error(p, "$t is past a 64-bit integer")
        return v
    end
    for (re, base) in ((TOML_HEX, 16), (TOML_OCT, 8), (TOML_BIN, 2))
        if occursin(re, t)
            v = tryparse(UInt64, replace(t[3:end], "_" => ""); base)
            (v === nothing || v > typemax(Int64)) && toml_error(p, "$t is past a 64-bit integer")
            return Int64(v)
        end
    end
    if occursin(TOML_FLOAT, t) && (occursin('.', t) || occursin('e', t) || occursin('E', t))
        return parse_double(replace(t, "_" => ""))
    end
    m = match(TOML_DATETIME, t)
    if m !== nothing
        mo, d = parse(Int, m[2]), parse(Int, m[3])
        (1 <= mo <= 12 && 1 <= d <= 31) || toml_error(p, "$t is not a date")
        if m[4] !== nothing
            (parse(Int, m[4]) < 24 && parse(Int, m[5]) < 60 && parse(Int, m[6]) <= 60) || toml_error(p, "$t is not a time")
            t = m[1] * "-" * m[2] * "-" * m[3] * "T" * t[12:end]
            endswith(t, 'z') && (t = chop(t) * "Z")
        end
        return PbrTime(t)
    end
    m = match(TOML_TIME, t)
    if m !== nothing
        (parse(Int, m[1]) < 24 && parse(Int, m[2]) < 60 && parse(Int, m[3]) <= 60) || toml_error(p, "$t is not a time")
        return PbrTime(t)
    end
    toml_error(p, "not a value: $t")
end

function read_value(p::TomlReader)
    b = peek_byte(p)
    if b == UInt8('"')
        return peek_byte(p, 1) == UInt8('"') && peek_byte(p, 2) == UInt8('"') ? read_multiline_string(p, b) : read_basic_string(p)
    elseif b == UInt8('\'')
        return peek_byte(p, 1) == UInt8('\'') && peek_byte(p, 2) == UInt8('\'') ? read_multiline_string(p, b) : read_literal_string(p)
    elseif b == UInt8('[')
        p.i += 1
        arr = Any[]
        p.fixed[arr] = nothing
        while true
            skip_all!(p)
            peek_byte(p) == UInt8(']') && (p.i += 1; return arr)
            push!(arr, read_value(p))
            skip_all!(p)
            if peek_byte(p) == UInt8(',')
                p.i += 1
            elseif peek_byte(p) == UInt8(']')
                p.i += 1
                return arr
            else
                toml_error(p, "an array's items are separated by commas")
            end
        end
    elseif b == UInt8('{')
        p.i += 1
        t = TomlTable()
        skip_ws!(p)
        if peek_byte(p) == UInt8('}')
            p.i += 1
        else
            while true
                read_pair!(p, t)
                skip_ws!(p)
                if peek_byte(p) == UInt8(',')
                    p.i += 1
                elseif peek_byte(p) == UInt8('}')
                    p.i += 1
                    break
                else
                    toml_error(p, "an inline table's pairs are separated by commas, on one line")
                end
            end
        end
        mark_fixed!(p, t)
        return t
    end
    read_scalar(p)
end

function mark_fixed!(p::TomlReader, t::TomlTable)
    p.fixed[t] = nothing
    for v in values(t)
        v isa TomlTable && mark_fixed!(p, v)
    end
end

function read_pair!(p::TomlReader, table::TomlTable)
    keys = read_key(p)
    skip_ws!(p)
    peek_byte(p) == UInt8('=') || toml_error(p, "= expected after a key")
    p.i += 1
    skip_ws!(p)
    t = table
    for k in keys[1:end-1]
        if haskey(t, k)
            v = t[k]
            (v isa TomlTable && !haskey(p.fixed, v) && !haskey(p.explicit, v)) || toml_error(p, "$k is already defined")
            t = v
        else
            t[k] = TomlTable()
            t = t[k]
            p.dotted[t] = nothing
        end
    end
    haskey(t, keys[end]) && toml_error(p, "$(keys[end]) is defined twice")
    t[keys[end]] = read_value(p)
end

function read_header!(p::TomlReader, root::TomlTable)
    array = peek_byte(p, 1) == UInt8('[')
    p.i += array ? 2 : 1
    keys = read_key(p)
    skip_ws!(p)
    for _ in 1:(array ? 2 : 1)
        peek_byte(p) == UInt8(']') || toml_error(p, "] expected")
        p.i += 1
    end
    t = root
    for k in keys[1:end-1]
        v = get!(TomlTable, t, k)
        if v isa Vector && haskey(p.aot, v)
            v = last(v)
        end
        (v isa TomlTable && !haskey(p.fixed, v)) || toml_error(p, "$k is not a table")
        t = v
    end
    k = keys[end]
    if array
        if !haskey(t, k)
            t[k] = Any[]
            p.aot[t[k]] = nothing
        end
        arr = t[k]
        (arr isa Vector && haskey(p.aot, arr)) || toml_error(p, "$k is not an array of tables")
        item = TomlTable()
        push!(arr, item)
        return item
    end
    if haskey(t, k)
        v = t[k]
        (v isa TomlTable && !haskey(p.explicit, v) && !haskey(p.fixed, v) && !haskey(p.dotted, v)) ||
            toml_error(p, "[$(join(keys, '.'))] is defined twice")
        p.explicit[v] = nothing
        return v
    end
    t[k] = TomlTable()
    p.explicit[t[k]] = nothing
    t[k]
end

"""
    read_toml(text) -> OrderedDict{String, Any}

A TOML 1.0 document, every table's keys in the order they were read. Values: `String`, `Int64`, `Float64`, `Bool`,
`PbrTime` (dates and times), `Vector{Any}` and `OrderedDict{String, Any}`. A `PbrError` for text that isn't TOML.
"""
function read_toml(text::AbstractString)
    bytes = Vector{UInt8}(codeunits(text))
    isvalid(String, bytes) || throw(PbrError("$PBR_MANIFEST is not UTF-8"))
    p = TomlReader(bytes, 1, 1, IdDict{Any, Nothing}(), IdDict{Any, Nothing}(), IdDict{Any, Nothing}(), IdDict{Any, Nothing}())
    root = TomlTable()
    current = root
    while true
        skip_all!(p)
        at_end(p) && break
        if peek_byte(p) == UInt8('[')
            current = read_header!(p, root)
        else
            read_pair!(p, current)
        end
        end_of_line!(p)
    end
    root
end

# ---- kinds, and the keys the container names ----

# The keys the container names, in its order: a writer writes them so, a reader counts the others as unknown.
const PBR_CONTAINER_KEYS = Dict{Tuple, Vector{String}}(
    () => ["format", "kind", "version", "kind_version", "state", "created", "title", "description", "origin",
           "environment", "source", "component", "seed", "part"],
    ("origin",) => ["app", "app_version", "engine_version", "paperboat_version"],
    ("environment",) => ["os", "os_version", "arch", "cpu", "cores"],
    ("source",) => ["path", "role", "sha256", "bytes", "copied"],
    ("component",) => ["kind", "name", "version", "sha256"],
    ("seed",) => ["path", "value"],
    ("part",) => ["path", "type", "bytes", "sha256", "role"],
)
const PBR_CONTAINER_ROLES = Set(["source", "log", "extension"])

"""
What the library knows of a kind: its name and version (`"major.minor"`), its part roles, its section's keys in order
(a tuple path of keys, the kind's name first, to the keys in order), the sections written inline though they sit
directly in the kind's table, and what a reader of it counts as unknown (`unknown(container)`, a vector of words).
"""
struct PbrKind
    name::String
    version::String
    major::Int
    roles::Set{String}
    keys::Dict{Tuple, Vector{String}}
    inline::Set{String}
    unknown::Union{Nothing, Function}
end
function PbrKind(name, version; roles, keys, inline = String[], unknown = nothing)
    PbrKind(name, version, parse(Int, split(version, '.')[1]), Set{String}(roles), keys, Set{String}(inline), unknown)
end

const PBR_KINDS = Dict{String, PbrKind}()
"""`register_kind!(kind::PbrKind)`: a kind this library reads as its kind; any other opens as a container only."""
register_kind!(k::PbrKind) = (PBR_KINDS[k.name] = k)

# ---- reading ----

"""
A file in a container: `path`, `listed` (in `[[part]]`), and from its entry `type`, `role`, `bytes`, `sha256` and
`entry` (every key of it).
"""
struct PbrPart
    path::String
    listed::Bool
    entry::TomlTable
end
function Base.getproperty(p::PbrPart, s::Symbol)
    s in (:path, :listed, :entry) && return getfield(p, s)
    s in (:type, :role, :bytes, :sha256) && return get(getfield(p, :entry), string(s), nothing)
    getfield(p, s)
end
Base.propertynames(::PbrPart) = (:path, :listed, :entry, :type, :role, :bytes, :sha256)
is_text_part(p::PbrPart) = p.type === nothing || is_text_type(p.type)
Base.show(io::IO, p::PbrPart) = print(io, "PbrPart(", repr(p.path), ", ", repr(p.type), ", listed = ", p.listed, ")")

"""
A container opened for reading (`read_pbr`): `source`, `form` (`:zip` or `:folder`), `manifest` (as read, ordered),
`kind`, `version`, `kind_version`, `state`, `stopped` (a `writing` container: its text parts end at their last whole
line), `opens` (`:kind` when this library knows the kind and its major, else `:container`), `kind_spec`, `parts`
(every part but the manifest, in path order) and `unknown` (what a reader of container 1.0 and of the kind doesn't
know: kept, and counted).
"""
struct PbrContainer
    source::String
    form::Symbol
    zip::Union{Nothing, ZipArchives.ZipReader}
    entries::Dict{String, Any}  # path → the zip's entry index, or the folder's file
    manifest::TomlTable
    kind::String
    version::String
    kind_version::Union{Nothing, String}
    state::Union{Nothing, String}
    stopped::Bool
    opens::Symbol
    kind_spec::Union{Nothing, PbrKind}
    parts::OrderedDict{String, PbrPart}
    unknown::Vector{String}
end
Base.show(io::IO, c::PbrContainer) =
    print(io, "PbrContainer(", repr(c.source), ": ", c.kind, " ", something(c.kind_version, "?"), ", ", length(c.parts), " parts)")

function major_minor(v, what)
    m = v isa AbstractString ? match(r"^([0-9]+)\.([0-9]+)$", v) : nothing
    m === nothing && throw(PbrRefused(:not_container, "$what is $(repr(v)), not \"major.minor\""))
    parse(Int, m[1]), parse(Int, m[2])
end

function folder_entries(source::String)
    names = String[]
    walk(dir, rel) = for n in sort(readdir(dir))
        full = joinpath(dir, n)
        r = isempty(rel) ? n : "$rel/$n"
        islink(full) && throw(PbrRefused(:link, "$r is a symbolic link"; path = r))
        isdir(full) ? walk(full, r) : push!(names, r)
    end
    walk(source, "")
    check_paths(names)
    PBR_MANIFEST in names || throw(PbrRefused(:not_container, "no $PBR_MANIFEST in $source"))
    Dict{String, Any}(n => joinpath(source, split(n, '/')...) for n in names)
end

function zip_entries(source::String)
    data = read(source)
    z = try
        ZipArchives.ZipReader(data)
    catch e
        throw(PbrRefused(:not_container, "$source: not a zip: $(sprint(showerror, e))"))
    end
    n = ZipArchives.zip_nentries(z)
    # in the order of their data: the first is the one a reader finds at the file's start
    idx = sort(1:n; by = i -> z.entries[i].offset)
    (n == 0 || ZipArchives.zip_name(z, first(idx)) != PBR_MANIFEST) &&
        throw(PbrRefused(:not_container, "$source: its first entry is not $PBR_MANIFEST"))
    entries = Dict{String, Any}()
    names = String[]
    for i in idx
        name = ZipArchives.zip_name(z, i)
        # the entry's Unix mode (external attributes, ZipArchives' own field): a symbolic link is 0o120000
        (z.entries[i].external_attrs >> 16) & 0o170000 == 0o120000 && throw(PbrRefused(:link, "$name is a symbolic link"; path = name))
        method = ZipArchives.zip_compression_method(z, i)
        (method in (0x0000, 0x0008) && z.entries[i].bit_flags & 0x0001 == 0) ||
            throw(PbrRefused(:method, "$name: compression method $method, or encrypted: only stored and deflated"; path = name))
        endswith(name, '/') && continue  # a directory entry: allowed, means nothing
        haskey(entries, name) && throw(PbrRefused(:path, "$name is in the zip twice"; path = name))
        entries[name] = i
        push!(names, name)
    end
    check_paths(names)
    z, entries
end

"""
    read_pbr(path) -> PbrContainer

Open a container, the zip form or the folder form. A `PbrRefused` when a reader must refuse it (container.md 1.2,
1.5, 2.1); a part not listed, a hash that doesn't match, or what a newer minor added are flagged, not refused.
"""
function read_pbr(path::AbstractString)
    source = String(path)
    form = isdir(source) ? :folder : :zip
    z, entries = form == :folder ? (nothing, folder_entries(source)) : zip_entries(source)
    raw = raw_bytes(z, entries, PBR_MANIFEST)
    length(raw) > PBR_MANIFEST_LIMIT && throw(PbrRefused(:not_container, "$PBR_MANIFEST is over 1 MiB"))
    m = try
        read_toml(String(raw))
    catch e
        e isa PbrError || rethrow()
        throw(PbrRefused(:not_container, "$PBR_MANIFEST is not TOML: $(e.msg)"))
    end
    get(m, "format", nothing) == "paperboat" || throw(PbrRefused(:not_container, "$PBR_MANIFEST does not say format = \"paperboat\""))
    major, _ = major_minor(get(m, "version", nothing), "version")
    major > PBR_MAJOR && throw(PbrRefused(:version, "container $(m["version"]): this reader knows $PBR_VERSION; a newer Paperboat reads it";
                                          needs = m["version"]))
    get(m, "kind", nothing) isa String || throw(PbrRefused(:not_container, "$PBR_MANIFEST has no kind"))
    kind, state, kind_version = m["kind"], get(m, "state", nothing), get(m, "kind_version", nothing)
    known = get(PBR_KINDS, kind, nothing)
    kind_major = major_minor(kind_version, "kind_version")[1]
    spec = known !== nothing && kind_major == known.major ? known : nothing
    listed = Dict{String, TomlTable}()
    for p in get(m, "part", Any[])
        p isa AbstractDict && get(p, "path", nothing) isa String && (listed[p["path"]] = p)
    end
    parts = OrderedDict{String, PbrPart}()
    for n in sort([n for n in keys(entries) if n != PBR_MANIFEST]; by = codeunits)
        parts[n] = PbrPart(n, haskey(listed, n), get(listed, n, TomlTable()))
    end
    c = PbrContainer(source, form, z, entries, m, kind, m["version"], kind_version, state, state == "writing",
                     spec === nothing ? :container : :kind, spec, parts, String[])
    append!(c.unknown, container_unknown(c))
    c
end

function container_unknown(c::PbrContainer)
    found = String[]
    m = c.manifest
    top = Set([PBR_CONTAINER_KEYS[()]; c.kind; "extensions"])
    append!(found, ["key $k" for k in keys(m) if !(k in top)])
    for (section, ks) in PBR_CONTAINER_KEYS
        (isempty(section) || (section == ("part",) && c.opens != :kind)) && continue  # a part's other keys are its kind's
        value = get(m, section[1], nothing)
        items = value isa AbstractVector ? value : value isa AbstractDict ? [value] : []
        for (i, item) in enumerate(items)
            item isa AbstractDict || continue
            where_ = section[1] * (value isa AbstractVector ? "[$(i - 1)]" : "")
            append!(found, ["key $where_.$k" for k in keys(item) if !(k in ks)])
        end
    end
    if c.opens == :kind
        roles = union(PBR_CONTAINER_ROLES, c.kind_spec.roles)
        append!(found, ["part $(p.path)" for p in values(c.parts)
                        if p.listed && !(p.role in roles) && !startswith(p.path, "extensions/")])
        c.kind_spec.unknown === nothing || append!(found, c.kind_spec.unknown(c))
    end
    found
end

function raw_bytes(z, entries, path)
    e = entries[path]
    z === nothing ? read(e) : ZipArchives.zip_readentry(z, e)
end

"""`read_part(c, path) -> Vector{UInt8}`: a part's bytes (in a `writing` container, a text part up to its last whole line)."""
function read_part(c::PbrContainer, path::AbstractString)
    haskey(c.entries, path) || throw(KeyError(path))
    data = raw_bytes(c.zip, c.entries, path)
    if c.stopped && path != PBR_MANIFEST && is_text_part(c.parts[path])
        k = findlast(==(UInt8('\n')), data)
        data = k === nothing ? UInt8[] : data[1:k]
    end
    data
end

"""`part_text(c, path) -> String`: a text part (UTF-8)."""
part_text(c::PbrContainer, path::AbstractString) = String(read_part(c, path))

"""
    csv_part(c, path) -> (header, rows)

A CSV part: its header (the column ids) and its rows, read as they are iterated, each a vector of cells (`nothing`
where missing). A row with another number of cells than the header is a `PbrError`.
"""
function csv_part(c::PbrContainer, path::AbstractString)
    rows = CsvRows(IOBuffer(read_part(c, path)), path)
    rows.header, rows
end

"""
    check_part(c, path) -> Symbol

A part's hash and size against its `[[part]]`: `:ok`, `:wrong`, or `:unchecked` (not listed, or the container is
still `writing`).
"""
function check_part(c::PbrContainer, path::AbstractString)
    part = c.parts[path]
    (!part.listed || c.stopped) && return :unchecked
    data = raw_bytes(c.zip, c.entries, path)
    part.sha256 == bytes2hex(SHA.sha256(data)) && part.bytes == length(data) ? :ok : :wrong
end
