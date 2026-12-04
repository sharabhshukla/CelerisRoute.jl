# Branch-and-price with Coluna.jl, priced by CelerisRoute.
#
# Three tankers of different sizes serve port calls inside time windows. A
# call that nobody makes costs a penalty. The original (compact) model is
# written in JuMP with BlockDecomposition: per vessel v,
#
#     arrive[v, (port, day)]   how often the vessel arrives at port on day
#     routecost[v]             what its route costs
#
# and the master constraints say that each call is made or paid for:
#
#     minimise    sum_v routecost[v] + sum_r penalty[r] skip[r]
#     subject to  sum_v sum_{day in window r} arrive[v, (port_r, day)] + skip[r] >= 1
#
# Coluna decomposes the model by vessel (Dantzig-Wolfe) and calls a pricing
# callback per vessel. ColunaPricer is that callback: it reads the reduced
# costs of the vessel's variables, turns them into edge costs through a
# VariableLink, runs the resource-constrained shortest path on the shared
# network, and hands the best routes back to Coluna as variable values.
#
# Run with:  julia --project=examples examples/coluna_vessel_routing.jl

using CelerisRoute
using BlockDecomposition
using Coluna
using HiGHS
using JuMP

const DAYS = 1:10
const PORTS = ["Dubai", "Mumbai", "Karachi"]
const SAILING_DAYS = Dict(("Dubai", "Mumbai") => 3, ("Dubai", "Karachi") => 2, ("Mumbai", "Karachi") => 2)
const VESSELS = [(name = "Aurora", home = "Dubai", tank = 4.0),      # small tank
                 (name = "Borealis", home = "Dubai", tank = 8.0),
                 (name = "Calypso", home = "Mumbai", tank = 6.0)]
#                port, first day, last day, penalty if nobody calls
const CALLS = [("Mumbai", 3, 5, 60.0),
               ("Karachi", 4, 6, 50.0),
               ("Dubai", 5, 7, 40.0),
               ("Mumbai", 7, 9, 60.0),
               ("Karachi", 8, 10, 50.0)]
sailing_days(a, b) = get(SAILING_DAYS, (a, b), get(SAILING_DAYS, (b, a), nothing))

# ---- the shared network: (day, port) states, waiting and sailing edges -------
states = StateSpace(day = DAYS, port = PORTS)
graph = Graph(states)
add_resource!(graph, Resource(:fuel; upper = maximum(v.tank for v in VESSELS)))
arrivals = Dict{Tuple{String,Int},Vector{Int}}()   # (port, day) => edges arriving there

for day in DAYS, port in PORTS
    day + 1 in DAYS && add_edge!(graph, (day, port), (day + 1, port); cost = 1)   # wait
    for other in PORTS
        duration = sailing_days(port, other)
        if duration !== nothing && day + duration in DAYS
            edge = add_edge!(graph, (day, port), (day + duration, other); cost = 8 * duration,
                             resources = (fuel = duration,))
            push!(get!(arrivals, (other, day + duration), Int[]), edge)
        end
    end
end
network = compile(graph)

# ---- the link: which edges move which subproblem variable ---------------------
link = VariableLink(network)
for e in 1:num_edges(network)
    link!(link, e, :routecost, (), edge_cost(network, e))
end
for ((port, day), edges) in arrivals, e in edges
    link!(link, e, :arrive, (port, day), 1.0)
end
finalize!(link)

# ---- the fleet: one shared network, three vessel profiles ---------------------
fleet = PricingFleet(network; num_constraints = 0)
add_vessels!(fleet; ids = [v.name for v in VESSELS],
             source = [(first(DAYS), v.home) for v in VESSELS],
             target = [(last(DAYS), v.home) for v in VESSELS],
             resource_limits = (fuel = [v.tank for v in VESSELS],))

# ---- the original model, decomposed by vessel ----------------------------------
coluna = optimizer_with_attributes(
    Coluna.Optimizer,
    "params" => Coluna.Params(solver = Coluna.Algorithm.BranchCutAndPriceAlgorithm()),
    "default_optimizer" => optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false))
model = BlockModel(coluna)

@axis(vessels, 1:length(VESSELS))
@variable(model, arrive[v in vessels, port in PORTS, day in DAYS], Int, lower_bound = 0)
@variable(model, routecost[v in vessels] >= 0)
@variable(model, skip[r in eachindex(CALLS)] >= 0)
@constraint(model, call[r in eachindex(CALLS)],
    sum(arrive[v, CALLS[r][1], day] for v in vessels for day in CALLS[r][2]:CALLS[r][3]) + skip[r] >= 1)
@objective(model, Min, sum(routecost) + sum(CALLS[r][4] * skip[r] for r in eachindex(CALLS)))
@dantzig_wolfe_decomposition(model, decomposition, vessels)

# ---- CelerisRoute prices every subproblem --------------------------------------
# variables(v) returns the vessel's JuMP variables keyed like the link: the
# link key (:arrive, (port, day)) is variables(v).arrive[port, day].
pricer = ColunaPricer(fleet, link;
                      variables = v -> (arrive = arrive[v, :, :], routecost = routecost[v]),
                      vessel_of = spid -> spid)
for (v, subproblem) in enumerate(BlockDecomposition.getsubproblems(decomposition))
    specify!(subproblem; lower_multiplicity = 0, upper_multiplicity = 1, solver = pricer[v])
end

optimize!(model)

# ---- the plan --------------------------------------------------------------------
println("\nstatus: ", termination_status(model))
println("optimum: ", objective_value(model))
for v in vessels
    visits = [(day, port) for day in DAYS for port in PORTS if value(arrive[v, port, day]) > 0.5]
    isempty(visits) && (println(VESSELS[v].name, ": stays home"); continue)
    println(VESSELS[v].name, ": cost ", value(routecost[v]), ", arrives at ",
            join(("$port (day $day)" for (day, port) in visits), ", "))
end
for (r, (port, first, last, penalty)) in enumerate(CALLS)
    value(skip[r]) > 0.5 && println("nobody calls at $port in days $first-$last: penalty $penalty")
end
println("pricing callbacks: ", pricer.statistics.callbacks, ", columns submitted: ",
        pricer.statistics.columns)
