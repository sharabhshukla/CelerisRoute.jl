# Small heterogeneous fleet instances, and two ways to solve them: Coluna
# branch-and-price with CelerisRoute pricing callbacks, and the compact
# arc-flow MILP in JuMP + HiGHS that must reach the same optimum.

using Coluna, BlockDecomposition, JuMP, HiGHS
const BD = BlockDecomposition

struct FleetInstance
    days::UnitRange{Int}
    ports::Vector{String}
    sailing::Dict{Tuple{String,String},Int}
    homes::Vector{String}                 # per vessel (or vessel type)
    tanks::Vector{Float64}
    counts::Vector{Int}                   # vessels of each type (1 = a single vessel)
    requests::Vector{Tuple{String,Int,Int,Float64}}   # port, first day, last day, penalty
    sail_cost::Int                        # per day at sea
end

function random_fleet_instance(seed; num_types = 3, days = 8, counts = ones(Int, num_types))
    rng = StableRNG(seed)
    ports = ["A", "B", "C"]
    sailing = Dict(("A", "B") => rand(rng, 1:2), ("A", "C") => rand(rng, 2:3), ("B", "C") => rand(rng, 1:2))
    homes = [rand(rng, ports) for _ in 1:num_types]
    tanks = Float64.(rand(rng, 2:5, num_types))
    requests = [(rand(rng, ports), first, first + rand(rng, 1:2), Float64(rand(rng, 20:60)))
                for first in sort(rand(rng, 2:days-3, 4))]
    return FleetInstance(1:days, ports, sailing, homes, tanks, counts, requests, 7)
end

sail_days(I::FleetInstance, a, b) = get(I.sailing, (a, b), get(I.sailing, (b, a), 0))

"The shared network, the arrival edges per (port, day), and every edge's (from, to)."
function fleet_network(I::FleetInstance)
    states = StateSpace(day = I.days, port = I.ports)
    graph = Graph(states)
    add_resource!(graph, Resource(:fuel; upper = maximum(I.tanks)))
    arrivals = Dict{Tuple{String,Int},Vector{Int}}()
    for day in I.days, port in I.ports
        day + 1 in I.days && add_edge!(graph, (day, port), (day + 1, port); cost = 1)
        for other in I.ports
            d = sail_days(I, port, other)
            if d > 0 && day + d in I.days
                e = add_edge!(graph, (day, port), (day + d, other); cost = I.sail_cost * d,
                              resources = (fuel = d,))
                push!(get!(arrivals, (other, day + d), Int[]), e)
            end
        end
    end
    return compile(graph), arrivals
end

"The link: arrive[(port, day)] counts arrivals, routecost carries the edge costs."
function fleet_link(network, arrivals)
    link = VariableLink(network)
    for e in 1:num_edges(network)
        link!(link, e, :routecost, (), edge_cost(network, e))
    end
    for ((port, day), edges) in sort!(collect(arrivals)), e in edges
        link!(link, e, :arrive, (port, day), 1.0)
    end
    return finalize!(link)
end

function fleet_pricing(I::FleetInstance, network)
    fleet = PricingFleet(network; num_constraints = 0)
    T = length(I.homes)
    add_vessels!(fleet; ids = ["type $t" for t in 1:T], source = [(first(I.days), h) for h in I.homes],
                 target = [(last(I.days), h) for h in I.homes], resource_limits = (fuel = I.tanks,))
    return fleet
end

