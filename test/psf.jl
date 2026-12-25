@testset "set_variable!" begin
    dir = mktempdir()
    psf = joinpath(dir, "f.psf")
    write(psf, """{"paperboat": 1, "station": {"name": "s"}, "variables": [{"name": "kp", "type": "number", "expr": "2*ki"}], "flow": {"nodes": [], "edges": []}}""")
    @test set_variable!(psf, "kp", 4) == psf
    @test set_variable!(psf, "K", [1.5 -2.0 1e-5]) == psf
    @test set_variable!(psf, "on", true) == psf
    set_variable!(psf, "gain", 0.25; station = true)
    set_variable!(psf, "gain", 0.5)  # the override it has now
    f = JSON3.read(read(psf, String))
    @test collect(keys(f)) == [:paperboat, :station, :variables, :flow, :overrides]
    @test Dict(pairs(f.variables[1])) == Dict(:name => "kp", :type => "number", :value => 4)
    @test f.variables[2].type == "matrix" && f.variables[2].value == "[1.5 -2.0 1.0e-5]"
    @test f.variables[3].type == "boolean" && f.variables[3].value === true
    @test Dict(pairs(f.overrides.variables.gain)) == Dict(:value => 0.5, :expr => nothing)
    @test length(f.variables) == 3
    @test startswith(read(psf, String), "{\n  \"paperboat\": 1,\n")
    @test_throws ArgumentError set_variable!(psf, "1x", 1)
    @test_throws ArgumentError set_variable!(psf, "x", Inf)
    @test_throws ArgumentError set_variable!(psf, "x", :sym)
    @test readdir(dir) == ["f.psf"]
end
