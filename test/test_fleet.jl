# Port of tests/test_fleet.py. Vessel positions, vertices, edges and rows are 1-based.

const COST_UPDATES = (:shared_sparse, :indexed, :per_vessel)
const SCHEDULERS = tbb_available() ? (:threads, :tbb) : (:threads,)

"A random fleet together with everything needed to price it by hand."
mutable struct Case
    instance::Instance
    network::Network
    matrix::Matrix{Float64}            # shared coefficients, dense (K, E)
    duals::Vector{Float64}
    source::Vector{Int}
    target::Vector{Int}
    limits::Dict{Symbol,Vector{Float64}}
    fixed_cost::Vector{Float64}
    fixed::Vector{Dict{Int,Float64}}
    offsets::Vector{Dict{Int,Float64}}
    forbidden::Vector{Vector{Int}}
    coefficients::Vector{Union{Nothing,Matrix{Float64}}}   # vessel-specific (K, E), dense
end

num_case_vessels(case::Case) = length(case.source)

function case_fleet(case::Case; algorithm = :rcsp, options...)
    options = Dict{Symbol,Any}(options)
    algorithm === :dag && !isempty(case.instance.upper) && get!(options, :unconstrained, true)
    fleet = PricingFleet(case.network; dual_matrix = sparse(case.matrix), algorithm, options...)
    add_case!(case, fleet; algorithm)
    return fleet
end

function add_case!(case::Case, fleet; algorithm = :rcsp, vessels = 1:num_case_vessels(case))
    chosen = collect(vessels)
    return add_vessels!(fleet;
        ids = ["v$(v - 1)" for v in chosen],
        source = case.source[chosen], target = case.target[chosen],
        resource_limits = algorithm === :rcsp && !isempty(case.limits) ?
                          Dict(name => values[chosen] for (name, values) in case.limits) : nothing,
        fixed_cost = case.fixed_cost[chosen],
        fixed_coefficients = case.fixed[chosen],
        cost_offsets = case.offsets[chosen],
        forbidden_edges = case.forbidden[chosen],
        edge_coefficients = [block === nothing ? nothing : sparse(block) for block in case.coefficients[chosen]])
end

"Paths of the vessel's own network: forbidden edges removed."
function case_paths(case::Case, v)
    removed = Set(case.forbidden[v])
    union!(removed, (e for (e, offset) in case.offsets[v] if offset == Inf))
    return [p for p in enumerate_paths(case.instance, case.source[v], case.target[v]) if isdisjoint(removed, p)]
end

function case_feasible(case::Case, v, path)
    for (name, limits) in case.limits
        total = 0.0
        for edge in path
            total += case.instance.resources[name][edge]
            total > limits[v] && return false
        end
    end
    return true
end

"(original cost, reduced cost, coefficient vector) of a path for vessel v."
function case_evaluate(case::Case, v, path)
    cost = case.fixed_cost[v]
    coefficients = zeros(size(case.matrix, 1))
    for (row, value) in case.fixed[v]
        coefficients[row] += value
    end
    for edge in path
        cost += case.instance.cost[edge] + get(case.offsets[v], edge, 0.0)
        coefficients .+= case.matrix[:, edge]
        case.coefficients[v] === nothing || (coefficients .+= case.coefficients[v][:, edge])
    end
    return cost, cost - case.duals' * coefficients, coefficients
end

"(status, sorted reduced costs of all admissible paths)."
function case_expected(case::Case, v, algorithm = :rcsp)
    paths = case_paths(case, v)
    isempty(paths) && return :unreachable, Float64[]
    if algorithm === :rcsp
        paths = [p for p in paths if case_feasible(case, v, p)]
        isempty(paths) && return :infeasible, Float64[]
    end
    return :optimal, sort([case_evaluate(case, v, p)[2] for p in paths])
end

function make_case(seed; num_vessels = 24, num_resources = 2, overlays = true)
    rng = StableRNG(seed)
    instance = random_dag(rng, 13, 54; num_resources, tightness = 0.9)
    network = build(instance)
    E, K = num_edges(instance), 7
    matrix = random_matrix(rng, K, E)
    duals = random_duals(rng, K)
    # Sources early and targets late in the hidden order give most vessels
    # paths; the rest exercise the unreachable branch.
    rank = invperm(topological_order(network))
    source = rand(rng, 1:13, num_vessels)
    target = rand(rng, 1:13, num_vessels)
    for v in 1:num_vessels
        rank[source[v]] > rank[target[v]] && ((source[v], target[v]) = (target[v], source[v]))
    end
    limits = Dict(name => floor.((0.15 .+ 0.85 .* rand(rng, num_vessels)) .* upper)
                  for (name, upper) in instance.upper)
    fixed_cost = Float64.(rand(rng, -3:3, num_vessels))
    fixed, offsets, forbidden = Dict{Int,Float64}[], Dict{Int,Float64}[], Vector{Int}[]
    coefficients = Union{Nothing,Matrix{Float64}}[]
    for _ in 1:num_vessels
        push!(fixed, Dict(rand(rng, 1:K) => Float64(rand(rng, 1:2))))
        if !overlays
            push!(offsets, Dict{Int,Float64}()); push!(forbidden, Int[]); push!(coefficients, nothing)
            continue
        end
        touched = randperm(rng, E)[1:rand(rng, 0:8)]
        push!(offsets, Dict(e => Float64(rand(rng, -5:5)) for e in touched))
        push!(forbidden, randperm(rng, E)[1:rand(rng, 0:4)])
        push!(coefficients, rand(rng) < 0.6 ? random_matrix(rng, K, E; density = 0.08) : nothing)
    end
    return Case(instance, network, matrix, duals, source, target, limits, fixed_cost, fixed,
                offsets, forbidden, coefficients)
