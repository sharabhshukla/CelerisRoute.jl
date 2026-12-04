# The solver-neutral layer: VariableLink and price(fleet, vessel, d̄), checked
# against brute-force enumeration with random link matrices and random
# variable reduced costs.

function neutral_case(seed; num_vessels = 6, num_resources = 1, num_variables = 5)
    rng = StableRNG(seed)
    instance = random_dag(rng, 11, 40; num_resources, tightness = 0.8)
    network = build(instance)
    E = num_edges(instance)
    # A random link: every edge touches up to two variables; variable 1 carries the edge costs.
    link = VariableLink(network)
    for e in 1:E
        link!(link, e, :routecost, (), edge_cost(network, e))
        for _ in 1:rand(rng, 0:2)
            link!(link, e, :x, (rand(rng, 1:num_variables - 1),), rand(rng, -2:3))
        end
    end
    finalize!(link)
    rank = invperm(topological_order(network))
    pairs = [(rand(rng, 1:11), rand(rng, 1:11)) for _ in 1:num_vessels]
    pairs = [rank[a] <= rank[b] ? (a, b) : (b, a) for (a, b) in pairs]
    offsets = [Dict(e => Float64(rand(rng, -3:3)) for e in randperm(rng, E)[1:3]) for _ in 1:num_vessels]
    forbidden = [randperm(rng, E)[1:2] for _ in 1:num_vessels]
    limits = isempty(instance.upper) ? nothing :
             Dict(name => floor.(upper .* (0.3 .+ 0.7 .* rand(rng, num_vessels))) for (name, upper) in instance.upper)
    return (; rng, instance, network, link, pairs, offsets, forbidden, limits)
end

function neutral_fleet(c; algorithm = :rcsp)
    fleet = PricingFleet(c.network; num_constraints = 2, algorithm,
                         unconstrained = algorithm === :dag && !isempty(c.instance.upper))
    add_vessels!(fleet; ids = ["n$v" for v in eachindex(c.pairs)], source = first.(c.pairs),
                 target = last.(c.pairs), cost_offsets = c.offsets, forbidden_edges = c.forbidden,
                 resource_limits = algorithm === :rcsp ? c.limits : nothing,
                 fixed_cost = 7.0, fixed_coefficients = [Dict(2 => 1.0) for _ in c.pairs])
    return fleet
end

function neutral_expected(c, v, edge_costs, algorithm, extra)
    removed = union(Set(c.forbidden[v]), extra)
    paths = [p for p in enumerate_paths(c.instance, c.pairs[v]...) if isdisjoint(removed, p)]
    isempty(paths) && return :unreachable, Float64[], []
    if algorithm === :rcsp && c.limits !== nothing
        ok(p) = all(begin
            total = 0.0
            all(e -> (total += c.instance.resources[name][e]) <= c.limits[name][v], p)
        end for name in keys(c.limits))
        paths = filter(ok, paths)
        isempty(paths) && return :infeasible, Float64[], []
    end
    scored = sort([(sum((edge_costs[e] + get(c.offsets[v], e, 0.0) for e in p); init = 0.0), p) for p in paths])
    return :optimal, first.(scored), last.(scored)
end

