# Result objects returned by the solvers and the pricing engines.

const STATUSES = (:optimal, :unreachable, :infeasible, :interrupted)
_status(code::Integer) = STATUSES[code + 1]

const ALGORITHMS = (:dag, :rcsp)
_algorithm_name(code::Integer) = ALGORITHMS[code + 1]

"""
    SolveStatistics

Counters of one solve. Label fields are zero for the `:dag` algorithm.

- `algorithm`: `:dag` or `:rcsp`
- `solve_time`: seconds inside the native solver
- `labels_created`: feasible labels generated, including the one at the source
- `labels_extended`: labels that survived dominance and were extended
- `labels_dominated`: labels discarded because another label dominated them
- `labels_infeasible`: extensions rejected by a resource bound, or because the
  label could not reach the target within the bounds
- `max_active_labels`: largest number of labels waiting at any time
- `pareto_labels`: nondominated labels at the target
"""
struct SolveStatistics
    algorithm::Symbol
    solve_time::Float64
    labels_created::Int
    labels_extended::Int
    labels_dominated::Int
    labels_infeasible::Int
    max_active_labels::Int
    pareto_labels::Int
end

# Matches cr_solve_stats.
struct CSolveStats
    solve_seconds::Cdouble
    labels_created::UInt64
    labels_extended::UInt64
    labels_dominated::UInt64
    labels_infeasible::UInt64
    max_active_labels::UInt64
    pareto_labels::UInt64
end
CSolveStats() = CSolveStats(0, 0, 0, 0, 0, 0, 0)

SolveStatistics(algorithm::Symbol, s::CSolveStats) = SolveStatistics(
    algorithm, s.solve_seconds, s.labels_created, s.labels_extended, s.labels_dominated,
    s.labels_infeasible, s.max_active_labels, s.pareto_labels)

"""
    PricingStatistics

Timings (seconds) and label counters of one pricing call: `algorithm`,
`update_time` (reduced-cost refresh), `solve_time` (the shortest-path
algorithm), `reconstruction_time` (columns from paths), `total_time` (the
whole call as seen from Julia) and the label counters of
[`SolveStatistics`](@ref).
"""
struct PricingStatistics
    algorithm::Symbol
    update_time::Float64
    solve_time::Float64
    reconstruction_time::Float64
    total_time::Float64
    labels_created::Int
    labels_extended::Int
    labels_dominated::Int
    labels_infeasible::Int
    max_active_labels::Int
    pareto_labels::Int
end

PricingStatistics(algorithm, update, solve, reconstruct, total, s::CSolveStats) = PricingStatistics(
    algorithm, update, solve, reconstruct, total, s.labels_created, s.labels_extended,
    s.labels_dominated, s.labels_infeasible, s.max_active_labels, s.pareto_labels)

# ------------------------------------------------------------- path views

abstract type PathResult end

# Vertex ids along the path, source first (empty when there is no path).
function _nodes(r::PathResult)
    cached = getfield(r, :nodes_cache)
    cached === nothing || return cached
    edges = getfield(r, :edges)
    network = getfield(r, :network)
    nodes = if !_has_path(r)
        Int[]
    elseif isempty(edges)
        [getfield(r, :source)]
    else
        sources, targets = edge_source(network), edge_target(network)
        vcat(sources[edges[1]], targets[edges])
    end
    setfield!(r, :nodes_cache, nodes)
    return nodes
end

# States along the path (vertex ids without a state space), decoded once.
function _path(r::PathResult)
    cached = getfield(r, :path_cache)
    cached === nothing || return cached
    nodes = _nodes(r)
    states = getfield(r, :network).states
    path = states === nothing ? copy(nodes) : decode_many(states, nodes)
    setfield!(r, :path_cache, path)
    return path
end

_has_path(::PathResult) = true

# ---------------------------------------------------------------- Solution

"""
    Solution

Result of a single shortest-path solve.

- `status`: `:optimal`, `:unreachable` (no path at all) or `:infeasible`
  (paths exist, but every one violates a resource bound)
- `cost`: total cost of the path, `Inf` when none was found
- `edges`: edge ids of the path in travel order (1-based)
- `nodes`: vertex ids along the path, source first
- `path`: the states along the path (decoded on first access), or vertex ids
  when the graph has no state space
- `resources`: final value of every resource as a `NamedTuple`, empty when no
  path was found
- `statistics`: [`SolveStatistics`](@ref)
- `found`: `status == :optimal`
"""
mutable struct Solution <: PathResult
    const network::Any
    const source::Int
    const status::Symbol
    const cost::Float64
    const edges::Vector{Int}
    const resources::NamedTuple
    const statistics::SolveStatistics
    nodes_cache::Union{Nothing,Vector{Int}}
    path_cache::Union{Nothing,Vector}
end

_has_path(s::Solution) = getfield(s, :status) === :optimal

function Base.getproperty(s::Solution, name::Symbol)
    name === :path && return _path(s)
    name === :nodes && return _nodes(s)
    name === :found && return getfield(s, :status) === :optimal
    return getfield(s, name)
end
Base.propertynames(::Solution) = (:status, :cost, :edges, :nodes, :path, :resources, :statistics, :found)

function Base.show(io::IO, s::Solution)
    if s.status !== :optimal
        print(io, "Solution(status=", repr(s.status), ")")
    else
        print(io, "Solution(status=:optimal, cost=", s.cost, ", edges=", length(s.edges),
              ", resources=", s.resources, ")")
    end
