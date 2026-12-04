# Port of tests/test_batch.py. Python threads become Julia tasks; run the
# suite with several threads (julia --threads=4) to make them parallel.

"Everything observable about a pricing result except its timings."
function snapshot(result::PricingResult)
    s = result.statistics
    return (result.status, result.best_reduced_cost,
            [(c.edges, c.original_cost, c.reduced_cost, c.resources, c.coefficient_indices,
              c.coefficient_values) for c in result],
            (s.algorithm, s.labels_created, s.labels_extended, s.labels_dominated,
             s.labels_infeasible, s.pareto_labels))
end

"A mix of dag and rcsp engines, on separate networks or on one shared network."
function make_engines(count; num_constraints = 6, seed = 0, shared_network = false)
    rng = StableRNG(seed)
    engines = PricingEngine[]
    shared = nothing
    for index in 0:count-1
        constrained = isodd(index)
        if shared_network && shared !== nothing
            instance, network, pairs = shared
        else
            instance = random_dag(rng, 14, 60; num_resources = constrained || shared_network ? 2 : 0,
                                  tightness = 0.6)
            network = build(instance)
            source, target, _ = busiest_pair(instance)
            pairs = [(source, target)]
            if shared_network
                pairs = [(s, t) for s in 1:14 for t in 1:14 if s != t]
                shared = (instance, network, pairs)
            end
        end
        source, target = shared_network ? rand(rng, pairs) : pairs[1]
        matrix = sparse(random_matrix(rng, num_constraints, num_edges(instance)))
        push!(engines, PricingEngine(network, source, target;
                                     algorithm = shared_network ? (constrained ? :rcsp : :dag) : :auto,
                                     unconstrained = shared_network && !constrained,
                                     dual_matrix = matrix, name = "engine-$index"))
    end
    return engines
end

