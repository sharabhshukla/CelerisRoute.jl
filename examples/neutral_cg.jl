# Column generation through the solver-neutral layer only.
#
# The planning problem of column_generation.jl, written the way a
# Dantzig-Wolfe framework sees it. Each vessel's pricing subproblem has a few
# variables, not one per edge:
#
#     deliver[k]   1 if the vessel's route serves contract k
#     routecost    the cost of the route
#
# A VariableLink says which edges move which variable. The master knows only
# these variables; the network stays inside CelerisRoute:
#
#     minimise    sum_{v,r} routecost[v,r] λ[v,r]  +  sum_k penalty[k] s[k]
#     subject to  sum_{v,r} deliver[v,r][k] λ[v,r] + s[k] >= 1   for every contract k
#                 sum_r λ[v,r]                         <= 1   for every vessel v
#
# Each round, the reduced cost of a subproblem variable is its objective
# coefficient minus the duals of the rows it appears in, and
# price(fleet, v, d̄; link) finds the vessel's best route for those costs.
#
# Run with:  julia --project=examples examples/neutral_cg.jl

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
const CONTRACTS = [("Mumbai", 4, 8, 300),
                   ("Singapore", 8, 14, 400),
                   ("Rotterdam", 13, 20, 500),
                   ("Mumbai", 16, 22, 300),
                   ("Singapore", 20, 27, 400)]
const VESSELS = ["Aurora" => "Dubai", "Borealis" => "Dubai", "Calypso" => "Singapore"]
sailing_days(a, b) = get(SAILING_DAYS, (a, b), get(SAILING_DAYS, (b, a), nothing))

# ---- the network, and how its edges move the subproblem variables -------------
states = StateSpace(day = DAYS, port = PORTS, cargo = ["empty", "full"])
graph = Graph(states)
add_resource!(graph, Resource(:fuel; upper = 26))
deliveries = Pair{Int,Int}[]   # edge => contract

for day in DAYS, port in PORTS
    for cargo in ["empty", "full"]
        here = (day, port, cargo)
        day + 1 in DAYS && add_edge!(graph, here, (day + 1, port, cargo); cost = 1)
        for other in PORTS
            duration = sailing_days(port, other)
            if duration !== nothing && day + duration in DAYS
                add_edge!(graph, here, (day + duration, other, cargo); cost = 10 * duration,
                          resources = (fuel = duration,))
            end
        end
    end
    day + 1 in DAYS || continue
    if port == "Dubai"
        add_edge!(graph, (day, port, "empty"), (day + 1, port, "full"); cost = 20)
    else
        edge = add_edge!(graph, (day, port, "full"), (day + 1, port, "empty"); cost = 20)
        for (k, (customer, first, last, _)) in enumerate(CONTRACTS)
            customer == port && first <= day <= last && push!(deliveries, edge => k)
        end
    end
end
network = compile(graph)

link = VariableLink(network)
for e in 1:num_edges(network)
    link!(link, e, :routecost, (), edge_cost(network, e))   # the route's cost is a variable too
end
for (edge, k) in deliveries
    link!(link, edge, :deliver, (k,), 1.0)
end
for k in eachindex(CONTRACTS)
    add_variable!(link, :deliver, (k,))   # also contracts no edge can serve
end
finalize!(link)
println(link)

# The vessels: one shared network, each with its own start and end.
fleet = PricingFleet(network; num_constraints = 0)
add_vessels!(fleet; ids = first.(VESSELS),
             source = [(1, home, "empty") for (_, home) in VESSELS],
             target = [(30, home, "empty") for (_, home) in VESSELS])

# ---- the master: a column per route, holding the route's variable values ----
routecost = variable_index(link, :routecost)
deliver = [variable_index(link, :deliver, (k,)) for k in eachindex(CONTRACTS)]
columns = Tuple{Int,SparseVector{Float64,Int}}[]   # (vessel, values of the linked variables)

function solve_master(columns)
    model = Model(HiGHS.Optimizer)
    set_silent(model)
    @variable(model, λ[1:length(columns)] >= 0)
    @variable(model, s[1:length(CONTRACTS)] >= 0)
    @constraint(model, cover[k = eachindex(CONTRACTS)],
                sum(values[deliver[k]] * λ[j] for (j, (_, values)) in enumerate(columns); init = 0.0) + s[k] >= 1)
    @constraint(model, convexity[v = eachindex(VESSELS)],
                sum(λ[j] for (j, (w, _)) in enumerate(columns) if w == v; init = 0.0) <= 1)
    @objective(model, Min, sum(values[routecost] * λ[j] for (j, (_, values)) in enumerate(columns); init = 0.0) +
                           sum(CONTRACTS[k][4] * s[k] for k in eachindex(CONTRACTS)))
    optimize!(model)
    return objective_value(model), dual.(cover), dual.(convexity)
end

println("round  columns  master cost  new routes")
local objective
for round in 1:50
    global objective
    objective, duals, μ = solve_master(columns)

    # Reduced costs of the subproblem variables: objective coefficient minus
    # the duals of the master rows they enter.
    d̄ = zeros(length(link))
    d̄[routecost] = 1.0
    d̄[deliver] .= .-duals

    new_routes = 0
    for v in eachindex(VESSELS)
        result = price(fleet, v, d̄; link)   # exact, with a valid lower bound in any case
        for column in result
            # The convexity dual belongs to the master; the layer does not know it.
            column.reduced_cost - μ[v] < -1e-6 || continue
            push!(columns, (v, column.values))
            new_routes += 1
        end
    end
    @printf("%5d  %7d  %11.2f  %10d\n", round, length(columns) - new_routes, objective, new_routes)
    new_routes == 0 && break
end

@printf("\nLP optimum: %.2f with %d generated routes\n", objective, length(columns))
