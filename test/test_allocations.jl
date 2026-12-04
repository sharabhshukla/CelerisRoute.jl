# After warm-up, re-pricing allocates only the result objects: the amount does
# not grow with the size of the network, and stays below a small bound.
#
# The bound (8 KiB for a one-column result; measured 0.8 KiB on 72 edges and
# 2.4 KiB on 318,000 edges, where the path is 40 times longer) covers the PricingResult, its
# Column, the column's edge, resource and coefficient vectors, the statistics,
# the NamedTuple of resources, and the Refs used to read the native result.

function layered(layers, width; seed = 1)
    rng = StableRNG(seed)
    n = layers * width + 2
    sources, targets = Int[], Int[]
    for j in 1:width
        push!(sources, n - 1); push!(targets, j)
        push!(sources, (layers - 1) * width + j); push!(targets, n)
    end
    for layer in 0:layers-2, a in 1:width, b in 1:width
        push!(sources, layer * width + a); push!(targets, (layer + 1) * width + b)
    end
    graph = Graph(num_vertices = n)
    add_edges!(graph, sources, targets; cost = rand(rng, length(sources)))
    network = compile(graph)
    A = sparse(rand(rng, 1:4, num_edges(network)), 1:num_edges(network), 1.0, 4, num_edges(network))
    return network, A, n - 1, n
end

function measure(f, repeats = 5)
    f()   # warm-up: compilation and native workspaces
    return minimum(@allocated(f()) for _ in 1:repeats)
end

@testset "allocations" begin
    small = layered(5, 4)
    large = layered(200, 40)   # about 320,000 edges
    duals = [1.0, 2.0, 3.0, 4.0]

    engine_bytes = map((small, large)) do (network, A, s, t)
        engine = PricingEngine(network, s, t; dual_matrix = A)
        measure(() -> solve(engine, duals; negative_only = false))
    end
    @test engine_bytes[1] < 8 * 1024
    # The path of the large network is 40 times longer; its result vectors
    # grow by a few hundred bytes, nothing else does.
    @test engine_bytes[2] - engine_bytes[1] < 4 * 1024

    fleet_bytes = map((small, large)) do (network, A, s, t)
        fleet = PricingFleet(network; dual_matrix = A, threads = 1)
        add_vessels!(fleet; source = s, target = t)
        prepare!(fleet)
        measure(() -> price(fleet, duals; negative_only = false))
    end
    @test fleet_bytes[1] < 8 * 1024
    @test fleet_bytes[2] - fleet_bytes[1] < 8 * 1024
end
