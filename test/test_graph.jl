# Port of tests/test_graph.py. Vertex and edge ids are 1-based.

graph_states() = StateSpace(day = 1:5, port = ["A", "B"])

@testset "graph" begin
    @testset "add_edge! returns stable consecutive ids" begin
        s = graph_states()
        graph = Graph(states = s, directed = true)
        @test num_vertices(graph) == 10 && num_edges(graph) == 0
        first = add_edge!(graph, (1, "A"), (2, "B"); cost = 3.0)
        second = add_edge!(graph, (2, "B"), (3, "A"); cost = -1.5)
        parallel = add_edge!(graph, (1, "A"), (2, "B"); cost = 7.0)
        @test (first, second, parallel) == (1, 2, 3)
        network = compile(graph)
        # Edge ids survive compilation, whatever order the adjacency is stored in.
        @test edge_source(network) == [1, 4, 1]
        @test edge_target(network) == [4, 5, 4]
        @test edge_cost(network) == [3.0, -1.5, 7.0]
        @test edge_cost(network, 2) == -1.5
    end

    @testset "integer and state endpoints are interchangeable" begin
        s = graph_states()
        graph = Graph(s)
        add_edge!(graph, id(s, (1, "A")), (2, "B"); cost = 1.0)
        add_edge!(graph, (day = 2, port = "B"), id(s, (3, "A")); cost = 1.0)
        solution = solve(compile(graph), (1, "A"), id(s, (3, "A")))
        @test solution.path == [(1, "A"), (2, "B"), (3, "A")]
    end

    @testset "graph without a state space" begin
        graph = Graph(num_vertices = 4)
        add_edge!(graph, 1, 2; cost = 1.0)
        add_edge!(graph, 2, 4; cost = 1.0)
        @test solve(compile(graph), 1, 4).path == [1, 2, 4]
        @test_throws ArgumentError add_edge!(graph, (1,), 2; cost = 1.0)
    end

    @testset "bulk edges match single edges" begin
        s = graph_states()
        rng = StableRNG(1)
        source = rand(rng, 1:5, 50)
        target = rand(rng, 6:10, 50)
        cost = randn(rng, 50)
        fuel = 3 .* rand(rng, 50)

        bulk = Graph(s)
        add_resource!(bulk, Resource(:fuel; upper = 10.0))
        @test add_edges!(bulk, source, target; cost, resources = (fuel = fuel,)) == 1:50
        @test add_edges!(bulk, source[1:3], target[1:3]; cost = cost[1:3]) == 51:53

        single = Graph(s)
        add_resource!(single, Resource(:fuel; upper = 10.0))
        for (a, b, c, f) in zip(source, target, cost, fuel)
            add_edge!(single, a, b; cost = c, resources = (fuel = f,))
        end
        for (a, b, c) in zip(source[1:3], target[1:3], cost[1:3])
            add_edge!(single, a, b; cost = c)
        end

        x, y = compile(bulk), compile(single)
        @test edge_source(x) == edge_source(y)
        @test edge_target(x) == edge_target(y)
        @test edge_cost(x) == edge_cost(y)
        @test edge_resource(x, :fuel) == edge_resource(y, "fuel")
        # Edges added without the resource carry a zero increment.
        @test edge_resource(x, :fuel)[51:end] == [0.0, 0.0, 0.0]
    end

    @testset "bulk edges accept other layouts and scalars" begin
        graph = Graph(num_vertices = 6)
        add_resource!(graph, Resource(:time; upper = 100.0))
        source = Int32[1, 3, 5, 7, 9]
        target = [2, 4, 6, 6, 6]
        @test_throws InvalidStateError add_edges!(graph, source, target; cost = 1.0)   # 7 and 9 do not exist
        @test num_edges(graph) == 0                                                    # nothing was added
        @test add_edges!(graph, view(source, 1:3), target[1:3]; cost = 2, resources = Dict(:time => 1.5)) == 1:3
        network = compile(graph)
        @test edge_cost(network) == [2.0, 2.0, 2.0]
        @test edge_resource(network, :time) == [1.5, 1.5, 1.5]
    end

    @testset "compile reports structure" begin
        s = graph_states()
        graph = Graph(s)
        add_resource!(graph, Resource(:fuel; upper = 5.0))
        add_resource!(graph, Resource(:distance))   # reported, not constraining
        add_edge!(graph, (1, "A"), (2, "A"); cost = 1.0, resources = (fuel = 1.0, distance = 10.0))
        add_edge!(graph, (2, "A"), (3, "A"); cost = 1.0, resources = (fuel = 1.0, distance = 12.0))
        network = compile(graph)
        @test is_acyclic(network)
        @test num_vertices(network) == 10 && num_edges(network) == 2
        @test [r.name for r in resources(network)] == [:fuel, :distance]
        @test tracked_resources(network) == (:fuel,)
        @test find_cycle(network) === nothing
        @test network.states === s
        @test decode(network, node_id(network, (2, "A"))) == (2, "A")

        order = topological_order(network)
        @test sort(order) == 1:10
        position = Dict(v => i for (i, v) in enumerate(order))
        for (a, b) in zip(edge_source(network), edge_target(network))
            @test position[a] < position[b]
        end
        @test solve(network, (1, "A"), (3, "A")).resources == (fuel = 2.0, distance = 22.0)
    end

    @testset "a network is a snapshot" begin
        s = graph_states()
        graph = Graph(s)
        add_edge!(graph, (1, "A"), (2, "A"); cost = 5.0)
        network = compile(graph)
        add_edge!(graph, (1, "A"), (2, "A"); cost = 1.0)   # later edits do not leak into the snapshot
        @test num_edges(network) == 1
        @test solve(network, (1, "A"), (2, "A")).cost == 5.0
        @test solve(compile(graph), (1, "A"), (2, "A")).cost == 1.0
    end

    @testset "with_costs shares topology" begin
        s = graph_states()
        graph = Graph(s)
        add_edge!(graph, (1, "A"), (2, "A"); cost = 5.0)
        add_edge!(graph, (1, "A"), (2, "A"); cost = 6.0)
        network = compile(graph)
        flipped = with_costs(network, [9.0, 2.0])
        @test solve(network, (1, "A"), (2, "A")).edges == [1]
        @test solve(flipped, (1, "A"), (2, "A")).edges == [2]
        @test_throws ArgumentError with_costs(network, [1.0])
        @test_throws ArgumentError with_costs(network, [1.0, NaN])
    end

    @testset "close releases native memory" begin
        graph = Graph(num_vertices = 2)
        add_edge!(graph, 1, 2; cost = 1.0)
        network = compile(graph)
        close(graph)
        close(graph)   # idempotent
        @test_throws ArgumentError add_edge!(graph, 1, 2; cost = 1.0)
        @test solve(network, 1, 2).cost == 1.0   # the network is independent of the graph
        close(network)
        @test_throws ArgumentError solve(network, 1, 2)
    end

    @testset "cyclic graphs are rejected by the solvers" begin
        graph = Graph(num_vertices = 5)
        add_edges!(graph, [1, 2, 3, 4, 4], [2, 3, 4, 2, 5]; cost = 1.0)   # 2 → 3 → 4 → 2
        network = compile(graph)
        @test !is_acyclic(network)
        cycle = find_cycle(network)
        @test sort(cycle) == [2, 3, 4]
        edges = Set(zip(edge_source(network), edge_target(network)))
        for (a, b) in zip(cycle, circshift(cycle, -1))
            @test (a, b) in edges
        end
        for algorithm in (:auto, :dag, :rcsp)
            error = try
                solve(network, 1, 5; algorithm)
            catch e
                e
            end
            @test error isa CyclicGraphError
            @test sort(error.cycle) == [2, 3, 4]
            @test occursin("cycle", error.message)
        end
        @test_throws CyclicGraphError shortest_path(network, 1, 5)
        @test_throws CyclicGraphError resource_shortest_path(network, 1, 5)
        @test_throws CyclicGraphError PricingEngine(network, 1, 5)
        @test_throws CyclicGraphError PricingFleet(network)
        @test_throws CyclicGraphError topological_order(network)
        @test CyclicGraphError <: CelerisRouteError
    end

    @testset "a self loop is a cycle" begin
        graph = Graph(num_vertices = 2)
        add_edge!(graph, 1, 1; cost = 1.0)
        add_edge!(graph, 1, 2; cost = 1.0)
        network = compile(graph)
        @test find_cycle(network) == [1]
        @test_throws CyclicGraphError solve(network, 1, 2)
    end

    @testset "cycle errors name states" begin
        graph = Graph(graph_states())
        add_edge!(graph, (1, "A"), (1, "B"); cost = 0.0)
        add_edge!(graph, (1, "B"), (1, "A"); cost = 0.0)
        error = try
            solve(compile(graph), (1, "A"), (1, "B"))
        catch e
            e
        end
        @test occursin("(1, \"A\")", error.message)
    end

    @testset "invalid graph construction" begin
        s = graph_states()
        @test_throws ArgumentError Graph()
        @test_throws NotImplementedError Graph(states = s, directed = false)
        @test_throws ArgumentError Graph(num_vertices = 0)
        @test_throws ArgumentError Graph(states = s, num_vertices = 3)
        @test_throws TypeError Graph(num_vertices = 2.5)
    end

    @testset "invalid single edges" begin
        graph = Graph(graph_states())
        @test_throws InvalidStateError add_edge!(graph, (1, "A"), (9, "A"); cost = 1.0)
        @test_throws InvalidStateError add_edge!(graph, 1, 11; cost = 1.0)
        @test_throws InvalidStateError add_edge!(graph, 0, 1; cost = 1.0)
        @test_throws TypeError add_edge!(graph, 1, 2; cost = "cheap")
        for bad in (NaN, Inf, -Inf)
            @test_throws ArgumentError add_edge!(graph, 1, 2; cost = bad)
        end
        @test_throws ArgumentError add_edge!(graph, 1, 2; cost = 1.0, resources = (fuel = NaN,))
        @test_throws ArgumentError add_edge!(graph, 1, 2; cost = 1.0, resources = (fuel = "lots",))
        @test num_edges(graph) == 0
    end

    @testset "invalid bulk edges" begin
        graph = Graph(num_vertices = 4)
        ok = [1, 2]
        @test_throws ArgumentError add_edges!(graph, ok, [2, 3, 4]; cost = 1.0)
        @test_throws ArgumentError add_edges!(graph, ok, ok .+ 1; cost = [1.0, 2.0, 3.0])
        @test_throws ArgumentError add_edges!(graph, ok, ok .+ 1; cost = 1.0, resources = (fuel = ones(5),))
        @test_throws ArgumentError add_edges!(graph, [1.0, 2.0], ok .+ 1; cost = 1.0)
        @test_throws ArgumentError add_edges!(graph, ok, ok .+ 1; cost = [1.0, NaN])
        @test_throws ArgumentError add_edges!(graph, ok, ok .+ 1; cost = [1.0, Inf])
        @test_throws ArgumentError add_edges!(graph, ok, ok .+ 1; cost = 1.0, resources = (fuel = [1.0, NaN],))
        @test_throws InvalidStateError add_edges!(graph, ok, [2, 5]; cost = 1.0)
        @test_throws InvalidStateError add_edges!(graph, [0, 1], ok .+ 1; cost = 1.0)
        @test num_edges(graph) == 0
        @test add_edges!(graph, Int[], Int[]; cost = Float64[]) == 1:0
    end

    @testset "negative increments of declared resources" begin
        graph = Graph(num_vertices = 3)
        add_resource!(graph, Resource(:fuel; upper = 5))
        @test_throws ArgumentError add_edge!(graph, 1, 2; cost = 1, resources = (fuel = -1,))
        @test_throws ArgumentError add_edges!(graph, [1], [2]; cost = 1, resources = (fuel = [-1.0],))
        @test_throws ArgumentError add_resource!(graph, Resource(:fuel; upper = 3))
    end

    @testset "undeclared resources are reported at compile" begin
        graph = Graph(num_vertices = 3)
        add_edge!(graph, 1, 2; cost = 1, resources = (fuel = 1,))
        @test_throws ArgumentError compile(graph)
        add_resource!(graph, Resource(:fuel))
        @test tracked_resources(compile(graph)) == ()
    end

    @testset "solve rejects bad arguments" begin
        s = graph_states()
        graph = Graph(s)
        add_edge!(graph, (1, "A"), (2, "A"); cost = 1.0)
        network = compile(graph)
        @test_throws ArgumentError solve(network, (1, "A"), (2, "A"); algorithm = :dijkstra)
        @test_throws InvalidStateError solve(network, (1, "A"), (7, "A"))
        @test_throws InvalidStateError solve(network, 1, 99)
        @test_throws ArgumentError solve(network, 1, 3; algorithm = :rcsp, dominance_tolerance = -1.0)
        @test_throws MethodError shortest_path("not a network", 1, 2)
        @test solve(network, (1, "A"), (2, "A"); algorithm = "dag").cost == 1.0
    end

    @testset "resources" begin
        @test_throws NotImplementedError Resource(:time; sense = :window)
        @test_throws ArgumentError Resource(:fuel; lower = 5, upper = 1)
        @test_throws ArgumentError Resource(:fuel; initial = 3, upper = 1)
        @test_throws ArgumentError Resource(:fuel; upper = NaN)
        @test_throws ArgumentError Resource(:fuel; initial = Inf, upper = Inf)
        @test_throws ArgumentError Resource("")
        @test is_constraining(Resource("fuel"; upper = 3))
        @test !is_constraining(Resource(:distance))
        @test Resource("fuel").name === :fuel
    end
end
