# Column generation for a whole fleet with one PricingFleet.
#
# column_generation.jl builds one pricing engine per vessel. That is fine for
# three vessels. This script plans twelve, and they are not alike: each has its
# own home port, fuel tank and hire, and the largest ones cannot enter Mumbai.
# A PricingFleet keeps the network and the reduced costs once, stores only these
# differences per vessel, and prices all vessels in one call on all cores.
#
# The master problem is the same as in column_generation.jl:
#
#     minimise    sum_r cost[r] x[r]  +  sum_k penalty[k] s[k]
#     subject to  sum_r delivers[k, r] x[r] + s[k] >= 1    for every contract k
#                 - sum_{r of vessel v} x[r]       >= -1   for every vessel v
#
# Run with:  julia --project=examples examples/fleet_pricing.jl

using CelerisRoute
using HiGHS
using JuMP
using Printf
using SparseArrays

const DAYS = 1:30
const PORTS = ["Dubai", "Mumbai", "Singapore", "Rotterdam"]
const SAILING_DAYS = Dict(
    ("Dubai", "Mumbai") => 3,
    ("Dubai", "Singapore") => 7,
    ("Dubai", "Rotterdam") => 12,
    ("Mumbai", "Singapore") => 5,
    ("Mumbai", "Rotterdam") => 13,
    ("Singapore", "Rotterdam") => 16,
)
const FUEL_COST_PER_DAY = 10
const PORT_FEE_PER_DAY = 1
const LOADING_COST = 20
const UNLOADING_COST = 20

# A delivery every three days per port: (port, first day, last day, penalty if nobody delivers)
CONTRACTS = Tuple{String,Int,Int,Int}[]
for first in 4:3:25
    push!(CONTRACTS, ("Mumbai", first, first + 2, 300))
end
for first in 8:3:25
    push!(CONTRACTS, ("Singapore", first, first + 2, 400))
end
for first in 13:3:27
    push!(CONTRACTS, ("Rotterdam", first, first + 2, 500))
end

# Twelve vessels, each a little different.
names = [@sprintf("vessel %02d", v) for v in 1:12]
homes = repeat(["Dubai", "Mumbai", "Dubai", "Singapore", "Mumbai", "Dubai"], 2)
tanks = repeat([14.0, 20.0, 26.0], 4)   # days of sailing
hire = repeat([40.0, 55.0, 70.0], 4)    # paid once if the vessel is used
too_large_for_mumbai = tanks .== 26.0

num_contracts, num_vessels = length(CONTRACTS), length(names)
num_rows = num_contracts + num_vessels
sailing_days(a, b) = get(SAILING_DAYS, (a, b), get(SAILING_DAYS, (b, a), nothing))

# ---- the network: built once, shared by all vessels ---------------------------
states = StateSpace(day = DAYS, port = PORTS, cargo = ["empty", "full"])
graph = Graph(states)
add_resource!(graph, Resource(:fuel; upper = maximum(tanks)))
delivery_rows, delivery_edges = Int[], Int[]   # which edge delivers which contract
mumbai_edges = Int[]                           # every edge that arrives in Mumbai

for day in DAYS, port in PORTS
    for cargo in ["empty", "full"]
        here = (day, port, cargo)
        day + 1 in DAYS && add_edge!(graph, here, (day + 1, port, cargo); cost = PORT_FEE_PER_DAY)
        for other in PORTS
            duration = sailing_days(port, other)
            if duration !== nothing && day + duration in DAYS
                edge = add_edge!(graph, here, (day + duration, other, cargo);
                                 cost = FUEL_COST_PER_DAY * duration, resources = (fuel = duration,))
                other == "Mumbai" && push!(mumbai_edges, edge)
            end
        end
    end
    day + 1 in DAYS || continue
    if port == "Dubai"
        add_edge!(graph, (day, port, "empty"), (day + 1, port, "full"); cost = LOADING_COST)
    else
        edge = add_edge!(graph, (day, port, "full"), (day + 1, port, "empty"); cost = UNLOADING_COST)
        for (k, (customer, first, last, _)) in enumerate(CONTRACTS)
            if customer == port && first <= day <= last
                push!(delivery_rows, k)
                push!(delivery_edges, edge)
            end
        end
    end
end

network = compile(graph)
A = sparse(delivery_rows, delivery_edges, 1.0, num_rows, num_edges(network))

# ---- the fleet: one network, twelve small vessel profiles ---------------------
fleet = PricingFleet(network; dual_matrix = A)
add_vessels!(fleet;
    ids = names,
    source = [(1, home, "empty") for home in homes],
    target = [(30, home, "empty") for home in homes],
    resource_limits = (fuel = tanks,),
    fixed_cost = hire,
    fixed_coefficients = [Dict(num_contracts + v => -1.0) for v in 1:num_vessels],
    forbidden_edges = [too_large ? mumbai_edges : nothing for too_large in too_large_for_mumbai],
)
println(network)
println(fleet)

# ---- column generation --------------------------------------------------------
"min costs' x  s.t.  M x >= rhs, x >= 0 (or x binary). Returns the model and its rows."
function master(M, costs, rhs; integer = false)
    model = Model(HiGHS.Optimizer)
    set_silent(model)
    integer ? @variable(model, x[1:length(costs)], Bin) : @variable(model, x[1:length(costs)] >= 0)
    @constraint(model, rows, M * x .>= rhs)
    @objective(model, Min, costs' * x)
    optimize!(model)
    return model, rows, x
end

# Start with one column per contract: "do not deliver, pay the penalty".
costs = Float64[penalty for (_, _, _, penalty) in CONTRACTS]
M = sparse(1:num_contracts, 1:num_contracts, 1.0, num_rows, num_contracts)
routes = Any[nothing for _ in CONTRACTS]
rhs = [fill(1.0, num_contracts); fill(-1.0, num_vessels)]

println("\nround  columns  master cost  new routes  pricing")
local objective
for round in 1:99
    model, rows, _ = master(M, costs, rhs)
    global objective = objective_value(model)
    duals = dual.(rows)   # >= rows of a minimisation: the sign the pricing expects

    result = price(fleet, duals; tolerance = 1e-6)   # all twelve vessels, one native call
    @printf("%5d  %7d  %11.2f  %10d  %6.2f ms\n", round, size(M, 2), objective,
            num_columns(result), 1e3 * result.statistics.total_time)
    converged(result) && break   # every vessel priced exactly, none has an improving route

    # The result already holds the new master columns as one sparse matrix.
    global M = hcat(M, coefficient_matrix(result))
    append!(costs, result.original_costs)
    append!(routes, columns(result))
end

@printf("\nLP optimum: %.2f with %d generated routes\n", objective, length(routes) - num_contracts)

# ---- from the LP to a plan ----------------------------------------------------
plan, _, x = master(M, costs, rhs; integer = true)
@printf("Integer plan from these routes: %.2f\n\n", objective_value(plan))

for j in findall(v -> v > 0.5, value.(x))
    if routes[j] === nothing
        port, first, last, penalty = CONTRACTS[j]
        println("nobody delivers to $port in days $first-$last: penalty $penalty")
        continue
    end
    route = routes[j]
    path = route.path
    stops = ["$port (day $day)" for ((day, port, cargo), (_, _, after)) in zip(path, path[2:end])
             if cargo == "full" && after == "empty"]
    @printf("%s from %-9s cost %4.0f, %2.0f of %.0f days at sea, delivers to %s\n", route.vessel,
            homes[route.vessel_index], route.original_cost, route.resources.fuel,
            tanks[route.vessel_index], join(stops, ", "))
end
