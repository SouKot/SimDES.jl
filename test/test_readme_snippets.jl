using Test

@testset "README.md Code Snippets" begin
    readme_path = normpath(joinpath(@__DIR__, "..", "README.md"))
    @test isfile(readme_path)
    content = read(readme_path, String)

    # Match fenced ```julia ... ``` blocks (ignoring ```julia-pkg, ```bash, etc.)
    blocks = [m.captures[1] for m in eachmatch(r"```julia\r?\n(.*?)```"s, content)]
    @test !isempty(blocks)

    executed = 0
    mktempdir() do dir
        for (idx, code) in enumerate(blocks)
            # Skip Pkg setup, REPL example runners, docs builders, and optional Makie GUI snippets
            if occursin("Pkg.add(", code) ||
               occursin("Pkg.activate(", code) ||
               occursin("include(\"examples/", code) ||
               occursin("include(\"docs/", code) ||
               occursin("CairoMakie", code) ||
               occursin("GLMakie", code)
                continue
            end

            snippet_file = joinpath(dir, "readme_snippet_$(idx).jl")
            write(snippet_file, code)

            ok = false
            redirect_stdout(devnull) do
                mod = Module(Symbol("SimDESReadmeSnippet_$idx"))
                Base.include(mod, snippet_file)
                ok = true
            end
            @test ok
            executed += 1
        end
    end
    @test executed >= 3
end
