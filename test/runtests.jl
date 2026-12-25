using Test
using JSON3
using JulixBase
using Aqua
using Tables
using SciMLBase
using JulixPlot

@testset "JulixBase" begin

@testset "clear and clc are Julix's to do" begin
    @test clear() === nothing && clc() === nothing
    # what no app read is gone
    for name in (:open_example, :take_events, :take_runs, :SimulationRequest, :run_json, :reset_queues!)
        @test !isdefined(JulixBase, name)
    end
    @test_throws MethodError simulate((nodes = [], edges = []))
end

@testset "no plotting surface" begin
    for name in (:plot, :surf, :mesh, :meshgrid, :peaks, :state_space, :figure, :title, :xlabel, :hold, :subplot)
        @test !isdefined(JulixBase, name)
    end
end

include("psf.jl")
include("stations.jl")
include("simulate.jl")
include("linearize.jl")
include("pbr.jl")
include("results.jl")
include("series_pbr.jl")
include("session.jl")
include("series_run.jl")
include("results_station.jl")
include("series.jl")
include("series_ops.jl")
include("series_adapters.jl")
include("mesh.jl")

@testset "Aqua" begin
    Aqua.test_all(JulixBase; persistent_tasks = false)
end

end
