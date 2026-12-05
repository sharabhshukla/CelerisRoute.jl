# Getting started

## Installation

```julia
using Pkg
Pkg.add(url = "https://github.com/sharabhshukla/CelerisRoute.jl")
```

CelerisRoute.jl is not registered yet, and neither is its binary package
`CelerisRoute_jll`. Until they are, installing the package also builds the
native library: `deps/build.jl` fetches the pinned commit of the
[C++ core](https://github.com/sharabhshukla/CelerisRoute) and compiles it,
which takes a minute or two. It needs `git`, CMake and a C++20 compiler
(GCC ≥ 10, Clang ≥ 14 or MSVC 2022) on `PATH`. The Boost headers come from the
system (`apt install libboost-dev`, `brew install boost`, `dnf install
boost-devel`) or `BOOST_ROOT`, and are downloaded when neither has them. If
the build fails, fix what it reports and run `Pkg.build("CelerisRoute")`.

To use a library you built yourself, build it from a checkout of the C++
repository with `julia deps/build_local.jl /path/to/CelerisRoute`, or point
the package at it with `CelerisRoute.set_library_path!(path)`. Either one sets
the preference `libcelerisroute_path`, which comes first. On load, the package checks the library's ABI version
and refuses a mismatch.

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