end

function check_against_reference(case::Case, result::FleetResult; algorithm = :rcsp, max_paths = 1,
                                 negative_only = false)
    @test result.vessel_ids == ["v$(v - 1)" for v in 1:num_case_vessels(case)]
    @test all_priced_exactly(result)
    seen = 0
    for v in 1:num_case_vessels(case)
        status, reduced = case_expected(case, v, algorithm)
        @test statuses(result)[v] === status
        cols = columns_of(result, v)
        seen += length(cols)
        if status !== :optimal
            @test result.best_reduced_costs[v] == Inf && isempty(cols)
            continue
        end
        @test result.best_reduced_costs[v] == reduced[1]
        wanted = reduced[1:min(max_paths, end)]
        negative_only && (wanted = [x for x in wanted if x < -result.tolerance])
        @test [c.reduced_cost for c in cols] == wanted
        for column in cols
            edges = column.edges
            @test column.vessel == "v$(v - 1)" && column.vessel_index == v
            @test check_path(case.instance, edges, case.source[v], case.target[v])
            @test edges in case_paths(case, v)
            algorithm === :rcsp && @test case_feasible(case, v, edges)
            cost, reduced_cost, coefficients = case_evaluate(case, v, edges)
            @test column.original_cost == cost
            @test column.reduced_cost == reduced_cost
            @test dense_coefficients(column) == coefficients
            for name in keys(case.instance.resources)
                @test column.resources[name] == path_resource(case.instance, edges, name)
            end
        end
    end
    @test seen == num_columns(result) == length(columns(result))
end

"Everything observable about a fleet result except its timings."
function snapshot(r::FleetResult)
    s = r.statistics
    return (r.vessel_ids, r.status_codes, r.best_reduced_costs, r.column_ptr, r.column_vessel,
            r.original_costs, r.reduced_costs, r.resources, r.edge_ptr, r.edges, r.coefficient_ptr,
            r.coefficient_indices, r.coefficient_values,
            (s.labels_created, s.labels_extended, s.labels_dominated, s.labels_infeasible,
             s.max_active_labels, s.pareto_labels))
end
# NaN never equals itself; compare snapshots with isequal.
same(a, b) = isequal(a, b)

"1 → 2 → … with a parallel, dearer edge between each pair."
function chain(n = 4; fuel = nothing)
    graph = Graph(num_vertices = n + 1)
    fuel === nothing || add_resource!(graph, Resource(:fuel; upper = fuel))
    for v in 1:n
        add_edge!(graph, v, v + 1; cost = 1.0, resources = fuel === nothing ? (;) : (fuel = 2.0,))  # edge 2v-1: cheap, thirsty
        add_edge!(graph, v, v + 1; cost = 5.0, resources = fuel === nothing ? (;) : (fuel = 1.0,))  # edge 2v: dear, frugal
    end
    return compile(graph)
end

"A fleet whose solve takes long enough to be interrupted half-way."
function heavy_fleet(; num_vessels = 400, threads = 4, scheduler = :auto)
    rng = StableRNG(0)
    layers, width = 10, 8
    n = layers * width + 2
    source, target = Int[], Int[]
    for j in 1:width
        push!(source, 1); push!(target, 1 + j)
    end
    for layer in 0:layers-2, a in 1:width, b in randperm(rng, width)[1:4]
        push!(source, 1 + layer * width + a); push!(target, 1 + (layer + 1) * width + b)
    end
    for j in 1:width
        push!(source, 1 + (layers - 1) * width + j); push!(target, n)
    end
    E = length(source)
    graph = Graph(num_vertices = n)
    add_resource!(graph, Resource(:a; upper = 27.5))
    add_resource!(graph, Resource(:b; upper = 27.5))
    add_edges!(graph, source, target; cost = 1 .+ 8 .* rand(rng, E),
               resources = (a = 5 .* rand(rng, E), b = 5 .* rand(rng, E)))
    fleet = PricingFleet(compile(graph); num_constraints = 0, threads, scheduler)
    add_vessels!(fleet; source = fill(1, num_vessels), target = n)
    return fleet
end

