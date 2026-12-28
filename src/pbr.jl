# The Paperboat container, `.pbr` (paperboat's docs/pbr/container.md): read and write it, as a zip or a folder.
#
#     c = read_pbr("runs/motor-step.pbr")        # the zip form or the folder form
#     c.kind, c.manifest["title"], c.parts       # what it is, the manifest (ordered, as read), every part
#     header, rows = csv_part(c, "tables/main.csv")
#     check_part(c, "tables/main.csv")           # :ok, :wrong or :unchecked
#
#     w = PbrWriter("out.pbr", manifest)          # the folder `.out.pbr.writing/` while it writes
#     add_part!(w, "tables/main.csv", "t,x\n0,1\n"; type = "text/csv", role = "table")
#     close(w)                                    # the manifest complete, then the zip (or form = :folder)
#
# Held byte for byte to the conformance fixtures (test/pbr, paperboat's docs/pbr/conformance). The manifest is read by
# this file's own TOML reader, which keeps every table's keys in the order they were read (a rewrite writes the keys
# it doesn't know in that order, container.md 2.7) and takes offset date-times, which the TOML standard library
# refuses; it is written by its own canonical writer (container.md 2.7), never a general TOML library.

const PBR_VERSION = "1.0"        # what a new file says: a writer writes the lowest version that has what the file uses
const PBR_VERSION_READ = "1.1"   # the container's spec this library knows; an edit mark makes a file 1.1
const PBR_MAJOR = 1
const PBR_MANIFEST = "manifest.toml"
const PBR_MANIFEST_LIMIT = 16 << 20  # about 100,000 variables with their units and descriptions
const PBR_MARK = ".writer"          # in a run's folder while a writer writes into it (hold_mark); no part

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

const PBR_OFFSET_TIME = r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:\d\d)$"

