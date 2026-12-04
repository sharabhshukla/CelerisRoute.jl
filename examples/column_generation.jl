# Column generation with path pricing, start to finish.
#
# Five customers each want one cargo delivered inside a time window, and three
# tankers can serve them. Skipping a customer is allowed but costs a penalty.
# The master problem chooses one route per vessel:
#
#     minimise    sum_r cost[r] x[r]  +  sum_k penalty[k] s[k]
#     subject to  sum_r delivers[k, r] x[r] + s[k] >= 1    for every contract k
#                 - sum_{r of vessel v} x[r]       >= -1   for every vessel v
#
# (The second row says "at most one route per vessel". It is written with >= so
# that all rows point the same way.)
#
# Nobody can list all routes, so we start with none. Each round the master
# gives a price (dual) to every row, and a shortest path per vessel finds the
# route that those prices make most attractive. When no vessel has a route
# with negative reduced cost, the master is optimal.
#
# Run with:  julia --project=examples examples/column_generation.jl

using CelerisRoute
using HiGHS
using JuMP
using LinearAlgebra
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
const FUEL_TANK = 26   # days of sailing

#                port, first day, last day, penalty if nobody delivers
const CONTRACTS = [("Mumbai", 4, 8, 300),
                   ("Singapore", 8, 14, 400),
                   ("Rotterdam", 13, 20, 500),
                   ("Mumbai", 16, 22, 300),
                   ("Singapore", 20, 27, 400)]
const VESSELS = ["Aurora" => "Dubai", "Borealis" => "Dubai", "Calypso" => "Singapore"]  # name => home port

num_rows = length(CONTRACTS) + length(VESSELS)   # contract rows first, then vessel rows
sailing_days(a, b) = get(SAILING_DAYS, (a, b), get(SAILING_DAYS, (b, a), nothing))

# ---- the network: the same for every vessel -----------------------------------
states = StateSpace(day = DAYS, port = PORTS, cargo = ["empty", "full"])
graph = Graph(states)
add_resource!(graph, Resource(:fuel; upper = FUEL_TANK))
delivery_rows, delivery_edges = Int[], Int[]   # which edge delivers which contract

for day in DAYS, port in PORTS
    for cargo in ["empty", "full"]
        here = (day, port, cargo)
        day + 1 in DAYS && add_edge!(graph, here, (day + 1, port, cargo); cost = PORT_FEE_PER_DAY)
        for other in PORTS
            duration = sailing_days(port, other)
            if duration !== nothing && day + duration in DAYS
                add_edge!(graph, here, (day + duration, other, cargo);
                          cost = FUEL_COST_PER_DAY * duration, resources = (fuel = duration,))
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

# A[k, e] = 1 if edge e delivers contract k. This is all the pricing needs to
# turn master duals into edge costs.
A = sparse(delivery_rows, delivery_edges, 1.0, num_rows, num_edges(network))

# ---- one pricing engine per vessel --------------------------------------------
# Every route of vessel v also has a -1 in that vessel's own row.
engines = [PricingEngine(network, (1, home, "empty"), (30, home, "empty"); dual_matrix = A,
                         fixed_coefficients = Dict(length(CONTRACTS) + v => -1.0), name)
           for (v, (name, home)) in enumerate(VESSELS)]
pricing = BatchPricingEngine(engines)   # solves all engines in parallel

# ---- the master problem -------------------------------------------------------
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
columns = [Vector{Float64}(I[1:num_rows, k]) for k in eachindex(CONTRACTS)]
routes = Any[nothing for _ in CONTRACTS]   # routes[j] = (vessel, route) for route columns
rhs = [fill(1.0, length(CONTRACTS)); fill(-1.0, length(VESSELS))]

println("round  columns  master cost  new routes")
local objective
for round in 1:99
    # For a minimisation, JuMP's duals of >= rows are >= 0: exactly the sign
    # the pricing expects.
    model, rows, _ = master(reduce(hcat, columns), costs, rhs)
    global objective = objective_value(model)
    duals = dual.(rows)

    new_routes = 0
    for ((name, _), result) in zip(VESSELS, solve_batch(pricing, duals; tolerance = 1e-6))
        for route in result   # only routes with a negative reduced cost come back
            push!(costs, route.original_cost)
            push!(columns, dense_coefficients(route))
            push!(routes, (name, route))
            new_routes += 1
        end
    end

    @printf("%5d  %7d  %11.2f  %10d\n", round, length(columns) - new_routes, objective, new_routes)
    new_routes == 0 && break
end

@printf("\nLP optimum: %.2f with %d generated routes\n", objective, length(costs) - length(CONTRACTS))

# ---- from the LP to a plan ----------------------------------------------------
# The LP may mix routes fractionally. Solving the same master with whole
# numbers over the routes found so far gives a plan a dispatcher can use.
# (It is the best plan from these routes; proving it best overall takes branch-and-price.)
plan, _, x = master(reduce(hcat, columns), costs, rhs; integer = true)
@printf("Integer plan: %.2f\n\n", objective_value(plan))

for j in eachindex(costs)
    value(x[j]) < 0.5 && continue
    if routes[j] === nothing
        port, first, last, penalty = CONTRACTS[j]
        println("Nobody delivers to $port in days $first-$last: penalty $penalty")
        continue
    end
    name, route = routes[j]
    @printf("%s: cost %.0f, %.0f days at sea\n", name, route.original_cost, route.resources.fuel)
    path = route.path
    for ((day, port, cargo), (next_day, next_port, next_cargo)) in zip(path, path[2:end])
        if next_port != port
            @printf("  day %2d  sail %s -> %s (%s), arrive on day %d\n", day, port, next_port, cargo, next_day)
        elseif next_cargo != cargo
            @printf("  day %2d  %s in %s\n", day, next_cargo == "full" ? "load" : "deliver", port)
        end
    end
end
