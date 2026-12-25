# What a writer leaves out of a container (paperboat's docs/pbr/container.md 5.6): what looks like a key, a token or a
# password. The rules of paperboat's C++ library (src/pbr/secrets.cpp), step for step, over bytes, so every library
# leaves the same ones. Each rule goes over a text once, however much of it there is to take out.

const REMOVED = "[removed]"
const Bytes = Vector{UInt8}
const REMOVED_BYTES = Bytes(REMOVED)

# A token by the prefix its maker gives it, at least so many characters after it, and which ones: `:plain` letters and
# digits only, so that a long name (hf_..._..., npm_config_...) is not one
const TOKEN_PREFIXES = [(Bytes(p), least, chars) for (p, least, chars) in [
    ("ghp_", 20, :plain), ("gho_", 20, :plain), ("ghu_", 20, :plain), ("ghs_", 20, :plain), ("ghr_", 20, :plain),
    ("github_pat_", 22, :token), ("glpat-", 20, :token), ("sk-", 20, :token),
    ("sk_live_", 16, :plain), ("rk_live_", 16, :plain),
    ("xoxb-", 10, :token), ("xoxp-", 10, :token), ("xoxa-", 10, :token), ("xoxr-", 10, :token), ("xoxs-", 10, :token),
    ("AKIA", 16, :token), ("ASIA", 16, :token), ("AIza", 35, :token), ("hf_", 30, :plain), ("npm_", 36, :plain),
    ("pypi-AgE", 40, :token),
    ("eyJ", 30, :jwt),  # a JSON web token: three parts with a dot between
]]

# The names whose value is a secret. A password of any length; the others from 8 characters, as "token=3" is a count.
const SECRET_NAMES = [("password", 1), ("passwd", 1), ("secret", 8), ("token", 8), ("api_key", 8), ("apikey", 8)]

# A value removed for its name is followed when it has this many bytes, a letter and a digit among them
const FOLLOWED = 8
# The keys of a JSON text whose strings name things, and the keys of a manifest whose strings a followed value is taken
# out of: the rest of a manifest names things
const NAMES_THINGS = ("app", "created", "format", "from", "hash", "id", "ids", "kind", "name", "part", "path", "sha256",
                      "table", "to", "type", "unit", "version", "wall")
const MANIFEST_TEXTS = ("description", "note", "summary", "title", "value")

# A JSON text nested deeper is gone through as any other text, and so is one in a string of one in a string … so many times
const JSON_DEPTH, JSON_IN_JSON = 200, 8

# A program's text, by its path; and how a value begins there that stands for another: "password={pw}", "$PW", "%s"
const PROGRAMS = (".c", ".cc", ".cpp", ".h", ".hpp", ".jl", ".js", ".lua", ".m", ".mjs", ".mo", ".py", ".r", ".rs", ".ts")
const STANDS_FOR_ANOTHER = UInt8.(('{', '$', '%'))

is_digit(b::UInt8) = UInt8('0') <= b <= UInt8('9')
is_capital(b::UInt8) = UInt8('A') <= b <= UInt8('Z')
is_alnum(b::UInt8) = is_digit(b) || is_capital(b) || UInt8('a') <= b <= UInt8('z')
one_of(chars) = in(Set(Bytes(chars)))
const TOKEN_CHARS = (plain = is_alnum, token = b -> is_alnum(b) || b in (0x5f, 0x2d), jwt = b -> is_alnum(b) || b in (0x5f, 0x2d, 0x2e))  # _ - .
const BEARER_CHARS = in(Set(Bytes("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.=+/~-")))
const KEY_CHARS = b -> is_alnum(b) || b in Bytes("+/=")
const VALUE_END, HOST_END = one_of(" \t\r\n&;,)]}<>\"'"), one_of("/ \t\r\n\"'")
const BLANKS, QUOTES = UInt8.((' ', '\t', '\r', '\n')), UInt8.(('"', '\'', '`'))

# Where `what` begins in `text` from `at` on, or nothing
find(what::Bytes, text::Bytes, at) = at > length(text) ? nothing : (r = findnext(what, text, at); r === nothing ? nothing : first(r))
find(what::AbstractString, text::Bytes, at) = find(Bytes(what), text, at)
lower(b::UInt8) = is_capital(b) ? b + 0x20 : b
is_at(what::Bytes, text::Bytes, at) = at + length(what) - 1 <= length(text) && all(i -> text[at + i - 1] == what[i], eachindex(what))
# The first byte from `at` on that isn't one of `chars`, the end when all are
past(chars, text::Bytes, at) = something(findnext(!chars, text, at), length(text) + 1)

