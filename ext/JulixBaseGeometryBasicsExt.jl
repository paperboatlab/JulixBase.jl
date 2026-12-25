module JulixBaseGeometryBasicsExt

using GeometryBasics: AbstractMesh, FaceView, Mesh, MetaMesh, Point, TriangleFace, Vec, decompose, faces
using JulixBase: JulixBase

JulixBase.mesh_triangles(m::AbstractMesh{3}) =
    NTuple{3, Float64}[Tuple(p) for p in decompose(Point{3, Float64}, m)],
    NTuple{3, Int}[Tuple(t) for t in decompose(TriangleFace{Int}, m)]

function JulixBase.mesh_moved(m::Mesh{3, T}, scale, origin, turn) where {T}
    o, x, y, z = (Vec{3, Float64}(v...) for v in (origin, eachcol(turn)...))
    along(v) = (sum(x .* v), sum(y .* v), sum(z .* v))
    place(p) = Point{3, float(T)}((scale .* along(Vec{3, Float64}(p...) - o))...)
    direction(n) = typeof(n)(along(n)...)
    moved(name, v) = name === :position ? map(place, v) : name === :normal ? map(direction, v) : copy(v)
    moved(name, v::FaceView) = FaceView(moved(name, values(v)), copy(faces(v)))
    attributes = NamedTuple(name => moved(name, v) for (name, v) in pairs(m.vertex_attributes))
    return Mesh(attributes, copy(faces(m)), copy(m.views))
end

# a file with named parts or materials (OBJ)
JulixBase.mesh_moved(m::MetaMesh{3}, scale, origin, turn) =
    MetaMesh(JulixBase.mesh_moved(Mesh(m), scale, origin, turn), copy(m.meta))

end
