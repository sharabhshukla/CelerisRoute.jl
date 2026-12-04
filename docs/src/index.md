# CelerisRoute.jl

**Fast shortest paths on state-space DAGs, built for the pricing step of column
generation.**

Routing and scheduling models are often solved by column generation: a master
LP picks routes, and a pricing problem keeps inventing better ones. The pricing
problem is a shortest path on a large acyclic network, usually with a resource
limit, solved thousands of times with slightly different costs.

CelerisRoute.jl is the Julia front end of the
[CelerisRoute](https://github.com/sharabhshukla/CelerisRoute) C++20 core. It
has the same API as the Python package, adapted to Julia conventions, and adds
a solver-neutral pricing layer with an integration for
[Coluna.jl](https://github.com/atoptima/Coluna.jl) branch-and-price.

```text
Users:       Coluna extension (CelerisRouteColunaExt) | plain JuMP CG loop | other frameworks
                 │ reduced costs in, columns out
Neutral:     VariableLink (sparse M: variables × edges) + price(fleet, vessel, reduced_costs)
                 │
Julia API:   StateSpace, Graph, Network, PricingEngine, BatchPricingEngine, PricingFleet, ...
                 │ ccall
C ABI:       libcelerisroute_c (CelerisRoute_jll)
                 │
C++20 core:  CompiledGraph, PricingEngine, PricingFleet, Boost dag_shortest_paths, r_c_shortest_paths
```

Only the top layer knows Coluna; the bottom two layers are the code the Python
wheels ship.

!!! note "Indices are 1-based"
    Vertex ids, state ids, edge ids, master rows and vessel positions start at
    1, as everywhere in Julia. A state id is the Python package's id plus one.
    The conversion to the 0-based native core happens at the boundary.

Start with [Getting started](getting_started.md).