"""
Coluna branch-and-price. One subproblem per vessel type, with
`upper_multiplicity = counts[t]` identical vessels. Returns the model and the pricer.
"""
function solve_with_coluna(I::FleetInstance; mode = :per_vessel, stabilization = 0.0,
                           time_limit = Inf, record = false, fix_to_zero = nothing,
                           lower_bound_one = nothing)
    network, arrivals = fleet_network(I)
    link = fleet_link(network, arrivals)
    fleet = fleet_pricing(I, network)
    T = 1:length(I.homes)
    R = 1:length(I.requests)
    coluna = optimizer_with_attributes(
        Coluna.Optimizer,
        "params" => Coluna.Params(solver = Coluna.Algorithm.BranchCutAndPriceAlgorithm(
            colgen_stabilization = stabilization)),
        "default_optimizer" => optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false))
    model = BlockModel(coluna)
    @axis(types, T)
    @variable(model, arrive[t in types, port in I.ports, day in I.days], Int, lower_bound = 0)
    @variable(model, routecost[t in types] >= 0)
    @variable(model, skip[r in R] >= 0)
    @constraint(model, cover[r in R],
        sum(arrive[t, I.requests[r][1], day] for t in types for day in I.requests[r][2]:I.requests[r][3]) +
        skip[r] >= 1)
    @objective(model, Min, sum(routecost[t] for t in types) + sum(I.requests[r][4] * skip[r] for r in R))
    @dantzig_wolfe_decomposition(model, decomposition, types)
    if fix_to_zero !== nothing
        t, (port, day) = fix_to_zero
        JuMP.set_upper_bound(arrive[t, port, day], 0.0)
    end
    if lower_bound_one !== nothing
        t, (port, day) = lower_bound_one
        JuMP.set_lower_bound(arrive[t, port, day], 1.0)
    end
    pricer = ColunaPricer(fleet, link; variables = t -> (arrive = arrive[t, :, :], routecost = routecost[t]),
                          vessel_of = spid -> spid, mode, time_limit, record)
    for (t, sp) in enumerate(BD.getsubproblems(decomposition))
        BD.specify!(sp; lower_multiplicity = 0, upper_multiplicity = I.counts[t], solver = pricer[t])
    end
    # Coluna has no MOI.Silent; its log goes to stdout.
    redirect_stdout(devnull) do
        optimize!(model)
    end
    return model, pricer
end

"The compact arc-flow MILP over every vessel; its optimum is the reference."
function solve_compact(I::FleetInstance; fix_to_zero = nothing)
    network, arrivals = fleet_network(I)
    E = 1:num_edges(network)
    vessels = [t for t in 1:length(I.homes) for _ in 1:I.counts[t]]
    V = 1:length(vessels)
    states = StateSpace(day = I.days, port = I.ports)
    source(v) = id(states, (first(I.days), I.homes[vessels[v]]))
    sink(v) = id(states, (last(I.days), I.homes[vessels[v]]))
    src, dst = edge_source(network), edge_target(network)
    fuel = edge_resource(network, :fuel)
    model = Model(HiGHS.Optimizer)
    set_silent(model)
    @variable(model, y[V, E], Bin)
    @variable(model, used[V], Bin)
    @variable(model, skip[1:length(I.requests)] >= 0)
    for v in V, n in 1:num_vertices(network)
        outflow = sum(y[v, e] for e in E if src[e] == n; init = 0)
        inflow = sum(y[v, e] for e in E if dst[e] == n; init = 0)
        balance = (n == source(v) ? used[v] : 0) - (n == sink(v) ? used[v] : 0)
        @constraint(model, outflow - inflow == balance)
    end
    @constraint(model, [v in V], sum(fuel[e] * y[v, e] for e in E) <= I.tanks[vessels[v]])
    for (r, (port, first, last, _)) in enumerate(I.requests)
        arriving = [e for day in first:last for e in get(arrivals, (port, day), Int[])]
        @constraint(model, sum(y[v, e] for v in V for e in arriving; init = 0) + skip[r] >= 1)
    end
    if fix_to_zero !== nothing
        t, (port, day) = fix_to_zero
        for v in V
            vessels[v] == t || continue
            for e in get(arrivals, (port, day), Int[])
                fix(y[v, e], 0; force = true)
            end
        end
    end
    @objective(model, Min, sum(edge_cost(network, e) * y[v, e] for v in V for e in E) +
                           sum(I.requests[r][4] * skip[r] for r in 1:length(I.requests)))
    optimize!(model)
    @assert termination_status(model) == MOI.OPTIMAL
    return objective_value(model)
end