@testset "fleet" begin
    @testset "rcsp fleet against enumeration ($cost_update, seed $seed)" for cost_update in COST_UPDATES, seed in 0:7
        case = make_case(seed)
        fleet = case_fleet(case; cost_update, threads = 3)
        result = price(fleet, case.duals; negative_only = false)
        check_against_reference(case, result)
        @test :optimal in statuses(result)
    end

    @testset "random cases cover every status and negative reduced costs" begin
        seen = Set{Symbol}()
        negative = 0
        for seed in 0:7
            case = make_case(seed)
            result = price(case_fleet(case), case.duals; negative_only = false)
            union!(seen, statuses(result))
            negative += count(<(0), result.best_reduced_costs)
        end
        @test seen == Set([:optimal, :unreachable, :infeasible])
        @test negative > 10
    end

    @testset "dag fleet against enumeration ($cost_update, $max_paths paths, seed $seed)" for cost_update in COST_UPDATES, max_paths in (1, 4), seed in 0:5
        case = make_case(100 + seed; num_resources = 0)
        fleet = case_fleet(case; algorithm = :dag, cost_update, threads = 3)
        check_against_reference(case, price(fleet, case.duals; max_paths_per_vessel = max_paths,
                                            negative_only = false); algorithm = :dag, max_paths)
        check_against_reference(case, price(fleet, case.duals; max_paths_per_vessel = max_paths,
                                            negative_only = true); algorithm = :dag, max_paths,
                                negative_only = true)
    end

    @testset "dag fleet ignores resources (seed $seed)" for seed in 0:3
        case = make_case(200 + seed; num_resources = 2)
        empty!(case.limits)
        fleet = case_fleet(case; algorithm = :dag)
        check_against_reference(case, price(fleet, case.duals; negative_only = false); algorithm = :dag)
    end

    @testset "fleet agrees with one engine per vessel ($algorithm)" for algorithm in (:dag, :rcsp)
        case = make_case(7; num_vessels = 30, overlays = false)
        empty!(case.limits)   # engines use the graph's bounds
        result = price(case_fleet(case; algorithm), case.duals; negative_only = false)
        for v in 1:num_case_vessels(case)
            engine = PricingEngine(case.network, case.source[v], case.target[v];
                                   dual_matrix = sparse(case.matrix), algorithm,
                                   unconstrained = algorithm === :dag, fixed_cost = case.fixed_cost[v],
                                   fixed_coefficients = case.fixed[v])
            single = solve(engine, case.duals; negative_only = false)
            @test statuses(result)[v] === single.status
            @test result.best_reduced_costs[v] == single.best_reduced_cost
            if !isempty(single)
                column = columns_of(result, v)[1]
                @test column.original_cost == single[1].original_cost
                @test dense_coefficients(column) == dense_coefficients(single[1])
            end
        end
    end

    @testset "negative_only keeps the certificate" begin
        case = make_case(3)
        fleet = case_fleet(case)
        everything = price(fleet, case.duals; negative_only = false)
        improving = price(fleet, case.duals; negative_only = true)
        check_against_reference(case, improving; negative_only = true)
        @test everything.best_reduced_costs == improving.best_reduced_costs
        @test 0 < num_columns(improving) < num_columns(everything)
        @test all(<(0), improving.reduced_costs)
        @test best_reduced_cost(improving) == best_reduced_cost(everything) < 0
        @test !converged(improving)
        # Duals of zero and costs shifted to be positive: nothing improves, and
        # the empty result is a certificate because every vessel was priced.
        quiet = PricingFleet(case.network; num_constraints = 0)
        add_vessels!(quiet; source = case.source, target = case.target,
                     fixed_cost = fill(1000.0, num_case_vessels(case)))
        result = price(quiet, Float64[])
        @test num_columns(result) == 0 && isempty(columns(result))
        @test all_priced_exactly(result) && converged(result)
        @test best_reduced_cost(result) > 0
    end

    @testset "tolerance decides what counts as negative" begin
        graph = Graph(num_vertices = 2)
        add_edge!(graph, 1, 2; cost = 1.0)
        fleet = PricingFleet(compile(graph); dual_matrix = [1.0;;])
        add_vessels!(fleet; source = 1, target = 2)
        @test num_columns(price(fleet, [1.5])) == 1
        result = price(fleet, [1.5]; tolerance = 0.75)
        @test num_columns(result) == 0 && result.converged
        @test result.best_reduced_cost == -0.5
        @test !price(fleet, [1.5]; tolerance = 0.25).converged
    end

    @testset "parallel pricing equals serial pricing ($algorithm)" for algorithm in (:dag, :rcsp)
        case = make_case(11; num_vessels = 90, num_resources = 2)
        paths = algorithm === :dag ? 3 : 1
        serial = case_fleet(case; algorithm, threads = 1, scheduler = :threads)
        reference = snapshot(price(serial, case.duals; max_paths_per_vessel = paths, negative_only = false))
        @test serial.threads == 1
        for scheduler in SCHEDULERS
            for partitioner in (scheduler === :tbb ? (:auto, :simple, :static) : (:auto,))
                for threads in (2, 5, 16)
                    fleet = case_fleet(case; algorithm, threads, scheduler, partitioner)
                    @test fleet.scheduler === scheduler && fleet.threads == threads
                    for _ in 1:3
                        result = price(fleet, case.duals; max_paths_per_vessel = paths, negative_only = false)
                        @test same(snapshot(result), reference)
                        @test result.statistics.threads == threads
                    end
                end
            end
        end
    end

    @testset "cost update modes are numerically identical ($cost_update)" for cost_update in COST_UPDATES
        case = make_case(12; num_vessels = 40)
        reference = snapshot(price(case_fleet(case; cost_update = :shared_sparse, threads = 1),
                                   case.duals; negative_only = false))
        fleet = case_fleet(case; cost_update, threads = 4)
        @test fleet.cost_update === cost_update
        @test same(snapshot(price(fleet, case.duals; negative_only = false)), reference)
    end

    @testset "repeated dual updates do not leak state" begin
        case = make_case(5; num_vessels = 30)
        rng = StableRNG(1)
        for cost_update in COST_UPDATES
            fleet = case_fleet(case; cost_update, threads = 4)
            first = snapshot(price(fleet, case.duals; negative_only = false))
            for _ in 1:4
                price(fleet, random_duals(rng, 7); negative_only = false)
            end
            @test same(snapshot(price(fleet, case.duals; negative_only = false)), first)
        end
    end

    @testset "update_duals! then solve equals price" begin
        case = make_case(6)
        fleet = case_fleet(case)
        error = try solve(fleet) catch e; e end
        @test error isa ArgumentError && occursin("update_duals", error.msg)
        fused = price(fleet, case.duals; negative_only = false)
        update_duals!(fleet, zeros(7))
        update_duals!(fleet, case.duals)
        split = solve(fleet; negative_only = false)
        @test same(snapshot(split), snapshot(fused))
        @test same(snapshot(solve(fleet; negative_only = false)), snapshot(fused))   # duals persist
        @test split.statistics.update_time == 0.0
        @test fused.statistics.total_time >= fused.statistics.solve_time > 0.0
    end

    @testset "results follow registration order and ids" begin
        case = make_case(8; num_vessels = 40)
        fleet = case_fleet(case; threads = 6)
        result = price(fleet, case.duals; negative_only = false)
        @test result.vessel_ids == vessel_ids(fleet)
        @test index_of(fleet, "v17") == 18
        @test issorted(result.column_vessel)
        for v in 1:num_case_vessels(case)
            @test all(c.vessel_index == v for c in columns_of(result, v))
        end
        @test_throws KeyError index_of(fleet, "nobody")
        @test_throws BoundsError columns_of(result, num_case_vessels(case) + 1)
    end

    @testset "vessels can be added between solves" begin
        case = make_case(9; num_vessels = 30)
        whole = snapshot(price(case_fleet(case), case.duals; negative_only = false))
        fleet = PricingFleet(case.network; dual_matrix = sparse(case.matrix), algorithm = :rcsp, threads = 3)
        @test add_case!(case, fleet; vessels = 1:12) == 1:12
        @test !is_prepared(fleet)
        @test prepare!(fleet) === fleet && is_prepared(fleet)
        partial = price(fleet, case.duals; negative_only = false)
        @test partial.num_vessels == 12
        @test add_case!(case, fleet; vessels = 13:30) == 13:30
        @test !is_prepared(fleet) && length(fleet) == 30 == num_vessels(fleet)
        @test same(snapshot(solve(fleet; negative_only = false)), whole)   # duals survive the addition
        @test is_prepared(fleet)
    end

    @testset "an empty fleet prices to an empty result" begin
        case = make_case(0)
        result = price(PricingFleet(case.network; dual_matrix = sparse(case.matrix)), case.duals)
        @test result.num_vessels == 0 && num_columns(result) == 0
        @test best_reduced_cost(result) == Inf && converged(result)
        @test size(coefficient_matrix(result)) == (7, 0)
    end

    @testset "cost offsets, masks and forbidden edges" begin
        network = chain()
        fleet = PricingFleet(network; num_constraints = 0)
        mask = trues(5, num_edges(network))
        mask[4, [1, 3]] .= false
        mask[5, [7, 8]] .= false
        add_vessels!(fleet; ids = ["plain", "offset", "forbidden", "masked", "cut"], source = 1, target = 5,
                     cost_offsets = [nothing, Dict(1 => 10.0, 2 => -1.0), nothing, nothing, nothing],
                     forbidden_edges = [nothing, nothing, [5], nothing, nothing], edge_mask = mask)
        result = price(fleet, Float64[]; negative_only = false)
        by_id = Dict(c.vessel => c for c in columns(result))
        @test by_id["plain"].edges == [1, 3, 5, 7] && by_id["plain"].original_cost == 4.0
        @test by_id["offset"].edges == [2, 3, 5, 7] && by_id["offset"].original_cost == 7.0
        @test by_id["forbidden"].edges == [1, 3, 6, 7]
        @test by_id["masked"].edges == [2, 4, 5, 7] && by_id["masked"].original_cost == 12.0
        @test !haskey(by_id, "cut")
        @test statuses(result) == [fill(:optimal, 4); :unreachable]
        @test reachable(fleet) == [true, true, true, true, false]
        @test same(snapshot(price(fleet, Float64[]; negative_only = false)), snapshot(result))
    end

    @testset "offset formats agree and duplicates add up" begin
        network = chain()
        E = num_edges(network)
        dense = zeros(2, E)
        dense[1, 1], dense[2, 3] = 7.0, Inf
        results = []
        for offsets in (dense, sparse(dense), [Dict(1 => 7.0), Dict(3 => Inf)], [dense[1, :], dense[2, :]])
            fleet = PricingFleet(network; num_constraints = 0)
            add_vessels!(fleet; source = 1, target = 5, cost_offsets = offsets)
            push!(results, snapshot(price(fleet, Float64[]; negative_only = false)))
        end
        @test all(same(r, results[1]) for r in results)
        @test results[1][6] == [8.0, 8.0]   # original costs
        fleet = PricingFleet(network; num_constraints = 0)
        add_vessels!(fleet; source = 1, target = 5, cost_offsets = [Dict(1 => 3.0)], forbidden_edges = [[2, 2]])
        @test price(fleet, Float64[]; negative_only = false).original_costs == [7.0]
    end

    @testset "per-vessel resource limits" begin
        network = chain(; fuel = 8.0)   # all cheap edges need 8 fuel, all dear ones 4
        fleet = PricingFleet(network; num_constraints = 0)
        @test fleet.algorithm === :rcsp
        add_vessels!(fleet; source = 1, target = 5, resource_limits = (fuel = [8.0, 6.0, 4.0, 3.0, Inf, 100.0],))
        add_vessels!(fleet; source = 1, target = 5)                                   # the graph's bound
        add_vessels!(fleet; source = [1, 1], target = [5, 5], resource_limits = [5.0; 7.0;;])
        result = price(fleet, Float64[]; negative_only = false)
        @test result.original_costs == [4.0, 12.0, 20.0, 4.0, 4.0, 4.0, 16.0, 8.0]
        @test statuses(result) == [fill(:optimal, 3); :infeasible; fill(:optimal, 5)]
        @test result.best_reduced_costs[4] == Inf
        @test result.resources[:, 1] == [8.0, 6.0, 4.0, 8.0, 8.0, 8.0, 5.0, 7.0]
        @test columns(result)[2].resources == (fuel = 6.0,)
        @test all(reachable(fleet))   # reachability ignores resources
    end

    @testset "vessel-specific coefficients and fixed parts" begin
        network = chain(2)
        shared = sparse([1.0 0 0 0; 0 0 1.0 0; 0 0 0 0])
        extra = sparse([0 0 0 0; 0 0 2.0 0; 0 3.0 0 0])
        for cost_update in COST_UPDATES
            fleet = PricingFleet(network; dual_matrix = shared, cost_update)
            add_vessels!(fleet; ids = ["shared", "own"], source = 1, target = 3,
                         edge_coefficients = Dict(2 => extra), fixed_cost = [0.0, 2.5],
                         fixed_coefficients = sparse([0 0 0; 0 0 1.0]))
            # Row 3 only matters to "own": edge 2 gets 3 * 4 = 12 cheaper for it.
            result = price(fleet, [1.0, 1.0, 4.0]; negative_only = false)
            shared_column, own = columns(result)
            @test shared_column.edges == [1, 3]
            @test shared_column.reduced_cost == 0.0
            @test dense_coefficients(shared_column) == [1.0, 1.0, 0.0]
            @test own.edges == [2, 3]
            @test dense_coefficients(own) == [0.0, 3.0, 4.0]
            @test own.original_cost == 8.5
            @test own.reduced_cost == 8.5 - 19.0
            @test Matrix(coefficient_matrix(result)) == [1.0 0.0; 1.0 3.0; 0.0 4.0]
        end
    end

    @testset "cancelling coefficients are dropped from columns" begin
        fleet = PricingFleet(chain(1); dual_matrix = [1.0 0.0; 1.0 0.0])
        add_vessels!(fleet; source = 1, target = 2, edge_coefficients = [sparse([-1.0 0.0; 0.0 0.0])])
        column = columns(price(fleet, [100.0, 1.0]; negative_only = false))[1]
        @test column.edges == [1]
        @test column.coefficient_indices == [2]
        @test column.reduced_cost == 0.0
    end

    @testset "sources and targets accept states, ids and scalars" begin
        graph = Graph(StateSpace(day = 0:2, port = ["A", "B", "C"]))
        add_edge!(graph, (0, "A"), (1, "B"); cost = 1.0)
        add_edge!(graph, (1, "B"), (2, "C"); cost = 1.0)
        add_edge!(graph, (0, "A"), (2, "C"); cost = 5.0)
        network = compile(graph)
        a, b, c = (node_id(network, s) for s in ((0, "A"), (1, "B"), (2, "C")))
        fleet = PricingFleet(network; num_constraints = 0)
        add_vessels!(fleet; source = [(0, "A"), (1, "B")], target = [(2, "C"), (2, "C")])
        add_vessels!(fleet; source = a, target = [b, c])
        add_vessels!(fleet; source = (0, "A"), target = a)   # a vessel that stays where it is
        result = price(fleet, Float64[]; negative_only = false)
        @test [col.path for col in columns(result)] == [[(0, "A"), (1, "B"), (2, "C")], [(1, "B"), (2, "C")],
                                                      [(0, "A"), (1, "B")], [(0, "A"), (1, "B"), (2, "C")],
                                                      [(0, "A")]]
        @test isempty(columns(result)[end].edges) && result.original_costs[end] == 0.0
        @test result.vessel_ids == [1, 2, 3, 4, 5]
    end

    @testset "indexed duals match the sparse matrix" begin
        case = make_case(13; num_vessels = 20)
        rng = StableRNG(0)
        E = num_edges(case.instance)
        row = rand(rng, 0:7, E, 3)
        coefficient = Float64.(rand(rng, -2:2, E, 3))
        mapping = IndexedDuals(row, coefficient; num_constraints = 7)
        @test (num_edges(mapping), CelerisRoute.width(mapping), mapping.num_constraints) == (E, 3, 7)
        dense = zeros(7, E)
        for edge in 1:E, k in 1:3
            row[edge, k] >= 1 && (dense[row[edge, k], edge] += coefficient[edge, k])
        end
        @test Matrix(matrix(mapping)) == dense
        case.matrix = dense
        reference = snapshot(price(case_fleet(case; threads = 1), case.duals; negative_only = false))
        local result
        for cost_update in (:auto, COST_UPDATES...)
            fleet = PricingFleet(case.network; dual_mapping = mapping, algorithm = :rcsp, cost_update)
            @test fleet.cost_update === (cost_update === :auto ? :indexed : cost_update)
            add_case!(case, fleet)
            result = price(fleet, case.duals; negative_only = false)
            @test same(snapshot(result), reference)
            @test Matrix(dual_matrix(fleet)) == dense
        end
        check_against_reference(case, result)
    end

    @testset "port-time-product duals" begin
        # Two ports, three days, two products; every edge discharges at one
        # (port, day, product), edge 4 is ballast.
        graph = Graph(num_vertices = 4)
        add_edges!(graph, [1, 1, 2, 3], [2, 3, 4, 4]; cost = 10.0)
        network = compile(graph)
        mapping = PortTimeProductDuals([1, 2, 2, 0], [1, 2, 3, 1], [2, 1, 2, 1], [5.0, 2.0, 1.0, 9.0];
                                       shape = (2, 3, 2), extra_constraints = 1)
        @test mapping.shape == (2, 3, 2) && mapping.num_constraints == 13
        @test vec(mapping.row) == [7, 4, 12, 0]   # column-major: port fastest
        @test row_of(mapping, 2, 3, 2) == 12
        @test_throws BoundsError row_of(mapping, 3, 1, 1)
        duals = zeros(2, 3, 2)
        duals[1, 1, 2] = 1.0   # edge 1: 5 * 1
        duals[2, 2, 1] = 4.0   # edge 2: 2 * 4
        duals[2, 3, 2] = 3.0   # edge 3: 1 * 3
        flat = flatten(mapping, duals, [6.0])
        @test length(flat) == 13 && flat[13] == 6.0
        @test_throws ArgumentError flatten(mapping, duals)
        @test_throws ArgumentError flatten(mapping, zeros(3, 2, 2), [0.0])
        fleet = PricingFleet(network; dual_mapping = mapping)
        @test fleet.cost_update === :indexed && fleet.num_constraints == 13
        add_vessels!(fleet; ids = ["a", "b"], source = 1, target = 4,
                     fixed_coefficients = [Dict(13 => 1.0), nothing])
        a, b = columns(price(fleet, flat; negative_only = false))
        @test b.reduced_cost == 12.0 && a.reduced_cost == 12.0 - 6.0
        @test dense_coefficients(a)[13] == 1.0
        plain = PortTimeProductDuals([1, 2, 2, 0], [1, 2, 3, 1], [2, 1, 2, 1], [5.0, 2.0, 1.0, 9.0])
        @test plain.shape == (2, 3, 2) && plain.extra_constraints == 0
        fleet = PricingFleet(network; dual_mapping = plain, cost_update = :shared_sparse)
        add_vessels!(fleet; source = 1, target = 4)
        @test price(fleet, duals; negative_only = false).reduced_costs == [12.0]   # 3-d duals
        update_duals!(fleet, vec(duals))
        @test solve(fleet; negative_only = false).reduced_costs == [12.0]
    end

    @testset "indexed duals validation" begin
        @test_throws MethodError IndexedDuals([0.5, 1.0])
        @test_throws ArgumentError IndexedDuals([1, 5]; num_constraints = 4)
        @test_throws ArgumentError IndexedDuals([1, 2, 3], [1.0, 2.0])
        @test_throws ArgumentError IndexedDuals([1, 2], [1.0, NaN])
        @test IndexedDuals([1, 0], [1.0, NaN]).num_constraints == 1   # unused pair
        @test_throws ArgumentError PortTimeProductDuals([1, 2], [1], [1, 1])
        @test_throws ArgumentError PortTimeProductDuals([1, 3], [1, 1], [1, 1]; shape = (2, 1, 1))
        @test_throws ArgumentError PortTimeProductDuals([1], [1], [1]; extra_constraints = -1)
    end

    # ------------------------------------- interruption, cancellation, failures

    @testset "a time limit of zero interrupts every vessel" begin
        case = make_case(2)
        for scheduler in SCHEDULERS
            fleet = case_fleet(case; scheduler)
            result = price(fleet, case.duals; negative_only = false, time_limit = 0)
            @test result.timed_out && !result.cancelled
            @test result.num_interrupted == num_case_vessels(case) == length(interrupted(result))
            @test all(==(:interrupted), statuses(result))
            @test all(isnan, result.best_reduced_costs)
            @test num_columns(result) == 0
            @test !all_priced_exactly(result) && !converged(result)   # no column, yet no proof
            @test isnan(best_reduced_cost(result))
            @test occursin("not priced", sprint(show, result))
            check_against_reference(case, price(fleet, case.duals; negative_only = false, time_limit = 60))
            check_against_reference(case, solve(fleet; negative_only = false))
        end
    end

    @testset "an expiring time limit keeps what was priced ($scheduler)" for scheduler in SCHEDULERS
        fleet = heavy_fleet(; scheduler)
        complete = price(fleet, Float64[]; negative_only = false)
        @test all_priced_exactly(complete) && num_columns(complete) == length(fleet)
        result = price(fleet, Float64[]; negative_only = false, time_limit = complete.statistics.solve_time / 4)
        if result.num_interrupted == 0
            @info "the solve finished within a quarter of its previous time; skipping"
        else
            @test result.timed_out && !all_priced_exactly(result) && !converged(result)
            done = result.status_codes .!= 3
            @test result.num_interrupted == count(!, done)
            @test num_columns(result) == count(done)
            @test result.best_reduced_costs[done] == complete.best_reduced_costs[done]
            @test all(isnan, result.best_reduced_costs[.!done])
            for column in columns(result)
                @test column.edges == columns_of(complete, column.vessel_index)[1].edges
            end
        end
        @test same(snapshot(price(fleet, Float64[]; negative_only = false)), snapshot(complete))
    end

    @testset "cancel! from another task ($scheduler)" for scheduler in SCHEDULERS
        if Threads.nthreads() < 2
            @info "cancel! test needs julia --threads=2 or more; skipped"
            @test_skip false
            continue
        end
        fleet = prepare!(heavy_fleet(; num_vessels = 1500, scheduler))
        cancel!(fleet)   # nothing is running: no effect on the next solve
        complete = price(fleet, Float64[]; negative_only = false)
        @test !complete.cancelled && all_priced_exactly(complete)
        # The canceller spins on its own thread without allocating, while this
        # task prices.
        started = Threads.Atomic{Bool}(false)
        stop = Threads.Atomic{Bool}(false)
        main = Threads.threadid()
        canceller = Threads.@spawn begin
            Threads.threadid() == main && return false
            started[] = true
            while !stop[]
                cancel!(fleet)
            end
            true
        end
        while !started[] && !istaskdone(canceller)
            yield()
        end
        if istaskdone(canceller)
            @info "the canceller was scheduled on the main thread; skipped"
            continue
        end
        result = price(fleet, Float64[]; negative_only = false)
        stop[] = true
        @test fetch(canceller)
        @test result.cancelled && !result.timed_out
        @test 0 < result.num_interrupted <= length(fleet)
        @test !all_priced_exactly(result) && !converged(result)
        done = result.status_codes .!= 3
        @test result.best_reduced_costs[done] == complete.best_reduced_costs[done]
        again = price(fleet, Float64[]; negative_only = false)   # a cancellation does not outlive its solve
        @test !again.cancelled && same(snapshot(again), snapshot(complete))
    end

    @testset "a failing vessel is reported and the fleet survives ($scheduler)" for scheduler in SCHEDULERS
        case = make_case(4)
        fleet = case_fleet(case; scheduler, threads = 4)
        expected = snapshot(price(fleet, case.duals; negative_only = false))
        CelerisRoute.debug_fail_vessel!(fleet, 6)
        error = try price(fleet, case.duals; negative_only = false) catch e; e end
        @test error isa BatchPricingError
        @test occursin("1 of 24 vessels failed: vessel \"v5\"", error.message)
        @test collect(keys(error.errors)) == [6] && !isempty(error.errors[6])
        @test_throws BatchPricingError solve(fleet)
        CelerisRoute.debug_fail_vessel!(fleet, nothing)
        @test same(snapshot(price(fleet, case.duals; negative_only = false)), expected)
    end

    @testset "a heuristic fleet never claims convergence" begin
        case = make_case(3)
        result = price(case_fleet(case; dominance_tolerance = 0.5), zeros(7); negative_only = true, tolerance = 1e6)
        @test num_columns(result) == 0 && result.num_interrupted == 0
        @test !all_priced_exactly(result) && !converged(result)
    end

    @testset "concurrent calls on one fleet are serialised" begin
        case = make_case(10; num_vessels = 40)
        fleet = case_fleet(case; threads = 3)
        rng = StableRNG(0)
        duals = [random_duals(rng, 7) for _ in 1:6]
        expected = [snapshot(price(fleet, pi; negative_only = false)) for pi in duals]
        tasks = [Threads.@spawn begin
                     local outcome
                     for _ in 1:5
                         outcome = snapshot(price(fleet, duals[i]; negative_only = false))
                     end
                     outcome
                 end for i in eachindex(duals)]
        @test all(same(fetch(t), e) for (t, e) in zip(tasks, expected))
    end

    # ---------------------------------------------------------- validation

    @testset "invalid fleet construction" begin
        case = make_case(0)
        network, matrix_ = case.network, sparse(case.matrix)
        graph = Graph(num_vertices = 2)
        add_edge!(graph, 1, 2; cost = 1.0)
        @test_throws ArgumentError PricingFleet(graph)
        @test_throws MethodError PricingFleet("network")
        @test_throws ArgumentError PricingFleet(network; dual_matrix = matrix_, dual_mapping = IndexedDuals(zeros(Int, 54)))
        @test_throws ArgumentError PricingFleet(network; dual_mapping = IndexedDuals([1, 2]))
        @test_throws ArgumentError PricingFleet(network; dual_mapping = matrix_)
        @test_throws ArgumentError PricingFleet(network; dual_matrix = spzeros(3, 5))
        @test_throws ArgumentError PricingFleet(network; dual_matrix = matrix_, num_constraints = 3)
        for options in ((scheduler = :openmp,), (partitioner = :affinity,), (cost_update = :dense,),
                        (threads = 0,), (threads = "many",), (dominance_tolerance = -1.0,),
                        (bound_cache_bytes = -1,), (algorithm = :dijkstra,), (threads = 2.5,))
            @test_throws ArgumentError PricingFleet(network; dual_matrix = matrix_, options...)
        end
        if tbb_available()
            @test tbb_version() isa String
            @test PricingFleet(network; dual_matrix = matrix_).scheduler === :tbb
        else
            @test_throws ConfigurationError PricingFleet(network; dual_matrix = matrix_, scheduler = :tbb)
            @test tbb_version() === nothing
            @test PricingFleet(network; dual_matrix = matrix_).scheduler === :threads
        end
        fleet = PricingFleet(network; dual_matrix = matrix_, threads = nothing)
        @test fleet.threads >= 1 && fleet.num_constraints == 7
        @test occursin("PricingFleet(vessels=0", sprint(show, fleet))
    end

    @testset "invalid vessels leave the fleet unchanged" begin
        case = make_case(1; num_vessels = 6)
        fleet = case_fleet(case)
        expected = snapshot(price(fleet, case.duals; negative_only = false))
        E = num_edges(case.instance)
        two = (source = [1, 2], target = [3, 4])
        bad = [((source = [1, 2], target = [3, 4, 5]), ArgumentError),
               ((source = [1, 99], target = [3, 4]), InvalidStateError),
               ((source = [1, 0], target = [3, 4]), InvalidStateError),
               ((source = 1,), ArgumentError),
               ((two..., ids = ["v0", "new"]), ArgumentError),   # v0 exists
               ((two..., ids = ["same", "same"]), ArgumentError),
               ((two..., ids = ["only"]), ArgumentError),
               ((two..., resource_limits = (nope = 1.0,)), ArgumentError),
               ((two..., resource_limits = (r0 = [1.0, 2.0, 3.0],)), ArgumentError),
               ((two..., resource_limits = (r0 = NaN,)), ArgumentError),
               ((two..., resource_limits = ones(2, 5)), ArgumentError),
               ((two..., fixed_cost = [1.0, Inf]), ArgumentError),
               ((two..., fixed_cost = [1.0, 2.0, 3.0]), ArgumentError),
               ((two..., fixed_coefficients = [Dict(8 => 1.0), nothing]), ArgumentError),
               ((two..., fixed_coefficients = [Dict(1 => NaN), nothing]), ArgumentError),
               ((two..., fixed_coefficients = ones(2, 3)), ArgumentError),
               ((two..., cost_offsets = [Dict(E + 1 => 1.0), nothing]), ArgumentError),
               ((two..., cost_offsets = [Dict(1 => NaN), nothing]), ArgumentError),
               ((two..., cost_offsets = [Dict(1 => -Inf), nothing]), ArgumentError),
               ((two..., cost_offsets = [nothing]), ArgumentError),
               ((two..., forbidden_edges = [[1], [E + 1]]), ArgumentError),
               ((two..., forbidden_edges = [[0.5], nothing]), ArgumentError),
               ((two..., forbidden_edges = [[1]]), ArgumentError),
               ((two..., edge_mask = trues(2, 3)), ArgumentError),
               ((two..., edge_mask = ones(2, E)), ArgumentError),
               ((two..., edge_coefficients = [spzeros(7, 3), nothing]), ArgumentError),
               ((two..., edge_coefficients = Dict(5 => spzeros(7, E))), ArgumentError),
               ((two..., edge_coefficients = [nothing]), ArgumentError)]
        for (arguments, error) in bad
            @test_throws error add_vessels!(fleet; arguments...)
        end
        @test length(fleet) == 6 && vessel_ids(fleet) == ["v$v" for v in 0:5]
        @test same(snapshot(price(fleet, case.duals; negative_only = false)), expected)
        dag = case_fleet(case; algorithm = :dag)
        error = try add_vessels!(dag; source = 1, target = 2, resource_limits = (r0 = 1.0,)) catch e; e end
        @test error isa ArgumentError && occursin("rcsp", error.msg)
    end

    @testset "untracked resources cannot be limited per vessel" begin
        graph = Graph(num_vertices = 2)
        add_resource!(graph, Resource(:fuel; upper = 5.0))
        add_resource!(graph, Resource(:distance))
        add_edge!(graph, 1, 2; cost = 1.0, resources = (fuel = 1.0, distance = 9.0))
        fleet = PricingFleet(compile(graph); num_constraints = 0)
        error = try add_vessels!(fleet; source = 1, target = 2, resource_limits = (distance = 3.0,)) catch e; e end
        @test error isa ArgumentError && occursin("finite upper", error.msg)
        add_vessels!(fleet; source = 1, target = 2, resource_limits = (fuel = 2.0,))
        @test columns(price(fleet, Float64[]; negative_only = false))[1].resources == (fuel = 1.0, distance = 9.0)
    end

    @testset "invalid solve arguments" begin
        case = make_case(0)
        fleet = case_fleet(case)
        for duals in (zeros(6), zeros(7, 1), fill(NaN, 7), fill(Inf, 7))
            @test_throws ArgumentError price(fleet, duals)
            @test_throws ArgumentError update_duals!(fleet, duals)
        end
        @test_throws ArgumentError price(fleet, "duals")
        @test_throws NotImplementedError price(fleet, case.duals; max_paths_per_vessel = 2)
        for arguments in ((max_paths_per_vessel = 0,), (tolerance = -1.0,), (time_limit = -1.0,), (time_limit = NaN,))
            @test_throws ArgumentError price(fleet, case.duals; arguments...)
        end
        @test_throws MethodError price(fleet, case.duals; time_limit = "soon")
        check_against_reference(case, price(fleet, case.duals; negative_only = false))
    end

    @testset "results" begin
        case = make_case(0)
        result = price(case_fleet(case), case.duals; negative_only = false)
        @test size(result.resources) == (num_columns(result), 2)
        @test length(result.vessel_seconds) == num_case_vessels(case)
        @test result.statistics.vessel_time ≈ sum(result.vessel_seconds)
        @test result.statistics.algorithm === :rcsp
        @test result.statistics.labels_created > 0
        @test occursin("FleetColumn(vessel=", sprint(show, columns(result)[1]))
        @test_throws MethodError length(result)   # an empty result must not read as "converged"
    end

    @testset "memory grows with overlays, not with vessels" begin
        case = make_case(0)
        E = num_edges(case.instance)
        fleet = prepare!(PricingFleet(case.network; dual_matrix = sparse(case.matrix), threads = 2))
        update_duals!(fleet, case.duals)
        empty = memory(fleet)
        @test keys(empty) == (:shared_graph, :shared_pricing, :vessels, :bound_cache, :workspaces, :results, :total)
        @test empty.total == sum(values(empty)[1:end-1])
        @test empty.shared_graph > 0 && empty.shared_pricing > 0
        add_vessels!(fleet; source = fill(1, 1000), target = 2)
        price(fleet, case.duals)
        plain = memory(fleet)
        @test plain.shared_graph == empty.shared_graph
        @test plain.shared_pricing == empty.shared_pricing
        per_vessel = (plain.vessels - empty.vessels) / 1000
        @test 0 < per_vessel < E * 8   # far below one cost array per vessel
        add_vessels!(fleet; source = fill(1, 1000), target = 2, forbidden_edges = fill([1, 2, 3], 1000))
        @test memory(fleet).vessels - plain.vessels > plain.vessels - empty.vessels
    end
end
