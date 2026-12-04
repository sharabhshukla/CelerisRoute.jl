# Pricing with duals

Column generation solves a large linear program by keeping only a few of its
columns and asking a *pricing problem* for more. When a column is a path in a
network, the pricing problem is a shortest path with edge costs reduced by the
duals of the master.

## The setting

The master is a minimisation with one column per path ``P``; a path collects
its cost and its coefficients edge by edge,
``c_P = \sum_{e \in P} c_e`` and ``a_{kP} = \sum_{e \in P} A_{ke}``, so with duals
``\pi`` its reduced cost is again a path length:

```math
\bar c_P = c_P - \sum_k \pi_k a_{kP} = \sum_{e \in P} \Bigl( c_e - \sum_k \pi_k A_{ke} \Bigr)
```

You supply the matrix ``A`` once; each iteration you supply ``\pi``.

## A pricing engine

```@example pricing
using CelerisRoute

states = StateSpace(day = 1:3, port = ["A", "B"])
graph = Graph(states)
add_resource!(graph, Resource(:fuel; upper = 10))
add_edge!(graph, (1, "A"), (2, "A"); cost = 1, resources = (fuel = 1,))   # edge 1
add_edge!(graph, (1, "A"), (2, "B"); cost = 5, resources = (fuel = 6,))   # edge 2
add_edge!(graph, (2, "A"), (3, "B"); cost = 9, resources = (fuel = 6,))   # edge 3
add_edge!(graph, (2, "B"), (3, "B"); cost = 1, resources = (fuel = 5,))   # edge 4
network = compile(graph)

A = [0.0 0.0 1.0 1.0]   # one master row: "arrive at B on day 3"
engine = PricingEngine(network, (1, "A"), (3, "B"); dual_matrix = A)
```

`A` has one row per master constraint and one column per edge, dense or
sparse. Building the engine prunes the network to the vertices between source
and target, stores ``A`` in a form that is fast to multiply, and allocates the
solver workspace, once.

```@example pricing
result = solve(engine, [12.0])
column = result[1]
column.original_cost, column.reduced_cost, column.path, dense_coefficients(column), column.resources
```

A [`Column`](@ref) is everything the master needs: the objective coefficient,
the constraint coefficients (`coefficient_indices` and `coefficient_values`,
`coefficients(column)` as a `SparseVector`, `dense_coefficients(column)`) and
the path itself.

## The convergence certificate

By default `solve` returns only columns with reduced cost below `-tolerance`.
`best_reduced_cost` is the exact minimum over all feasible paths whether or not
a column comes back:

```@example pricing
result = solve(engine, [4.0])
length(result), result.best_reduced_cost
```

When it is not negative for any subproblem, the restricted master is optimal
for the full problem. Pass `negative_only = false` to get the best path
whatever its sign.

## Dual signs

`duals` must be the usual LP duals of a minimisation problem: ``\pi_k \ge 0``
for `>=` rows, ``\pi_k \le 0`` for `<=` rows, free for `=` rows. JuMP's
`dual(constraint)` of a minimisation model has exactly this sign (the test
suite checks it against JuMP's own reduced costs). For a maximisation master,
minimise the negated objective instead.

## Terms that do not live on edges

Route-level terms, such as a vehicle's fixed charge and its convexity row, are
given to the engine as `fixed_cost` and `fixed_coefficients` (a vector, a
`SparseVector` or a `Dict(row => value)`). They are part of every
`reduced_cost`, `original_cost` and coefficient vector the engine returns.

## K best paths and many subproblems

On an unconstrained network an engine returns the `k` cheapest distinct paths
with `solve(engine, duals; max_paths = k)`. The resource-constrained solver
returns one path per call.

[`BatchPricingEngine`](@ref) solves many engines on native threads;
`solve_batch(batch, duals)` returns `results[i]` for `engines[i]`, identical to
solving them one by one. When many subproblems share **one** network and
differ only in start, end or limits, a [`PricingFleet`](fleet.md) is the better
tool.
