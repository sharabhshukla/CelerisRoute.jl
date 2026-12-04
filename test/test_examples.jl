# Parity with the Python package: every Julia example is run, and the numbers
# on the lines that do not depend on the LP solver's choice of dual solution
# are compared with the output of the matching Python example, recorded in
# test/parity/<example>.python.txt (regenerate with test/parity/record.sh when
# the Python package changes).

const EXAMPLES = joinpath(dirname(@__DIR__), "examples")
const PARITY = joinpath(@__DIR__, "parity")

# For each example, the beginnings of the lines whose numbers and words must
# agree. The optimum of a column-generation run is the same everywhere; the
# rounds and routes on the way there depend on which of several optimal dual
# solutions the LP solver returns, so they are not compared (as in the
# Python package's own example tests).
const CHECKED = Dict(
    "shortest_path" => ["Network(", "status:", "cost:", "route:", "Paris to Zurich:", "still acyclic?",
                        "cycle found:"],
    "resource_limits" => ["  route:", "  cost:", "  labels created", "with only 28 hours:"],
    "vessel_routing" => ["Network(", "Best voyage", "  day"],
    "column_generation" => ["LP optimum:", "Integer plan:"],
    "fleet_pricing" => ["Network(", "LP optimum:", "Integer plan from these routes:"],
)

numbers(line) = [parse(Float64, m.match) for m in eachmatch(r"-?\d+(\.\d+)?", line)]
words(line) = lowercase.([m.match for m in eachmatch(r"[A-Za-z]+", line)])

function lines_starting(output, prefixes)
    return [line for line in split(output, '\n') if any(p -> startswith(line, p), prefixes)]
end

function run_example(name)
    path, io = mktemp()
    try
        redirect_stdout(io) do
            Base.include(Module(Symbol(name)), joinpath(EXAMPLES, "$name.jl"))
        end
        flush(io)
        return read(path, String)
    finally
        close(io)
        rm(path; force = true)
    end
end

@testset "examples and parity with Python" begin
    @test Set(splitext(f)[1] for f in readdir(EXAMPLES) if endswith(f, ".jl")) ⊇ keys(CHECKED)
    @testset "$name" for name in sort(collect(keys(CHECKED)))
        julia = lines_starting(run_example(name), CHECKED[name])
        python = lines_starting(read(joinpath(PARITY, "$name.python.txt"), String), CHECKED[name])
        @test length(julia) == length(python)
        for (j, p) in zip(julia, python)
            @test numbers(j) == numbers(p)
            # Words too, except Python's dict and boolean spellings.
            @test setdiff(words(j), ["true", "false", "symbol"]) == setdiff(words(p), ["true", "false"])
        end
    end
end

@testset "neutral_cg reaches the column-generation optimum" begin
    output = run_example("neutral_cg")
    # The same planning problem as column_generation, through VariableLink and
    # price only: the same LP optimum as the Python and Julia examples.
    python = lines_starting(read(joinpath(PARITY, "column_generation.python.txt"), String), ["LP optimum:"])
    @test numbers(only(lines_starting(output, ["LP optimum:"])))[1] == numbers(only(python))[1]
end
