using Documenter
using SimCore
using SimDES

makedocs(
    sitename = "SimDES.jl",
    authors = "Sourabh Kotnala <sauravkotnala@gmail.com>",
    modules = [SimDES, SimCore],
    format = Documenter.HTML(
        prettyurls = get(ENV, "CI", nothing) == "true",
        canonical = "https://SouKot.github.io/SimDES.jl",
        sidebar_sitename = true,
    ),
    pages = [
        "Home" => "index.md",
        "Queueing Theory Reference" => "queueing_theory.md",
        "Conveyor Kinematics" => "conveyors.md",
        "Manufacturing & Flow Control" => "manufacturing_and_flow.md",
        "Material Handling & Resources" => "material_handling.md",
        "Parallel DES & Engines" => "pdes_and_engines.md",
        "Makie Visualization Recipes" => "makie_recipes.md",
        "API Reference" => "api.md",
    ],
    checkdocs = :exports,
    warnonly = [:missing_docs, :cross_references, :docs_block],
)

deploydocs(
    repo = "github.com/SouKot/SimDES.jl.git",
    devbranch = "main",
    push_preview = true,
)
