# API reference

Vertex ids, state ids, edge ids, master rows and vessel positions are 1-based.

## States and graphs

```@docs
StateSpace
id
ids
decode
decode_many
dimension_names
dimensions
CelerisRoute.shape
Resource
is_constraining
Graph
add_resource!
add_edge!
add_edges!
node_id
num_vertices
num_edges
resources
compile
```

## Networks and solving

```@docs
Network
is_acyclic
tracked_resources
edge_source
edge_target
edge_cost
topological_order
edge_resource
find_cycle
with_costs
solve(::Network, ::Any, ::Any)
shortest_path
resource_shortest_path
Solution
SolveStatistics
```

## Pricing engines

```@docs
PricingEngine
solve(::PricingEngine, ::Any)
reduced_costs
is_target_reachable
num_active_vertices
num_active_edges
CelerisRoute.num_constraints
dual_matrix
PricingResult
Column
coefficients
dense_coefficients
PricingStatistics
BatchPricingEngine
solve_batch
```

## Fleets

```@docs
PricingFleet
add_vessels!
prepare!
update_duals!
solve(::PricingFleet)
price(::PricingFleet, ::Any)
cancel!
num_vessels
vessel_ids
index_of
is_prepared
reachable
memory
IndexedDuals
PortTimeProductDuals
row_of
flatten
matrix
FleetResult
FleetColumn
FleetStatistics
statuses
interrupted
all_priced_exactly
best_reduced_cost
converged
num_columns
columns
columns_of
coefficient_matrix
original_costs
tbb_available
tbb_version
```

## Solver-neutral layer

```@docs
VariableLink
link!
add_variable!
finalize!
variable_index
CelerisRoute.num_variables
edge_reduced_costs
edge_reduced_costs!
variable_values
price(::PricingFleet, ::Integer, ::AbstractVector{<:Real})
VesselPriceResult
VesselColumn
```

## Coluna

```@docs
ColunaPricer
```

## Errors

```@docs
CelerisRouteError
InvalidStateError
CyclicGraphError
BatchPricingError
NotImplementedError
ConfigurationError
NativeError
```

## Library

```@docs
CelerisRoute
CelerisRoute.set_library_path!
CelerisRoute.library_path
CelerisRoute.check_abi_version
CelerisRoute.abi_version
CelerisRoute.core_version
```
