# Modelling a network

Everything starts with a directed acyclic graph. This page shows how to
describe one in terms of your problem rather than integer ids.

## States

A [`StateSpace`](@ref) is the Cartesian product of named dimensions. Each
combination is one vertex.

```@example model
using CelerisRoute

states = StateSpace(day = 1:30, port = ["Dubai", "Mumbai", "Singapore"], cargo = ["empty", "full"])
```

```@example model
dimension_names(states), size(states), length(states)
```

A state is a `Tuple` in dimension order, a `NamedTuple`, or keyword arguments:

```@example model
id(states, (4, "Mumbai", "full")), id(states; day = 4, port = "Mumbai", cargo = "full")
```

```@example model
decode(states, 22)
```

Ids are dense and deterministic: the mixed-radix position with the last
dimension varying fastest, plus one. A value outside a dimension throws
[`InvalidStateError`](@ref) instead of creating a vertex.

!!! tip "Not every state has to be used"
    The state space is a full grid, but a state without edges costs four bytes
    and no solver time. Declare the grid generously and add only the edges that
    make sense.

## Edges

An edge goes from one state to another, has a cost, and optionally consumes
[resources](resources.md). [`add_edge!`](@ref) returns the edge's id, counting
from 1 in insertion order. Keep the ids you care about: they are how you tell a
pricing engine which edges belong to which master constraint.

```@example model
graph = Graph(states)
edge = add_edge!(graph, (1, "Dubai", "empty"), (2, "Dubai", "full"); cost = 50.0)
```

Parallel edges and negative costs are allowed; cycles are not (see below).

### Many edges at once

[`add_edges!`](@ref) takes vectors of vertex ids ([`ids`](@ref) translates
states in bulk, broadcasting scalars) and returns the range of new edge ids:

```@example model
days = 1:29
for port in ["Dubai", "Mumbai", "Singapore"], cargo in ["empty", "full"]
    global waiting = add_edges!(graph, ids(states; day = days, port, cargo),
                                ids(states; day = days .+ 1, port, cargo); cost = 1.0)
end
waiting
```

### Without states

If your vertices are already integers, skip the state space. An `Integer` is
always a vertex id and a `Tuple` always a state, so they cannot be confused.

```@example model
plain = Graph(num_vertices = 4)
add_edge!(plain, 1, 2; cost = 2.0)
add_edge!(plain, 2, 4; cost = -1.0)
```

## Compile, then solve

[`compile`](@ref) turns the editable `Graph` into an immutable
[`Network`](@ref): compressed adjacency, a topological order and resource
columns. The graph stays editable; a network never changes and can be shared
between tasks.

```@example model
network = compile(graph)
solution = solve(network, (1, "Dubai", "empty"), (5, "Dubai", "full"))
solution.status, solution.cost, solution.path
```

| status | meaning |
|---|---|
| `:optimal` | a cheapest path was found |
| `:unreachable` | no path leads from source to target |
| `:infeasible` | paths exist, but none respects the resource limits |

A missing path is an answer, not an error: check `solution.status` or
`solution.found`. [`shortest_path`](@ref) and [`resource_shortest_path`](@ref)
are the same solvers as plain functions, and `solve(...; max_paths = k)` returns
the `k` cheapest paths of an unconstrained network.

[`with_costs`](@ref) gives a network with new edge costs on the same topology;
for the repeated re-costing of column generation use a
[pricing engine](pricing.md) instead.

## Cycles

The solvers need an acyclic graph; that is what makes them fast and negative
costs safe. `compile` detects cycles, and [`find_cycle`](@ref) shows one:

```@example model
loop = Graph(num_vertices = 3)
add_edges!(loop, [1, 2, 3], [2, 3, 1]; cost = 1.0)
cyclic = compile(loop)
is_acyclic(cyclic), find_cycle(cyclic)
```

Solving a cyclic network throws a [`CyclicGraphError`](@ref) carrying the same
witness cycle. Most routing and scheduling models become acyclic once a state
carries something that only moves forward: a day, a stage, a number of stops.
