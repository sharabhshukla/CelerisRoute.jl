"""
    CelerisRoute

Fast shortest paths on state-space DAGs, built for the pricing step of column
generation. A Julia front end on the CelerisRoute C++20 core (Boost Graph
Library `dag_shortest_paths` and `r_c_shortest_paths`), with the same API as
the Python package.

Vertex ids, edge ids, master-row indices and vessel positions are **1-based**
in Julia; the conversion to the 0-based native core happens at the boundary.
"""
module CelerisRoute

using Libdl
using LinearAlgebra
using Preferences
using SparseArrays

export StateSpace, id, ids, decode, decode_many, dimension_names, dimensions
export Resource, is_constraining
export Graph, Network, add_resource!, add_edge!, add_edges!, node_id, num_vertices, num_edges,
       resources, compile, is_acyclic, tracked_resources, edge_source, edge_target, edge_cost,
       topological_order, edge_resource, find_cycle, with_costs, solve, shortest_path,
       resource_shortest_path
export Solution, SolveStatistics, Column, PricingResult, PricingStatistics, coefficients,
       dense_coefficients
export CelerisRouteError, InvalidStateError, CyclicGraphError, BatchPricingError,
       NotImplementedError, ConfigurationError, NativeError
export PricingEngine, BatchPricingEngine, reduced_costs, solve_batch, is_target_reachable,
       num_active_vertices, num_active_edges, dual_matrix
export IndexedDuals, PortTimeProductDuals, PricingFleet, FleetResult, FleetColumn, FleetStatistics,
       add_vessels!, prepare!, update_duals!, price, cancel!, num_vessels, vessel_ids, index_of,
       is_prepared, reachable, memory, statuses, interrupted, all_priced_exactly, best_reduced_cost,
       converged, num_columns, columns, columns_of, coefficient_matrix, original_costs, row_of,
       flatten, matrix
export VariableLink, link!, add_variable!, finalize!, variable_index, edge_reduced_costs,
       edge_reduced_costs!, variable_values, VesselColumn, VesselPriceResult
export ColunaPricer
export tbb_available, tbb_version

# Not exported because JuMP exports the same names, and a package used next to
# JuMP must not make them ambiguous: `shape` (use `size(states)`) and
# `num_constraints` (use `engine.num_constraints`), both reachable as
# `CelerisRoute.shape` and `CelerisRoute.num_constraints`. Likewise
# `num_variables` of a VariableLink (use `length(link)`).

include("errors.jl")
include("core_source.jl")
include("library.jl")
include("handles.jl")
include("states.jl")
include("resources.jl")
include("results.jl")
include("graph.jl")
include("pricing.jl")
include("fleet.jl")
include("neutral.jl")
include("coluna.jl")

"""
    tbb_available() -> Bool

Whether the native library was built with oneTBB, so fleets can use the
`:tbb` scheduler.
"""
tbb_available() = (@cr cr_tbb_available()::Int32) != 0

"""
    tbb_version() -> Union{String,Nothing}

Version of the oneTBB runtime in use, or `nothing` without oneTBB.
"""
function tbb_version()
    version = unsafe_string(@cr cr_tbb_version()::Cstring)
    return isempty(version) ? nothing : version
end

"Version of the native CelerisRoute core."
core_version() = VersionNumber(unsafe_string(@cr cr_core_version()::Cstring))

"ABI version reported by the loaded native library."
abi_version() = @cr cr_abi_version()::Int32

function __init__()
    try
        _load_library()
    catch error
        _load_problem[] = sprint(showerror, error)
        rethrow()
    end
end

end # module CelerisRoute
