# Port of tests/test_pricing.py. Rows, vertices and edges are 1-based.

using JuMP, HiGHS

"Integer-valued sparse K × E matrix (negative entries included), as a dense matrix."
function random_matrix(rng, num_constraints, num_edges; density = 0.35)
    dense = Float64.(rand(rng, -2:3, num_constraints, num_edges))
    dense[rand(rng, num_constraints, num_edges) .> density] .= 0.0
    return dense
end

"Multiples of 0.5: all reduced costs are exact binary fractions."
random_duals(rng, num_constraints) = rand(rng, -8:8, num_constraints) ./ 2.0

"The source–target pair connected by the most paths."
function busiest_pair(instance)
    best = (1, 1, Vector{Vector{Int}}())
    for source in 1:instance.num_vertices, target in 1:instance.num_vertices
        source == target && continue
        paths = enumerate_paths(instance, source, target)
        length(paths) > length(best[3]) && (best = (source, target, paths))
    end
    return best
end

"c(P) - π' a_P with a_P accumulated edge by edge, independently of the library."
function reference_reduced_cost(instance, matrix, duals, edges)
    cost = sum((instance.cost[e] for e in edges); init = 0.0)
    coefficients = zeros(size(matrix, 1))
    for e in edges
        coefficients .+= matrix[:, e]
    end
    return cost - duals' * coefficients, cost, coefficients
end

"1 → {2, 3} → 4 with one constraint row per intermediate vertex."
function small_pricing()
    graph = Graph(num_vertices = 4)
    add_edges!(graph, [1, 2, 1, 3], [2, 4, 3, 4]; cost = [10.0, 10.0, 12.0, 12.0])
    return compile(graph), sparse([1.0 0 0 0; 0 0 1.0 0])
end

