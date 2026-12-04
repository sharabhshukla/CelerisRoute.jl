# The solver-neutral layer

A branch-and-price framework does not think in edges. It describes a pricing
subproblem by a handful of variables, such as a load per port and day or the
route's cost, and hands over their reduced costs ``\bar d``. A
[`VariableLink`](@ref) says how much using each edge contributes to each
variable, as a sparse matrix ``M`` (variables × edges). Then

```math
\bar c = M^\top \bar d \quad \text{(edge reduced costs)}, \qquad
v_P = M x_P \quad \text{(the variables' values on path } P\text{)}
```

and [`price(fleet, vessel, d̄; link)`](@ref price(::PricingFleet, ::Integer, ::AbstractVector{<:Real}))
prices one vessel with those costs. Coluna uses this layer; so can any other
framework, or a hand-written loop.

## Linking edges to variables

```@example neutral
using CelerisRoute

graph = Graph(num_vertices = 3)
add_edges!(graph, [1, 2, 1], [2, 3, 3]; cost = [1.0, 2.0, 5.0])
network = compile(graph)

link = VariableLink(network)
link!(link, 1, :load, ("A", 1), 3.0)     # using edge 1 loads 3 at port A on day 1
link!(link, 2, :load, ("B", 2), 5.0)
for e in 1:num_edges(network)
    link!(link, e, :routecost, (), edge_cost(network, e))   # the route cost is a variable too
end
finalize!(link)
keys(link)
```

```@example neutral
Matrix(matrix(link))
```

Keys are `(name, index)` with `index` a tuple (`()` for a scalar variable).
Only what the master needs becomes a variable; edges that touch no variable
have reduced cost 0 unless a variable such as `routecost` carries their cost.

## Pricing one vessel

```@example neutral
fleet = PricingFleet(network; num_constraints = 0)
add_vessels!(fleet; source = 1, target = 3)

d̄ = [-2.0, 0.5, 1.0]   # reduced costs of (load A 1), (load B 2), routecost
result = price(fleet, 1, d̄; link, negative_only = false)
column = result[1]
column.edges, column.reduced_cost, column.values
```

`column.values` is ``M x_P``, the value of every linked variable on the
column, ready to be sent to the framework. The result also carries:

- `status`: `:optimal`, `:unreachable`, `:infeasible`, or `:interrupted` when
  `time_limit` stopped the search;
- `exact`: whether the search ran to completion with an exact algorithm;
- `best_reduced_cost`: exact when `exact`;
- `lower_bound`: **always** a valid lower bound on the minimum reduced cost:
  the exact minimum, or after an interrupted or heuristic search the minimum
  with the resource limits ignored. This is what a framework may submit as the
  subproblem's dual bound.

`forbidden_edges` removes edges for one call, for example those of variables a
branching decision fixed to zero. `exclude_fixed = true` leaves out the
vessel's fixed cost and fixed coefficients for frameworks that price them
separately. Calls for different vessels may run in parallel tasks.

Without a link, `price(fleet, vessel, edge_costs)` takes one reduced cost per
edge directly.

## Column generation without a framework

[`examples/neutral_cg.jl`](https://github.com/sharabhshukla/CelerisRoute.jl/blob/main/examples/neutral_cg.jl)
is a complete Dantzig–Wolfe column generation on a JuMP master that uses only
`VariableLink` and `price`: each round, the reduced cost of a subproblem
variable is its objective coefficient minus the duals of the master rows it
enters, and the convexity dual is subtracted from each column's reduced cost
in the master. It reaches the same optimum as the engine-based
`column_generation.jl`.