"""
`format_time(t)`: a date and time as a writer spells it (container.md 2.7, 3.3): RFC 3339 in UTC with `Z`, whole
seconds without a fraction, else milliseconds as three digits (a finer fraction is not kept). A `DateTime` is UTC; a
local date or time (no offset) is written as it was read.
"""
format_time(t::PbrTime) = format_time(t.text)
format_time(t::AbstractString) = occursin(PBR_OFFSET_TIME, t) ? format_time(DateTime(PbrTime(t))) : String(t)
function format_time(t::DateTime)
    s = Dates.format(t, dateformat"yyyy-mm-ddTHH:MM:SS")
    ms = Dates.millisecond(t)
    ms == 0 ? s * "Z" : s * "." * lpad(ms, 3, '0') * "Z"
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
           "environment", "source", "component", "seed", "part", "edit"],
    ("origin",) => ["app", "app_version", "engine_version", "paperboat_version", "saved"],
    ("environment",) => ["os", "os_version", "arch", "cpu", "cores"],
    ("source",) => ["path", "role", "sha256", "bytes", "copied"],
    ("component",) => ["kind", "name", "version", "sha256"],
    ("seed",) => ["path", "value"],
    ("part",) => ["path", "type", "bytes", "sha256", "role"],
    ("edit",) => ["at", "app", "app_version", "via", "by", "account", "what", "summary", "note", "undoes", "from",
                  "parts", "before", "after", "spans", "undo"],
)
const PBR_CONTAINER_ROLES = Set(["source", "log", "extension", "undo"])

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
A container opened for reading (`read_pbr`): `source`, as it was given, `path`, the whole path it was then (the session
may go to another folder), `form` (`:zip` or `:folder`), `manifest` (as read, ordered),
`kind`, `version`, `kind_version`, `state`, `stopped` (a `writing` container: its text parts end at their last whole
line), `opens` (`:kind` when this library knows the kind and its major, else `:container`), `kind_spec`, `parts`
(every part but the manifest, in path order) and `unknown` (what a reader of container 1.0 and of the kind doesn't
know: kept, and counted).
"""
struct PbrContainer
    source::String
    path::String
    form::Symbol
    zip::Union{Nothing, ZipArchives.ZipReader}
    entries::Dict{String, Any}  # path → the zip's entry index, the folder's file, or in a session what the service has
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

function folder_entries(source::String, at::String)
    names = String[]
    walk(dir, rel) = for n in sort(readdir(dir))
        full = joinpath(dir, n)
        r = isempty(rel) ? n : "$rel/$n"
        islink(full) && throw(PbrRefused(:link, "$r is a symbolic link"; path = r))
        isdir(full) ? walk(full, r) : push!(names, r)
    end
    walk(at, "")
    filter!(!=(PBR_MARK), names)  # the writer's, no part of the container (container.md 1.6)
    check_paths(names)
    PBR_MANIFEST in names || throw(PbrRefused(:not_container, "no $PBR_MANIFEST in $source"))
    Dict{String, Any}(n => joinpath(at, split(n, '/')...) for n in names)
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
    at = joinpath(splitpath(abspath(source)))  # without a slash at its end
    form = isdir(at) ? :folder : :zip
    z, entries = nothing, service_entries(source, at)  # through a session's socket, when it reaches the file
    if entries === nothing
        z, entries = form == :folder ? (nothing, folder_entries(source, at)) : zip_entries(source)
    end
    raw = raw_bytes(z, entries, PBR_MANIFEST)
    length(raw) > PBR_MANIFEST_LIMIT && throw(PbrRefused(:not_container, "$PBR_MANIFEST is over 16 MiB"))
    m = try
        read_toml(String(raw))
    catch e
        e isa PbrError || rethrow()
        throw(PbrRefused(:not_container, "$PBR_MANIFEST is not TOML: $(e.msg)"))
    end
    get(m, "format", nothing) == "paperboat" || throw(PbrRefused(:not_container, "$PBR_MANIFEST does not say format = \"paperboat\""))
    major, _ = major_minor(get(m, "version", nothing), "version")
    major > PBR_MAJOR && throw(PbrRefused(:version, "container $(m["version"]): this reader knows $PBR_VERSION_READ; a newer Paperboat reads it";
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
    c = PbrContainer(source, at, form, z, entries, m, kind, m["version"], kind_version, state, state == "writing",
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
    e isa Vector{UInt8} && return copy(e)
    e isa ServicePart && return part_bytes(e)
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
    c.entries[path] isa ServicePart && return c.entries[path].hash
    data = raw_bytes(c.zip, c.entries, path)
    part.sha256 == bytes2hex(SHA.sha256(data)) && part.bytes == length(data) ? :ok : :wrong
end

# ---- the canonical manifest (container.md 2.7) ----

const TOML_ESCAPES = Dict('"' => "\\\"", '\\' => "\\\\", '\b' => "\\b", '\t' => "\\t", '\n' => "\\n", '\f' => "\\f",
                          '\r' => "\\r")

function toml_string(s::AbstractString)
    io = IOBuffer()
    print(io, '"')
    for c in s
        if haskey(TOML_ESCAPES, c)
            print(io, TOML_ESCAPES[c])
        elseif c < ' ' || c == '\x7f'
            print(io, "\\u", uppercase(string(UInt32(c); base = 16, pad = 4)))
        else
            print(io, c)
        end
    end
    print(io, '"')
    String(take!(io))
end

toml_key(k::AbstractString) = !isempty(k) && all(c -> isascii(c) && is_bare(UInt8(c)), k) ? String(k) : toml_string(k)

"""`toml_double(x)`: a double in a manifest: the canonical spelling, `.0` on a whole number, `nan`, `inf`, `-inf`."""
function toml_double(x::Real)
    s = format_double(x)
    s == "NaN" && return "nan"
    s == "Inf" && return "inf"
    s == "-Inf" && return "-inf"
    occursin('.', s) || occursin('e', s) ? s : s * ".0"
end

const TomlOrder = Dict{Tuple, Vector{String}}

table_keys(t::AbstractDict) = String[string(k) for k in keys(t)]
table_keys(t::NamedTuple) = String[string(k) for k in keys(t)]
table_get(t::AbstractDict, k) = haskey(t, k) ? t[k] : t[Symbol(k)]
table_get(t::NamedTuple, k) = t[Symbol(k)]
is_table(v) = v isa AbstractDict || v isa NamedTuple

function toml_value(v, path::Tuple, order::TomlOrder)
    v isa Bool && return v ? "true" : "false"
    if v isa Integer
        typemin(Int64) <= v <= typemax(Int64) ||
            throw(PbrError("$(join(path, '.')): $v is past TOML's integers: give it as a string of digits"))
        return string(Int64(v))
    end
    v isa AbstractFloat && return toml_double(v)
    v isa AbstractString && return toml_string(v)
    v isa Symbol && return toml_string(string(v))
    (v isa PbrTime || v isa DateTime) && return format_time(v)
    v isa Date && return Dates.format(v, dateformat"yyyy-mm-dd")
    if v isa AbstractVector || v isa Tuple
        return "[" * join((toml_value(x, path, order) for x in v), ", ") * "]"
    end
    if is_table(v)
        isempty(v) && return "{}"
        return "{ " * join(("$(toml_key(k)) = $(toml_value(table_get(v, k), (path..., k), order))"
                            for k in ordered_keys(v, path, order)), ", ") * " }"
    end
    throw(PbrError("$(join(path, '.')): a $(typeof(v)) has no TOML form"))
end

function ordered_keys(table, path::Tuple, order::TomlOrder, last = ())
    known = get(order, path, String[])
    ks = table_keys(table)
    out = [k for k in known if k in ks]
    append!(out, [k for k in ks if !(k in known) && !(k in last)])
    append!(out, [k for k in last if k in ks && !(k in known)])
    out
end

is_tables(v) = (v isa AbstractVector || v isa Tuple) && !isempty(v) && all(is_table, v)

"""
    dump_manifest(manifest; kind = nothing) -> String