@testset "pricing" begin
    @testset "columns carry original and reduced costs" begin
        network, matrix = small_pricing()
        pricing = PricingEngine(network, 1, 4; algorithm = :dag, dual_matrix = matrix)
        @test pricing.num_constraints == 2
        @test pricing.algorithm === :dag
        @test (pricing.source, pricing.target) == (1, 4)
        @test pricing.network === network
        columns = solve(pricing, [0.0, 30.0]; max_paths = 5, negative_only = true)
        @test length(columns) == 1 && columns.status === :optimal
        column = columns[1]
        @test column.path == [1, 3, 4]
        @test column.edges == [3, 4]
        @test column.nodes == [1, 3, 4]
        @test column.original_cost == 24.0   # the graph's own costs
        @test column.reduced_cost == -6.0    # 24 - 30 * 1
        @test column.resources == NamedTuple()
        @test column.coefficients isa SparseVector && length(column.coefficients) == 2
        @test Vector(column.coefficients) == [0.0, 1.0]
        @test dense_coefficients(column) == [0.0, 1.0]
        @test column.coefficient_indices == [2]
        @test column.coefficient_values == [1.0]
        @test columns.best_reduced_cost == -6.0
    end

    @testset "negative_only filter and certificate" begin
        network, matrix = small_pricing()
        pricing = PricingEngine(network, 1, 4; dual_matrix = matrix)
        nothing_ = solve(pricing, [0.0, 0.0])
        @test isempty(nothing_)
        @test nothing_.status === :optimal          # a path exists; it just does not price out
        @test nothing_.best_reduced_cost == 20.0    # certificate: min reduced cost >= 0
        everything = solve(pricing, [0.0, 0.0]; max_paths = 5, negative_only = false)
        @test [c.reduced_cost for c in everything] == [20.0, 24.0]
        @test isempty(solve(pricing, [20.0, 0.0]))  # exactly zero is not improving
        @test solve(pricing, [20.0, 0.0]).best_reduced_cost == 0.0
        slightly = solve(pricing, [20.0 + 1e-7, 0.0]; tolerance = 1e-6)
        @test isempty(slightly) && slightly.best_reduced_cost ≈ -1e-7
        @test length(solve(pricing, [20.0 + 1e-7, 0.0]; tolerance = 1e-9)) == 1
        @test length(solve(pricing, [20.0 + 1e-7, 0.0]; tolerance = 0.0)) == 1
    end

    @testset "repeated dual updates do not leak state" begin
        network, matrix = small_pricing()
        pricing = PricingEngine(network, 1, 4; dual_matrix = matrix)
        sequence = [[0.0, 0.0], [50.0, 0.0], [0.0, 50.0], [-5.0, 3.0], [50.0, 0.0], [0.0, 0.0]]
        expected = [20.0, -30.0, -26.0, 21.0, -30.0, 20.0]
        for (duals, best) in zip(sequence, expected)
            @test solve(pricing, duals; negative_only = false)[1].reduced_cost == best
        end
        @test edge_cost(network) == [10.0, 10.0, 12.0, 12.0]
        @test solve(network, 1, 4).cost == 20.0
    end

    @testset "dual matrix formats agree ($format)" for format in (:sparse, :dense, :duplicates, :unsorted, :adjoint)
        rng = StableRNG(3)
        instance = random_dag(rng, 9, 24)
        source, target, _ = busiest_pair(instance)
        network = build(instance)
        dense = random_matrix(rng, 6, num_edges(instance))
        matrix = if format === :sparse
            sparse(dense)
        elseif format === :dense
            dense
        elseif format === :duplicates
            # Each entry split into two halves stored separately: duplicates must be summed.
            rows, cols, values = findnz(sparse(dense))
            sparse(vcat(rows, rows), vcat(cols, cols), vcat(values ./ 2, values ./ 2), size(dense)...)
        elseif format === :unsorted
            M = sparse(dense)
            for j in 1:size(M, 2)
                reverse!(view(M.rowval, nzrange(M, j)))
                reverse!(view(M.nzval, nzrange(M, j)))
            end
            M
        else
            sparse(permutedims(dense))'
        end
        pricing = PricingEngine(network, source, target; dual_matrix = matrix)
        @test pricing.num_constraints == 6
        for _ in 1:5
            duals = random_duals(rng, 6)
            column = solve(pricing, duals; negative_only = false)[1]
            reduced, cost, coefficients = reference_reduced_cost(instance, dense, duals, column.edges)
            @test column.reduced_cost == reduced
            @test column.original_cost == cost
            @test dense_coefficients(column) == coefficients
        end
    end

    @testset "the dual matrix is copied" begin
        graph = Graph(num_vertices = 2)
        add_edge!(graph, 1, 2; cost = 5.0)
        matrix = sparse([1.0;;])
        pricing = PricingEngine(compile(graph), 1, 2; dual_matrix = matrix)
        matrix.nzval[1] = 100.0   # later edits by the caller must not change the engine
        @test solve(pricing, [2.0]; negative_only = false)[1].reduced_cost == 3.0
        @test reduced_costs(pricing, [2.0]) == [3.0]
    end

    @testset "dag pricing against enumeration (seed $seed)" for seed in 0:29
        rng = StableRNG(seed)
        n = rand(rng, 4:9)
        instance = random_dag(rng, n, rand(rng, n:3n-1))
        source, target, paths = busiest_pair(instance)
        network = build(instance)
        K = rand(rng, 1:7)
        dense = random_matrix(rng, K, num_edges(instance))
        pricing = PricingEngine(network, source, target; algorithm = :dag, dual_matrix = sparse(dense))
        for _ in 1:6
            duals = random_duals(rng, K)
            reference = sort([reference_reduced_cost(instance, dense, duals, p)[1] for p in paths])
            edge_reduced = reduced_costs(pricing, duals)
            @test edge_reduced == instance.cost .- dense' * duals
            k = rand(rng, 1:length(paths)+2)
            result = solve(pricing, duals; max_paths = k, negative_only = false)
            @test result.status === :optimal
            @test result.best_reduced_cost == reference[1]
            @test [c.reduced_cost for c in result] == reference[1:min(k, end)]
            @test length(unique(c.edges for c in result)) == length(result) == min(k, length(paths))
            for column in result
                @test check_path(instance, column.edges, source, target)
                reduced, cost, coefficients = reference_reduced_cost(instance, dense, duals, column.edges)
                @test column.reduced_cost == reduced
                @test column.original_cost == cost
                @test dense_coefficients(column) == coefficients
                @test Vector(column.coefficients) == coefficients
                @test column.reduced_cost == sum((edge_reduced[e] for e in column.edges); init = 0.0)
                @test issorted(column.coefficient_indices)
            end
            negative = solve(pricing, duals; max_paths = k, negative_only = true)
            @test [c.reduced_cost for c in negative] == [r for r in reference[1:min(k, end)] if r < -1e-9]
            @test negative.best_reduced_cost == reference[1]
        end
    end

    @testset "rcsp pricing against enumeration ($num_resources resources, seed $seed)" for num_resources in 1:2, seed in 0:19
        rng = StableRNG(500 * num_resources + seed)
        n = rand(rng, 4:9)
        instance = random_dag(rng, n, rand(rng, n:3n-1); num_resources, tightness = rand(rng, [0.3, 0.6]))
        source, target, paths = busiest_pair(instance)
        feasible = [p for p in paths if is_feasible(instance, p)]
        network = build(instance)
        K = rand(rng, 1:7)
        dense = random_matrix(rng, K, num_edges(instance))
        pricing = PricingEngine(network, source, target; algorithm = :rcsp, dual_matrix = sparse(dense))
        @test pricing.algorithm === :rcsp
        for _ in 1:6
            duals = random_duals(rng, K)
            result = solve(pricing, duals; negative_only = false)
            if isempty(feasible)
                @test result.status === :infeasible && isempty(result)
                @test result.best_reduced_cost == Inf
                continue
            end
            reference = minimum(reference_reduced_cost(instance, dense, duals, p)[1] for p in feasible)
            @test result.status === :optimal && length(result) == 1
            column = result[1]
            @test check_path(instance, column.edges, source, target)
            @test is_feasible(instance, column.edges)
            reduced, cost, coefficients = reference_reduced_cost(instance, dense, duals, column.edges)
            @test column.reduced_cost == reduced == reference == result.best_reduced_cost
            @test column.original_cost == cost
            @test dense_coefficients(column) == coefficients
            for (name, limit) in instance.upper
                @test column.resources[name] == path_resource(instance, column.edges, name)
                @test column.resources[name] <= limit
            end
            negative = solve(pricing, duals)
            @test length(negative) == (reference < -1e-9 ? 1 : 0)
            @test negative.best_reduced_cost == reference
            @test result.statistics.labels_created >= 1
        end
    end

    @testset "duals change which path is resource-optimal" begin
        graph = Graph(num_vertices = 4)
        add_resource!(graph, Resource(:fuel; upper = 10.0))
        add_edge!(graph, 1, 2; cost = 1.0, resources = (fuel = 6.0,))
        add_edge!(graph, 2, 4; cost = 1.0, resources = (fuel = 6.0,))   # infeasible route, row 1
        add_edge!(graph, 1, 3; cost = 5.0, resources = (fuel = 2.0,))
        add_edge!(graph, 3, 4; cost = 5.0, resources = (fuel = 2.0,))   # feasible route, row 2
        pricing = PricingEngine(compile(graph), 1, 4; dual_matrix = [1.0 0 0 0; 0 0 1.0 0])
        @test pricing.algorithm === :rcsp
        result = solve(pricing, [1000.0, 0.0])
        @test isempty(result) && result.best_reduced_cost == 10.0
        result = solve(pricing, [1000.0, 25.0])
        @test result[1].path == [1, 3, 4]
        @test result[1].reduced_cost == -15.0 && result[1].original_cost == 10.0
        @test result[1].resources == (fuel = 4.0,)
        stats = result.statistics
        @test stats.algorithm === :rcsp && stats.labels_infeasible >= 1
        @test stats.update_time >= 0 && stats.solve_time >= 0 && stats.reconstruction_time >= 0
        @test stats.total_time >= stats.solve_time
    end

    @testset "parallel and duplicate edges are distinct columns" begin
        graph = Graph(num_vertices = 2)
        add_edges!(graph, [1, 1, 1], [2, 2, 2]; cost = [5.0, 5.0, 7.0])
        pricing = PricingEngine(compile(graph), 1, 2; dual_matrix = [1.0 0.0 4.0])
        result = solve(pricing, [1.0]; max_paths = 10, negative_only = false)
        @test [(c.edges, c.reduced_cost) for c in result] == [([3], 3.0), ([1], 4.0), ([2], 5.0)]
        @test [dense_coefficients(c) for c in result] == [[4.0], [1.0], [0.0]]
    end

    @testset "zero cost edges and ties" begin
        graph = Graph(num_vertices = 4)
        add_edges!(graph, [1, 2, 1, 3], [2, 4, 3, 4]; cost = 0.0)
        pricing = PricingEngine(compile(graph), 1, 4; dual_matrix = spzeros(1, 4))
        result = solve(pricing, [3.0]; max_paths = 4, negative_only = false)
        @test [c.reduced_cost for c in result] == [0.0, 0.0]
        @test sort([c.edges for c in result]) == [[1, 2], [3, 4]]
        @test all(isempty(c.coefficient_indices) for c in result)
        @test isempty(solve(pricing, [3.0]; max_paths = 4))
    end

    @testset "fixed cost and fixed coefficients" begin
        graph = Graph(num_vertices = 3)
        add_edges!(graph, [1, 2], [2, 3]; cost = [4.0, 6.0])
        network = compile(graph)
        # Row 1: covering constraint touched by edge 1. Row 2: convexity row of this vehicle.
        matrix = [1.0 0.0; 0.0 0.0]
        for fixed in ([0.0, 1.0], Dict(2 => 1.0), sparsevec([2], [1.0], 2))
            pricing = PricingEngine(network, 1, 3; dual_matrix = matrix, fixed_cost = 100.0,
                                    fixed_coefficients = fixed)
            @test pricing.fixed_cost == 100.0
            column = solve(pricing, [7.0, 90.0]; negative_only = false)[1]
            @test column.original_cost == 110.0   # 100 + 4 + 6
            @test dense_coefficients(column) == [1.0, 1.0]
            @test column.reduced_cost == 110.0 - 7.0 - 90.0
            @test column.reduced_cost == column.original_cost - [7.0, 90.0]' * dense_coefficients(column)
            @test isempty(solve(pricing, [7.0, 90.0]))      # the fixed terms take part in the sign test
            @test length(solve(pricing, [7.0, 110.0])) == 1
        end
        pricing = PricingEngine(network, 1, 3; dual_matrix = matrix, fixed_coefficients = Dict(1 => 2.0))
        column = solve(pricing, [1.0, 0.0]; negative_only = false)[1]
        @test dense_coefficients(column) == [3.0, 0.0] && column.reduced_cost == 7.0
    end

    @testset "engine without a dual matrix" begin
        graph = Graph(num_vertices = 2)
        add_edge!(graph, 1, 2; cost = 4.0)
        network = compile(graph)
        plain = PricingEngine(network, 1, 2)
        @test plain.num_constraints == 0
        @test solve(plain, Float64[]; negative_only = false)[1].reduced_cost == 4.0
        convexity = PricingEngine(network, 1, 2; fixed_coefficients = [1.0])
        @test convexity.num_constraints == 1
        @test solve(convexity, [10.0])[1].reduced_cost == -6.0
    end

    @testset "unreachable and infeasible pricing problems" begin
        graph = Graph(num_vertices = 4)
        add_resource!(graph, Resource(:fuel; upper = 1.0))
        add_edge!(graph, 1, 2; cost = 1.0, resources = (fuel = 2.0,))
        add_edge!(graph, 3, 4; cost = 1.0)
        network = compile(graph)
        matrix = spzeros(3, 2)
        unreachable = PricingEngine(network, 1, 4; dual_matrix = matrix)
        @test !is_target_reachable(unreachable)
        @test num_active_edges(unreachable) == 0
        result = solve(unreachable, ones(3); negative_only = false)
        @test result.status === :unreachable && isempty(result)
        @test result.best_reduced_cost == Inf
        infeasible = PricingEngine(network, 1, 2; dual_matrix = matrix)
        @test is_target_reachable(infeasible)
        result = solve(infeasible, ones(3); negative_only = false)
        @test result.status === :infeasible && isempty(result)
    end

    @testset "engines prune to the relevant subgraph" begin
        graph = Graph(num_vertices = 12)
        add_edges!(graph, 1:9, 2:10; cost = 1.0)
        add_edges!(graph, [4, 11], [11, 12]; cost = 1.0)
        pricing = PricingEngine(compile(graph), 3, 7)
        @test num_active_vertices(pricing) == 5   # 3, 4, 5, 6, 7
        @test num_active_edges(pricing) == 4
        @test solve(pricing, Float64[]; negative_only = false)[1].path == [3, 4, 5, 6, 7]
        @test occursin("active_edges=4/11", sprint(show, pricing))
    end

    @testset "source equals target" begin
        graph = Graph(num_vertices = 2)
        add_edge!(graph, 1, 2; cost = 1.0)
        pricing = PricingEngine(compile(graph), 1, 1; fixed_cost = 3.0, fixed_coefficients = [1.0])
        @test length(solve(pricing, [5.0]; negative_only = false)) == 1
        column = solve(pricing, [5.0])[1]
        @test isempty(column.edges) && column.path == [1]
        @test column.original_cost == 3.0 && column.reduced_cost == -2.0
    end

    @testset "state-space columns decode paths" begin
        states = StateSpace(day = 1:3, port = ["A", "B"])
        graph = Graph(states)
        visit = add_edge!(graph, (1, "A"), (2, "B"); cost = 5.0)
        add_edge!(graph, (2, "B"), (3, "A"); cost = 5.0)
        add_edge!(graph, (1, "A"), (3, "A"); cost = 9.0)
        network = compile(graph)
        matrix = sparse([1], [visit], [1.0], 1, num_edges(network))
        pricing = PricingEngine(network, (1, "A"), (3, "A"); dual_matrix = matrix, name = "vessel-1")
        @test pricing.name == "vessel-1" && occursin("vessel-1", sprint(show, pricing))
        column = solve(pricing, [4.0]; negative_only = false)[1]
        @test column.path == [(1, "A"), (2, "B"), (3, "A")]
        @test column.reduced_cost == 6.0
    end

    @testset "multiple paths with rcsp are not implemented" begin
        graph = Graph(num_vertices = 3)
        add_resource!(graph, Resource(:fuel; upper = 5.0))
        add_edges!(graph, [1, 2], [2, 3]; cost = 1.0, resources = (fuel = 1.0,))
        network = compile(graph)
        pricing = PricingEngine(network, 1, 3; algorithm = :rcsp)
        error = try solve(pricing, Float64[]; max_paths = 2) catch e; e end
        @test error isa NotImplementedError && occursin("max_paths > 1", error.message)
        @test length(solve(pricing, Float64[]; max_paths = 1, negative_only = false)) == 1
        relaxed = PricingEngine(network, 1, 3; algorithm = :dag, unconstrained = true)
        @test length(solve(relaxed, Float64[]; max_paths = 2, negative_only = false)) == 1
        @test_throws ArgumentError PricingEngine(network, 1, 3; algorithm = :dag)
    end

    @testset "invalid engine construction" begin
        network, matrix = small_pricing()
        @test_throws ArgumentError PricingEngine(Graph(num_vertices = 2), 1, 2)
        @test_throws MethodError PricingEngine("network", 1, 2)
        @test_throws ArgumentError PricingEngine(network, 1, 4; dual_matrix = spzeros(2, 5))
        @test_throws ArgumentError PricingEngine(network, 1, 4; dual_matrix = sparse(matrix'))
        @test_throws ArgumentError PricingEngine(network, 1, 4; dual_matrix = zeros(4))
        @test_throws ArgumentError PricingEngine(network, 1, 4; dual_matrix = "matrix")
        for bad in (NaN, Inf)
            dense = zeros(2, 4)
            dense[2, 3] = bad
            @test_throws ArgumentError PricingEngine(network, 1, 4; dual_matrix = dense)
        end
        @test_throws InvalidStateError PricingEngine(network, 1, 10; dual_matrix = matrix)
        @test_throws ArgumentError PricingEngine(network, 1, 4; algorithm = :astar, dual_matrix = matrix)
        @test_throws ArgumentError PricingEngine(network, 1, 4; dual_matrix = matrix, fixed_cost = Inf)
        @test_throws TypeError PricingEngine(network, 1, 4; dual_matrix = matrix, fixed_cost = "free")
        @test_throws ArgumentError PricingEngine(network, 1, 4; dual_matrix = matrix, fixed_coefficients = [1.0, 2.0, 3.0])
        @test_throws ArgumentError PricingEngine(network, 1, 4; dual_matrix = matrix, fixed_coefficients = Dict(3 => 1.0))
        @test_throws ArgumentError PricingEngine(network, 1, 4; dual_matrix = matrix, fixed_coefficients = [1.0, NaN])
        @test_throws ArgumentError PricingEngine(network, 1, 4; dual_matrix = matrix, dominance_tolerance = -1.0)
    end

    @testset "invalid solve arguments" begin
        network, matrix = small_pricing()
        pricing = PricingEngine(network, 1, 4; dual_matrix = matrix)
        @test_throws ArgumentError solve(pricing, [1.0, 2.0, 3.0])
        @test_throws ArgumentError solve(pricing, [1.0])
        @test_throws ArgumentError solve(pricing, zeros(2, 1))
        @test_throws ArgumentError solve(pricing, ["a", "b"])
        for bad in (NaN, Inf, -Inf)
            @test_throws ArgumentError solve(pricing, [0.0, bad])
        end
        @test_throws ArgumentError solve(pricing, [0.0, 0.0]; max_paths = 0)
        @test_throws TypeError solve(pricing, [0.0, 0.0]; max_paths = 1.5)
        @test_throws ArgumentError solve(pricing, [0.0, 0.0]; tolerance = -1e-9)
        @test_throws ArgumentError solve(pricing, [0.0, 0.0]; tolerance = NaN)
        @test solve(pricing, [50.0, 0.0])[1].reduced_cost == -30.0   # a failed call leaves it usable
    end

    # ---------------------------------------------------- column generation

    "Tasks in a fixed order; a route is an increasing subsequence within capacity."
    function routing_instance(seed; num_tasks = 7, capacity = 3.0)
        rng = StableRNG(seed)
        source, sink = 1, num_tasks + 2
        sources, targets, costs, load = Int[], Int[], Float64[], Float64[]
        for task in 2:num_tasks+1
            append!(sources, [source, task]); append!(targets, [task, sink])
            append!(costs, [rand(rng, 5:14), rand(rng, 5:14)]); append!(load, [1.0, 0.0])
            for later in task+1:num_tasks+1
                push!(sources, task); push!(targets, later)
                push!(costs, rand(rng, 1:7)); push!(load, 1.0)
            end
        end
        instance = Instance(num_tasks + 2, sources, targets, costs, Dict(:load => load),
                            Dict(:load => capacity))
        # Row k is covered by every edge that enters task k + 1.
        entering = [(t - 1, e) for (e, t) in enumerate(targets) if t != sink]
        matrix = sparse(first.(entering), last.(entering), 1.0, num_tasks, length(sources))
        return instance, matrix, source, sink
    end

    "min c'x  s.t.  A x >= 1, x >= 0. Returns (objective, duals of the >= rows)."
    function solve_covering_lp(costs, columns, num_rows)
        A = reduce(hcat, columns)
        model = Model(HiGHS.Optimizer)
        set_silent(model)
        @variable(model, x[1:length(costs)] >= 0)
        @constraint(model, cover, A * x .>= 1)
        @objective(model, Min, costs' * x)
        optimize!(model)
        @assert termination_status(model) == MOI.OPTIMAL
        return objective_value(model), dual.(cover)
    end

    @testset "column generation reaches the LP optimum (seed $seed)" for seed in 0:5
        instance, matrix, source, sink = routing_instance(seed)
        num_rows = size(matrix, 1)
        pricing = PricingEngine(build(instance), source, sink; algorithm = :rcsp, dual_matrix = matrix)
        dense = Matrix(matrix)
        all_paths = [p for p in enumerate_paths(instance, source, sink) if is_feasible(instance, p)]
        expected, _ = solve_covering_lp([path_cost(instance, p) for p in all_paths],
                                         [vec(sum(dense[:, p]; dims = 2)) for p in all_paths], num_rows)
        costs = fill(1e4, num_rows)   # expensive artificial columns
        columns = [Vector{Float64}(I[1:num_rows, k]) for k in 1:num_rows]
        objective = Inf
        converged_ = false
        for _ in 1:200
            objective, duals = solve_covering_lp(costs, columns, num_rows)
            priced = solve(pricing, duals; tolerance = 1e-7)
            if isempty(priced)
                @test priced.best_reduced_cost >= -1e-7   # the certificate
                converged_ = true
                break
            end
            column = priced[1]
            @test column.reduced_cost ≈ column.original_cost - duals' * dense_coefficients(column) atol = 1e-9
            push!(costs, column.original_cost)
            push!(columns, dense_coefficients(column))
        end
        @test converged_
        @test objective ≈ expected rtol = 1e-7 atol = 1e-7
        @test 0 < length(columns) - num_rows < length(all_paths)
    end
end
