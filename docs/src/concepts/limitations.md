# Limitations

## Modelling

**DAGs only.** Cyclic graphs are rejected with a witness cycle. Model cycles
away by expanding states in time or phase. Undirected graphs are not supported.

**Cumulative resources only.** Nonnegative increments and an upper bound. Time
windows, replenishment and minimum consumption are not expressible as
resources; other `sense` values throw [`NotImplementedError`](@ref). Time
windows can usually be modelled in the state space.

**Sizes.** At most ``2^{32} - 2`` vertices and ``2^{32} - 2`` edges per graph.

## Resource-constrained search

**One path per call.** `max_paths > 1` with `:rcsp` throws
`NotImplementedError`; K best paths are available for the DAG algorithm.

**Exponential in the worst case.** There is no label limit; expect trouble
beyond a few million labels.

**Time limits** exist for fleets (`solve`, `price`, `cancel!`) and for
`price(fleet, vessel, ...)`, not for `solve(network, ...)` or engines.

## Performance

`dag_shortest_paths` repeats a depth-first search on each call and
`r_c_shortest_paths` allocates per-vertex bookkeeping on each call; engines
limit this by pruning to the vertices between source and target. Fleets
parallelise across vessels only.

## Julia specifics

**Not exported.** `num_constraints`, `shape` and `num_variables` are also
exported by JuMP; exporting them would make them ambiguous for every program
that uses both. Use `engine.num_constraints`, `size(states)` and
`length(link)` (or the qualified `CelerisRoute.` names).

**Results are copies.** Arrays of results are copied out of native memory (and
shifted to 1-based ids); nothing in Julia points into memory the library may
free.

**Garbage collection** waits for long native calls on Julia 1.10 and 1.11
(see [Guarantees](guarantees.md#Threads)).

## Coluna integration

**Bounds.** Only an upper bound of 0 on a linked variable is enforced (by
removing edges); a positive lower bound throws; other bounds are not
expressible on paths and are not enforced. Coluna 0.8 branches by adding
master constraints, which reach the pricer through the reduced costs.

**Batch mode** reads Coluna internals and may break with a new Coluna
version; it then falls back to per-vessel mode.

**Pricing statuses.** A vessel without any path submits the dual bound 0
instead of `+Inf`, because Coluna 0.8 would otherwise end the node even when
the vessel may stay idle.

## Project status

**Pre-release.** CelerisRoute.jl and `CelerisRoute_jll` are not registered
yet; the library is built locally (see [Getting started](../getting_started.md)).
