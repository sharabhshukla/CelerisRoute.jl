# The four headline rows of the Python README, timed in Julia on the
# instances exported by benchmark/python_rows.py, next to the Python timings
# of the same run.
#
#   python benchmark/python_rows.py /path/to/CelerisRoute --threads 10
#   julia --project=benchmark --threads=1 benchmark/run.jl [--threads 10]
#
# Every row checks that Julia returns the same answer as Python. Writes
# benchmark/results/julia.json and benchmark/results/comparison.md.

using CelerisRoute
using JSON3
using Printf
using SparseArrays
using Statistics

const HERE = @__DIR__
const INSTANCES = joinpath(HERE, "instances")
const RESULTS = joinpath(HERE, "results")
const REPEATS = 30

threads = let i = findfirst(==("--threads"), ARGS)
    i === nothing ? min(10, Sys.CPU_THREADS) : parse(Int, ARGS[i+1])
end

manifest = JSON3.read(read(joinpath(INSTANCES, "manifest.json"), String))
python = JSON3.read(read(joinpath(RESULTS, "python.json"), String))

function load(name, key)
    spec = manifest[name].arrays[key]
    T = spec.dtype == "int64" ? Int64 : Float64
    data = Vector{T}(undef, prod(spec.shape))
    read!(joinpath(INSTANCES, spec.file), data)
    # NumPy arrays are row-major: a (rows, columns) array arrives transposed.
    return length(spec.shape) == 2 ? permutedims(reshape(data, reverse(Tuple(spec.shape))...)) : data
end
meta(name) = manifest[name].meta

median_ms(samples) = 1e3 * median(samples)
rows = Dict{String,Any}()

# ---- DAG shortest paths ----------------------------------------------------------
for name in ("dag_100k", "dag_1m")
    graph = Graph(num_vertices = meta(name).num_vertices)
    add_edges!(graph, load(name, "source") .+ 1, load(name, "target") .+ 1; cost = load(name, "cost"))
    network = compile(graph)
    source, sink = 1, meta(name).sink + 1
    solve(network, source, sink; algorithm = :dag)   # warm-up
    samples = [@elapsed(solve(network, source, sink; algorithm = :dag)) for _ in 1:REPEATS]
    cost = solve(network, source, sink; algorithm = :dag).cost
    @assert cost == python.rows[name].cost "$name: Julia $cost, Python $(python.rows[name].cost)"
    rows[name] = (edges = num_edges(network), median_ms = median_ms(samples))
    @printf("%-9s %9d edges  %8.2f ms\n", name, num_edges(network), median_ms(samples))
end

# ---- re-pricing with new duals ---------------------------------------------------
let name = "reprice"
    graph = Graph(num_vertices = meta(name).num_vertices)
    add_edges!(graph, load(name, "source") .+ 1, load(name, "target") .+ 1; cost = load(name, "cost"))
    network = compile(graph)
    E = num_edges(network)
    A = SparseMatrixCSC(meta(name).rows, E, load(name, "indptr") .+ 1, load(name, "indices") .+ 1,
                        load(name, "data"))
    duals = load(name, "duals")
    engine = PricingEngine(network, 1, meta(name).sink + 1; algorithm = :dag, dual_matrix = A)
    solve(engine, duals[1, :]; negative_only = false)   # warm-up
    samples = Float64[]
    best = Float64[]
    for k in 2:size(duals, 1)
        π = duals[k, :]
        push!(samples, @elapsed(result = solve(engine, π; negative_only = false)))
        push!(best, result.best_reduced_cost)
    end
    @assert best ≈ python.rows[name].best
    rows[name] = (edges = E, median_ms = median_ms(samples))
    @printf("%-9s %9d edges  %8.2f ms\n", name, E, median_ms(samples))
end

