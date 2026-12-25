# What a writer leaves out of a container (paperboat's docs/pbr/container.md 5.6): what looks like a key, a token or a
# password. The rules of paperboat's C++ library (src/pbr/secrets.cpp), step for step, over bytes, so every library
# leaves the same ones.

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

is_digit(b::UInt8) = UInt8('0') <= b <= UInt8('9')
is_capital(b::UInt8) = UInt8('A') <= b <= UInt8('Z')
is_alnum(b::UInt8) = is_digit(b) || is_capital(b) || UInt8('a') <= b <= UInt8('z')
one_of(chars) = in(Set(Bytes(chars)))
const TOKEN_CHARS = (plain = is_alnum, token = b -> is_alnum(b) || b in Bytes("_-"), jwt = b -> is_alnum(b) || b in Bytes("_.-"))
const BEARER_CHARS = b -> is_alnum(b) || b in Bytes("_.=+/~-")
const KEY_CHARS = b -> is_alnum(b) || b in Bytes("+/=")
const VALUE_END, HOST_END = one_of(" \t\r\n&;,)]}<>\"'"), one_of("/ \t\r\n\"'")

# Where `what` begins in `text` from `at` on, or nothing
find(what::Bytes, text::Bytes, at) = at > length(text) ? nothing : (r = findnext(what, text, at); r === nothing ? nothing : first(r))
find(what::AbstractString, text::Bytes, at) = find(Bytes(what), text, at)
lower(b::UInt8) = is_capital(b) ? b + 0x20 : b
is_at(what::Bytes, text::Bytes, at) = at + length(what) - 1 <= length(text) && all(i -> text[at + i - 1] == what[i], eachindex(what))
# The first byte from `at` on that isn't one of `chars`, the end when all are
past(chars, text::Bytes, at) = something(findnext(!chars, text, at), length(text) + 1)
from(text::Bytes, at) = text[at:end]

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
    n, at = 0, 1
    if open
        past_it = end_of_key(text, 1)
        past_it === nothing && return (is_key_line(text) ? copy(REMOVED_BYTES) : text), 0, true
        text, at = [REMOVED_BYTES; from(text, past_it)], length(REMOVED_BYTES) + 1
        open = false
    end
    while (begins = find("-----BEGIN ", text, at)) !== nothing
        at = begins
        dashes = find("-----", text, at + 11)
        if dashes === nothing || find("PRIVATE KEY", text[at:dashes-1], 1) === nothing
            at += 11
            continue
        end
        past_it = end_of_key(text, dashes + 5)
        open = past_it === nothing
        text = [text[1:at-1]; REMOVED_BYTES; open ? UInt8[] : from(text, past_it)]
        at += length(REMOVED_BYTES)
        n += 1
    end
    text, n, open
end

# The password of a URL (scheme://user:password@host)
function without_url_passwords(text::Bytes)
    n, at = 0, find("://", text, 1)
    while at !== nothing
        stop = something(findnext(HOST_END, text, at + 3), length(text) + 1)
        host = findprev(==(UInt8('@')), text, stop - 1)
        colon = findnext(==(UInt8(':')), text, at + 3)
        if host !== nothing && host >= at + 3 && colon !== nothing && colon < host && colon + 1 != host &&
           !is_at(REMOVED_BYTES, text, colon + 1)
            text = [text[1:colon]; REMOVED_BYTES; from(text, host)]
            n += 1
        end
        at = find("://", text, at + 3)
    end
    text, n
end

function without_bearers(text::Bytes)
    n, at, word = 0, 1, Bytes("bearer ")
    while (begins = find(word, lower.(text), at)) !== nothing
        value = begins + length(word)
        stop = past(BEARER_CHARS, text, value)
        if stop - value >= 16
            text = [text[1:value-1]; REMOVED_BYTES; from(text, stop)]
            at = value + length(REMOVED_BYTES)
            n += 1
        else
            at = begins + 1
        end
    end
    text, n
end

function without_tokens(text::Bytes)
    n = 0
    for (prefix, least, chars) in TOKEN_PREFIXES
        name, at = String(copy(prefix)), find(prefix, text, 1)
        while at !== nothing
            stop = past(TOKEN_CHARS[chars], text, at + length(prefix))
            rest = text[at+length(prefix):stop-1]
            # AWS's ids are capitals and digits; "sk-" also begins words and CSS classes: a key has both of these
            if length(rest) >= least && !(at > 1 && is_alnum(text[at-1])) && (name != "eyJ" || count(==(UInt8('.')), rest) == 2) &&
               (!(name in ("AKIA", "ASIA")) || all(b -> is_digit(b) || is_capital(b), rest)) &&
               (name != "sk-" || any(is_digit, rest) && any(is_capital, rest))
                text = [text[1:at-1]; REMOVED_BYTES; from(text, stop)]
                n += 1
            end
            at = find(prefix, text, at + 1)
        end
    end
    text, n
end

# name=value, quoted or not (PGPASSWORD=…, client_secret="…")
function without_assigned(text::Bytes)
    n, spaces = 0, ==(UInt8(' '))
    for (name, least) in SECRET_NAMES
        at = find(name, lower.(text), 1)
        while at !== nothing
            sign = past(spaces, text, at + ncodeunits(name))
            if sign <= length(text) && text[sign] == UInt8('=') && !(sign < length(text) && text[sign+1] == UInt8('='))
                value = past(spaces, text, sign + 1)
                quoted = value <= length(text) && text[value] in Bytes("\"'")
                ends = quoted ? ==(text[value]) : VALUE_END
                quoted && (value += 1)
                stop = something(findnext(ends, text, value), length(text) + 1)
                if stop - value >= least && !is_at(REMOVED_BYTES, text, value)
                    text = [text[1:value-1]; REMOVED_BYTES; from(text, stop)]
                    n += 1
                end
            end
            at = find(name, lower.(text), at + 1)
        end
    end
    text, n
end

"""
`remove_secrets(text, open = false) -> (text, n, open)`: `text` with `[removed]` for each secret, how many there were, and
whether a private key block goes on in the next line (`open`: one does from the line before).
"""
function remove_secrets(text::AbstractString, open::Bool = false)
    bytes, n, open = without_keys(Bytes(String(text)), open)
    for step in (without_url_passwords, without_bearers, without_tokens, without_assigned)
        bytes, k = step(bytes)
        n += k
    end
    String(bytes), n, open
end

"""`remove_secret_value(value, name) -> (value, n)`: a setting's value, all of it removed when its name says that it is a secret."""
function remove_secret_value(value::AbstractString, name::AbstractString)
    if any(((secret, _),) -> endswith(lowercase(name), secret), SECRET_NAMES)
        return isempty(value) || value == REMOVED ? (String(value), 0) : (REMOVED, 1)
    end
    remove_secrets(value)[1:2]
end

"""`holds_key(bytes)`: whether the bytes of a source hold a private key or a token."""
function holds_key(data)
    text, n, _ = without_keys(Bytes(data), false)
    n > 0 || without_tokens(text)[2] > 0
end