# A text with some of it replaced, the pieces given in their order
mutable struct Cuts
    text::Bytes
    out::Bytes
    done::Int
    n::Int
end
Cuts(text::Bytes) = Cuts(text, UInt8[], 1, 0)
function cut!(c::Cuts, from, to, with = REMOVED_BYTES)
    append!(append!(c.out, view(c.text, c.done:from-1)), with)
    c.done = to
    c.n += 1
end
text_of(c::Cuts) = c.n == 0 ? c.text : append!(c.out, view(c.text, c.done:length(c.text)))

"""Whether a setting of this name is a secret, all of it."""
names_secret(name::AbstractString) = any(((secret, _),) -> endswith(lowercase(name), secret), SECRET_NAMES)

# The name a parameter's row goes by: its own, or a part of its path that says it is a secret
function secret_by(name::AbstractString, path)
    (path === nothing || names_secret(name)) && return name
    parts = split(path, '.')
    i = findfirst(names_secret, parts)
    i === nothing ? name : parts[i]
end

# The values a writer removed for their names, which it takes out of what comes after them (container.md 5.6)
mutable struct Followed
    by_start::Dict{Bytes, Set{Bytes}}  # by their first bytes
    count::Int
end
Followed() = Followed(Dict{Bytes, Set{Bytes}}(), 0)

function note!(followed::Followed, value::AbstractString)
    data = Bytes(codeunits(value))
    length(data) >= FOLLOWED && any(b -> is_capital(b) || UInt8('a') <= b <= UInt8('z'), data) && any(is_digit, data) || return
    values = get!(Set{Bytes}, followed.by_start, data[1:FOLLOWED])
    data in values || (push!(values, data); followed.count += 1)
    nothing
end

# `text` with [removed] for each followed value, the longest where more than one begins, and how many there were
function take_followed(followed::Followed, text::Bytes)
    starts = keys(followed.by_start)
    length(starts) <= 16 && !any(start -> find(start, text, 1) !== nothing, starts) && return text, 0
    cuts, at = Cuts(text), 1
    while at + FOLLOWED - 1 <= length(text)
        values = get(followed.by_start, view(text, at:at+FOLLOWED-1), nothing)
        len = values === nothing ? 0 : maximum(v -> is_at(v, text, at) ? length(v) : 0, values)
        len == 0 || cut!(cuts, at, at + len)
        at += max(len, 1)
    end
    text_of(cuts), cuts.n
end

# A line of a private key's body, or of its headers
function is_key_line(line::Bytes)
    blank = one_of(" \t\r")
    a, z = findfirst(!blank, line), findlast(!blank, line)
    body = a === nothing ? UInt8[] : line[a:z]
    (is_at(Bytes("Proc-Type:"), body, 1) || is_at(Bytes("DEK-Info:"), body, 1)) && return true
    !isempty(body) && all(KEY_CHARS, body) && (length(body) >= 16 || body[end] == UInt8('='))
end

# The byte after the -----END …----- line at or after `at`; nothing when there is none
function end_of_key(text::Bytes, at)
    last = find("-----END ", text, at)
    last === nothing && return nothing
    dashes = find("-----", text, last + 9)
    dashes === nothing ? length(text) + 1 : dashes + 5
end

# Private key blocks. `open` says one has begun and not ended, over the lines of a log
function without_keys(text::Bytes, open::Bool)
    cuts, n, at = Cuts(text), 0, 1
    if open
        past_it = end_of_key(text, 1)
        past_it === nothing && return (is_key_line(text) ? copy(REMOVED_BYTES) : text), 0, true
        cut!(cuts, 1, past_it)  # the end of one that began before: it was counted there
        open, at = false, past_it
    end
    while (begins = find("-----BEGIN ", text, at)) !== nothing
        dashes = find("-----", text, begins + 11)
        if dashes === nothing || find("PRIVATE KEY", text[begins:dashes-1], 1) === nothing
            at = begins + 11
            continue
        end
        past_it = end_of_key(text, dashes + 5)
        open = past_it === nothing
        at = something(past_it, length(text) + 1)
        cut!(cuts, begins, at)
        n += 1
    end
    text_of(cuts), n, open
end

# The password of a URL (scheme://user:password@host)
function without_url_passwords(text::Bytes; program::Bool = false)
    cuts, at = Cuts(text), find("://", text, 1)
    while at !== nothing
        stop = something(findnext(HOST_END, text, at + 3), length(text) + 1)
        user = view(text, at+3:stop-1)
        host, colon = findlast(==(UInt8('@')), user), findfirst(==(UInt8(':')), user)
        if host !== nothing && colon !== nothing && colon + 1 < host && !is_at(REMOVED_BYTES, text, at + 3 + colon) &&
           !(program && user[colon+1] in STANDS_FOR_ANOTHER)
            cut!(cuts, at + 3 + colon, at + 2 + host)
        end
        at = find("://", text, at + 3)
    end
    text_of(cuts), cuts.n