end

# ------------------------------------------------------------------ Column

"""
    Column

A path returned by a pricing engine, ready to enter a master problem.

- `edges`, `nodes`, `path`: the path, as for [`Solution`](@ref)
- `original_cost`: cost of the path under the graph's own edge costs plus the
  engine's `fixed_cost`: the column's objective coefficient
- `reduced_cost`: `original_cost - duals' * coefficients`
- `resources`: final value of every resource along the path (`NamedTuple`)
- `coefficient_indices`, `coefficient_values`: the master coefficients
  `a_P = ∑ A[:, e]` over the path (plus `fixed_coefficients`), as ascending
  1-based rows and their nonzero values
- `coefficients`: the same as a `SparseVector` of length `num_constraints`

`dense_coefficients(column)` gives a dense vector.
"""
mutable struct Column <: PathResult
    const network::Any
    const source::Int
    const num_constraints::Int
    const edges::Vector{Int}
    const original_cost::Float64
    const reduced_cost::Float64
    const resources::NamedTuple
    const coefficient_indices::Vector{Int}
    const coefficient_values::Vector{Float64}
    nodes_cache::Union{Nothing,Vector{Int}}
    path_cache::Union{Nothing,Vector}
end

Column(network, source, num_constraints, edges, original, reduced, resources, rows, values) =
    Column(network, source, num_constraints, edges, original, reduced, resources, rows, values,
           nothing, nothing)

function Base.getproperty(c::Column, name::Symbol)
    name === :path && return _path(c)
    name === :nodes && return _nodes(c)
    name === :coefficients && return coefficients(c)
    return getfield(c, name)
end
Base.propertynames(::Column) = (:edges, :nodes, :path, :original_cost, :reduced_cost, :resources,
                                :coefficient_indices, :coefficient_values, :coefficients)

"""
    coefficients(column) -> SparseVector{Float64,Int}

The column's master coefficients as a sparse vector of length
`num_constraints`.
"""
coefficients(c::Column) = SparseVector(getfield(c, :num_constraints),
                                       copy(getfield(c, :coefficient_indices)),
                                       copy(getfield(c, :coefficient_values)))

"""
    dense_coefficients(column) -> Vector{Float64}

The column's master coefficients as a dense vector of length
`num_constraints`.
"""
function dense_coefficients(c::Column)
    dense = zeros(getfield(c, :num_constraints))
    dense[getfield(c, :coefficient_indices)] .= getfield(c, :coefficient_values)
    return dense
end

Base.show(io::IO, c::Column) = print(io, "Column(reduced_cost=", c.reduced_cost, ", original_cost=",
    c.original_cost, ", edges=", length(c.edges), ", nonzeros=", length(c.coefficient_indices), ")")

# ----------------------------------------------------------- PricingResult

"""
    PricingResult <: AbstractVector{Column}

Columns found by one pricing call, cheapest reduced cost first. Indexable and
iterable like a vector (empty when no column qualified), and also carries:

- `status`: of the subproblem *before* the `negative_only` filter;
  `:optimal` means a feasible path exists even if its reduced cost was not
  negative
- `best_reduced_cost`: the minimum reduced cost over all feasible paths
  (`Inf` if there are none). With an exact algorithm this is the pricing
  certificate: `best_reduced_cost >= -tolerance` proves that no improving
  column exists for these duals
- `statistics`: [`PricingStatistics`](@ref)
"""
struct PricingResult <: AbstractVector{Column}
    columns::Vector{Column}
    status::Symbol
    best_reduced_cost::Float64
    statistics::PricingStatistics
end

Base.size(r::PricingResult) = size(r.columns)
Base.getindex(r::PricingResult, i::Int) = r.columns[i]
Base.IndexStyle(::Type{PricingResult}) = IndexLinear()

Base.show(io::IO, r::PricingResult) = print(io, "PricingResult(columns=", length(r.columns),
    ", status=", repr(r.status), ", best_reduced_cost=", r.best_reduced_cost, ")")
Base.show(io::IO, ::MIME"text/plain", r::PricingResult) = show(io, r)

# --------------------------------------------------------------- FleetColumn

"""
    FleetColumn

A [`Column`](@ref) that knows which vessel it belongs to: `vessel` is the id
the vessel was registered with and `vessel_index` its (1-based) position in
the fleet. Every property of `Column` is available.
"""
struct FleetColumn
    column::Column
    vessel::Any
    vessel_index::Int
end

function Base.getproperty(c::FleetColumn, name::Symbol)
    name === :vessel && return getfield(c, :vessel)
    name === :vessel_index && return getfield(c, :vessel_index)
    name === :column && return getfield(c, :column)
    return getproperty(getfield(c, :column), name)
end
Base.propertynames(c::FleetColumn) = (:vessel, :vessel_index, propertynames(getfield(c, :column))...)

coefficients(c::FleetColumn) = coefficients(getfield(c, :column))
dense_coefficients(c::FleetColumn) = dense_coefficients(getfield(c, :column))

Base.show(io::IO, c::FleetColumn) = print(io, "FleetColumn(vessel=", repr(c.vessel), ", reduced_cost=",
    c.reduced_cost, ", original_cost=", c.original_cost, ", edges=", length(c.edges), ", nonzeros=",
    length(c.coefficient_indices), ")")
