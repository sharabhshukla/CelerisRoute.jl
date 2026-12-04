# Port of tests/test_dag.py.

function build_edges(num_vertices, edges)
    graph = Graph(num_vertices = num_vertices)
    for (source, target, cost) in edges
        add_edge!(graph, source, target; cost)
    end
    return compile(graph)
end

@testset "dag" begin
    @testset "single edge path" begin
        network = build_edges(2, [(1, 2, 4.5)])
        solution = solve(network, 1, 2; algorithm = :dag)
        @test solution.status === :optimal
        @test solution.found
        @test solution.cost == 4.5
        @test solution.edges == [1]
        @test solution.nodes == [1, 2]
        @test solution.path == [1, 2]
        @test solution.resources == NamedTuple()
        @test solution.statistics.algorithm === :dag
        @test solution.statistics.solve_time >= 0.0
    end

    @testset "source equals target" begin
        network = build_edges(3, [(1, 2, 1.0), (2, 3, 1.0)])
        solution = solve(network, 2, 2)
        @test solution.status === :optimal
        @test solution.cost == 0.0
        @test isempty(solution.edges)
        @test solution.path == [2]
    end

    @testset "multiple competing paths" begin
        network = build_edges(5, [(1, 2, 2.0), (2, 5, 9.0), (1, 3, 5.0), (3, 5, 5.0), (1, 4, 6.0),
                                  (4, 5, 1.0), (1, 5, 8.0)])
        solution = solve(network, 1, 5)
        @test solution.cost == 7.0
        @test solution.edges == [5, 6]
        @test solution.path == [1, 4, 5]
    end

    @testset "negative cost edges" begin
        # The greedy first step (1 → 2, cost 1) is wrong; the negative edge wins.
        network = build_edges(4, [(1, 2, 1.0), (2, 4, 1.0), (1, 3, 10.0), (3, 4, -12.0)])
        solution = solve(network, 1, 4)
        @test solution.cost == -2.0
        @test solution.path == [1, 3, 4]
        @test solve(build_edges(3, [(1, 2, -1.0), (2, 3, -2.5), (1, 3, -3.0)]), 1, 3).cost == -3.5
    end

    @testset "unreachable target" begin
        network = build_edges(4, [(1, 2, 1.0), (3, 4, 1.0)])
        solution = solve(network, 1, 4)
        @test solution.status === :unreachable
        @test !solution.found
        @test solution.cost == Inf
        @test isempty(solution.edges) && isempty(solution.nodes)
        @test solution.path == []
        @test solution.resources == NamedTuple()
        @test solve(network, 2, 1).status === :unreachable   # reachability is directional
    end

    @testset "parallel edges pick the cheapest" begin
        network = build_edges(3, [(1, 2, 5.0), (1, 2, 2.0), (1, 2, 3.0), (2, 3, 4.0), (2, 3, 1.0)])
        solution = solve(network, 1, 3)
        @test solution.cost == 3.0
        @test solution.edges == [2, 5]   # the edge ids, not just the vertices
    end

    @testset "zero cost and equal cost paths" begin
        network = build_edges(4, [(1, 2, 0.0), (2, 4, 0.0), (1, 3, 0.0), (3, 4, 0.0), (1, 4, 0.0)])
        solution = solve(network, 1, 4)
        @test solution.cost == 0.0
        @test solution.edges in ([1, 2], [3, 4], [5])
        @test all(solve(network, 1, 4).edges == solution.edges for _ in 1:5)   # deterministic ties
    end

    @testset "duplicate edges" begin
        solution = solve(build_edges(2, [(1, 2, 2.0), (1, 2, 2.0)]), 1, 2)
        @test solution.cost == 2.0 && solution.edges in ([1], [2])
    end

    @testset "path through a state space" begin
        states = StateSpace(day = 1:4, port = ["A", "B"])
        graph = Graph(states)
        for day in 1:3
            add_edge!(graph, (day, "A"), (day + 1, "A"); cost = 1.0)    # wait at A
            add_edge!(graph, (day, "A"), (day + 1, "B"); cost = 0.25)   # sail A → B
            add_edge!(graph, (day, "B"), (day + 1, "B"); cost = 1.0)    # wait at B
        end
        solution = shortest_path(compile(graph), (1, "A"), (4, "B"))
        @test solution.cost == 2.25
        @test solution.path == [(1, "A"), (2, "B"), (3, "B"), (4, "B")]
        @test solution.nodes == [id(states, s) for s in solution.path]
    end

    @testset "repeated solves are independent" begin
        rng = StableRNG(5)
        instance = random_dag(rng, 30, 120)
        network = build(instance)
        pairs = [(rand(rng, 1:30), rand(rng, 1:30)) for _ in 1:40]
        first = [(solve(network, a, b).status, solve(network, a, b).cost) for (a, b) in pairs]
        for index in repeat(randperm(rng, length(pairs)), 2)
            a, b = pairs[index]
            solution = solve(network, a, b)
            @test (solution.status, solution.cost) == first[index]
        end
    end

    @testset "shortest_path reuses networks and accepts graphs" begin
        graph = Graph(num_vertices = 3)
        add_edge!(graph, 1, 2; cost = 1.0)
        add_edge!(graph, 2, 3; cost = 1.0)
        @test shortest_path(compile(graph), 1, 3).cost == 2.0
        @test shortest_path(graph, 1, 3).cost == 2.0   # compiled on the fly
    end

    @testset "dag refuses to silently ignore resource bounds" begin
        graph = Graph(num_vertices = 3)
        add_resource!(graph, Resource(:fuel; upper = 5.0))
        add_edge!(graph, 1, 2; cost = 1.0, resources = (fuel = 4.0,))
        add_edge!(graph, 2, 3; cost = 1.0, resources = (fuel = 4.0,))
        add_edge!(graph, 1, 3; cost = 9.0, resources = (fuel = 1.0,))
        network = compile(graph)
        message(f) = try
            f(); ""
        catch e
            sprint(showerror, e)
        end
        @test occursin("unconstrained = true", message(() -> solve(network, 1, 3; algorithm = :dag)))
        @test occursin("unconstrained = true", message(() -> shortest_path(network, 1, 3)))
        @test occursin("contradicts", message(() -> solve(network, 1, 3; algorithm = :rcsp, unconstrained = true)))
        relaxed = solve(network, 1, 3; algorithm = :dag, unconstrained = true)
        @test relaxed.cost == 2.0
        @test relaxed.resources == (fuel = 8.0,)   # reported, although above the bound
        @test shortest_path(network, 1, 3; unconstrained = true).cost == 2.0
        @test solve(network, 1, 3; unconstrained = true).statistics.algorithm === :dag
        @test solve(network, 1, 3).cost == 9.0   # :auto respects the bound
    end

    @testset "unbounded resources are reported by the dag solver" begin
        graph = Graph(num_vertices = 3)
        add_resource!(graph, Resource(:distance; initial = 2.0))
        add_edge!(graph, 1, 2; cost = 1.0, resources = (distance = 10.0,))
        add_edge!(graph, 2, 3; cost = 1.0, resources = (distance = 5.5,))
        solution = solve(compile(graph), 1, 3)
        @test solution.statistics.algorithm === :dag
        @test solution.resources == (distance = 17.5,)
    end

    @testset "random DAGs against exhaustive enumeration (seed $seed)" for seed in 0:39
        rng = StableRNG(seed)
        n = rand(rng, 2:10)
        instance = random_dag(rng, n, rand(rng, 1:3n-1))
        network = build(instance)
        @test is_acyclic(network)
        for source in 1:n, target in 1:n
            paths = enumerate_paths(instance, source, target)
            expected = best_cost(instance, paths; feasible_only = false)
            for solution in (solve(network, source, target; algorithm = :dag),
                             solve(network, source, target; algorithm = :rcsp),
                             shortest_path(network, source, target))
                if isempty(paths)
                    @test solution.status === :unreachable
                    continue
                end
                @test solution.status === :optimal
                @test solution.cost == expected
                @test check_path(instance, solution.edges, source, target)
                @test path_cost(instance, solution.edges) == expected
            end
        end
    end

    @testset "K best paths against exhaustive enumeration (seed $seed)" for seed in 0:14
        rng = StableRNG(100 + seed)
        n = rand(rng, 3:9)
        instance = random_dag(rng, n, rand(rng, n:3n))
        network = build(instance)
        for source in 1:n, target in 1:n
            source == target && continue
            costs = sort!([path_cost(instance, p) for p in enumerate_paths(instance, source, target)])
            solutions = solve(network, source, target; algorithm = :dag, max_paths = 4)
            @test [s.cost for s in solutions] == costs[1:min(end, 4)]
            @test all(check_path(instance, s.edges, source, target) for s in solutions)
            @test length(unique(s.edges for s in solutions)) == length(solutions)
        end
        @test_throws NotImplementedError solve(network, 1, n; algorithm = :rcsp, max_paths = 2)
    end

    @testset "layered graph built in bulk" begin
        # 200 layers of 50 vertices, complete bipartite between consecutive layers.
        rng = StableRNG(11)
        layers, width = 200, 50
        n = layers * width + 2
        source_vertex, target_vertex = n - 1, n
        left = repeat(1:width; inner = width)
        right = repeat(1:width; outer = width)
        sources = Int[]
        targets = Int[]
        for layer in 0:layers-2
            append!(sources, layer * width .+ left)
            append!(targets, (layer + 1) * width .+ right)
        end
        append!(sources, fill(source_vertex, width)); append!(targets, 1:width)
        append!(sources, (layers - 1) * width .+ (1:width)); append!(targets, fill(target_vertex, width))
        cost = 2 .* rand(rng, length(sources)) .- 1

        graph = Graph(num_vertices = n)
        add_edges!(graph, sources, targets; cost)
        solution = solve(compile(graph), source_vertex, target_vertex)

        # Reference: plain dynamic programme over the layers.
        best = fill(Inf, n)
        best[source_vertex] = 0.0
        for edge in sortperm(targets; alg = Base.Sort.DEFAULT_STABLE)
            targets[edge] == target_vertex && continue
            best[targets[edge]] = min(best[targets[edge]], best[sources[edge]] + cost[edge])
        end
        final = findall(==(target_vertex), targets)
        expected = minimum(best[sources[final]] .+ cost[final])
        @test solution.cost ≈ expected rtol = 1e-12 atol = 1e-12
        @test length(solution.edges) == layers + 1
        @test sum(cost[solution.edges]) ≈ solution.cost atol = 1e-9
    end
end
