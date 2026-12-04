# Port of tests/test_rcsp.py.

"Two routes 1 → 4: cheap but thirsty (via 2), dear but frugal (via 3)."
function diamond(upper; options...)
    graph = Graph(num_vertices = 4)
    add_resource!(graph, Resource(:fuel; upper, options...))
    add_edge!(graph, 1, 2; cost = 1.0, resources = (fuel = 6.0,))
    add_edge!(graph, 2, 4; cost = 1.0, resources = (fuel = 6.0,))
    add_edge!(graph, 1, 3; cost = 5.0, resources = (fuel = 2.0,))
    add_edge!(graph, 3, 4; cost = 5.0, resources = (fuel = 2.0,))
    return compile(graph)
end

@testset "rcsp" begin
    @testset "one resource changes the optimal path" begin
        loose = solve(diamond(100.0), 1, 4)
        @test loose.statistics.algorithm === :rcsp   # chosen by :auto
        @test (loose.cost, loose.path, loose.resources) == (2.0, [1, 2, 4], (fuel = 12.0,))
        tight = solve(diamond(10.0), 1, 4)
        @test (tight.cost, tight.path, tight.resources) == (10.0, [1, 3, 4], (fuel = 4.0,))
        @test tight.edges == [3, 4]
    end

    @testset "bounds hold at exact limits" begin
        @test solve(diamond(12.0), 1, 4).cost == 2.0
        @test solve(diamond(prevfloat(12.0)), 1, 4).cost == 10.0
        @test solve(diamond(15.0; initial = 3.0), 1, 4).resources == (fuel = 15.0,)
        @test solve(diamond(15.0; initial = 3.5), 1, 4).cost == 10.0
        @test solve(diamond(4.0), 1, 4).status === :optimal
    end

    @testset "infeasible resource restrictions" begin
        solution = solve(diamond(3.0), 1, 4)
        @test solution.status === :infeasible
        @test !solution.found
        @test solution.cost == Inf
        @test isempty(solution.edges) && solution.path == [] && solution.resources == NamedTuple()
        @test solution.statistics.labels_infeasible >= 1
        @test solve(diamond(3.0), 4, 1).status === :unreachable
    end

    @testset "bounds are checked along the path" begin
        graph = Graph(num_vertices = 3)
        add_resource!(graph, Resource(:fuel; upper = 5.0))
        add_edge!(graph, 1, 2; cost = 1.0, resources = (fuel = 6.0,))
        add_edge!(graph, 2, 3; cost = 1.0, resources = (fuel = 0.0,))
        @test solve(compile(graph), 1, 3).status === :infeasible
    end

    @testset "two resources" begin
        graph = Graph(num_vertices = 5)
        add_resource!(graph, Resource(:fuel; upper = 10.0))
        add_resource!(graph, Resource(:time; upper = 8.0))
        add_edge!(graph, 1, 2; cost = 1.0, resources = (fuel = 6.0, time = 1.0))
        add_edge!(graph, 2, 5; cost = 1.0, resources = (fuel = 6.0, time = 1.0))   # too much fuel
        add_edge!(graph, 1, 3; cost = 2.0, resources = (fuel = 1.0, time = 5.0))
        add_edge!(graph, 3, 5; cost = 2.0, resources = (fuel = 1.0, time = 5.0))   # too slow
        add_edge!(graph, 1, 4; cost = 4.0, resources = (fuel = 4.0, time = 3.0))
        add_edge!(graph, 4, 5; cost = 4.0, resources = (fuel = 4.0, time = 3.0))   # feasible
        network = compile(graph)
        @test tracked_resources(network) == (:fuel, :time)
        solution = resource_shortest_path(network, 1, 5)
        @test solution.cost == 8.0
        @test solution.path == [1, 4, 5]
        @test solution.resources == (fuel = 8.0, time = 6.0)
    end

    @testset "equal labels keep exactly one" begin
        graph = Graph(num_vertices = 5)
        add_resource!(graph, Resource(:fuel; upper = 10.0))
        add_edges!(graph, [1, 2, 1, 3, 4], [2, 4, 3, 4, 5]; cost = [2.0, 2.0, 2.0, 2.0, 1.0],
                   resources = (fuel = [3.0, 3.0, 3.0, 3.0, 1.0],))
        network = compile(graph)
        solution = solve(network, 1, 5)
        @test solution.cost == 5.0 && solution.resources == (fuel = 7.0,)
        @test solution.edges in ([1, 2, 5], [3, 4, 5])
        @test solution.statistics.labels_dominated == 1
        @test solution.statistics.pareto_labels == 1
        @test all(solve(network, 1, 5).edges == solution.edges for _ in 1:5)
    end

    @testset "equal parallel edges" begin
        graph = Graph(num_vertices = 2)
        add_resource!(graph, Resource(:fuel; upper = 10.0))
        add_edges!(graph, [1, 1], [2, 2]; cost = 2.0, resources = (fuel = 3.0,))
        solution = solve(compile(graph), 1, 2)
        @test solution.cost == 2.0 && solution.edges in ([1], [2])
        @test solution.statistics.pareto_labels == 1
    end

    @testset "multiple nondominated labels" begin
        graph = Graph(num_vertices = 4)
        add_resource!(graph, Resource(:fuel; upper = 9.0))
        for a in 1:3
            add_edge!(graph, a, a + 1; cost = 1.0, resources = (fuel = 4.0,))   # cheap, thirsty
            add_edge!(graph, a, a + 1; cost = 3.0, resources = (fuel = 2.0,))   # dear, frugal
        end
        solution = solve(compile(graph), 1, 4)
        @test solution.cost == 7.0 && solution.resources == (fuel = 8.0,)
        stats = solution.statistics
        @test stats.pareto_labels == 2
        @test stats.labels_dominated >= 1 && stats.labels_infeasible >= 1
        @test stats.labels_created >= stats.labels_extended >= stats.pareto_labels
        @test stats.max_active_labels >= 2
        @test stats.solve_time >= 0.0
    end

    @testset "cheaper but thirstier label is not pruned" begin
        function cheapest(upper)
            graph = Graph(num_vertices = 3)
            add_resource!(graph, Resource(:fuel; upper))
            add_edge!(graph, 1, 2; cost = 1.0, resources = (fuel = 5.0,))
            add_edge!(graph, 1, 2; cost = 4.0, resources = (fuel = 1.0,))
            add_edge!(graph, 2, 3; cost = 1.0, resources = (fuel = 5.0,))
            return solve(compile(graph), 1, 3)
        end
        @test cheapest(10.0).cost == 2.0
        @test cheapest(9.0).cost == 5.0
        @test cheapest(5.0).status === :infeasible
    end

    @testset "negative costs with resources" begin
        graph = Graph(num_vertices = 4)
        add_resource!(graph, Resource(:fuel; upper = 5.0))
        add_edge!(graph, 1, 2; cost = 2.0, resources = (fuel = 1.0,))
        add_edge!(graph, 2, 4; cost = -10.0, resources = (fuel = 5.0,))   # tempting but infeasible
        add_edge!(graph, 1, 3; cost = 3.0, resources = (fuel = 2.0,))
        add_edge!(graph, 3, 4; cost = -4.0, resources = (fuel = 3.0,))
        solution = solve(compile(graph), 1, 4)
        @test solution.cost == -1.0 && solution.path == [1, 3, 4]
    end

    @testset "zero increments and unused resources" begin
        graph = Graph(num_vertices = 3)
        add_resource!(graph, Resource(:fuel; upper = 1.0))
        add_resource!(graph, Resource(:crew; upper = 2.0, initial = 2.0))   # never consumed
        add_edge!(graph, 1, 2; cost = 1.0)
        add_edge!(graph, 2, 3; cost = 1.0, resources = (fuel = 1.0,))
        solution = solve(compile(graph), 1, 3)
        @test solution.cost == 2.0
        @test solution.resources == (fuel = 1.0, crew = 2.0)
    end

    @testset "source equals target with resources" begin
        solution = solve(diamond(10.0; initial = 4.0), 3, 3)
        @test solution.status === :optimal && solution.cost == 0.0
        @test solution.resources == (fuel = 4.0,)
    end

    @testset "many resources use the general code path" begin
        names = [Symbol("r$i") for i in 0:5]
        graph = Graph(num_vertices = 3)
        foreach(name -> add_resource!(graph, Resource(name; upper = 3.0)), names)
        add_edge!(graph, 1, 2; cost = 1.0, resources = Dict(name => 1.0 for name in names))
        add_edge!(graph, 2, 3; cost = 1.0, resources = Dict(name => 2.0 for name in names))
        add_edge!(graph, 1, 3; cost = 9.0, resources = (r5 = 3.0,))
        add_edge!(graph, 2, 3; cost = 0.5, resources = (r5 = 2.5,))   # breaks r5 only
        solution = solve(compile(graph), 1, 3)
        @test solution.cost == 2.0
        @test solution.resources == NamedTuple{Tuple(names)}(ntuple(_ -> 3.0, 6))
    end

    @testset "repeated solves reuse the network" begin
        network = diamond(10.0)
        reference = solve(network, 1, 4)
        for _ in 1:50
            solution = solve(network, 1, 4)
            @test solution.cost == reference.cost
            @test solution.edges == reference.edges
            @test solution.statistics.labels_created == reference.statistics.labels_created
        end
    end

    @testset "dominance tolerance is a documented heuristic" begin
        network = diamond(100.0)
        @test solve(network, 1, 4; dominance_tolerance = 0.0).cost == 2.0
        @test solve(network, 1, 4; dominance_tolerance = 1e-9).cost == 2.0
        @test resource_shortest_path(network, 1, 4; dominance_tolerance = 1e-9).cost == 2.0
    end

    @testset "resource declaration errors" begin
        graph = Graph(num_vertices = 3)
        add_resource!(graph, Resource(:fuel; upper = 10.0))
        @test_throws ArgumentError add_resource!(graph, Resource(:fuel; upper = 20.0))
        @test_throws MethodError add_resource!(graph, "fuel")
        @test_throws ArgumentError add_edge!(graph, 1, 2; cost = 1.0, resources = (fuel = -1.0,))
        @test_throws ArgumentError add_edges!(graph, [1, 2], [2, 3]; cost = 1.0, resources = (fuel = [1.0, -0.5],))
        @test num_edges(graph) == 0
        @test_throws ArgumentError Resource(:fuel; lower = 2.0, initial = 0.0)   # minimum consumption
    end

    @testset "undeclared resources are rejected at compile" begin
        graph = Graph(num_vertices = 3)
        add_resource!(graph, Resource(:fuel; upper = 10.0))
        add_edge!(graph, 1, 2; cost = 1.0, resources = (feul = 3.0,))   # typo
        error = try compile(graph) catch e; e end
        @test error isa ArgumentError && occursin("feul", error.msg)
    end

    @testset "negative increments declared late are rejected at compile" begin
        graph = Graph(num_vertices = 3)
        add_edge!(graph, 1, 2; cost = 1.0, resources = (fuel = -3.0,))   # not yet known to be cumulative
        add_resource!(graph, Resource(:fuel; upper = 10.0))
        error = try compile(graph) catch e; e end
        @test error isa ArgumentError && occursin("fuel", error.msg)
    end

    @testset "random instances against exhaustive enumeration ($num_resources resources, seed $seed)" for num_resources in 1:3, seed in 0:24
        rng = StableRNG(1000 * num_resources + seed)
        n = rand(rng, 3:9)
        instance = random_dag(rng, n, rand(rng, n:3n-1); num_resources,
                              tightness = rand(rng, [0.25, 0.5, 0.9]))
        network = build(instance)
        outcomes = Set{Symbol}()
        for source in 1:n, target in 1:n
            paths = enumerate_paths(instance, source, target)
            feasible = [p for p in paths if is_feasible(instance, p)]
            solution = solve(network, source, target)
            @test solution.statistics.algorithm === :rcsp
            push!(outcomes, solution.status)
            if isempty(paths)
                @test solution.status === :unreachable
                continue
            end
            if isempty(feasible)
                @test solution.status === :infeasible
                continue
            end
            expected = best_cost(instance, paths; feasible_only = true)
            @test solution.status === :optimal
            @test solution.cost == expected
            @test check_path(instance, solution.edges, source, target)
            @test is_feasible(instance, solution.edges)
            @test path_cost(instance, solution.edges) == expected
            for name in keys(instance.upper)
                @test solution.resources[name] == path_resource(instance, solution.edges, name)
                @test solution.resources[name] <= instance.upper[name]
            end
            relaxed = solve(network, source, target; algorithm = :dag, unconstrained = true)
            @test relaxed.cost <= solution.cost
        end
        @test :optimal in outcomes
    end

    @testset "the random suite exercises binding constraints" begin
        binding = infeasible = 0
        for seed in 0:24
            rng = StableRNG(1000 + seed)
            n = rand(rng, 3:9)
            instance = random_dag(rng, n, rand(rng, n:3n-1); num_resources = 1,
                                  tightness = rand(rng, [0.25, 0.5, 0.9]))
            network = build(instance)
            for source in 1:n, target in 1:n
                constrained = solve(network, source, target)
                relaxed = solve(network, source, target; algorithm = :dag, unconstrained = true)
                if constrained.status === :infeasible
                    infeasible += 1
                elseif constrained.found && constrained.cost > relaxed.cost
                    binding += 1
                end
            end
        end
        @test binding >= 10
        @test infeasible >= 1
    end

    @testset "completion bounds keep paths exactly at the limit" begin
        for count in (7, 60, 500)
            increments = [0.1 * (1 + index % 7) for index in 0:count-1]
            accumulated = 0.0
            for value in increments
                accumulated += value   # exactly how the solver accumulates
            end
            for (upper, expected) in ((accumulated, :optimal), (prevfloat(accumulated), :infeasible))
                graph = Graph(num_vertices = count + 1)
                add_resource!(graph, Resource(:r; upper))
                add_edges!(graph, 1:count, 2:count+1; cost = 1.0, resources = (r = increments,))
                solution = solve(compile(graph), 1, count + 1)
                @test solution.status === expected
                solution.found && @test solution.resources.r == accumulated
            end
        end
    end

    @testset "labels that cannot be completed are not created" begin
        graph = Graph(num_vertices = 11)
        add_resource!(graph, Resource(:r; upper = 10.0))
        add_edge!(graph, 1, 2; cost = 1.0, resources = (r = 4.0,))
        add_edge!(graph, 2, 3; cost = 1.0, resources = (r = 4.0,))
        for dead_end in 4:10
            add_edge!(graph, 1, dead_end; cost = -5.0, resources = (r = 1.0,))
        end
        add_edge!(graph, 1, 11; cost = -9.0, resources = (r = 3.0,))
        add_edge!(graph, 11, 3; cost = -9.0, resources = (r = 8.0,))   # 3 + 8 > 10
        solution = solve(compile(graph), 1, 3)
        @test solution.status === :optimal && solution.cost == 2.0
        @test solution.statistics.labels_created == 3
        @test solution.statistics.labels_infeasible == 8
    end
end