# ---- a fleet of 125 vessels ------------------------------------------------------
let name = "fleet"
    m = meta(name)
    graph = Graph(num_vertices = m.num_vertices)
    fuel_limit = load(name, "fuel_limit")
    add_resource!(graph, Resource(:fuel; upper = maximum(fuel_limit)))
    add_edges!(graph, load(name, "source") .+ 1, load(name, "target") .+ 1; cost = load(name, "cost"),
               resources = (fuel = load(name, "fuel"),))
    network = compile(graph)
    port, day, product = load(name, "op_port"), load(name, "op_day"), load(name, "op_product")
    unused = (port .< 0) .| (day .< 0) .| (product .< 0)
    # The Python mapping numbers rows in C order; build the same rows.
    row = [unused[e] ? 0 : (port[e] * m.days + day[e]) * m.products + product[e] + 1 for e in eachindex(port)]
    mapping = IndexedDuals(row, 1.0; num_constraints = m.ports * m.days * m.products + m.vessels)
    fleet = PricingFleet(network; dual_mapping = mapping, algorithm = :rcsp, threads,
                         scheduler = tbb_available() ? :tbb : :threads, cost_update = :indexed)
    n = m.vessels
    fptr, forbidden = load(name, "forbidden_ptr"), load(name, "forbidden") .+ 1
    dptr, discounted = load(name, "discounted_ptr"), load(name, "discounted") .+ 1
    first_row = m.ports * m.days * m.products
    add_vessels!(fleet; source = load(name, "start") .+ 1, target = m.sink + 1,
                 resource_limits = (fuel = fuel_limit,), fixed_cost = load(name, "charter"),
                 fixed_coefficients = [Dict(first_row + v => 1.0) for v in 1:n],
                 cost_offsets = [Dict(e => -m.fee_discount for e in discounted[dptr[v]+1:dptr[v+1]]) for v in 1:n],
                 forbidden_edges = [forbidden[fptr[v]+1:fptr[v+1]] for v in 1:n])
    prepare!(fleet)
    duals = load(name, "duals")
    price(fleet, duals[1, :])   # warm-up
    price_samples, total_samples = Float64[], Float64[]
    for k in 2:size(duals, 1)
        start = time()
        result = price(fleet, duals[k, :])
        priced = time()
        columns(result)
        coefficient_matrix(result)
        done = time()
        push!(price_samples, priced - start)
        push!(total_samples, done - start)
        @assert all_priced_exactly(result)
        @assert result.best_reduced_costs ≈ python.rows[name].best[k-1]
    end
    rows[name] = (edges = num_edges(network), median_ms = median_ms(price_samples),
                  with_columns_median_ms = median_ms(total_samples), threads = threads,
                  scheduler = fleet.scheduler)
    @printf("%-9s %9d edges  %8.2f ms (%.2f ms with columns), %d threads, %s\n", name,
            num_edges(network), median_ms(price_samples), median_ms(total_samples), threads, fleet.scheduler)
end

# ---- side by side -----------------------------------------------------------------
labels = [("dag_100k", "Shortest path on a DAG", "100,002 vertices, 799,400 edges"),
          ("dag_1m", "Shortest path on a DAG", "1,000,002 vertices, 7,999,400 edges"),
          ("reprice", "Re-price with new duals (DAG)", "100,002 vertices, 794,000 edges, 200 master rows"),
          ("fleet", "Price a fleet of 125 vessels (RCSP, $threads threads)", "22,501 vertices, 87,584 edges")]
table = IOBuffer()
println(table, "| task | size | Python | Julia | Julia / Python |")
println(table, "|---|---|---:|---:|---:|")
for (key, task, size) in labels
    p, j = python.rows[key].median_ms, rows[key].median_ms
    @printf(table, "| %s | %s | %.2f ms | %.2f ms | %.2f |\n", task, size, p, j, j / p)
end
markdown = String(take!(table))
println("\n", markdown)
mkpath(RESULTS)
open(io -> JSON3.pretty(io, Dict("rows" => rows, "julia" => string(VERSION),
                                 "tbb" => tbb_version(), "threads" => threads)), joinpath(RESULTS, "julia.json"), "w")
write(joinpath(RESULTS, "comparison.md"), markdown)
