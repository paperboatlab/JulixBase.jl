# A flow file's variables, written from Julia (the hub note's H1: a gain computed in a note, read by the flow's
# controller in Simplicial). The format is Simplicial's docs/flow_files.rst; a variable is {name, type, value}.

# JSON objects read in their order, so a rewritten file keeps its keys where they were
ordered(x::JSON3.Object) = OrderedDict{String, Any}(String(k) => ordered(v) for (k, v) in pairs(x))
ordered(x::JSON3.Array) = Any[ordered(v) for v in x]
ordered(x) = x

# A value as a variable holds it: its type and value (a matrix is text, its rows split by ';')
variable_value(v::Bool) = ("boolean", v)
variable_value(v::Real) = (isfinite(v) || throw(ArgumentError("a variable's number must be finite")); ("number", v isa Integer ? v : Float64(v)))
variable_value(v::AbstractString) = ("text", String(v))
variable_value(v::AbstractVector{<:Real}) = variable_value(reshape(v, 1, :))
function variable_value(v::AbstractMatrix{<:Real})
    all(isfinite, v) || throw(ArgumentError("a matrix variable's numbers must be finite"))
    ("matrix", "[" * join([join([repr(Float64(x)) for x in row], " ") for row in eachrow(v)], "; ") * "]")
end
variable_value(v) = throw(ArgumentError("a variable is a number, a Bool, text, a vector or a matrix of numbers"))

# JSON in the shape Simplicial writes: two spaces a level
function write_json(io::IO, x, indent = 0)
    pad = " "^(indent + 2)
    if x isa AbstractDict
        isempty(x) && return print(io, "{}")
        print(io, "{\n")
        for (i, (k, v)) in enumerate(x)
            print(io, pad, JSON3.write(k), ": ")
            write_json(io, v, indent + 2)
            print(io, i < length(x) ? ",\n" : "\n")
        end
        print(io, " "^indent, "}")
    elseif x isa AbstractVector
        isempty(x) && return print(io, "[]")
        print(io, "[\n")
        for (i, v) in enumerate(x)
            print(io, pad)
            write_json(io, v, indent + 2)
            print(io, i < length(x) ? ",\n" : "\n")
        end
        print(io, " "^indent, "]")
    else
        print(io, JSON3.write(x))
    end
end

# What a flow says of a station's variable to give it a value: its formula, when it has one, taken away (a bare value
# would leave both, and the run is refused), as Simplicial's page writes it. `was`: the override there now
function station_override(was, value)
    out = was isa AbstractDict ? was : OrderedDict{String, Any}()
    out["value"] = value
    out["expr"] = nothing
    out
end

"""
    set_variable!(psf, name, value; station = false) -> psf

Writes `name = value` into the flow file `psf`: a number, a Bool, text, or a vector (one row) or matrix of numbers (a
`matrix` variable, written as Simplicial reads it: `[1.5 2; 3 4]`). Where it goes:
- the flow's own variable of that name, its value replaced (a formula becomes this value);
- else, in a format 1 file, the station's variable the flow already overrides;
- else a new variable of the flow's own, or with `station = true` an override of the station's variable of that
  name (Simplicial leaves out, with a warning, an override the station hasn't).

The file is rewritten whole (a temp file renamed over it), its keys in their order, two spaces a level.

```julia
K = place(A, B, poles)                       # in a note's Julia cell
set_variable!("flows/motor-control.psf", "K", K)
```
"""
function set_variable!(psf::AbstractString, name::AbstractString, value; station::Bool = false)
    occursin(r"^[A-Za-z_][A-Za-z0-9_]*$", name) || throw(ArgumentError("\"$name\" can't be a variable's name"))
    type, v = variable_value(value)
    file = ordered(JSON3.read(read(psf, String)))
    file isa AbstractDict || throw(ArgumentError("$psf is not a flow file"))
    vars = get!(file, "variables", Any[])
    vars === nothing && (vars = file["variables"] = Any[])
    i = findfirst(x -> x isa AbstractDict && get(x, "name", nothing) == name, vars)
    overrides = get(file, "overrides", nothing)
    ov = overrides isa AbstractDict ? get(overrides, "variables", nothing) : nothing
    if i !== nothing
        var = vars[i]
        delete!(var, "expr")
        var["type"] = get(var, "type", type) == "enum" && type == "text" ? "enum" : type
        var["value"] = v
    elseif ov isa AbstractDict && haskey(ov, name)
        ov[name] = station_override(get(ov, name, nothing), v)
    elseif station
        get(file, "paperboat", 0) == 1 || throw(ArgumentError("$psf is format 0: a station's variable is overridden in format 1"))
        overrides isa AbstractDict || (overrides = file["overrides"] = OrderedDict{String, Any}())
        ov isa AbstractDict || (ov = overrides["variables"] = OrderedDict{String, Any}())
        ov[name] = station_override(nothing, v)
    else
        push!(vars, OrderedDict{String, Any}("name" => String(name), "type" => type, "value" => v))
    end
    tmp = psf * ".tmp-" * string(rand(UInt32))
    try
        open(tmp, "w") do io
            write_json(io, file)
            print(io, "\n")
        end
        mv(tmp, psf; force = true)
    catch
        rm(tmp; force = true)
        rethrow()
    end
    psf
end
