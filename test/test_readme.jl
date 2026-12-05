# Runs the `julia` code blocks of the README in order, in one module, and
# checks the values their comments promise. Fragments fenced as `jl` are
# illustrations and are not run.

const README = joinpath(dirname(@__DIR__), "README.md")

@testset "README" begin
    blocks = [m.captures[1] for m in eachmatch(r"^```julia\n(.*?)^```$"ms, replace(read(README, String), "\r\n" => "\n"))]
    @test length(blocks) >= 2
    sandbox = Module(:README)
    Core.eval(sandbox, :(using CelerisRoute))
    for (number, block) in enumerate(blocks)
        for line in split(block, '\n')
            # `expression   # value: ...` lines are checked, everything else just runs.
            m = match(r"^(\S.*?)\s+#\s*(\S.*?)(:|$)", line)
            code = m === nothing ? line : m.captures[1]
            result = Base.include_string(sandbox, code, "README block $number")
            if m !== nothing && !occursin(r"^\w+ = |^add_|^graph|^network|^engine|^states", code)
                expected = try
                    Core.eval(sandbox, Meta.parse(strip(split(m.captures[2], ':')[1])))
                catch
                    continue   # the comment is prose, not a value
                end
                @test isequal(result, expected)
            end
        end
    end
end
