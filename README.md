> [!NOTE]
> Versions before 1.0.0 are pre-release software and may change.

# JulixBase.jl

The Julia session layer of Julix for [Paperboat](https://github.com/paperboatlab/paperboat). It records
session events (`clear`, `clc`) and simulation run requests (`simulate`); it does not plot, solve or
integrate. For optimization use [CasADiNative.jl](https://github.com/casadi/CasADiNative.jl).

**Docs:** <https://paperboatlab.org/apps/julix/>

## Use

JulixBase comes with Julix, as [JulixPlot.jl](https://github.com/paperboatlab/JulixPlot.jl) does: inside Julix there
is nothing to add.

```julia
using JulixBase

clear()
simulate(graph; duration=5) # graph.run request for a Paperboat station
```

Only for Julia without Julix, add it from this repository:

```julia
using Pkg; Pkg.add(url = "https://github.com/paperboatlab/JulixBase.jl", rev = "main")
```

## Stations

`Station("x.pst")` runs a station package's own module (`station.wasm`, the station ABI) in Wasmtime 48.0.11, the
runtime and settings Simplicial's station host uses, so a station computes the same bits in Julia as in Simplicial.
[docs/stations.md](docs/stations.md) is the guide, with the check of QA's stations in a Julix session:

```julia
st = Station("stations/MotorMSDLumped.pst")   # its model, as a dynamical system
st.states, st.inputs, st.outputs, st.parameters
rhs(st, 0.0, st.x0, [1.0])                     # f(t, x, u), computed by the module

r = simulate(st, "flows/pid-position.psf"; solver = :rk4, duration = 3)  # a flow, run by the engine in the module
r["scope-x.a"]                                 # a table (Tables.jl): t, value
y = simulate(st; u = 1.0, duration = 3)        # the system alone: a table of t and its outputs
set_variable!("flows/motor-control.psf", "K", [12.0 3.5])  # a gain for the flow's controller
A, B, C, D = linearize(st; x = st.x0, u = [0.0])  # exact for a linear station, else central differences

using JulixPlot; lines(y)                      # a figure of the run (a package extension)
using OrdinaryDiffEq; solve(ODEProblem(st; u = 1.0, tspan = (0, 3)))  # SciML (an extension): not guaranteed
```

A run with inputs given as engine blocks (a flow) or as numbers and tables gives the same bits as Simplicial. A Julia
function `u(t)` as an input is not guaranteed (`r.guaranteed` is false), nor is a SciML integrator's solution of
`ODEProblem(st; …)`: Julia computes those doubles.

Wasmtime is upstream's own release, pinned by sha256 (`Artifacts.toml`; on Windows fetched at first use with the
same pin). Compiled modules are cached in `<PAPERBOAT_HOME>/cache/modules`, shared with Paperboat's station host
(paperboat's `docs/runtime.md`).

## Results files

`load_results` and `save_results` read and write a results file, `.pbr`, the one every Paperboat app writes for a run
(paperboat's [`docs/pbr/`](https://github.com/paperboatlab/paperboat/tree/main/docs/pbr)), held byte for byte to the
spec's conformance fixtures. [docs/results.md](docs/results.md) is the guide:

```julia
r = load_results("runs/motor-step.pbr")        # a zip, or the folder form
r["motor.w"]                                   # a series: t, value, unit
r.parameters, r.origin, r.views                # what made the run
save_results("runs/step.pbr", (t = t, x = x); units = Dict("x" => "m"))  # any Tables.jl table with a t column
save_results("runs/pid.pbr", simulate(st, "flows/pid-position.psf"))      # a station's run, with what made it
```

## Check

```sh
test/make_stations.sh <simplicial commit> test/stations   # the stations the tests run (CI's stations job)
julia --project=. -e 'using Pkg; Pkg.test()'
```

`test/pbr/` is a copy of the Paperboat container's conformance fixtures (paperboat's `docs/pbr/conformance`), with the
paperboat commit it came from in `test/pbr/PIN`; CI fails when the copy differs from that commit's. To take newer
fixtures, from a paperboat checkout: `scripts/pbr-fixtures.py pin <JulixBase.jl>/test/pbr <commit>`.

## CI

[![ci](https://github.com/paperboatlab/JulixBase.jl/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/paperboatlab/JulixBase.jl/actions/workflows/ci.yml?query=branch%3Amain) runs the Julia package test suite.

## Licence

Mozilla Public License Version 2.0 (see [LICENSE](LICENSE)).