The canonical text of a manifest (container.md 2.7), or of a fragment of one that an edit keeps (2.8): keys in the spec's order (`kind`, a `PbrKind`, gives its
section's; without it the kind's keys come in the order given), then the others in the order given; headers for the
tables at the top level and directly in them, everything deeper inline; `[[part]]` in path order.
"""
function dump_manifest(manifest; kind::Union{Nothing, PbrKind} = nothing)
    order = TomlOrder(PBR_CONTAINER_KEYS)
    whole = haskey(manifest, "kind")  # else a fragment, its `absent` first
    name = whole ? string(manifest["kind"]) : kind === nothing ? nothing : kind.name
    order[()] = [whole ? String[] : ["absent"]; PBR_CONTAINER_KEYS[()]; name === nothing ? String[] : [name]]
    inline = Set{Tuple}()
    if kind !== nothing
        merge!(order, kind.keys)
        inline = Set{Tuple}((kind.name, k) for k in kind.inline)
    end
    lines = String[]
    header(title, array) = begin
        isempty(lines) || push!(lines, "")
        t = join((toml_key(x) for x in title), '.')
        push!(lines, array ? "[[$t]]" : "[$t]")
    end
    own_header(v, path, depth, headed) = depth < 2 && !headed && !(path in inline) && (is_table(v) || is_tables(v))
    function body(table, path, depth, headed)
        subs = String[]
        for k in ordered_keys(table, path, order, depth == 0 ? ("extensions",) : ())
            v = table_get(table, k)
            if own_header(v, (path..., k), depth, headed)
                push!(subs, k)
            else
                push!(lines, "$(toml_key(k)) = $(toml_value(v, (path..., k), order))")
            end
        end
        for k in subs
            v = table_get(table, k)
            if is_table(v)
                if isempty(v) || any(kk -> !own_header(table_get(v, kk), (path..., k, kk), depth + 1, false), table_keys(v))
                    header((path..., k), false)
                end
                body(v, (path..., k), depth + 1, false)
            else
                items = (path..., k) == ("part",) ? sort(collect(v); by = x -> codeunits(string(table_get(x, "path")))) : v
                for item in items
                    header((path..., k), true)
                    body(item, (path..., k), depth + 1, true)
                end
            end
        end
    end
    body(manifest, (), 0, false)
    join(lines, '\n') * "\n"
end

# ---- the edit marks (container.md 2.8) ----

"""
`edit_marks(manifest)`: a file's edit marks, oldest first: each `[[edit]]` entry with `n`, its number from 1, `in_force`
(no later mark in force undoes it) and `undoable` (it may be undone now).
"""
function edit_marks(manifest::AbstractDict)
    edits = get(manifest, "edit", nothing)
    edits isa AbstractVector || return TomlTable[]
    out = TomlTable[merge(TomlTable(), e isa AbstractDict ? e : TomlTable(), TomlTable("n" => n)) for (n, e) in enumerate(edits)]
    is_undo(m) = get(m, "what", nothing) == "undo"
    for i in reverse(eachindex(out))  # it depends only on those after it
        out[i]["in_force"] = !any(m -> m["in_force"] && is_undo(m) && get(m, "undoes", nothing) == i, @view out[i+1:end])
    end
    for (i, m) in enumerate(out)
        after = [x for x in @view(out[i+1:end]) if x["in_force"] && (is_undo(m) || !is_undo(x))]
        m["undoable"] = m["in_force"] && haskey(m, "undo") && get(m, "what", nothing) != "subset" && isempty(after)
    end
    out
end

"""`is_edited(marks)`: whether the file shows as Edited: a mark in force that changed its data (one of an unknown `what` did)."""
is_edited(marks) = any(m -> m["in_force"] && !(get(m, "what", nothing) in ("meta", "parts", "undo")), marks)

# Who writes a mark and when: this library, and user@host or "unknown"
function edit_stamp()
    by = try
        "$(Sys.username())@$(gethostname())"
    catch
        "unknown"
    end
    (at = PbrTime(format_time(floor(Dates.now(Dates.UTC), Dates.Second))), via = "JulixBase $(pkgversion(@__MODULE__))",
     by = startswith(by, '@') || endswith(by, '@') ? "unknown" : by)
end
const EDIT_STAMP = Ref{Function}(edit_stamp)  # the tests give their own

# "Changed title, description": the words `before` has not, after those it has
function change_summary(before::AbstractString, words)
    lead = "Changed "
    found = findlast(lead, before)
    head, said = if found !== nothing && (first(found) == 1 || endswith(before[1:prevind(before, first(found))], "; "))
        before[1:prevind(before, first(found))], filter(!isempty, split(before[nextind(before, last(found)):end], ", "))
    else
        isempty(before) ? "" : before * "; ", String[]
    end
    head * lead * join([said; [w for w in unique(words) if !(w in said)]], ", ")
end

at_keys(table, ks) = isempty(ks) ? Some(table) :
    table isa AbstractDict && haskey(table, first(ks)) ? at_keys(table[first(ks)], Base.tail(ks)) : nothing
put_keys!(table, ks::Tuple{String}, value) = (table[first(ks)] = value)
put_keys!(table, ks::Tuple, value) = put_keys!(get!(TomlTable, table, first(ks)), Base.tail(ks), value)

# Leaves in `m`, a changed copy of the manifest of `c`, the mark of a change of the title, the description or the like:
# `changed` is each key's path and its word in the summary. It joins the mark before when that one is of the same app and
# person, and keeps the oldest values of both. Returns the parts it writes, as rewrite_pbr's `add` takes them.
function mark_meta!(c::PbrContainer, m::TomlTable, changed; app = "script", app_version = nothing, note = nothing)
    edits = get!(() -> Any[], m, "edit")
    edits isa AbstractVector || throw(PbrError("the manifest's edit is not a list of marks"))
    who, fragment = EDIT_STAMP[](), TomlTable()
    files(n) = ("edits/$n.ndjson", "edits/$n/$PBR_MANIFEST", "{\"do\":\"manifest\",\"from\":\"edits/$n/$PBR_MANIFEST\"}\n")
    n = length(edits)
    path, kept, text = files(n)
    mark = n > 0 && edits[n] isa AbstractDict ? edits[n] : TomlTable()
    if get(mark, "what", nothing) == "meta" && [get(mark, k, nothing) for k in ("app", "by", "undo")] == [app, who.by, path] &&
       haskey(c.parts, path) && haskey(c.parts, kept) && part_text(c, path) == text
        fragment = read_toml(part_text(c, kept))
    else
        path, kept, text = files(n + 1)
        mark = TomlTable("app" => app, "by" => who.by, "what" => "meta", "undo" => path)
        push!(edits, mark)
    end
    mark["at"], mark["via"] = who.at, who.via
    mark["summary"] = change_summary(get(mark, "summary", ""), [word for (_, word) in changed])
    delete!(mark, "app_version")
    for (k, v) in ("app_version" => app_version, "note" => note)
        v === nothing || isempty(v) || (mark[k] = String(v))
    end

    absent = pop!(fragment, "absent", Any[])
    for (ks, _) in changed
        name = join(ks, '.')
        (name in absent || at_keys(fragment, ks) !== nothing) && continue
        old = at_keys(c.manifest, ks)
        old === nothing ? push!(absent, name) : put_keys!(fragment, ks, deepcopy(something(old)))
    end
    isempty(absent) || (fragment["absent"] = absent)
    major_minor(get(m, "version", nothing), "version")[2] < 1 && (m["version"] = PBR_VERSION_READ)
    OrderedDict(path => (data = text, type = "application/x-ndjson", role = "undo"),
                kept => (data = dump_manifest(fragment; kind = c.kind_spec), type = "application/toml", role = "undo"))
end

# ---- writing ----

"""
    PbrWriter(target, manifest; kind = nothing)

