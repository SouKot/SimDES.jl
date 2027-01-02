using Test

@testset "SimDES Standalone Examples (01..13)" begin
    exdir = normpath(joinpath(@__DIR__, "..", "examples"))
    headless_scripts = [
        "01_mm1_analytical_audit.jl",
        "02_jackson_open_network.jl",
        "03_conveyor_accumulation.jl",
        "04_nhpp_call_center.jl",
        "05_makie_visualization.jl",
        "07_bottlenecks_failures_changeovers_shifts.jl",
        "08_combiner_diverter_separator_cell.jl",
        "09_warehouse_racks_paths_agv_operators.jl",
        "10_custom_hooks_and_dynamic_routing.jl",
        "11_replications_warmup_and_scenarios.jl",
        "12_conservative_pdes_and_scaling.jl",
        "13_routing_sequences_and_sinks.jl",
    ]

    mktempdir() do outdir
        withenv("SIMDES_EXAMPLES_OUT" => outdir) do
            for s in headless_scripts
                path = joinpath(exdir, s)
                @test isfile(path)
                @testset "$s" begin
                    ok = false
                    redirect_stdout(devnull) do
                        mod = Module(Symbol("SimDESExample_", replace(s, r"[^A-Za-z0-9]" => "_")))
                        Base.include(mod, path)
                        ok = true
                    end
                    @test ok
                end
            end
        end
    end

    @testset "06_interactive_conveyor_makie.jl (syntax parse)" begin
        path = joinpath(exdir, "06_interactive_conveyor_makie.jl")
        @test isfile(path)
        expr = Meta.parseall(read(path, String))
        @test expr isa Expr
    end
end
