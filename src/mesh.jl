# A mesh as a solid, and in another frame. The meshes are GeometryBasics', which is what FileIO's `load` gives for an
# STL, OBJ or PLY file; ext/JulixBaseGeometryBasicsExt.jl takes them apart and puts them together.

"""
    mass_properties(mesh; density) -> (; mass, center, inertia, axes)

The body that fills a closed mesh, of one `density`: its mass, its centre of mass, its inertia matrix about that centre
in the mesh's axes, and its principal axes, the columns of a rotation, the axis of the least moment first.

All numbers are in the units of the mesh: with metres and kg/m³ the mass is in kg and the inertia in kg·m². A cavity
counts as empty when its triangles face into it. A mesh that is open has no inside, and is an error that says in how
many places it is open. Parts that go through each other count twice where they do.

```julia
using FileIO
arm = reframe(load("arm.stl"); scale = 0.001)   # a file in millimetres
p = mass_properties(arm; density = 2700)        # aluminium
p.mass, p.center, p.inertia
```
"""
function mass_properties(mesh; density::Real)
    (isfinite(density) && density > 0) || throw(ArgumentError("density must be a number above 0, got $density"))
    points, triangles = Base.invokelatest(mesh_triangles, mesh)::Tuple{Vector{NTuple{3, Float64}}, Vector{NTuple{3, Int}}}
    isempty(triangles) && throw(ArgumentError("this mesh has no triangles"))
    all(p -> all(isfinite, p), points) || throw(ArgumentError("this mesh has a corner whose place is not a number"))
    used = [points[k] for t in triangles for k in t]
    lo, hi = reduce((a, b) -> min.(a, b), used), reduce((a, b) -> max.(a, b), used)
    extent = maximum(hi .- lo)
    check_closed(points, triangles, extent)

    # The sum over the tetrahedra from one point inside the bounds to each triangle: volume, ∫x and ∫x·xᵀ, each with
    # the sign of the side the triangle shows to that point.
    from = (lo .+ hi) ./ 2
    volume, first_moment, second_moment = 0.0, zeros(3), zeros(3, 3)
    for t in triangles
        a, b, c = (points[k] .- from for k in t)
        v = (a[1] * (b[2] * c[3] - b[3] * c[2]) + a[2] * (b[3] * c[1] - b[1] * c[3]) + a[3] * (b[1] * c[2] - b[2] * c[1])) / 6
        s = a .+ b .+ c
        volume += v
        for i in 1:3
            first_moment[i] += v * s[i] / 4
            for j in 1:3
                second_moment[i, j] += v * (s[i] * s[j] + a[i] * a[j] + b[i] * b[j] + c[i] * c[j]) / 20
            end
        end
    end
    abs(volume) > 1e-12 * extent^3 || throw(ArgumentError("this mesh has no volume: it is flat"))
    # All triangles facing in is a file with the other convention, not a body of negative mass: the ratios are the same.
    offset = first_moment / volume
    about_center = second_moment / volume - offset * offset'
    mass = density * abs(volume)
    inertia = mass * (tr(about_center) * I - about_center)
    inertia = (inertia + inertia') / 2
    return (; mass, center = collect(from) + offset, inertia, axes = principal_axes(inertia))
end

"""The eigenvectors of an inertia matrix as a rotation, the least moment first."""
function principal_axes(inertia::Matrix{Float64})
    # Products smaller than a file's own rounding (Float32) are none, so that a box along the axes has just those axes.
    small = 1e-7 * tr(inertia)
    axes = eigvecs(Symmetric([i == j || abs(inertia[i, j]) > small ? inertia[i, j] : 0.0 for i in 1:3, j in 1:3]))
    for k in 1:2
        axes[argmax(abs.(axes[:, k])), k] < 0 && (axes[:, k] .*= -1)
    end
    axes[:, 3] = cross(axes[:, 1], axes[:, 2])
    return axes
end

"""
Throws unless the triangles close: each edge has as many triangles on its one side as on its other. Corners in the same
place are one corner (an STL file gives each triangle its own).
"""
function check_closed(points, triangles, extent)
    place = Dict{NTuple{3, Float64}, Int}()
    corner = [get!(place, p .+ 0.0, k) for (k, p) in enumerate(points)]  # + 0.0: -0.0 is 0.0
    edges = open_edges(corner, triangles)
    if any(e -> isodd(e[2][1]), edges)
        # The two sides of a seam may differ by their rounding: corners of open edges that are that near are one, too
        join_near!(corner, points, unique!([k for (e, _) in edges for k in e]), 1e-6 * extent)
        edges = open_edges(corner, triangles)
    end
    isempty(edges) && return
    rims = [e for (e, (n, _)) in edges if isodd(n)]
    if !isempty(rims)
        at = join(round.(points[minimum(first, rims)]; sigdigits = 4), ", ")
        n = count_groups(rims)
        throw(ArgumentError("this mesh is open in $n $(n == 1 ? "place" : "places"), so it has no inside: " *
                            "$(length(rims)) of its edges have a triangle on one side only, one of them at ($at)"))
    end
    throw(ArgumentError("this mesh has no clear inside: at $(length(edges)) of its edges the two triangles face opposite ways"))
end

"""The edges whose triangles do not cancel, each with how many it has and how many more go one way than the other."""
function open_edges(corner, triangles)
    edges = Dict{NTuple{2, Int}, NTuple{2, Int}}()
    for t in triangles, (i, j) in ((1, 2), (2, 3), (3, 1))
        a, b = corner[t[i]], corner[t[j]]
        a == b && continue
        n, way = get(edges, minmax(a, b), (0, 0))
        edges[minmax(a, b)] = (n + 1, way + (a < b ? 1 : -1))
    end
    return sort!([e for e in edges if e[2][2] != 0]; by = first)
end

"""Makes the corners among `ks` that are nearer than `near` to each other one corner."""
function join_near!(corner, points, ks, near)
    cells = Dict{NTuple{3, Float64}, Vector{Int}}()
    joined = Dict{Int, Int}()
    for k in sort!(ks)
        cell = floor.(points[k] ./ near)
        for d in Iterators.product(-1:1, -1:1, -1:1), o in get(cells, cell .+ d, ())
            sum(abs2, points[o] .- points[k]) <= near^2 && (joined[k] = o; break)
        end
        haskey(joined, k) || push!(get!(cells, cell, Int[]), k)
    end
    map!(k -> get(joined, k, k), corner, corner)
end

"""How many groups the edges make that hang together: the holes of a mesh."""
function count_groups(edges)
    up = Dict(k => k for e in edges for k in e)
    top(k) = (while up[k] != k; k = up[k] = up[up[k]]; end; k)
    for (a, b) in edges
        up[top(a)] = top(b)
    end
    return count(k -> up[k] == k, keys(up))
end

"""
    reframe(mesh; scale = 1, origin = (0, 0, 0), axes = I)

The same mesh in another frame, as a new mesh. `origin` is where the new frame has its origin and the columns of `axes`
are its x, y and z axes (a rotation), both in the frame of `mesh`; then all lengths are multiplied by `scale`. Normals
turn with the mesh.

```julia
arm = reframe(load("arm.stl"); scale = 0.001)               # millimetres to metres
p = mass_properties(arm; density = 2700)
save("arm_com.stl", reframe(arm; origin = p.center))        # the frame at the centre of mass
reframe(arm; origin = p.center, axes = p.axes)              # and along the principal axes
```
"""
function reframe(mesh; scale::Real = 1, origin = (0, 0, 0), axes = I)
    (isfinite(scale) && scale > 0) || throw(ArgumentError("scale must be a number above 0, got $scale"))
    (length(origin) == 3 && all(isfinite, origin)) || throw(ArgumentError("origin must be three numbers, got $origin"))
    turn = axes isa UniformScaling ? Matrix{Float64}(axes, 3, 3) : Matrix{Float64}(axes)
    (size(turn) == (3, 3) && isapprox(turn' * turn, I; atol = 1e-6) && det(turn) > 0) || throw(ArgumentError(
        "axes must be a rotation: a 3 × 3 matrix whose columns are the new x, y and z axes, each of length 1, at right angles and right-handed"))
    return Base.invokelatest(mesh_moved, mesh, Float64(scale), Float64[origin...], turn)
end

# In the latest world (`invokelatest` above): `load` may have loaded GeometryBasics, and the extension with it, a moment
# ago in the function that now calls these.
not_a_mesh(x) = throw(ArgumentError("expected a mesh in space, as FileIO's `load` gives it for an STL, OBJ or PLY file, got $(typeof(x))"))

"""A mesh as its corners (three `Float64` each) and its triangles (three numbers of corners each)."""
mesh_triangles(x) = not_a_mesh(x)

"""The mesh with each corner `p` at `scale * turn' * (p - origin)`."""
mesh_moved(x, scale, origin, turn) = not_a_mesh(x)