Writes a container: the folder form in `.<name>.writing/` beside the target while it writes (container.md 1.6), its
manifest first with `state = "writing"`; at `close(w)` the manifest complete (each part's size and hash), then the zip
made and renamed onto the target in one step (`close(w; form = :folder)`: the folder renamed to the target).

`manifest` is every manifest key but `format`, `state` and `[[part]]` (`version` defaults to this library's); `kind`
and `kind_version` are required. Parts: `add_part!` (a whole part), `append_part` (an `IO` written as it goes),
`keep_part!` (a rewrite's part as it was).
"""
mutable struct PbrWriter
    target::String
    folder::String
    manifest::TomlTable
    kind::Union{Nothing, PbrKind}
    parts::OrderedDict{String, TomlTable}        # path → its [[part]] entry, without bytes and sha256
    listed_as_is::OrderedDict{String, TomlTable} # path → an entry kept as it was (a rewrite's parts it doesn't change)
    open::OrderedDict{String, IO}
    mark::Union{Nothing, Base.Filesystem.File}   # PBR_MARK, while this writer holds its lock
end

# The mark of a run being written (container.md 1.6): a file in its folder, locked while the writer writes into it, with
# the computer's name, by which a finder tells a run still written from one that stopped. `nothing` where there is no
# such lock (Windows, a disk that has none).
function hold_mark(folder::AbstractString)
    Sys.iswindows() && return nothing
    path = joinpath(folder, PBR_MARK)
    f = Base.Filesystem.open(path, Base.JL_O_WRONLY | Base.JL_O_CREAT | Base.JL_O_EXCL, 0o644)
    # LOCK_EX (2), waited for: a reader that asks who writes holds the file for a moment
    if ccall(:flock, Cint, (RawFD, Cint), fd(f), 2) != 0
        close(f)
        rm(path; force = true)
        return nothing
    end
    write(f, gethostname())
    f
end

function release_mark!(w)
    w.mark === nothing || close(w.mark)
    w.mark = nothing
end

"""`as_table(x)`: a manifest table (an `OrderedDict`) from a Dict, a NamedTuple or pairs, its order kept, deeply."""
as_table(x::AbstractDict) = TomlTable(string(k) => as_value(v) for (k, v) in x)
as_table(x::NamedTuple) = TomlTable(string(k) => as_value(v) for (k, v) in pairs(x))
as_value(v::Union{AbstractDict, NamedTuple}) = as_table(v)
as_value(v::Union{AbstractVector, Tuple}) = Any[as_value(x) for x in v]
as_value(v::Symbol) = string(v)
as_value(v::AbstractString) = String(v)
as_value(v) = v

function PbrWriter(target::AbstractString, manifest; kind::Union{Nothing, PbrKind} = nothing)
    m = as_table(manifest)
    (haskey(m, "kind") && haskey(m, "kind_version")) || throw(PbrError("a manifest needs its kind and kind_version"))
    delete!(m, "part")
    target = abspath(target)
    parent, name = splitdir(target)
    folder = joinpath(parent, ".$name.writing")
    ispath(folder) && throw(PbrError("$folder is there: a write that stopped. Open it (it reads as a container) or remove it"))
    mkpath(folder)
    w = PbrWriter(target, folder, m, kind === nothing ? get(PBR_KINDS, m["kind"], nothing) : kind,
                  OrderedDict{String, TomlTable}(), OrderedDict{String, TomlTable}(), OrderedDict{String, IO}(),
                  hold_mark(folder))
    finalizer(release_mark!, w)  # thrown away without close or abort!: nobody writes the run any more
    write_manifest(w)
    w
end

function full_manifest(w::PbrWriter, state, parts)
    m = TomlTable("format" => "paperboat", "kind" => w.manifest["kind"], "version" => get(w.manifest, "version", PBR_VERSION),
                  "kind_version" => w.manifest["kind_version"], "state" => state)
    for (k, v) in w.manifest
        haskey(m, k) || (m[k] = v)
    end
    isempty(parts) || (m["part"] = parts)
    m
end

"""`write_manifest(w)`: the manifest as it is now, `state = "writing"` (written again as parts are added)."""
function write_manifest(w::PbrWriter, state = "writing", parts = nothing)
    parts === nothing && (parts = Any[copy(e) for e in [collect(values(w.listed_as_is)); collect(values(w.parts))]])
    text = dump_manifest(full_manifest(w, state, parts); kind = w.kind)
    ncodeunits(text) > PBR_MANIFEST_LIMIT && throw(PbrError("the manifest is over 16 MiB"))
    write(joinpath(w.folder, PBR_MANIFEST), text)
    nothing
end

function part_file(w::PbrWriter, path::AbstractString)
    problem = path == PBR_MANIFEST ? "the manifest is written by the writer" : path_problem(path)
    problem === nothing || throw(PbrError("$path: $problem"))
    for p in Iterators.flatten((keys(w.parts), keys(w.listed_as_is)))
        p != path && lowercase(p) == lowercase(path) && throw(PbrError("$path and $p differ only by case"))
    end
    full = joinpath(w.folder, split(path, '/')...)
    mkpath(dirname(full))
    full
end

function part_entry!(w::PbrWriter, path, type, role, extra)
    entry = TomlTable("path" => String(path), "type" => String(type))
    role === nothing || (entry["role"] = String(role))
    for (k, v) in pairs(extra)
        entry[string(k)] = as_value(v)
    end
    delete!(w.listed_as_is, path)
    w.parts[path] = entry
end

"""`add_part!(w, path, data; type, role = nothing, extra...)`: a whole part, `data` bytes or text; `extra`, keys the kind adds to its `[[part]]`."""
function add_part!(w::PbrWriter, path::AbstractString, data; type::AbstractString, role = nothing, extra...)
    write(part_file(w, path), data isa AbstractString ? codeunits(data) : data)
    part_entry!(w, String(path), type, role, extra)
    nothing
end

"""`append_part(w, path; type, role = nothing, extra...) -> IO`: a text part written as it goes (a run's table); closed at `close(w)`."""
function append_part(w::PbrWriter, path::AbstractString; type::AbstractString, role = nothing, extra...)
    get!(w.open, String(path)) do
        io = open(part_file(w, path), "w")
        part_entry!(w, String(path), type, role, extra)
        io
    end
end

"""`keep_part!(w, path, data, entry)`: a part kept as it was by a rewrite: its bytes, and its `[[part]]` entry as it was (`nothing`: not listed)."""
function keep_part!(w::PbrWriter, path::AbstractString, data, entry)
    write(part_file(w, path), data)
    entry === nothing || (w.listed_as_is[String(path)] = entry)
    nothing
end

function close_parts!(w::PbrWriter)
    foreach(close, values(w.open))
    empty!(w.open)
end

"""
    close(w::PbrWriter; form = :zip)

Finish: the manifest complete (each part's size and hash), then the zip renamed onto the target, or, with
`form = :folder`, the folder renamed to the target.
"""
function Base.close(w::PbrWriter; form::Symbol = :zip)
    form in (:zip, :folder) || throw(PbrError("form $form: :zip or :folder"))
    close_parts!(w)
    parts = Any[copy(e) for e in values(w.listed_as_is)]
    for (path, entry) in w.parts
        data = read(joinpath(w.folder, split(path, '/')...))
        full = TomlTable("path" => path, "type" => entry["type"], "bytes" => length(data), "sha256" => bytes2hex(SHA.sha256(data)))
        for (k, v) in entry
            haskey(full, k) || (full[k] = v)
        end
        push!(parts, full)
    end
    write_manifest(w, "complete", parts)
    w.mark === nothing || rm(joinpath(w.folder, PBR_MARK); force = true)  # before its lock goes: no reader finds it left
    release_mark!(w)
    parent, name = splitdir(w.target)
    if form == :folder
        if isdir(w.target)  # a folder written again in place: the old one goes once the new one is there
            old = joinpath(parent, ".$name.old")
            mv(w.target, old)
            mv(w.folder, w.target)
            rm(old; recursive = true)
        else
            mv(w.folder, w.target; force = true)
        end
    else
        zipping = joinpath(parent, ".$name.zipping")
        zip_folder(w.folder, zipping, Dict(p["path"] => get(p, "type", "") for p in parts))
        mv(zipping, w.target; force = true)
        rm(w.folder; recursive = true)
    end
    nothing
end

"""`abort!(w)`: stop without a file; the folder is removed."""
function abort!(w::PbrWriter)
    close_parts!(w)
    rm(w.folder; recursive = true, force = true)  # the mark with it
    release_mark!(w)
    nothing
end

"""
    zip_folder(folder, target, types = Dict())

The zip of a folder form: the manifest first and stored, then every part in path order (the paths' UTF-8 bytes),
deflated, stored when its media type (`types`, by path) is binary; every entry dated 1980-01-01 00:00 with the UTF-8
flag (ZipArchives' defaults), Zip64 where a size needs it.
"""
function zip_folder(folder::AbstractString, target::AbstractString, types = Dict{String, String}())
    names = String[]
    walk(dir, rel) = for n in readdir(dir)
        full = joinpath(dir, n)
        r = isempty(rel) ? n : "$rel/$n"
        isdir(full) ? walk(full, r) : push!(names, r)
    end
    walk(folder, "")
    sort!(names; by = p -> (p != PBR_MANIFEST, codeunits(p)))
    ZipArchives.ZipWriter(target) do z
        for name in names
            stored = name == PBR_MANIFEST || (haskey(types, name) && !is_text_type(types[name]))
            ZipArchives.zip_newfile(z, name; compress = !stored)
            open(joinpath(folder, split(name, '/')...)) do f
                while !eof(f)
                    write(z, read(f, 1 << 20))
                end
            end
            ZipArchives.zip_commitfile(z)
        end
    end
    nothing
end

"""
    rewrite_pbr(source, target; edit = nothing, replace = Dict(), add = Dict(), form = :zip)

Write `source` again as `target` (the same path is fine), keeping every part, key and column as it was
(container.md 5.1): `edit(manifest)` changes the manifest (an ordered table) in place; `replace` maps a part's path to
its new bytes (its size and hash then made again); `add` a new part's path to its `(data, type, role)`. Only what changed
differs, and it leaves no edit mark: `rewrite_results` leaves one.
"""
function rewrite_pbr(source::AbstractString, target::AbstractString; edit = nothing, replace = Dict{String, Any}(),
                     add = Dict{String, Any}(), form::Symbol = :zip)
    c = read_pbr(source)
    m = deepcopy(c.manifest)
    listed = OrderedDict{String, TomlTable}()
    for p in get(m, "part", Any[])
        p isa AbstractDict && haskey(p, "path") && (listed[p["path"]] = p)
    end
    delete!(m, "part"); delete!(m, "format"); delete!(m, "state")
    edit === nothing || edit(m)
    w = PbrWriter(target, m; kind = c.kind_spec)
    try
        for path in keys(c.parts)
            (haskey(replace, path) || haskey(add, path)) && continue
            keep_part!(w, path, read_part(c, path), get(listed, path, nothing))
        end
        for (path, data) in replace
            old = get(listed, path, TomlTable())
            extra = [Symbol(k) => v for (k, v) in old if !(k in ("path", "type", "role", "bytes", "sha256"))]
            add_part!(w, path, data; type = get(old, "type", media_type(path)), role = get(old, "role", nothing), extra...)
        end
        for (path, part) in add
            add_part!(w, path, part.data; type = part.type, role = part.role)
        end
    catch
        abort!(w)
        rethrow()
    end
    close(w; form)
end