@testset "batch" begin
    @testset "batch equals serial ($threads threads)" for threads in (1, 2, 3, 8, 64)
        engines = make_engines(24)
        @test Set(e.algorithm for e in engines) == Set([:dag, :rcsp])
        batch = BatchPricingEngine(engines)
        @test length(batch) == 24 && batch.engines == engines
        rng = StableRNG(1)
        for _ in 1:5
            duals = rand(rng, -8:8, 6) ./ 2
            serial = [snapshot(solve(e, duals; negative_only = false)) for e in engines]
            results = solve_batch(batch, duals; max_paths_per_engine = 1, threads, negative_only = false)
            @test results isa Vector{PricingResult} && length(results) == length(engines)
            @test snapshot.(results) == serial   # results[i] belongs to engines[i]
            serial = [snapshot(solve(e, duals)) for e in engines]
            @test snapshot.(solve_batch(batch, duals; threads)) == serial
        end
    end

    @testset "deterministic across runs and thread counts" begin
        engines = make_engines(40; seed = 7)
        batch = BatchPricingEngine(engines)
        duals = collect(range(-3.0, 3.0; length = 6))
        reference = snapshot.(solve_batch(batch, duals; threads = 1, negative_only = false))
        for threads in (nothing, 2, 4, 8, 8, 8, 16)
            @test snapshot.(solve_batch(batch, duals; threads, negative_only = false)) == reference
        end
    end

    @testset "engines sharing one network" begin
        engines = make_engines(30; seed = 3, shared_network = true)
        @test length(unique(objectid(e.network) for e in engines)) == 1
        batch = BatchPricingEngine(engines)
        rng = StableRNG(2)
        for _ in 1:4
            duals = rand(rng, -8:8, 6) ./ 2
            serial = [snapshot(solve(e, duals; negative_only = false)) for e in engines]
            @test snapshot.(solve_batch(batch, duals; threads = 8, negative_only = false)) == serial
        end
    end

    @testset "per-engine dual vectors" begin
        engines = make_engines(10; seed = 4)
        batch = BatchPricingEngine(engines)
        duals = rand(StableRNG(9), -8:8, 10, 6) ./ 2
        serial = [snapshot(solve(e, duals[i, :]; negative_only = false)) for (i, e) in enumerate(engines)]
        @test snapshot.(solve_batch(batch, duals; threads = 4, negative_only = false)) == serial
        @test snapshot.(solve_batch(batch, [duals[i, :] for i in 1:10]; threads = 4, negative_only = false)) == serial
    end

    @testset "engines with different numbers of constraints" begin
        first = make_engines(1; num_constraints = 3, seed = 5)[1]
        second = make_engines(1; num_constraints = 5, seed = 6)[1]
        batch = BatchPricingEngine([first, second])
        duals = [[1.0, -2.0, 0.5], [0.5, 0.0, 3.0, -1.0, 2.0]]
        serial = [snapshot(solve(e, d; negative_only = false)) for (e, d) in zip((first, second), duals)]
        @test snapshot.(solve_batch(batch, duals; threads = 2, negative_only = false)) == serial
        error = try solve_batch(batch, zeros(3)) catch e; e end   # a shared vector fits only the first
        @test error isa ArgumentError && occursin("engines[2]", error.msg)
    end

    @testset "multiple paths per engine" begin
        engines = [e for e in make_engines(16; seed = 8) if e.algorithm === :dag]
        batch = BatchPricingEngine(engines)
        duals = [1.0, -1.0, 2.0, 0.5, -2.5, 3.0]
        serial = [snapshot(solve(e, duals; max_paths = 4, negative_only = false)) for e in engines]
        parallel = solve_batch(batch, duals; max_paths_per_engine = 4, threads = 4, negative_only = false)
        @test snapshot.(parallel) == serial
        @test maximum(length, parallel) > 1
        error = try solve_batch(BatchPricingEngine(make_engines(4; seed = 8)), zeros(6); max_paths_per_engine = 2) catch e; e end
        @test error isa NotImplementedError && occursin("max_paths > 1", error.message)
    end

    @testset "a failing engine is identified" begin
        engines = make_engines(6; seed = 10)
        batch = BatchPricingEngine(engines)
        duals = zeros(6, 6)
        duals[5, 3] = NaN
        duals[2, 1] = Inf
        error = try solve_batch(batch, duals; threads = 3) catch e; e end
        @test error isa BatchPricingError
        @test sort(collect(keys(error.errors))) == [2, 5]
        @test error.engine_index == 2
        @test occursin("engines[2]", error.message) && occursin("engines[5]", error.message)
        @test occursin("engine-4", error.message)   # the engine's name
        @test occursin("not finite", error.errors[5])
        @test error isa CelerisRouteError
        @test length(solve_batch(batch, zeros(6); negative_only = false)) == 6   # still usable
    end

    @testset "invalid batch arguments" begin
        engines = make_engines(3; seed = 11)
        batch = BatchPricingEngine(engines)
        @test_throws ArgumentError BatchPricingEngine([engines[1], "engine"])
        @test_throws ArgumentError BatchPricingEngine([engines[1], engines[1]])
        error = try solve_batch(batch, zeros(2, 6)) catch e; e end
        @test occursin("2 dual vectors for 3 engines", error.msg)
        @test_throws ArgumentError solve_batch(batch, zeros(5))
        @test_throws ArgumentError solve_batch(batch, zeros(3, 4))
        @test_throws ArgumentError solve_batch(batch, zeros(3, 6, 1))
        for bad in (0, -2)
            @test_throws ArgumentError solve_batch(batch, zeros(6); threads = bad)
            @test_throws ArgumentError BatchPricingEngine(engines; threads = bad)
        end
        @test_throws TypeError solve_batch(batch, zeros(6); threads = 2.5)
        @test_throws ArgumentError solve_batch(batch, zeros(6); max_paths_per_engine = 0)
        @test_throws ArgumentError solve_batch(batch, zeros(6); tolerance = -1.0)
    end

    @testset "empty and single-engine batches" begin
        @test solve_batch(BatchPricingEngine(PricingEngine[]), zeros(3)) == PricingResult[]
        engine = make_engines(1; seed = 12)[1]
        duals = ones(6)
        result = solve_batch(BatchPricingEngine([engine]; threads = 4), duals; negative_only = false)
        @test snapshot.(result) == [snapshot(solve(engine, duals; negative_only = false))]
    end

    @testset "one engine shared by Julia tasks" begin
        engine = make_engines(2; seed = 13)[2]
        @test engine.algorithm === :rcsp
        duals = rand(StableRNG(14), -8:8, 64, 6) ./ 2
        expected = [snapshot(solve(engine, duals[i, :]; negative_only = false)) for i in 1:64]
        tasks = [Threads.@spawn [(i, snapshot(solve(engine, duals[i, :]; negative_only = false)))
                                 for i in offset:8:64] for offset in 1:8]
        for task in tasks, (index, got) in fetch(task)
            @test got == expected[index]
        end
    end

    @testset "network solves from Julia tasks" begin
        rng = StableRNG(15)
        instance = random_dag(rng, 40, 200; num_resources = 1, tightness = 0.6)
        network = build(instance)
        pairs = [(rand(rng, 1:40), rand(rng, 1:40)) for _ in 1:200]
        observe(s) = (s.status, s.cost, s.edges)
        expected = [observe(solve(network, a, b)) for (a, b) in pairs]
        tasks = [Threads.@spawn observe(solve(network, pairs[i]...)) for i in eachindex(pairs)]
        @test fetch.(tasks) == expected
    end

    @testset "batch statistics are per engine" begin
        engines = make_engines(4; seed = 16)
        results = solve_batch(BatchPricingEngine(engines), zeros(6); threads = 2, negative_only = false)
        for (engine, result) in zip(engines, results)
            s = result.statistics
            @test s.algorithm === engine.algorithm
            @test s.solve_time >= 0.0 && s.total_time >= s.solve_time
            @test (s.labels_created > 0) == (engine.algorithm === :rcsp)
        end
    end
end