@testset "solver-neutral layer" begin
    @testset "VariableLink" begin
        graph = Graph(num_vertices = 3)
        add_edges!(graph, [1, 2, 1], [2, 3, 3]; cost = [1.0, 2.0, 5.0])
        network = compile(graph)
        link = VariableLink(network)
        link!(link, 1, :load, ("A", 1), 3.0)
        link!(link, 2, :load, ("B", 2), 4.0)
        link!(link, 2, :load, ("B", 2), 1.0)   # adds up
        for e in 1:3
            link!(link, e, :routecost, (), edge_cost(network, e))
        end
        add_variable!(link, :unused, 7)
        @test_throws ArgumentError edge_reduced_costs(link, zeros(4))   # not finalized
        finalize!(link)
        @test keys(link) == [(:load, ("A", 1)), (:load, ("B", 2)), (:routecost, ()), (:unused, (7,))]
        @test length(link) == CelerisRoute.num_variables(link) == 4
        @test Matrix(matrix(link)) == [3.0 0 0; 0 5.0 0; 1.0 2.0 5.0; 0 0 0]
        @test variable_index(link, :load, ("B", 2)) == 2
        @test variable_index(link, :unused, 7) == 4
        d̄ = [1.0, -1.0, 1.0, 9.0]
        @test edge_reduced_costs(link, d̄) == [4.0, -3.0, 5.0]
        @test variable_values(link, [1, 2]) == sparsevec([1, 2, 3], [3.0, 5.0, 3.0], 4)
        @test_throws ArgumentError link!(link, 1, :late, (), 1.0)
        @test_throws ArgumentError edge_reduced_costs(link, zeros(3))
        @test_throws ArgumentError link!(VariableLink(network), 4, :x, (), 1.0)
        @test_throws ArgumentError link!(VariableLink(network), 1, :x, (), NaN)

        fleet = PricingFleet(network; num_constraints = 0)
        add_vessels!(fleet; source = 1, target = 3)
        result = price(fleet, 1, d̄; link, negative_only = false)
        @test result.status === :optimal && result.exact
        @test result.best_reduced_cost == result.lower_bound == 1.0   # 4 - 3 beats 5
        column = result[1]
        @test column.edges == [1, 2]
        @test column.reduced_cost == 1.0
        @test column.values == sparsevec([1, 2, 3], [3.0, 5.0, 3.0], 4)
        @test column.original_cost == 3.0
        @test column.vessel == 1 && column.vessel_index == 1
        other = VariableLink(compile(graph))
        finalize!(other)
        @test_throws ArgumentError price(fleet, 1, Float64[]; link = other)
    end

    @testset "price against brute force ($algorithm, seed $seed)" for algorithm in (:rcsp, :dag), seed in 0:9
        c = neutral_case(seed)
        fleet = neutral_fleet(c; algorithm)
        V = length(c.link)
        for v in eachindex(c.pairs), exclude_fixed in (true, false)
            d̄ = Float64.(rand(c.rng, -4:4, V))
            d̄[variable_index(c.link, :routecost)] = 1.0
            extra = randperm(c.rng, num_edges(c.instance))[1:rand(c.rng, 0:2)]
            edge_costs = matrix(c.link)' * d̄
            result = price(fleet, v, d̄; link = c.link, forbidden_edges = extra, negative_only = false,
                           exclude_fixed)
            status, costs, paths = neutral_expected(c, v, edge_costs, algorithm, extra)
            fixed = exclude_fixed ? 0.0 : 7.0   # no dual update yet: the convexity row is priced at 0
            @test result.status === status
            @test result.exact
            if status !== :optimal
                @test result.lower_bound == result.best_reduced_cost == Inf && isempty(result)
                continue
            end
            @test result.best_reduced_cost ≈ fixed + costs[1]
            @test result.lower_bound == result.best_reduced_cost
            column = result[1]
            @test column.edges in [p for (x, p) in zip(costs, paths) if x ≈ costs[1]]
            @test column.reduced_cost ≈ fixed + costs[1]
            @test Vector(column.values) ≈ matrix(c.link) * [count(==(e), column.edges) for e in 1:num_edges(c.instance)]
            # Without a link: the same edge costs give the same answer.
            raw = price(fleet, v, edge_costs; forbidden_edges = extra, negative_only = false, exclude_fixed)
            @test raw.best_reduced_cost == result.best_reduced_cost
            @test raw[1].values === nothing
        end
    end

    @testset "interrupted pricing keeps a valid lower bound (seed $seed)" for seed in 0:4
        c = neutral_case(seed; num_resources = 2)
        fleet = neutral_fleet(c)
        for v in eachindex(c.pairs)
            d̄ = Float64.(rand(c.rng, -4:4, length(c.link)))
            edge_costs = matrix(c.link)' * d̄
            result = price(fleet, v, d̄; link = c.link, time_limit = 0.0, exclude_fixed = true, negative_only = false)
            status, costs, _ = neutral_expected(c, v, edge_costs, :rcsp, Int[])
            if status === :unreachable
                @test result.status === :unreachable && result.exact
                continue
            end
            @test result.status === :interrupted && !result.exact
            @test isnan(result.best_reduced_cost) && isempty(result)
            @test result.lower_bound <= (isempty(costs) ? Inf : costs[1])
        end
    end

    @testset "parallel tasks on different vessels" begin
        c = neutral_case(3; num_vessels = 16)
        fleet = neutral_fleet(c)
        d̄s = [Float64.(rand(c.rng, -4:4, length(c.link))) for _ in c.pairs]
        serial = [price(fleet, v, d̄s[v]; link = c.link, negative_only = false) for v in eachindex(c.pairs)]
        tasks = [Threads.@spawn price(fleet, v, d̄s[v]; link = c.link, negative_only = false) for v in eachindex(c.pairs)]
        for (a, t) in zip(serial, tasks)
            b = fetch(t)
            @test isequal((a.status, a.best_reduced_cost, [x.edges for x in a]),
                          (b.status, b.best_reduced_cost, [x.edges for x in b]))
        end
    end

    @testset "invalid arguments" begin
        c = neutral_case(1)
        fleet = neutral_fleet(c)
        V, E = length(c.link), num_edges(c.instance)
        @test_throws ArgumentError price(fleet, 1, zeros(V - 1); link = c.link)
        @test_throws ArgumentError price(fleet, 1, zeros(E - 1))
        @test_throws ArgumentError price(fleet, 99, zeros(E))
        @test_throws ArgumentError price(fleet, 1, zeros(E); forbidden_edges = [E + 1])
        @test_throws ArgumentError price(fleet, 1, fill(NaN, E))
        @test_throws NotImplementedError price(fleet, 1, zeros(E); max_paths = 2)
        @test_throws ArgumentError price(fleet, 1, zeros(E); time_limit = -1)
    end
end