end

function without_bearers(text::Bytes)
    cuts, low, word = Cuts(text), lower.(text), Bytes("bearer ")
    at = find(word, low, 1)
    while at !== nothing
        value = at + length(word)
        stop = past(BEARER_CHARS, text, value)
        stop - value >= 16 && cut!(cuts, value, stop)
        at = find(word, low, stop - value >= 16 ? stop : value)
    end
    text_of(cuts), cuts.n
end

function without_tokens(text::Bytes)
    n = 0
    for (prefix, least, chars) in TOKEN_PREFIXES
        cuts, name, at = Cuts(text), String(copy(prefix)), find(prefix, text, 1)
        while at !== nothing
            next = at + 1
            if !(at > 1 && is_alnum(text[at-1]))
                stop = past(TOKEN_CHARS[chars], text, at + length(prefix))
                rest = view(text, at+length(prefix):stop-1)
                # AWS's ids are capitals and digits; "sk-" also begins words and CSS classes: a key has both of these
                if length(rest) >= least && (name != "eyJ" || count(==(UInt8('.')), rest) == 2) &&
                   (!(name in ("AKIA", "ASIA")) || all(b -> is_digit(b) || is_capital(b), rest)) &&
                   (name != "sk-" || any(is_digit, rest) && any(is_capital, rest))
                    cut!(cuts, at, stop)
                    next = stop
                end
            end
            at = find(prefix, text, next)
        end
        text = text_of(cuts)
        n += cuts.n
    end
    text, n
end

# name=value, quoted or not (PGPASSWORD=…, client_secret="…"): the value of the name that ends before `at`, as where it
# is and the quote before it (0 for none), or nothing
function value_after(text::Bytes, at, least)
    spaces = ==(UInt8(' '))
    sign = past(spaces, text, at)
    sign <= length(text) && text[sign] == UInt8('=') && !(sign < length(text) && text[sign+1] == UInt8('=')) || return nothing
    value = past(spaces, text, sign + 1)
    quoted = value <= length(text) && text[value] in QUOTES[1:2] ? text[value] : 0x00
    quoted == 0x00 || (value += 1)
    stop = something(findnext(quoted == 0x00 ? VALUE_END : ==(quoted), text, value), length(text) + 1)
    stop - value >= least && !is_at(REMOVED_BYTES, text, value) ? (value, stop, quoted) : nothing
end

function without_assigned(text::Bytes)
    n = 0
    for (name, least) in SECRET_NAMES
        cuts, low = Cuts(text), lower.(text)
        at = find(name, low, 1)
        while at !== nothing
            at += ncodeunits(name)
            value = value_after(text, at, least)
            value === nothing || (cut!(cuts, value[1], value[2]); at = value[2])
            at = find(name, low, at)
        end
        text = text_of(cuts)
        n += cuts.n
    end
    text, n
end

# ---- a JSON text ----

struct NotJson <: Exception end
struct JsonText  # a string of it, and where it stands
    at::UnitRange{Int}
    text::String
end
struct JsonTable
    keys::Vector{JsonText}
    values::Vector{Any}
end
# A JSON text's tables and lists with its strings, `nothing` for any other value; NotJson for another text
mutable struct JsonReader
    text::Bytes
    at::Int
end
byte(r::JsonReader) = r.at <= length(r.text) ? r.text[r.at] : throw(NotJson())
blanks!(r::JsonReader) = (r.at = past(in(BLANKS), r.text, r.at); r)
takes!(r::JsonReader, c::Char) = r.at <= length(r.text) && r.text[r.at] == UInt8(c) && (r.at += 1; blanks!(r); true)
expect!(r::JsonReader, c::Char) = takes!(r, c) || throw(NotJson())

