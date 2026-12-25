"""
    JulixBase

The session layer of Julix: `clear`/`clc` session events, the bridge that hands work to Paperboat
(`simulate` builds a run request for a station), and stations in Julia: `Station("x.pst")` runs a
station package's own module (station.wasm) in Wasmtime, the same bits as Simplicial. It does not
plot; plotting is JulixPlot's. Optimization: CasADiNative.jl.

The kernel collects what a statement recorded with `take_events` and `take_runs`.
"""
module JulixBase

using JSON3
using SHA: SHA
using Sockets: Sockets
using TOML: TOML
using Artifacts: Artifacts
using Libdl: Libdl
using LinearAlgebra: I, Symmetric, UniformScaling, cross, det, eigvecs, tr
using Downloads: Downloads
using p7zip_jll: p7zip_jll
using ZipArchives: ZipArchives
using Tables: Tables
using OrderedCollections: OrderedDict
using Dates: Dates, Date, DateTime, Minute, @dateformat_str

export clear, clc, open_example
export simulate, SimulationRequest, run_json
export take_events, take_runs, reset_queues!
export Station, StationSystem, StationError, WasmtimeError, rhs, output, matrices
export StationResult, SystemRun, FlowRun, recorded, linearize, set_variable!
export Series, Event, ResultSeries, eachsample, timeinfo, isuniform
export window, findtime, resample, synchronize, addevent, addevent!, deleteevent, deleteevent!, events
export Results, load_results, save_results, PbrError, PbrRefused
export mass_properties, reframe

include("session.jl")
include("simulate.jl")
include("wasmtime.jl")
include("cache.jl")
include("station.jl")
include("pbr.jl")
include("secrets.jl")
include("series.jl")
include("series_ops.jl")
include("run.jl")
include("linearize.jl")
include("psf.jl")
include("pbr_service.jl")
include("results.jl")
include("mesh.jl")

"""`reset_queues!()`: drop every recorded event and run (a kernel `reset`)."""
function reset_queues!()
    empty!(EVENTS)
    empty!(RUNS)
    return nothing
end

end
