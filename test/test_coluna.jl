# The Coluna extension: branch-and-price with CelerisRoute pricing callbacks,
# checked against the compact arc-flow MILP solved by HiGHS.

include("coluna_instances.jl")

@testset "Coluna extension" begin
    @test Base.get_extension(CelerisRoute, :CelerisRouteColunaExt) !== nothing

    @testset "optimum equals the compact MILP (seed $seed)" for seed in 1:6
        I = random_fleet_instance(seed)
        reference = solve_compact(I)
        model, pricer = solve_with_coluna(I)
        @test termination_status(model) == MOI.OPTIMAL
        @test objective_value(model) ≈ reference atol = 1e-6
        # Coluna throws unless every callback submits exactly one dual bound;
        # the counters show it as well.
        s = pricer.statistics
        @test s.callbacks > 0 && s.bounds == s.callbacks && s.interrupted == 0
    end

    @testset "batch mode matches per-vessel mode (seed $seed)" for seed in 1:4
        I = random_fleet_instance(seed)
        per_vessel, p1 = solve_with_coluna(I; record = true)
        batch, p2 = solve_with_coluna(I; mode = :batch, record = true)
        @test p2.mode === :batch                # no fallback on Coluna 0.8
        @test objective_value(batch) ≈ objective_value(per_vessel) atol = 1e-9
        @test Set(p1.submitted) == Set(p2.submitted)
        @test p2.statistics.batch_refreshes > 0
        @test p2.statistics.batch_refreshes <= p2.statistics.callbacks
    end

    @testset "interrupted pricing still gives a valid run" begin
        I = random_fleet_instance(2)
        reference = solve_compact(I)
        model, pricer = solve_with_coluna(I; time_limit = 0.0)
        @test pricer.statistics.interrupted > 0
        @test pricer.statistics.columns == 0              # nothing was priced to completion
        # Whatever Coluna concludes, it never claims more than it knows.
        @test objective_bound(model) <= reference + 1e-6
        @test !(termination_status(model) == MOI.OPTIMAL && !isapprox(objective_value(model), reference; atol = 1e-6))
    end

    @testset "variables fixed to zero forbid their edges" begin
        I = random_fleet_instance(3)
        _, unrestricted = solve_with_coluna(I; record = true)
        # Fix an arrival that the unrestricted run used.
        used = [(v, first(entry)) for (v, column) in unrestricted.submitted for entry in column
                if first(entry)[1] === :arrive]
        t, (_, (port, day)) = first(used)
        reference = solve_compact(I; fix_to_zero = (t, (port, day)))
        model, pricer = solve_with_coluna(I; fix_to_zero = (t, (port, day)), record = true)
        @test objective_value(model) ≈ reference atol = 1e-6
        # No column of that vessel arrives there.
        @test all(!any(entry -> first(entry) == (:arrive, (port, day)), column)
                  for (v, column) in pricer.submitted if v == t)
    end

    @testset "a positive lower bound is an error" begin
        I = random_fleet_instance(4)
        network, arrivals = fleet_network(I)
        key = first(sort!(collect(keys(arrivals))))
        error = try
            solve_with_coluna(I; lower_bound_one = (1, key))
            nothing
        catch e
            e
        end
        @test error !== nothing
        message = sprint(showerror, error)
        @test occursin("lower bound", message) && occursin("path", message)
    end

    @testset "stabilisation reaches the same optimum (seed $seed)" for seed in 1:3
        I = random_fleet_instance(seed)
        reference = solve_compact(I)
        model, pricer = solve_with_coluna(I; stabilization = 1.0)
        @test objective_value(model) ≈ reference atol = 1e-6
        @test pricer.statistics.bounds == pricer.statistics.callbacks
    end

    @testset "identical vessels as one subproblem with multiplicity (seed $seed)" for seed in 1:3
        I = random_fleet_instance(seed; num_types = 2, counts = [2, 1])
        reference = solve_compact(I)    # three separate vessels
        model, pricer = solve_with_coluna(I)
        @test objective_value(model) ≈ reference atol = 1e-6
        @test pricer.statistics.bounds == pricer.statistics.callbacks
    end

    @testset "the example reaches the compact optimum" begin
        # The data of examples/coluna_vessel_routing.jl as a FleetInstance.
        example = FleetInstance(1:10, ["Dubai", "Mumbai", "Karachi"],
            Dict(("Dubai", "Mumbai") => 3, ("Dubai", "Karachi") => 2, ("Mumbai", "Karachi") => 2),
            ["Dubai", "Dubai", "Mumbai"], [4.0, 8.0, 6.0], [1, 1, 1],
            [("Mumbai", 3, 5, 60.0), ("Karachi", 4, 6, 50.0), ("Dubai", 5, 7, 40.0),
             ("Mumbai", 7, 9, 60.0), ("Karachi", 8, 10, 50.0)], 8)
        reference = solve_compact(example)
        output = mktemp() do path, io
            redirect_stdout(io) do
                Base.include(Module(:ColunaExample), joinpath(dirname(@__DIR__), "examples", "coluna_vessel_routing.jl"))
            end
            flush(io)
            read(path, String)
        end
        @test occursin("status: OPTIMAL", output)
        optimum = parse(Float64, match(r"optimum: ([0-9.]+)", output).captures[1])
        @test optimum ≈ reference atol = 1e-6
    end

    @testset "construction errors" begin
        I = random_fleet_instance(1)
        network, arrivals = fleet_network(I)
        link = fleet_link(network, arrivals)
        fleet = fleet_pricing(I, network)
        @test_throws ArgumentError ColunaPricer(fleet, link; variables = identity, mode = :parallel)
        unfinished = VariableLink(network)
        @test_throws ArgumentError ColunaPricer(fleet, unfinished; variables = identity)
        other = fleet_pricing(I, fleet_network(I)[1])
        @test_throws ArgumentError ColunaPricer(other, link; variables = identity)
    end
end
