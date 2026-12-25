# mass_properties and reframe, against bodies whose answers are known.
using FileIO: FileIO, load
using LinearAlgebra

# a box from (0, 0, 0) to (a, b, c), its triangles counterclockwise from outside
box_corners(a, b, c) = [(x, y, z) for x in (0, a) for y in (0, b) for z in (0, c)]
const BOX_FACES = [(1, 2, 4), (1, 4, 3), (5, 7, 8), (5, 8, 6), (1, 5, 6), (1, 6, 2), (3, 4, 8), (3, 8, 7), (1, 3, 7), (1, 7, 5), (2, 6, 8), (2, 8, 4)]
box_inertia(m, a, b, c) = m / 12 * diagm([b^2 + c^2, a^2 + c^2, a^2 + b^2])

"""An STL file as text, where each triangle has corners of its own."""
write_stl(path, corners, faces) = write(path, "solid part\n" * join("facet normal 0 0 0\nouter loop\n" *
    join("vertex $(join(corners[k], ' '))\n" for k in f) * "endloop\nendfacet\n" for f in faces) * "endsolid part\n")

@testset "a mesh file, in a script that only has FileIO" begin
    dir = mktempdir()
    file = joinpath(dir, "block.stl")
    write_stl(file, box_corners(40, 30, 20), BOX_FACES)
    @test !any(id -> id.name == "GeometryBasics", keys(Base.loaded_modules))
    function weigh(path)
        block = reframe(load(path); scale = 0.001)
        return block, mass_properties(block; density = 2700)
    end
    block, p = weigh(file)
    @test p.mass ≈ 2700 * 0.04 * 0.03 * 0.02 rtol = 1e-6
    @test p.center ≈ [0.02, 0.015, 0.01] rtol = 1e-6
    @test p.inertia ≈ box_inertia(p.mass, 0.04, 0.03, 0.02) rtol = 1e-6
    @test p.axes == I
    FileIO.save(joinpath(dir, "block_com.stl"), reframe(block; origin = p.center))
    q = mass_properties(load(joinpath(dir, "block_com.stl")); density = 2700)
    @test norm(q.center) < 1e-8
    @test q.mass ≈ p.mass rtol = 1e-6
    @test q.inertia ≈ p.inertia rtol = 1e-6
end

using GeometryBasics: GeometryBasics, FaceView, MetaMesh, Point, Sphere, Tessellation, TriangleFace, Vec, coordinates, faces, normal_mesh

body(corners, triangles) = GeometryBasics.Mesh([Point{3, Float64}(p...) for p in corners], [TriangleFace{Int}(f...) for f in triangles])
box(a, b, c) = body(box_corners(a, b, c), BOX_FACES)