function read_value!(r::JsonReader, deep::Int = 0)
    c = byte(r)
    if c == UInt8('{')
        deep == JSON_DEPTH && throw(NotJson())
        table = JsonTable(JsonText[], Any[])
        expect!(r, '{')
        takes!(r, '}') && return table
        while true
            push!(table.keys, read_string!(r))
            expect!(r, ':')
            push!(table.values, read_value!(r, deep + 1))
            takes!(r, ',') || break
        end
        expect!(r, '}')
        return table
    elseif c == UInt8('[')
        deep == JSON_DEPTH && throw(NotJson())
        list = Any[]
        expect!(r, '[')
        takes!(r, ']') && return list
        while true
            value = read_value!(r, deep + 1)
            value === nothing || push!(list, value)
            takes!(r, ',') || break
        end
        expect!(r, ']')
        return list
    end
    c == UInt8('"') && return read_string!(r)
    stop = past(b -> is_alnum(b) || b in (0x2b, 0x2d, 0x2e), r.text, r.at)
    word = String(r.text[r.at:stop-1])
    word in ("true", "false", "null") || occursin(r"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$", word) &&
        isfinite(parse(Float64, word)) || throw(NotJson())
    r.at = stop
    blanks!(r)
    nothing
end

const JSON_ESCAPES = Dict('"' => '"', '\\' => '\\', '/' => '/', 'b' => '\b', 'f' => '\f', 'n' => '\n', 'r' => '\r', 't' => '\t')

function read_string!(r::JsonReader)
    byte(r) == UInt8('"') || throw(NotJson())
    from, out = r.at, IOBuffer()
    r.at += 1
    unit() = (r.at + 3 <= length(r.text) && all(is_hex, view(r.text, r.at:r.at+3)) || throw(NotJson());
              r.at += 4; parse(UInt32, String(r.text[r.at-4:r.at-1]); base = 16))
    while (c = byte(r)) != UInt8('"')
        c < 0x20 && throw(NotJson())
        r.at += 1
        if c != UInt8('\\')
            write(out, c)
            continue
        end
        e = Char(byte(r))
        r.at += 1
        if e == 'u'
            u = unit()
            if 0xd800 <= u < 0xdc00
                is_at(Bytes("\\u"), r.text, r.at) || throw(NotJson())
                r.at += 2
                low = unit()
                0xdc00 <= low < 0xe000 || throw(NotJson())
                u = 0x10000 + ((u - 0xd800) << 10) + (low - 0xdc00)
            elseif 0xdc00 <= u < 0xe000
                throw(NotJson())
            end
            print(out, Char(u))
        else
            haskey(JSON_ESCAPES, e) || throw(NotJson())
            print(out, JSON_ESCAPES[e])
        end
    end
    r.at += 1
    text = JsonText(from:r.at-1, String(take!(out)))
    blanks!(r)
    text
end
is_hex(b::UInt8) = is_digit(b) || UInt8('a') <= lower(b) <= UInt8('f')

function json_literal(text::AbstractString)
    io = IOBuffer()
    print(io, '"')
    for c in text
        escape = findfirst(==(c), JSON_ESCAPES)
        c == '/' || escape === nothing ? c < ' ' ? print(io, "\\u", string(UInt32(c); base = 16, pad = 4)) : print(io, c) :
        print(io, '\\', escape)
    end
    print(io, '"')
    take!(io)
end

# `f(string, name, follow)` of each string in its order. Its name is its key's, or for a `value` what the `name`, `key` or
# `id` beside it says, else its table's own; a key is a text with no name. `follow`: whether a followed value is taken
# out of it, which it isn't of a key, nor of what names a thing
each_string(f, text::JsonText, name, follow) = f(text, name, follow)
each_string(f, list::Vector, name, follow) = foreach(v -> each_string(f, v, name, follow), list)
each_string(f, ::Nothing, name, follow) = nothing
function each_string(f, table::JsonTable, name, follow)
    own = name
    for said in ("id", "key", "name")
        i = findfirst(i -> table.keys[i].text == said && table.values[i] isa JsonText, eachindex(table.keys))
        i === nothing || (own = table.values[i].text)
    end
    for (key, value) in zip(table.keys, table.values)
        f(key, "", false)
        each_string(f, value, key.text == "value" ? own : key.text, !(key.text in NAMES_THINGS))
    end
end

# A JSON table or list, each string of it as a setting, and how many secrets there were; nothing for any other text. The
# rest stays as it is spelt
function without_json(text::Bytes, depth, followed)
    at = past(in(BLANKS), text, 1)
    (at > length(text) || !(text[at] in UInt8.(('{', '['))) || depth == JSON_IN_JSON || !isvalid(String, text)) && return nothing
    r = JsonReader(text, at)
    value = try
        read_value!(r)
    catch e
        e isa NotJson || rethrow()
        return nothing
    end
    r.at > length(text) || return nothing
    cuts, n = Cuts(text), 0
    each_string(value, "", true) do string, name, follow
        said, k = without_value(string.text, name, depth + 1, followed, follow)
        k == 0 || cut!(cuts, first(string.at), last(string.at) + 1, json_literal(said))
        n += k
    end
    text_of(cuts), n
