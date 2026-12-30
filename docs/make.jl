using Documenter
using CairoMakie
using SimCore
using SimDES

CairoMakie.activate!(type = "png", px_per_unit = 2)

makedocs(
    sitename = "SimDES.jl",
    authors = "Sourabh Kotnala <sauravkotnala@gmail.com>",
    modules = [SimDES],
    format = Documenter.HTML(
        prettyurls = get(ENV, "CI", nothing) == "true",
        canonical = "https://SouKot.github.io/SimDES.jl",
        sidebar_sitename = true,
        size_threshold = 512 * 1024,
        size_threshold_warn = 300 * 1024,
    ),
    pages = [
        "Home" => "index.md",
        "Quickstart (5 Minutes)" => "quickstart.md",
        "Queueing Theory Reference" => "queueing_theory.md",
        "Conveyor Kinematics" => "conveyors.md",
        "Manufacturing & Flow Control" => "manufacturing_and_flow.md",
        "Material Handling & Resources" => "material_handling.md",
        "Hooks & Custom Logic" => "hooks_and_custom_logic.md",
        "Parallel DES & Engines" => "pdes_and_engines.md",
        "Makie Visualization Recipes" => "makie_recipes.md",
        "Benchmarks & Comparison" => "benchmarks_and_comparison.md",
        "Examples Gallery" => "examples.md",
        "API Reference" => "api.md",
    ],
    checkdocs = :exports,
    warnonly = Symbol[],
)

deploydocs(
    repo = "github.com/SouKot/SimDES.jl.git",
    devbranch = "main",
    push_preview = true,
)
