# Resource limits

A shortest path is often not allowed to be just any path: the tank holds only
so much fuel, the driver may work only so many hours. CelerisRoute handles such
limits as **resources**.

## Declaring a resource

A [`Resource`](@ref) is *cumulative*: a path starts at `initial` (0 unless you
say otherwise), every edge adds a nonnegative amount, and the running total
must never exceed `upper`. Edges state what they consume; resources they do not
mention consume nothing.

```@example resources
using CelerisRoute

cities = ["Lisbon", "Porto", "Madrid", "Bordeaux", "Lyon", "Paris", "Zurich", "Berlin"]
graph = Graph(StateSpace(city = cities))
add_resource!(graph, Resource(:hours; upper = 34))
add_resource!(graph, Resource(:tolls; upper = 2))

legs = [("Lisbon", "Madrid") => (180, 6, 1), ("Lisbon", "Porto") => (90, 3, 0),
        ("Porto", "Madrid") => (120, 6, 0), ("Porto", "Bordeaux") => (310, 11, 1),
        ("Madrid", "Bordeaux") => (200, 7, 1), ("Madrid", "Lyon") => (330, 12, 1),
        ("Bordeaux", "Lyon") => (150, 6, 0), ("Bordeaux", "Paris") => (170, 6, 1),
        ("Lyon", "Zurich") => (-40, 5, 0), ("Paris", "Berlin") => (320, 10, 1),
        ("Zurich", "Berlin") => (260, 9, 1)]
for ((from, to), (cost, hours, tolls)) in legs
    add_edge!(graph, (from,), (to,); cost, resources = (; hours, tolls))
end
network = compile(graph)
```

## Solving

Nothing changes in the call. Because the network has bounded resources,
`algorithm = :auto` picks the resource-constrained solver, and the result is
exact: no cheaper path stays within both limits.

```@example resources
best = solve(network, ("Lisbon",), ("Berlin",))
best.cost, best.resources, [city for (city,) in best.path]
```

Asking for the plain DAG algorithm on a constrained network requires
`unconstrained = true`, so that bounds are never dropped by accident:

```@example resources
cheapest = solve(network, ("Lisbon",), ("Berlin",); algorithm = :dag, unconstrained = true)
cheapest.cost, cheapest.resources
```

| `algorithm` | what happens |
|---|---|
| `:auto` (default) | resource-constrained search if some resource has a finite `upper`, otherwise the DAG algorithm |
| `:rcsp` | always the resource-constrained search |
| `:dag` | the DAG algorithm; on a constrained network only with `unconstrained = true` |

A resource without an upper bound, `Resource(:distance)`, is tracked and
reported on every solution but costs the solver nothing.

## What the search costs

The resource-constrained solver is a labelling algorithm. A label is a partial
path with its cost and resource totals; it is discarded when another label at
the same vertex is at least as good in cost and every bounded resource, or when
it can no longer reach the target within the bounds. The work follows the
number of labels, not the size of the graph:

```@example resources
best.statistics.labels_created, best.statistics.labels_dominated
```

Tight bounds, few bounded resources and short paths keep label counts small.

!!! warning "Exponential in the worst case"
    Resource-constrained shortest path is NP-hard. Two loosely bounded
    resources on paths with dozens of edges can produce millions of labels.

!!! tip "Use integers where you can"
    Feasibility is an exact floating-point comparison: a total equal to
    `upper` is feasible. If increments are not exactly representable (such as
    0.1) and paths can hit a bound exactly, scale to integers or add slack.

Resources are cumulative with an upper bound. Time windows, refuelling and
minimum consumption are not expressible as resources; they usually belong in
the state space (see [Limitations](../concepts/limitations.md)).