@testset "mass_properties" begin
    p = mass_properties(box(4, 3, 2); density = 0.5)
    @test keys(p) == (:mass, :center, :inertia, :axes)
    @test p.mass ≈ 12 && p.center ≈ [2, 1.5, 1] && p.inertia ≈ box_inertia(12, 4, 3, 2) && p.axes == I

    @testset "a turned and moved box" begin
        turn = [cos(0.7) -sin(0.7) 0; sin(0.7) cos(0.7) 0; 0 0 1] * [1 0 0; 0 cos(0.4) -sin(0.4); 0 sin(0.4) cos(0.4)]
        shift = [100, -50, 25]
        q = mass_properties(body([turn * collect(c) + shift for c in box_corners(4, 3, 2)], BOX_FACES); density = 0.5)
        @test q.mass ≈ 12 && q.center ≈ turn * [2, 1.5, 1] + shift
        @test q.inertia ≈ turn * box_inertia(12, 4, 3, 2) * turn'
        @test q.inertia == q.inertia'
        # its principal axes are the box's own, either way round, and a rotation
        @test abs.(q.axes' * turn) ≈ I && det(q.axes) ≈ 1
        @test q.axes' * q.inertia * q.axes ≈ box_inertia(12, 4, 3, 2)
    end

    @testset "a sphere, within the error of its triangles" begin
        errors = map((20, 40, 80)) do n
            s = mass_properties(normal_mesh(Tessellation(Sphere(Point(1.0, 2.0, 3.0), 2.0), n)); density = 3)
            m = 3 * 4 / 3 * π * 2^3
            @test s.center ≈ [1, 2, 3] rtol = 1e-6
            @test s.inertia ≈ s.inertia[1, 1] * I rtol = 0.02
            @test s.mass < m && s.inertia[1, 1] < 2 / 5 * m * 2^2   # its corners are on the sphere
            1 - s.mass / m, 1 - s.inertia[1, 1] / (2 / 5 * m * 2^2)
        end
        @test errors[3][1] < 0.004 && errors[3][2] < 0.006
        # half the size of the triangles, a quarter of the error
        @test all(3.8 .< errors[1] ./ errors[2] .< 4.8) && all(3.8 .< errors[2] ./ errors[3] .< 4.4)
    end

    @testset "a seam" begin
        # each triangle with corners of its own, as in an STL file, and one of them a little away from its neighbours'
        own = [collect(Float64, box_corners(4, 3, 2)[k]) for f in BOX_FACES for k in f]
        seam(d) = body([k == 1 ? c .+ d : c for (k, c) in enumerate(own)], [(3i - 2, 3i - 1, 3i) for i in 1:12])
        @test mass_properties(seam(0); density = 0.5).mass ≈ 12
        @test mass_properties(seam(1e-6); density = 0.5).mass ≈ 12 rtol = 1e-5   # the rounding of a file
        @test_throws "open in 1 place" mass_properties(seam(1e-3); density = 0.5)
    end

    @testset "which way the triangles face" begin
        turned(f) = (f[1], f[3], f[2])
        q = mass_properties(body(box_corners(4, 3, 2), turned.(BOX_FACES)); density = 0.5)
        @test q.mass ≈ p.mass && q.center ≈ p.center && q.inertia ≈ p.inertia
        # a box in a box that faces into it is a cavity
        inner = [c .+ 1 for c in box_corners(1, 1, 0.5)]
        q = mass_properties(body([box_corners(4, 3, 2); inner], [BOX_FACES; [turned(f) .+ 8 for f in BOX_FACES]]); density = 0.5)
        @test q.mass ≈ 12 - 0.25
        @test q.center ≈ (12 * [2, 1.5, 1] - 0.25 * [1.5, 1.5, 1.25]) / 11.75
        @test_throws "at 3 of its edges the two triangles face opposite ways" mass_properties(
            body(box_corners(4, 3, 2), [[turned(BOX_FACES[1])]; BOX_FACES[2:end]]); density = 1)
    end

    @testset "what has no mass" begin
        without(ks) = body(box_corners(4, 3, 2), BOX_FACES[setdiff(1:12, ks)])
        @test_throws ArgumentError mass_properties(without(12); density = 1)
        @test_throws "open in 1 place, so it has no inside: 3 of its edges" mass_properties(without(12); density = 1)
        @test_throws "open in 1 place, so it has no inside: 4 of its edges" mass_properties(without(1:2); density = 1)
        @test_throws "open in 2 places, so it has no inside: 8 of its edges" mass_properties(without(1:4); density = 1)
        @test_throws "one of them at (4.0, 0.0, 0.0)" mass_properties(without(3:4); density = 1)
        @test_throws "no volume" mass_properties(box(4, 3, 0); density = 1)
        @test_throws "no triangles" mass_properties(without(1:12); density = 1)
        @test_throws "not a number" mass_properties(box(4, 3, NaN); density = 1)
        @test_throws "density" mass_properties(box(4, 3, 2); density = 0)
        @test_throws UndefKeywordError mass_properties(box(4, 3, 2))
        @test_throws "expected a mesh" mass_properties("block.stl"; density = 1)
    end
end

@testset "reframe" begin
    m = box(4, 3, 2)
    z90 = [0 -1 0; 1 0 0; 0 0 1]   # the new x axis along y, the new y axis along -x
    n = reframe(m; scale = 10, origin = (4, 3, 2), axes = z90)
    @test coordinates(n)[8] ≈ [0, 0, 0]           # where the origin was asked for
    @test coordinates(n)[6] ≈ [-30, 0, 0]         # (4, 0, 2): 3 back along y
    @test coordinates(n)[4] ≈ [0, 40, 0]          # (0, 3, 2): 4 back along x
    @test faces(n) == faces(m) && coordinates(m)[8] == [4, 3, 2]
    @test coordinates(reframe(m)) == coordinates(m) && coordinates(reframe(m)) !== coordinates(m)

    # the frame at the centre of mass, along the principal axes
    p = mass_properties(n; density = 1)
    q = mass_properties(reframe(n; origin = p.center, axes = p.axes); density = 1)
    @test norm(q.center) < 1e-9 && q.mass ≈ p.mass && q.axes == I
    @test q.inertia ≈ diagm(eigvals(Symmetric(p.inertia)))

    # normals turn and keep their length; what else a corner has, and the names of parts, stay
    s = normal_mesh(Sphere(Point(0f0, 0f0, 0f0), 1f0))
    t = reframe(s; scale = 5, origin = (1, 2, 3), axes = z90)
    @test eltype(coordinates(t)) == Point{3, Float32}
    @test all(a ≈ Vec(b[2], -b[1], b[3]) for (a, b) in zip(t.normal, s.normal))
    parts = MetaMesh(GeometryBasics.Mesh(coordinates(m), faces(m); uv = FaceView([Vec(0.5, 0.5)], [TriangleFace(1, 1, 1) for _ in faces(m)])); names = ["block"])
    u = reframe(parts; scale = 2)
    @test u isa MetaMesh && u[:names] == ["block"] && u.uv == parts.uv && coordinates(u)[8] ≈ [8, 6, 4]

    @test_throws "scale" reframe(m; scale = 0)
    @test_throws "origin" reframe(m; origin = (1, 2))
    @test_throws "axes must be a rotation" reframe(m; axes = 2I)
    @test_throws "axes must be a rotation" reframe(m; axes = [1 0 0; 0 1 0; 0 0 -1])   # a mirror
    @test_throws "axes must be a rotation" reframe(m; axes = [1 0; 0 1])
    @test_throws "expected a mesh" reframe([1, 2, 3])
end
