# Exception types. They mirror celerisroute/errors.py; where Python derives
# from ValueError, Julia code throws ArgumentError for plain bad input and
# these types for what is specific to this library.

"""
    CelerisRouteError

Supertype of every exception specific to CelerisRoute. Plain bad input
(wrong lengths, out-of-range numbers) throws Julia's `ArgumentError`.
"""
abstract type CelerisRouteError <: Exception end

"""
    InvalidStateError(message)

A state (or vertex id) does not belong to the state space or graph.
"""
struct InvalidStateError <: CelerisRouteError
    message::String
end

"""
    CyclicGraphError(message, cycle)

A solver was asked to run on a graph that contains a directed cycle. `cycle`
holds one witness cycle as vertex ids `[v1, v2, ..., vk]` (1-based) with edges
`v1 → v2 → … → vk → v1`.
"""
struct CyclicGraphError <: CelerisRouteError
    message::String
    cycle::Vector{Int}
end

"""
    BatchPricingError(message, errors)

One or more engines of a batch, or vessels of a fleet, failed. `errors` maps
the (1-based) position of every failing engine or vessel to its message;
`engine_index` is the first one. The others were still priced.
"""
struct BatchPricingError <: CelerisRouteError
    message::String
    errors::Dict{Int,String}
    engine_index::Int
end
BatchPricingError(message::AbstractString, errors::AbstractDict) =
    BatchPricingError(String(message), Dict{Int,String}(errors),
                      isempty(errors) ? 0 : minimum(keys(errors)))

"""
    NotImplementedError(message)

The request is valid but not supported, for example `max_paths > 1` with the
resource-constrained algorithm, or a resource sense other than `:cumulative`.
"""
struct NotImplementedError <: CelerisRouteError
    message::String
end

"""
    ConfigurationError(message)

An infeasible configuration, such as the `:tbb` scheduler in a build without
oneTBB.
"""
struct ConfigurationError <: CelerisRouteError
    message::String
end

"""
    NativeError(code, message)

Any other failure reported by the native library.
"""
struct NativeError <: CelerisRouteError
    code::Int32
    message::String
end

function Base.showerror(io::IO, e::CelerisRouteError)
    print(io, nameof(typeof(e)), ": ", e.message)
end
