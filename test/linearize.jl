# linearize, and the SciMLBase and JulixPlot extensions

if HAVE_STATIONS

@testset "linearize" begin
    tank = Station(station_path("Tank"); p = (x0 = 0.2, tau = 1, d = 0.5))
    @test linearize(tank) == matrices(tank)          # a linear station: exact
    @test linearize(tank; x = [0.4], u = [1.0]) == matrices(tank)
    lumped = Station(station_path("MotorMSDLumped"))
    A, B, C, D = linearize(lumped)
    @test size(A) == (3, 3) && size(B) == (3, 1) && size(C) == (2, 3) && size(D) == (2, 1)
    # the motor's model is linear in x and u: the differences give f back at another point
    x, u = [0.01, -0.2, 0.3], [2.0]
    @test A * x + B * u ≈ rhs(lumped, 0.0, x, u) rtol = 1e-6
    # a fixed order: the same bits every time
    A2, B2, C2, D2 = linearize(lumped)
    @test reinterpret(UInt64, vec(A2)) == reinterpret(UInt64, vec(A)) && B2 == B && C2 == C && D2 == D
    @test_throws DimensionMismatch linearize(lumped; x = [1.0])
end

@testset "ODEProblem (SciMLBase)" begin
    tank = Station(station_path("Tank"); p = (x0 = 0.2, tau = 1, d = 0.5))
    prob = SciMLBase.ODEProblem(tank; u = 0.7, tspan = (0, 1))
    @test prob.u0 == [0.2] && prob.tspan == (0.0, 1.0)
    dx = zeros(1)
    prob.f(dx, [0.3], nothing, 0.1)
    @test dx == rhs(tank, 0.1, [0.3], [0.7])
    ramp = SciMLBase.ODEProblem(tank; u = (t = [0.0, 1.0], u = [0.0, 1.0]), tspan = (0, 1))
    ramp.f(dx, [0.3], nothing, 0.5)
    @test dx ≈ rhs(tank, 0.5, [0.3], [0.5])
    fed = SciMLBase.ODEProblem(tank; u = t -> 2t, tspan = (0, 1), x0 = [0.0])
    @test fed.u0 == [0.0]
    fed.f(dx, [0.0], nothing, 0.25)
    @test dx == rhs(tank, 0.25, [0.0], [0.5])
end

@testset "JulixPlot recipes" begin
    tank = Station(station_path("Tank"); p = (x0 = 0.2, tau = 1, d = 0.5))
    r = simulate(tank; u = 0.7, duration = 1, dt = 0.01)
    fig = JulixPlot.lines(r)
    @test fig isa JulixPlot.Figure
    @test JulixPlot.axes_count(fig) == length(tank.outputs)
    fig2 = JulixPlot.Figure()
    ax = JulixPlot.Axis(fig2[1, 1])
    JulixPlot.lines!(ax, r, "y")
    @test JulixPlot.plot_count(fig2) == 1
    flow = simulate(Station(station_path("MotorMSDLumped")), joinpath(STATIONS_DIR, "pid-position.psf"); duration = 0.2)
    @test JulixPlot.axes_count(JulixPlot.lines(flow)) == length(keys(flow))
    @test JulixPlot.axes_count(JulixPlot.lines(flow; names = ["scope-x.a"])) == 1
    fed = simulate(tank; u = t -> t, duration = 0.1, dt = 0.01)
    @test JulixPlot.lines(fed) isa JulixPlot.Figure
end

end
