# Getting started

## Installation

CelerisRoute.jl and its binary package `CelerisRoute_jll` are not registered
yet. Build the native library from a checkout of the C++ repository (CMake, a
C++20 compiler and the Boost headers are needed) and point the package at it:

```bash
git clone https://github.com/sharabhshukla/CelerisRoute
git clone https://github.com/sharabhshukla/CelerisRoute.jl
cd CelerisRoute.jl
julia --project -e 'using Pkg; Pkg.instantiate()'
julia deps/build_local.jl ../CelerisRoute
```

`deps/build_local.jl` builds the library, runs its C tests and writes the
preference `libcelerisroute_path` to `LocalPreferences.toml`.
`CelerisRoute.set_library_path!(path)` does the same for any other build. On
load, the package checks the library's ABI version and refuses a mismatch.

## A first route

A state space gives every vertex a meaning; here a vertex is a `(day, port)`
pair. A resource limits paths: the tank holds 10 units of fuel.

```@example start
using CelerisRoute

states = StateSpace(day = 1:3, port = ["A", "B"])
graph = Graph(states)
add_resource!(graph, Resource(:fuel; upper = 10))

add_edge!(graph, (1, "A"), (2, "A"); cost = 1, resources = (fuel = 1,))
add_edge!(graph, (1, "A"), (2, "B"); cost = 5, resources = (fuel = 6,))
add_edge!(graph, (2, "A"), (3, "B"); cost = 9, resources = (fuel = 6,))
add_edge!(graph, (2, "B"), (3, "B"); cost = 1, resources = (fuel = 5,))

network = compile(graph)
route = solve(network, (1, "A"), (3, "B"))
route.cost, route.path, route.resources
```

The cheapest route costs 6 but would burn 11 units of fuel; the solver returns
the cheapest route that fits in the tank.

## Pricing with duals

Tell an engine once which edges belong to which master row, then hand it the
duals of each column-generation iteration.

```@example start
A = [0.0 0.0 1.0 1.0]   # one master row: "arrive at B on day 3"
engine = PricingEngine(network, (1, "A"), (3, "B"); dual_matrix = A)

result = solve(engine, [12.0])
column = result[1]
column.reduced_cost, column.original_cost, dense_coefficients(column)
```

```@example start
result = solve(engine, [4.0])
length(result), result.best_reduced_cost   # nothing prices out, proven
```

The [examples](https://github.com/sharabhshukla/CelerisRoute.jl/tree/main/examples)
are complete programs: shortest paths, resource limits, vessel routing, column
generation with a JuMP master, a fleet of twelve vessels, column generation
through the solver-neutral layer, and branch-and-price with Coluna.
