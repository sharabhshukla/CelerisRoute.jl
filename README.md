# CelerisRoute.jl

[![CI](https://github.com/sharabhshukla/CelerisRoute.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/sharabhshukla/CelerisRoute.jl/actions/workflows/CI.yml)
[![Docs](https://img.shields.io/badge/docs-dev-blue.svg)](https://sharabhshukla.github.io/CelerisRoute.jl/dev/)

**Fast shortest paths on state-space DAGs, built for the pricing step of column
generation.** The Julia front end of the [CelerisRoute](https://github.com/sharabhshukla/CelerisRoute)
C++20 core, with the same API as the Python package and a branch-and-price
integration for [Coluna.jl](https://github.com/atoptima/Coluna.jl).

---

Routing and scheduling models are often solved by column generation: a master
LP picks routes, and a pricing problem keeps inventing better ones. The pricing
problem is a shortest path on a large acyclic network, usually with a resource
limit, solved thousands of times with slightly different costs.

CelerisRoute does that one job well. You describe the network in the words of
your problem, and it returns exact answers from native code.

```julia
using CelerisRoute

states = StateSpace(day = 1:3, port = ["A", "B"])   # a vertex is a (day, port) state
graph = Graph(states)
add_resource!(graph, Resource(:fuel; upper = 10))   # the tank holds 10

add_edge!(graph, (1, "A"), (2, "A"); cost = 1, resources = (fuel = 1,))
add_edge!(graph, (1, "A"), (2, "B"); cost = 5, resources = (fuel = 6,))
add_edge!(graph, (2, "A"), (3, "B"); cost = 9, resources = (fuel = 6,))
add_edge!(graph, (2, "B"), (3, "B"); cost = 1, resources = (fuel = 5,))

network = compile(graph)
route = solve(network, (1, "A"), (3, "B"))

route.cost        # 10.0
route.path        # [(1, "A"), (2, "A"), (3, "B")]
route.resources   # (fuel = 7.0,)
```

The cheapest route costs 6 but would burn 11 units of fuel. CelerisRoute returns
the cheapest route that fits in the tank.

## Highlights

- **Model with states, not integers.** `StateSpace(day = ..., port = ..., cargo = ...)`
  gives every vertex a meaning. Paths come back as states.
- **Exact.** Shortest paths with negative costs, K best paths, and
  resource-constrained shortest paths with any number of cumulative resources.
  Every solver is tested against brute-force enumeration.
- **Made for column generation.** A `PricingEngine` is built once and re-solved
  for new duals. It returns ready-made master columns and an exact proof of
  convergence.
- **Whole fleets in one call.** A `PricingFleet` shares one network between
  hundreds of vehicles and prices them on native threads.
- **Branch-and-price.** A solver-neutral layer turns subproblem variables into
  edge costs and paths back into variable values, and a package extension makes
  it a pricing callback for Coluna.jl.
- **Same native code as Python.** The Julia package calls the C++ core through a
  flat C ABI; nothing is reimplemented in Julia.

## Indices are 1-based

Vertex ids, state ids, edge ids, master rows and vessel positions all start at
1, as everywhere in Julia. A state id is the Python package's id plus one; the
conversion to the 0-based native core happens at the boundary.

## Installation

```jl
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
the preference `libcelerisroute_path`, which comes first.

## Pricing with duals

In column generation the same network is solved again and again with edge costs
reduced by the duals of the master problem. Tell the engine once which edges
belong to which master row, then hand it the duals of each iteration.

```julia
# One master row: "arrive at B on day 3". Edges 3 and 4 do that.
A = [0.0 0.0 1.0 1.0]
engine = PricingEngine(network, (1, "A"), (3, "B"); dual_matrix = A)

result = solve(engine, [12.0])             # duals from the master
column = result[1]
column.reduced_cost                        # -2.0: this route improves the master
column.original_cost                       # 10.0: its objective coefficient
dense_coefficients(column)                 # [1.0]: its column in the master matrix

result = solve(engine, [4.0])
length(result), result.best_reduced_cost   # (0, 6.0): nothing prices out, proven
```

## A whole fleet

Twelve vessels, each with its own home port, fuel tank and hire, some barred
from a port. One network, one call per iteration:

```jl
fleet = PricingFleet(network; dual_matrix = A)
add_vessels!(fleet;
    ids = names,
    source = [(1, home, "empty") for home in homes],
    target = [(30, home, "empty") for home in homes],
    resource_limits = (fuel = tanks,),
    fixed_cost = hire,
    forbidden_edges = [big ? mumbai_edges : nothing for big in too_large_for_mumbai],
)

while true
    duals = solve_master(M, costs)              # your LP, e.g. JuMP + HiGHS
    result = price(fleet, duals)                # all vessels, native threads
    converged(result) && break                  # exact stopping test
    M = hcat(M, coefficient_matrix(result))
    append!(costs, result.original_costs)
end
```

The complete program is [`examples/fleet_pricing.jl`](examples/fleet_pricing.jl).

## Branch-and-price with Coluna

A solver-neutral layer turns subproblem variables into edge costs and paths
back into variable values: a `VariableLink` is a sparse matrix `M` (variables ×
edges), `price(fleet, vessel, d̄; link)` prices one vessel with the edge costs
`Mᵀd̄` and returns columns carrying `M x` and a dual bound that is valid even
after an interrupted search. Any framework, or a hand-written JuMP loop
([`examples/neutral_cg.jl`](examples/neutral_cg.jl)), can use it.

With `using Coluna, BlockDecomposition, JuMP`, a package extension makes it a
pricing callback for [Coluna.jl](https://github.com/atoptima/Coluna.jl):

```jl
pricer = ColunaPricer(fleet, link;
                      variables = v -> (arrive = arrive[v, :, :], routecost = routecost[v]),
                      vessel_of = spid -> spid)
for (v, sp) in enumerate(BlockDecomposition.getsubproblems(decomposition))
    specify!(sp; lower_multiplicity = 0, upper_multiplicity = 1, solver = pricer[v])
end
optimize!(model)
```

The complete program is [`examples/coluna_vessel_routing.jl`](examples/coluna_vessel_routing.jl);
the tests check branch-and-price against the compact arc-flow MILP.

## Performance

The same native code as the Python package, so the same speed. On identical
instances (the Python package's own benchmark generators), Intel Core Ultra 7
255H, medians:

| task | size | Python | Julia |
|---|---|---:|---:|
| Shortest path on a DAG | 100,002 vertices, 799,400 edges | 5.6 ms | 5.2 ms |
| Shortest path on a DAG | 1,000,002 vertices, 7,999,400 edges | 66 ms | 65 ms |
| Re-price with new duals (DAG) | 100,002 vertices, 794,000 edges, 200 master rows | 8.0 ms | 7.7 ms |
| Price a fleet of 125 vessels (RCSP, 10 threads) | 22,501 vertices, 87,584 edges | 38 ms | 37 ms |

See [`benchmark/`](benchmark) and the performance page of the documentation.

## Examples

Plain scripts that read from top to bottom, in [`examples/`](examples). Run
them with `julia --project=examples examples/<name>.jl` after
`julia --project=examples -e 'using Pkg; Pkg.develop(path="."); Pkg.instantiate()'`.

| script | what it shows |
|---|---|
| [`shortest_path.jl`](examples/shortest_path.jl) | states, edges, a negative cost, a cycle |
| [`resource_limits.jl`](examples/resource_limits.jl) | limits on driving hours and toll legs |
| [`vessel_routing.jl`](examples/vessel_routing.jl) | a `(day, port, cargo)` network with a fuel tank |
| [`column_generation.jl`](examples/column_generation.jl) | a full column-generation loop with a JuMP + HiGHS master |
| [`fleet_pricing.jl`](examples/fleet_pricing.jl) | twelve different vessels priced in one call |
| [`neutral_cg.jl`](examples/neutral_cg.jl) | column generation through `VariableLink` and `price` only |
| [`coluna_vessel_routing.jl`](examples/coluna_vessel_routing.jl) | branch-and-price with Coluna |

The first five print the same numbers as their Python counterparts; the test
suite checks that.

## Project layout

```text
src/                Julia package
  library.jl        finding and calling the C library
  states.jl         StateSpace
  graph.jl          Graph, Network, solve
  pricing.jl        PricingEngine, BatchPricingEngine
  fleet.jl          PricingFleet, IndexedDuals, FleetResult
  neutral.jl        VariableLink, price(fleet, vessel, d̄)
  coluna.jl         the ColunaPricer entry point
ext/                CelerisRouteColunaExt, the Coluna integration
test/               test suite, including brute-force references and parity
examples/           runnable scripts
deps/               build on install, local build script, BinaryBuilder recipe
benchmark/          Julia and Python timings on identical instances
docs/               documentation (Documenter.jl)
```

## Development

```bash
julia deps/build_local.jl /path/to/CelerisRoute
julia --project -e 'using Pkg; Pkg.test(; julia_args = `--threads=4`)'
```

## Good to know

- Graphs must be acyclic. Put something that only moves forward, such as a
  day, into the state. A cycle is reported with the vertices involved.
- Resources are cumulative with an upper bound. Time windows usually belong in
  the state space.
- `num_constraints`, `shape` and `num_variables` are not exported, because
  JuMP exports the same names; use `engine.num_constraints`, `size(states)` and
  `length(link)`.
- The API may still change before 1.0.

## License

MIT. See [LICENSE](LICENSE).
