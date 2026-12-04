# The conventions of docs/concepts/guarantees.md of the Python package, checked
# against a JuMP + HiGHS master: dual signs, reduced costs and the Lagrangian
# bound of column generation.

using JuMP, HiGHS

# Every path between two vertices of a small DAG, as master columns.
function all_paths_master(seed)
    rng = StableRNG(seed)
    instance = random_dag(rng, 8, 22; cost_low = 1, cost_high = 9)
    source, target, paths = busiest_pair(instance)
    network = build(instance)
    return instance, network, source, target, paths
end

@testset "guarantees" begin
    @testset "dual signs and reduced costs match JuMP (seed $seed)" for seed in 0:5
        instance, network, source, target, paths = all_paths_master(seed)
        E = num_edges(instance)
        rng = StableRNG(100 + seed)
        # Three rows, one of each sense, on random edges.
        A = zeros(3, E)
        for k in 1:3, e in randperm(rng, E)[1:4]
            A[k, e] = 1.0
        end
        cost(p) = path_cost(instance, p)
        a(p) = vec(sum(A[:, p]; dims = 2))
        model = Model(HiGHS.Optimizer)
        set_silent(model)
        @variable(model, x[1:length(paths)] >= 0)
        @variable(model, slack[1:3] >= 0)   # keeps every row feasible
        @constraint(model, ge, sum(a(p)[1] * x[i] for (i, p) in enumerate(paths)) + slack[1] >= 1)
        @constraint(model, le, sum(a(p)[2] * x[i] for (i, p) in enumerate(paths)) - slack[2] <= 0.5)
        @constraint(model, eq, sum(x) == 1)
        @objective(model, Min, sum(cost(p) * x[i] for (i, p) in enumerate(paths)) + 100 * sum(slack))
        optimize!(model)
        @test termination_status(model) == MOI.OPTIMAL
        π = [dual(ge), dual(le), dual(eq)]
        # The signs the documentation promises for a minimisation master.
        @test π[1] >= -1e-9
        @test π[2] <= 1e-9
        # Row 3 is the convexity row: every path has coefficient 1 in it.
        B = vcat(A[1:2, :], zeros(1, E))
        engine = PricingEngine(network, source, target; algorithm = :dag, dual_matrix = B,
                               fixed_coefficients = [0.0, 0.0, 1.0])
        result = solve(engine, π; max_paths = length(paths) + 5, negative_only = false)
        by_edges = Dict(c.edges => c for c in result)
        @test length(by_edges) == length(paths)
        for (i, p) in enumerate(paths)
            # c_P - π' a_P is JuMP's reduced cost of the column.
            @test by_edges[p].reduced_cost ≈ reduced_cost(x[i]) atol = 1e-7
        end
        # At an LP optimum no column prices out: the certificate holds.
        @test result.best_reduced_cost >= -1e-7
    end

    @testset "z_RMP + Σ min(0, c̄*) is a lower bound (seed $seed)" for seed in 0:5
        rng = StableRNG(200 + seed)
        instance = random_dag(rng, 9, 26; cost_low = 1, cost_high = 9)
        network = build(instance)
        E = num_edges(instance)
        source, target, paths = busiest_pair(instance)
        # Two subproblems on the same network: vehicle 1 and vehicle 2 (dearer),
        # each with a convexity row, and three covering rows.
        K = 3
        A = zeros(K, E)
        for k in 1:K, e in randperm(rng, E)[1:6]
            A[k, e] = 1.0
        end
        hire = [0.0, 3.0]
        rows = K + 2
        dual_matrix = vcat(A, zeros(2, E))
        engines = [PricingEngine(network, source, target; algorithm = :dag, dual_matrix,
                                 fixed_cost = hire[v], fixed_coefficients = Dict(K + v => 1.0))
                   for v in 1:2]
        function master(columns, costs)
            model = Model(HiGHS.Optimizer)
            set_silent(model)
            @variable(model, x[1:length(costs)] >= 0)
            @variable(model, s[1:K] >= 0)
            M = reduce(hcat, columns)
            @constraint(model, cover[k = 1:K], sum(M[k, j] * x[j] for j in eachindex(costs)) + s[k] >= 1)
            @constraint(model, convex[v = 1:2], sum(M[K + v, j] * x[j] for j in eachindex(costs)) == 1)
            @objective(model, Min, costs' * x + 50 * sum(s))
            optimize!(model)
            return objective_value(model), vcat(dual.(cover), dual.(convex))
        end
        # The full master over every path of both vehicles.
        everything = [(v, p) for v in 1:2 for p in paths]
        col(v, p) = vcat(vec(sum(A[:, p]; dims = 2)), [v == 1, v == 2])
        z_star, _ = master([col(v, p) for (v, p) in everything],
                           [hire[v] + path_cost(instance, p) for (v, p) in everything])
        # Restricted masters with one column per vehicle, then column generation.
        columns = [col(v, paths[1]) for v in 1:2]
        costs = [hire[v] + path_cost(instance, paths[1]) for v in 1:2]
        for _ in 1:50
            z, π = master(columns, costs)
            results = [solve(e, π; negative_only = false) for e in engines]
            bound = z + sum(min(0.0, r.best_reduced_cost) for r in results)
            @test bound <= z_star + 1e-7
            @test z >= z_star - 1e-7
            all(r.best_reduced_cost >= -1e-9 for r in results) && (@test z ≈ z_star atol = 1e-7; break)
            for r in results, c in r
                c.reduced_cost < -1e-9 || continue
                push!(columns, dense_coefficients(c))
                push!(costs, c.original_cost)
            end
        end
    end

    @testset "fleet reduced costs follow the documented formula" begin
        # c̄_{v,e} = c_e + o_{v,e} - Σ_k π_k (A_ke + B_{v,ke})
        graph = Graph(num_vertices = 3)
        add_edges!(graph, [1, 2], [2, 3]; cost = [4.0, 6.0])
        network = compile(graph)
        A = [1.0 0.0; 0.0 1.0]
        B = [0.0 2.0; 0.0 0.0]
        fleet = PricingFleet(network; dual_matrix = A)
        add_vessels!(fleet; source = 1, target = 3, cost_offsets = [Dict(1 => 0.5)],
                     edge_coefficients = [B], fixed_cost = 1.0, fixed_coefficients = [Dict(2 => 1.0)])
        π = [3.0, -2.0]
        column = columns(price(fleet, π; negative_only = false))[1]
        expected = (4.0 + 0.5 - 3.0) + (6.0 - (-2.0) * (1.0) - 3.0 * 2.0) + (1.0 - (-2.0) * 1.0)
        @test column.reduced_cost == expected
        @test column.original_cost == 1.0 + 4.0 + 0.5 + 6.0
        @test dense_coefficients(column) == [1.0 + 2.0, 1.0 + 1.0]
    end
end
