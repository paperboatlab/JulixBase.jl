# Stations in Julia

A Paperboat station package (`.pst`) carries its model as a WebAssembly module, `station.wasm`. Simplicial's station
host runs that module, and JulixBase runs the same file in the same Wasmtime with the same settings. So a station
computes the same bits in a Julia script as in Simplicial, on every platform. Julia only moves numbers in and out;
the module computes them.

```julia
using JulixBase

st = Station("stations/MotorMSDLumped.pst")
```

```text
StationSystem("motor-msd-lumped" of motor-msd-lumped: 3 states, 1 inputs, 2 outputs, ode)
  states: x1, x2, x3
  inputs: u [V]
  outputs: x [m], v [m/s]
  parameters: R [Ohm], L [H], kt [N.m/A], J [kg.m2], r [m], m [kg], ks [N/m], b [N.s/m], L1_i_start [A]
```

A station that runs an FMU (Articula 0.1's FMU path) has no module, so JulixBase refuses it as Simplicial does, with
the command that exports it again on the equations path:

```text
StationError: It runs an FMU (fmu/MotorMSDViz.fmu), which JulixBase doesn't run: a station runs from its WebAssembly
module, and an FMU is native code. Export it again on the equations path, with Articula 0.4.0 or newer: articula
export --from-pst /home/me/stations/MotorMSDViz.pst
```

## The station as a dynamical system

    dx/dt = f(t, x, u)     x: states,  u: inputs,  p: parameters (the station's props)
    y     = g(t, x, u)     y: outputs

- `Station(path; p, type)` returns a `StationSystem`, the station's model made with props `p` (a NamedTuple or Dict,
  by the props' names; left out, its defaults). `type` picks the model when the station has several. A file is read and
  its module compiled once.
- `st.states`, `st.inputs`, `st.outputs` and `st.parameters` name the vectors, in the order every function takes and
  gives them. `st.units` gives the units, `st.x0` the initial state, `st.p` the parameters' values, and `st.kind`
  either `:ode` or `:linear`.
- `rhs(st, t, x, u)` is f and `output(st, t, x, u)` is g, both computed by the module.
- `matrices(st)` gives a linear station's exact `A, B, C, D`.

## Simulating

Both forms run the engine's own run: Simplicial's solvers (`rk4`, `rk45`, `cvode`, …), its run loop and its blocks,
inside the module.

**A flow**, the guaranteed way to give inputs as engine blocks (steps, controllers, the station's linked block):

```julia
r = simulate(st, "flows/pid-position.psf"; solver = :rk4, duration = 3)
keys(r)            # ["graph-u", "graph-x", "scope-x.a", "scope-x.b"]
r["scope-x.a"]     # a table (Tables.jl): t, value
r.records          # every sample, in the order the engine sent them
```

The flow file is read as Simplicial reads it. `p` goes over the props of the station's objects, and the keywords
override the file's run settings. A station whose descriptor lists no objects (built-in blocks only), or several types, has no
one system for `Station(path)` to make; run a flow on its module instead: `simulate(JulixBase.load_station(path), flow; …)`.

**The station's system alone**, its inputs given in Julia:

```julia
y = simulate(st; u = 1.0, duration = 3, dt = 0.001)                 # held: a number, or a vector, one per input
y = simulate(st; u = (t = [0, 1, 2], u = [0, 1, 1]), duration = 3)   # a table, read linearly (interpolation = :hold holds rows)
y = simulate(st; u = t -> sin(t), duration = 3)                      # a Julia function: not guaranteed
y.t, y["x"], y.y   # a table (Tables.jl) of t and the outputs
```

`duration`, `dt`, `solver`, `rtol`, `atol` and `max_step` set the run (left out: the station's own settings).

## What is guaranteed

**The guarantee:** a run gives the same bits as Simplicial's when its inputs are engine blocks (a flow) or numbers and
tables. That holds on every platform: the WebAssembly specification fixes the arithmetic and the maths library is
inside the module.

**What is not guaranteed:**
- A run fed a Julia function `u(t)`: Julia computes those doubles. `r.guaranteed` is false, and the result's `show`
  says "not guaranteed".
- `ODEProblem(st; …)` through SciML: the integrator is SciML's.

### Checked in a Julix session

QA's two stations from Articula, MotorMSDLumped and MotorMSDPID, ran in a Julix session (Julix's session on a
Paperboat julia runtime lease). Each run is digested as simplicial's `paperboat_bench` digests its runs: FNV-1a 64 over
every record's node, port, time, index and value. Each digest is compared with simplicial's
`engine/bench/identity.txt`, which `paperboat_bench` gives for the same flows under Wasmtime:

```text
Julia 1.11.9, Wasmtime 48.0.11, x86_64-linux-gnu
pid-position rk4    f42846bd961d6791 12004  = identity.txt
pid-position rk45   841dac9a8a4edc49 672  = identity.txt
pid-position cvode  64af72096785f056 1044  = identity.txt
modelica-pid rk4    873a63b473688b9f 6002  = identity.txt
modelica-pid rk45   c5f79e3acd1aca13 332  = identity.txt
modelica-pid cvode  d86f038e75d74e51 498  = identity.txt
6 of 6 bit for bit
```

The script is [`identity.jl`](identity.jl). It ends by drawing the first run with JulixPlot, `lines(r; names = ["scope-x.a", "scope-x.b", "graph-u"])`:

![MotorMSDLumped under pid-position, rk4: the position, its setpoint and the voltage](pid-position.png)

### The parity proof

JulixBase's CI runs the same check on every change, on every fixture of Simplicial's six-platform proof (simplicial's
`engine/bench`: QA's two stations, MotorMSD with its torn set, a linear station and a model of maths-library calls,
flows of built-in blocks with Boost.Math's special functions and Eigen's matrices), each on its solvers, 17 runs. It
runs on Linux and macOS, x86_64 and arm64, and Windows x86_64; Julia has no Windows arm64 build. A pull request leaves
macOS to the run on main. The stations are built from a pinned simplicial commit (`test/make_stations.sh`), and each
platform's digests must be `identity.txt`'s, the bits Simplicial's station host, `paperboat-station`, gives on every
platform it runs on. A last job sets every platform's digests against every other's (simplicial's
`scripts/parity_compare.py`) and fails on any difference.

## The state-space model

```julia
A, B, C, D = linearize(st; x = st.x0, u = [0.0])   # p, t too
```

A linear station gives its exact matrices. Any other station gets central differences through the module's f and g.
The states' columns come first, then the inputs', each with the step `h = sqrt(eps()) * max(1, |v|)` and divided by
the step as taken. Only `+ − × ÷` are used, each correctly rounded, in a fixed order, so the matrices are the same bits
everywhere.

## A gain for Simplicial

```julia
set_variable!("flows/motor-control.psf", "K", K)   # a number, a Bool, text, a vector (a row) or a matrix
```

This writes the flow's own variable, which its blocks read in Simplicial. With `station = true`, or when the file
already overrides the station's variable of that name, it writes that override instead. The file is rewritten whole.

## Plots and SciML

With JulixPlot loaded, `lines(r)` draws a run's outputs or series, each in an axis of its own, and
`lines!(ax, r, "x")` draws one into an axis of yours. With SciML loaded, `ODEProblem(st; u, p, tspan)` gives the
station's f to SciML's integrators. Both come as package extensions.

## Wasmtime and the module cache

- **Wasmtime** is 48.0.11, upstream's own release, pinned by sha256 in `Artifacts.toml`. Pkg installs it with
  JulixBase; on Windows it is fetched the first time it is used, with the same pin.
- **The engine's settings** are those of Paperboat's station host: relaxed SIMD, threads and NaN canonicalisation
  off, exceptions on, and 1 GiB of memory a station.
- **Compiled modules** are cached in `<PAPERBOAT_HOME>/cache/modules/48.0.11/<cpu>/<sha256>.cwasm`, the cache
  Paperboat's station host uses (paperboat's `docs/runtime.md`). A module compiled once loads in milliseconds after
  that. `paperboat runtime prune` removes the ones unused for 30 days.