end

function without_any(text::Bytes, open::Bool, depth, followed = nothing, follow::Bool = true)
    json = open ? nothing : without_json(text, depth, followed)
    json === nothing || return json..., false
    text, n, open = without_keys(text, open)
    for step in (without_url_passwords, without_bearers, without_tokens, without_assigned)
        text, k = step(text)
        n += k
    end
    if followed !== nothing && follow  # last: what a pattern finds is longer
        text, k = take_followed(followed, text)
        n += k
    end
    text, n, open
end

function without_value(value::AbstractString, name::AbstractString, depth, followed = nothing, follow::Bool = true)
    if names_secret(name)
        (isempty(value) || value == REMOVED) && return String(value), 0
        followed === nothing || note!(followed, value)
        return REMOVED, 1
    end
    text, n, _ = without_any(Bytes(String(value)), false, depth, followed, follow)
    String(text), n
end

"""
`remove_secrets(text, open = false; followed) -> (text, n, open)`: `text` with `[removed]` for each secret, how many there
were, and whether a private key block goes on in the next line (`open`: one does from the line before).
"""
function remove_secrets(text::AbstractString, open::Bool = false; followed = nothing)
    bytes, n, open = without_any(Bytes(String(text)), open, 0, followed)
    String(bytes), n, open
end

"""
`remove_secret_value(value, name = ""; followed, follow = true) -> (value, n)`: a setting's value, all of it removed when
its name says that it is a secret; of a manifest's table or list a copy, with every text in it a setting. `followed`: a
writer's followed values; `follow`: whether they are taken out of this text (a manifest's keys say which of its texts).
"""
remove_secret_value(value::AbstractString, name::AbstractString = ""; followed = nothing, follow::Bool = true) =
    without_value(value, name, 0, followed, follow)
remove_secret_value(value, ::AbstractString = ""; followed = nothing, follow::Bool = true) = (value, 0)
function remove_secret_value(values::AbstractVector, name::AbstractString = ""; followed = nothing, follow::Bool = true)
    n = Ref(0)
    counted((value, k)) = (n[] += k; value)
    Any[counted(remove_secret_value(v, name; followed, follow)) for v in values], n[]
end
function remove_secret_value(table::AbstractDict, name::AbstractString = ""; followed = nothing, follow::Bool = true)
    own, n, out = name, 0, TomlTable()
    for said in ("id", "key", "name")
        get(table, said, nothing) isa AbstractString && (own = table[said])
    end
    for (key, value) in table
        out[key], k = remove_secret_value(value, key == "value" ? own : key; followed, follow = key in MANIFEST_TEXTS)
        n += k
    end
    out, n
end

# ---- a source ----

# A value written out: in quotes, a number, or in a text that is in quotes. password = readline() and password=pw are none
function assigns_secret(text::Bytes)
    low = lower.(text)
    for (name, least) in SECRET_NAMES
        at, seen, around = find(name, low, 1), 1, 0x00  # around: the quote that is open at `seen` on its line, 0 for none
        while at !== nothing
            while seen < at
                c = text[seen]
                if c == UInt8('\n')
                    around = 0x00
                elseif around != 0x00 && c == UInt8('\\')
                    seen += 1
                elseif around != 0x00
                    c == around && (around = 0x00)
                elseif c in QUOTES
                    around = c
                end
                seen += 1
            end
            at += ncodeunits(name)
            value = value_after(text, at, least)
            if value !== nothing && !(text[value[1]] in STANDS_FOR_ANOTHER) && !(around != 0x00 && value[3] == around) &&  # "password=" * pw
               (value[3] != 0x00 || around != 0x00 || is_digit(text[value[1]]))
                return true
            end
            at = find(name, low, at)
        end
    end
    false
end

"""
`holds_secret(bytes, path, followed = nothing)`: whether the bytes of a source hold a secret; in a program, one that is
written out; or a followed value.
"""
function holds_secret(data, path::AbstractString, followed = nothing)
    text = Bytes(data)
    found = if any(ending -> endswith(lowercase(path), ending), PROGRAMS)
        without_keys(text, false)[2] > 0 || without_url_passwords(text; program = true)[2] > 0 ||
            without_bearers(text)[2] > 0 || without_tokens(text)[2] > 0 || assigns_secret(text)
    else
        without_any(text, false, 0, followed)[2] > 0  # what a JSON text names is followed from here on
    end
    found || followed !== nothing && take_followed(followed, text)[2] > 0  # anywhere in it, a name's place too
end
