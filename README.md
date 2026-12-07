# JulixBase.jl

The Julia session layer of Julix for [Paperboat](https://github.com/paperboatlab/paperboat). It records
session events (`clear`, `clc`) and simulation run requests (`simulate`); it does not plot, solve or
integrate. For optimization use [CasADiNative.jl](https://github.com/casadi/CasADiNative.jl).

**Docs:** <https://paperboatlab.org/apps/julix/>

## Use

In a Julix session, beside [JulixPlot.jl](https://github.com/paperboatlab/JulixPlot.jl):

```julia
using Pkg; Pkg.add(url = "https://github.com/paperboatlab/JulixBase.jl", rev = "main")
using JulixBase

clear()
simulate(graph; duration=5) # graph.run request for a Paperboat station
```

## Check

```sh
julia --project=. -e 'using Pkg; Pkg.test()'
```

## CI

[![ci](https://github.com/paperboatlab/JulixBase.jl/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/paperboatlab/JulixBase.jl/actions/workflows/ci.yml?query=branch%3Amain) runs the Julia package test suite.

## Licence

Mozilla Public License Version 2.0 (see [LICENSE](LICENSE)).
