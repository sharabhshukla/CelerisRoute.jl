# Fleet pricing

A planning problem rarely has one pricing problem. It has one per vessel,
truck or crew member, hundreds of them, and they are almost the same: the same
network, but a different start, a different tank, a few ports that are off
limits. A [`PricingFleet`](@ref) keeps **one** network and **one** array of
reduced costs and stores each vehicle as a small profile on top.

## A small fleet

Ports over sixteen days, where sailing burns fuel. We remember which edges
arrive where.

```@example fleet
using CelerisRoute, SparseArrays

DAYS = 1:16
PORTS = ["Dubai", "Mumbai", "Singapore"]
SAILING = Dict(("Dubai", "Mumbai") => 3, ("Dubai", "Singapore") => 7, ("Mumbai", "Singapore") => 5)
sailing(a, b) = get(SAILING, (a, b), get(SAILING, (b, a), 0))

states = StateSpace(day = DAYS, port = PORTS)
graph = Graph(states)
add_resource!(graph, Resource(:fuel; upper = 15))
arrivals = Dict(port => Int[] for port in PORTS)
for day in DAYS, port in PORTS
    day + 1 in DAYS && add_edge!(graph, (day, port), (day + 1, port); cost = 1)
    for other in PORTS
        d = sailing(port, other)
        if d > 0 && day + d in DAYS
            push!(arrivals[other], add_edge!(graph, (day, port), (day + d, other);
                                             cost = 10d, resources = (fuel = d,)))
        end
    end
end
network = compile(graph)
```

The master has two demand rows, "call at Mumbai" and "call at Singapore",
followed by one row per vessel saying it sails at most one route:

```@example fleet
names = ["Aurora", "Borealis", "Calypso"]
rows = vcat(fill(1, length(arrivals["Mumbai"])), fill(2, length(arrivals["Singapore"])))
A = sparse(rows, vcat(arrivals["Mumbai"], arrivals["Singapore"]), 1.0, 2 + length(names), num_edges(network))

fleet = PricingFleet(network; dual_matrix = A)
add_vessels!(fleet;
    ids = names,
    source = [(1, "Dubai"), (1, "Dubai"), (1, "Mumbai")],
    target = [(16, "Dubai"), (16, "Dubai"), (16, "Mumbai")],
    resource_limits = (fuel = [15, 6, 15],),                  # Borealis has a small tank
    fixed_cost = [40, 25, 40],                                # hire, paid per route
    fixed_coefficients = [Dict(2 + v => 1.0) for v in 1:3],   # a 1 in the vessel's own row
    forbidden_edges = [nothing, nothing, arrivals["Singapore"]],   # Calypso may not call at Singapore
)
prepare!(fleet)
```

## Pricing

One call folds the duals into the shared reduced costs and prices every vessel:

```@example fleet
result = price(fleet, [100.0, 170.0, 0.0, 0.0, 0.0])
num_columns(result), converged(result), result.best_reduced_costs
```

```@example fleet
[(c.vessel, c.original_cost, c.reduced_cost, c.resources.fuel) for c in columns(result)]
```

The result is shaped like the columns of a master problem:

```@example fleet
Matrix(coefficient_matrix(result)), result.original_costs
```

so a column-generation round is `M = hcat(M, coefficient_matrix(result))` and
`append!(costs, result.original_costs)`.

## When to stop

```@example fleet
result = price(fleet, [100.0, 170.0, -80.0, -6.0, -37.0])
num_columns(result), converged(result)
```

[`converged`](@ref) is true when every vessel was priced exactly and none has a
route with reduced cost below `-tolerance`: the proof that the restricted
master is optimal.

!!! warning "`converged` is false after an interruption"
    With `time_limit = ...` or [`cancel!`](@ref), some vessels may not have
    been priced. `converged` is then false and `all_priced_exactly` tells you
    why. Never stop column generation on "no columns returned" alone.

## What can differ per vessel

| argument of `add_vessels!` | meaning |
|---|---|
| `source`, `target` | where the vessel starts and ends |
| `resource_limits` | its own upper bounds, replacing those of the network |
| `fixed_cost` | a cost per route, such as hire |
| `fixed_coefficients` | route-level master coefficients, such as the convexity row |
| `forbidden_edges` / `edge_mask` | edges the vessel may not use |
| `cost_offsets` | additions to edge costs, such as a more expensive fuel |
| `edge_coefficients` | vessel-specific coefficients on top of the shared matrix |

Only the differences are stored; [`memory`](@ref) shows where the bytes go.

## Threads, schedulers and dual updates

All vessels are priced on native threads (`threads = :auto` is one per CPU).
`scheduler = :tbb` uses a oneTBB work-stealing arena in builds with oneTBB
([`tbb_available`](@ref)), `:threads` plain native threads. Results are
bit-identical for every scheduler and thread count.

When every edge touches a small fixed number of master rows known by index,
[`IndexedDuals`](@ref) replaces the sparse matrix with a flat gather;
[`PortTimeProductDuals`](@ref) is the same for rows indexed by
`(port, day, product)`, numbered so that a Julia array of size
`(ports, days, products)` can be passed as duals as it is.

## Engine or fleet?

Use engines for a handful of subproblems or when the networks differ. Use a
fleet when many subproblems share one network: on the Python package's 125-vessel
benchmark, one shared network needs 124 MB where a graph per vessel needs 975 MB.
