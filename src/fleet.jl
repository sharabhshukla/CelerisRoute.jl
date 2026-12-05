# Fleet pricing: many pricing subproblems ("vessels") on one shared network.
#
# A PricingEngine owns a pruned copy of the network for its own source and
# target. A PricingFleet keeps one network, one coefficient mapping and one
# array of reduced edge costs in native memory, shares them between all
# vessels, and describes each vessel by a small profile (source, target,
# resource limits, and sparse overlays of forbidden edges, cost offsets and
# vessel-specific coefficients). With A the shared coefficients, B_v those of
# vessel v and o_v its cost offsets, the reduced cost of edge e for vessel v is
#
#     reduced_v[e] = cost[e] + o_v[e] - ∑_k π[k] (A[k, e] + B_v[k, e])
#
# and a column also carries the vessel's fixed_cost and fixed_coefficients.

# --------------------------------------------------------------------- duals

"""
    IndexedDuals(row, coefficient = 1.0; num_constraints = nothing)

Shared dual coefficients given as a fixed number of master rows per edge, the
fast alternative to a sparse `dual_matrix` when every edge touches at most
`width` rows, known by index.

- `row`: integer vector (one row per edge) or matrix of size
  `(num_edges, width)`; the 1-based master row(s) of each edge, `0` (or any
  value `< 1`) meaning no contribution.
- `coefficient`: a number, one value per edge, or a matrix shaped like `row`.
- `num_constraints`: number of master rows; defaults to the largest row.
"""
struct IndexedDuals
    row::Matrix{Int}            # (num_edges, width), 0 where unused
    coefficient::Matrix{Float64}
    num_constraints::Int
end

function IndexedDuals(row::AbstractVecOrMat{<:Integer}, coefficient = 1.0;
                      num_constraints::Union{Nothing,Integer} = nothing)
    rows = row isa AbstractVector ? reshape(collect(Int, row), :, 1) : Matrix{Int}(row)
    size(rows, 2) >= 1 || throw(ArgumentError("row must have at least one column"))
    rows[rows .< 1] .= 0
    values = if coefficient isa Real
        fill(Float64(coefficient), size(rows))
    elseif coefficient isa AbstractVector
        length(coefficient) == size(rows, 1) || throw(ArgumentError(
            "coefficient has $(length(coefficient)) entries, but row describes $(size(rows, 1)) edges"))
        repeat(Float64.(coefficient), 1, size(rows, 2))
    else
        size(coefficient) == size(rows) || throw(ArgumentError(
            "coefficient of size $(size(coefficient)) does not match row, which describes " *
            "$(size(rows, 1)) edges with $(size(rows, 2)) entries each"))
        Matrix{Float64}(coefficient)
    end
    all(isfinite, values[rows .> 0]) || throw(ArgumentError("coefficient contains NaN or infinite values"))
    largest = isempty(rows) ? 0 : maximum(rows)
    K = num_constraints === nothing ? largest : Int(num_constraints)
    K >= largest || throw(ArgumentError("row refers to constraint $largest, but num_constraints is $K"))
    return IndexedDuals(rows, values, K)
end

num_edges(m::IndexedDuals) = size(m.row, 1)

"Coefficient slots per edge."
width(m::IndexedDuals) = size(m.row, 2)

"""
    matrix(mapping::IndexedDuals) -> SparseMatrixCSC{Float64,Int}

The same coefficients as a sparse `(num_constraints, num_edges)` matrix.
"""
function matrix(m::IndexedDuals)
    used = findall(>(0), m.row)
    return sparse([m.row[i] for i in used], [i[1] for i in used], [m.coefficient[i] for i in used],
                  m.num_constraints, num_edges(m))
end

Base.show(io::IO, m::IndexedDuals) = print(io, "IndexedDuals(num_edges=", num_edges(m), ", width=",
    width(m), ", num_constraints=", m.num_constraints, ")")

"""
    PortTimeProductDuals(port, day, product, quantity = 1.0; shape = nothing, extra_constraints = 0)

A dual mapping for master rows indexed by (port, day, product), as in
inventory or demand balances: an edge that loads or discharges `quantity` of
`product` at `port` on `day` has that coefficient in row `(port, day, product)`.

`port`, `day` and `product` are 1-based indices per edge (vectors, or
`(num_edges, width)` matrices when an edge touches several rows); an edge with
any index `< 1` contributes nothing. `shape = (num_ports, num_days,
num_products)` defaults to the largest index of each kind.

Rows are numbered in Julia's column-major order,
`row = LinearIndices(shape)[port, day, product]`, so a dual array of size
`shape` can be passed to `update_duals!`/`price` as it is. (The Python package
numbers rows in C order instead.) `extra_constraints` further rows follow the
block, such as convexity rows; edges do not contribute to them through this
mapping.
"""
struct PortTimeProductDuals
    indexed::IndexedDuals
    shape::NTuple{3,Int}
    extra_constraints::Int
    PortTimeProductDuals(indexed::IndexedDuals, shape::NTuple{3,Int}, extra::Int) =
        new(indexed, shape, extra)
end

function PortTimeProductDuals(port, day, product, quantity = 1.0;
                              shape::Union{Nothing,NTuple{3,Integer}} = nothing,
                              extra_constraints::Integer = 0)
    as_matrix(x) = x isa AbstractVector ? reshape(collect(Int, x), :, 1) : Matrix{Int}(x)
    p, d, q = as_matrix(port), as_matrix(day), as_matrix(product)
    size(p) == size(d) == size(q) || throw(ArgumentError(
        "port, day and product must have the same size, got $(size(p)), $(size(d)), $(size(q))"))
    unused = (p .< 1) .| (d .< 1) .| (q .< 1)
    largest = [isempty(x) ? 0 : maximum(ifelse.(unused, 0, x)) for x in (p, d, q)]
    dims = shape === nothing ? Tuple(largest) : Tuple(Int.(shape))
    for (name, extent, seen) in zip(("port", "day", "product"), dims, largest)
        seen <= extent || throw(ArgumentError("$name index $seen is outside the shape $dims"))
    end
    extra_constraints >= 0 || throw(ArgumentError("extra_constraints must be >= 0"))
    indices = LinearIndices(dims)
    rows = [unused[i] ? 0 : indices[p[i], d[i], q[i]] for i in CartesianIndices(p)]
    indexed = IndexedDuals(rows, quantity; num_constraints = prod(dims) + extra_constraints)
    return PortTimeProductDuals(indexed, dims, Int(extra_constraints))
end

"""
    row_of(mapping::PortTimeProductDuals, port, day, product) -> Int

Master row of one (port, day, product) triple.
"""
function row_of(m::PortTimeProductDuals, port::Integer, day::Integer, product::Integer)
    for (name, index, extent) in zip(("port", "day", "product"), (port, day, product), m.shape)
        1 <= index <= extent || throw(BoundsError("$name index $index is outside [1, $extent]"))
    end
    return LinearIndices(m.shape)[port, day, product]
end

"""
    flatten(mapping::PortTimeProductDuals, duals, extra = nothing) -> Vector{Float64}

Dual vector of length `num_constraints` from an array of size `shape`
(followed by `extra`, the duals of the `extra_constraints` trailing rows).
"""
function flatten(m::PortTimeProductDuals, duals::AbstractArray, extra = nothing)
    size(duals) == m.shape || length(duals) == prod(m.shape) && ndims(duals) == 1 ||
        throw(ArgumentError("duals has size $(size(duals)), expected $(m.shape) (num_ports, num_days, num_products)"))
    tail = extra === nothing ? Float64[] : vec(Float64.(extra))
    length(tail) == m.extra_constraints || throw(ArgumentError(
        "expected $(m.extra_constraints) dual values for the extra constraints, got $(length(tail))"))
    return vcat(vec(Float64.(duals)), tail)
end

function Base.getproperty(m::PortTimeProductDuals, name::Symbol)
    name in (:row, :coefficient, :num_constraints) && return getfield(getfield(m, :indexed), name)
    return getfield(m, name)
end
Base.propertynames(::PortTimeProductDuals) = (:indexed, :shape, :extra_constraints, :row,
                                              :coefficient, :num_constraints)

matrix(m::PortTimeProductDuals) = matrix(m.indexed)
num_edges(m::PortTimeProductDuals) = num_edges(m.indexed)
width(m::PortTimeProductDuals) = width(m.indexed)
Base.show(io::IO, m::PortTimeProductDuals) = print(io, "PortTimeProductDuals(shape=", m.shape,
    ", extra_constraints=", m.extra_constraints, ", num_edges=", num_edges(m), ")")

const DualMapping = Union{IndexedDuals,PortTimeProductDuals}
_indexed(m::IndexedDuals) = m
_indexed(m::PortTimeProductDuals) = m.indexed

# Pads the columns of a CSC matrix to equal length: (row, value) per edge.
function _matrix_to_indexed(M::SparseMatrixCSC)
    E = size(M, 2)
    counts = diff(M.colptr)
    w = max(1, isempty(counts) ? 0 : maximum(counts))
    rows = zeros(Int, E, w)
    values = zeros(E, w)
    for e in 1:E
        for (j, k) in enumerate(nzrange(M, e))
            rows[e, j] = M.rowval[k]
            values[e, j] = M.nzval[k]
        end
    end
    return IndexedDuals(rows, values, size(M, 1))
end

# ------------------------------------------------------------- C structures

struct CFleetVessels
    count::Csize_t
    source::Ptr{Int64}
    target::Ptr{Int64}
    fixed_cost::Ptr{Cdouble}
    limits::Ptr{Cdouble}
    limits_len::Csize_t
    fixed_ptr::Ptr{Int64}
    fixed_row::Ptr{Int64}
    fixed_value::Ptr{Cdouble}
    fixed_len::Csize_t
    offset_ptr::Ptr{Int64}
    offset_edge::Ptr{Int64}
    offset_value::Ptr{Cdouble}
    offset_len::Csize_t
    coef_ptr::Ptr{Int64}
    coef_edge::Ptr{Int64}
    coef_row::Ptr{Int64}
    coef_value::Ptr{Cdouble}
    coef_len::Csize_t
end

struct CFleetMemory
    shared_graph::UInt64
    shared_pricing::UInt64
    vessels::UInt64
    bound_cache::UInt64
    workspaces::UInt64
    results::UInt64
end

struct CFleetResultInfo
    update_seconds::Cdouble
    solve_seconds::Cdouble
    assemble_seconds::Cdouble
    num_failed::UInt64
    num_interrupted::UInt64
    threads::UInt32
    cancelled::Int32
    timed_out::Int32
    reserved::Int32
    labels::CSolveStats
end

# ------------------------------------------------------------------- results

"""
    FleetStatistics

Timings (seconds) and label counters of one fleet pricing call: `algorithm`,
`scheduler`, `threads` (worker slots available), `update_time` (folding the
duals into the shared reduced costs; 0 for a bare `solve`), `solve_time`
(wall time of the parallel pricing phase), `assemble_time` (merging the
per-vessel outcomes), `total_time` (the whole call as seen from Julia),
`vessel_time` (sum of the per-vessel solve times; `vessel_time / solve_time`
is the realised speed-up) and the label counters of [`SolveStatistics`](@ref).
"""
struct FleetStatistics
    algorithm::Symbol
    scheduler::Symbol
    threads::Int
    update_time::Float64
    solve_time::Float64
    assemble_time::Float64
    total_time::Float64
    vessel_time::Float64
    labels_created::Int
    labels_extended::Int
    labels_dominated::Int
    labels_infeasible::Int
    max_active_labels::Int
    pareto_labels::Int
end

"""
    FleetResult

The outcome of pricing a whole fleet once, as flat arrays (1-based ids
throughout). [`FleetColumn`](@ref) objects are created on first access to
`columns`.

Per vessel (indexed by position in the fleet): `vessel_ids`, `status_codes`,
`statuses` (`:optimal` means a feasible path exists; `:interrupted` means the
vessel was not priced), `best_reduced_costs` (`Inf` without a feasible path,
`NaN` when not priced), `vessel_seconds`, and `column_ptr`: vessel `i` owns
columns `column_ptr[i]:column_ptr[i+1]-1`.

Per column (vessels in registration order, cheapest first within a vessel):
`column_vessel`, `original_costs`, `reduced_costs`, `resources` (a
`(num_columns, num_resources)` matrix), `edge_ptr` and `edges` (column `c`
uses `edges[edge_ptr[c]:edge_ptr[c+1]-1]`), and the master coefficients in
CSC form `coefficient_ptr`, `coefficient_indices`, `coefficient_values`.

Also `cancelled`, `timed_out`, `num_interrupted`, `tolerance` and
`statistics`, plus the derived `converged`, `all_priced_exactly`,
`best_reduced_cost`, `interrupted`, `num_columns`, `columns` and
`coefficient_matrix`, available as properties and as functions.

!!! warning
    An empty result is not by itself a proof that column generation has
    converged. Use `converged`, which also requires that every vessel was
    priced to completion with an exact algorithm.
"""
mutable struct FleetResult
    const network::Network
    const num_constraints::Int
    const exact::Bool
    const vessel_ids::Vector{Any}
    const sources::Vector{Int}
    const status_codes::Vector{Int8}
    const best_reduced_costs::Vector{Float64}
    const vessel_seconds::Vector{Float64}
    const column_ptr::Vector{Int}
    const column_vessel::Vector{Int}
    const original_costs::Vector{Float64}
    const reduced_costs::Vector{Float64}
    const resources::Matrix{Float64}
    const edge_ptr::Vector{Int}
    const edges::Vector{Int}
    const coefficient_ptr::Vector{Int}
    const coefficient_indices::Vector{Int}
    const coefficient_values::Vector{Float64}
    const cancelled::Bool
    const timed_out::Bool
    const num_interrupted::Int
    const tolerance::Float64
    const statistics::FleetStatistics
    columns_cache::Union{Nothing,Vector{FleetColumn}}
end

const INTERRUPTED = Int8(3)

"""
    statuses(result::FleetResult) -> Vector{Symbol}

Status of every vessel, before the `negative_only` filter.
"""
statuses(r::FleetResult) = [_status(code) for code in r.status_codes]

"""
    interrupted(result::FleetResult) -> Vector{Int}

Positions of the vessels that were not priced.
"""
interrupted(r::FleetResult) = findall(==(INTERRUPTED), r.status_codes)

"""
    all_priced_exactly(result::FleetResult) -> Bool

Whether every vessel was priced to completion by an exact algorithm. False
after a cancellation or an expired time limit, and always for a fleet with
`dominance_tolerance > 0`. Only then do the reduced costs certify anything
about vessels that returned no column.
"""
all_priced_exactly(r::FleetResult) = r.exact && r.num_interrupted == 0

"""
    best_reduced_cost(result) -> Float64

For a [`FleetResult`](@ref), the minimum of `best_reduced_costs` over the
fleet: `NaN` if any vessel was not priced (the minimum is then unknown), `Inf`
if no vessel has a feasible path.
"""
best_reduced_cost(r::FleetResult) =
    r.num_interrupted > 0 ? NaN : minimum(r.best_reduced_costs; init = Inf)

"""
    converged(result::FleetResult) -> Bool

Whether this result proves that no improving column exists: every vessel was
priced exactly and none has a path with reduced cost below `-tolerance`. The
termination certificate of column generation for the duals that were priced.
"""
converged(r::FleetResult) = all_priced_exactly(r) && !(best_reduced_cost(r) < -r.tolerance)

"""
    num_columns(result) -> Int
"""
num_columns(r::FleetResult) = length(r.reduced_costs)

"""
    columns(result::FleetResult) -> Vector{FleetColumn}

All returned columns as objects, created on first access.
"""
function columns(r::FleetResult)
    cached = r.columns_cache
    cached === nothing || return cached
    network = r.network
    out = Vector{FleetColumn}(undef, num_columns(r))
    for c in eachindex(out)
        v = r.column_vessel[c]
        edges = r.edges[r.edge_ptr[c]:r.edge_ptr[c+1]-1]
        span = r.coefficient_ptr[c]:r.coefficient_ptr[c+1]-1
        values = NamedTuple{Tuple(network.columns)}(Tuple(r.resources[c, :]))
        column = Column(network, r.sources[v], r.num_constraints, edges, r.original_costs[c],
                        r.reduced_costs[c], isempty(values) ? NamedTuple() : values,
                        r.coefficient_indices[span], r.coefficient_values[span])
        out[c] = FleetColumn(column, r.vessel_ids[v], v)
    end
    r.columns_cache = out
    return out
end

"""
    columns_of(result::FleetResult, vessel_index) -> Vector{FleetColumn}

The columns of the vessel at position `vessel_index`, cheapest first.
"""
function columns_of(r::FleetResult, vessel_index::Integer)
    1 <= vessel_index <= length(r.status_codes) || throw(BoundsError(r.status_codes, vessel_index))
    return columns(r)[r.column_ptr[vessel_index]:r.column_ptr[vessel_index+1]-1]
end

"""
    coefficient_matrix(result::FleetResult) -> SparseMatrixCSC{Float64,Int}

Master coefficients of all columns, `(num_constraints, num_columns)`. Column
`c` belongs to `columns(result)[c]`; its objective coefficient is
`original_costs[c]`. Ready to be appended to a master problem.
"""
coefficient_matrix(r::FleetResult) = SparseMatrixCSC(r.num_constraints, num_columns(r),
    copy(r.coefficient_ptr), copy(r.coefficient_indices), copy(r.coefficient_values))

"""
    original_costs(result) -> Vector{Float64}

Objective coefficient of every returned column.
"""
original_costs(r::FleetResult) = r.original_costs

const _FLEET_RESULT_DERIVED = (:statuses, :interrupted, :all_priced_exactly, :best_reduced_cost,
                               :converged, :num_columns, :columns, :coefficient_matrix)

function Base.getproperty(r::FleetResult, name::Symbol)
    name === :statuses && return statuses(r)
    name === :interrupted && return interrupted(r)
    name === :all_priced_exactly && return all_priced_exactly(r)
    name === :best_reduced_cost && return best_reduced_cost(r)
    name === :converged && return converged(r)
    name === :num_columns && return num_columns(r)
    name === :columns && return columns(r)
    name === :coefficient_matrix && return coefficient_matrix(r)
    name === :num_vessels && return length(getfield(r, :status_codes))
    return getfield(r, name)
end
Base.propertynames(::FleetResult) = (fieldnames(FleetResult)[1:end-1]..., _FLEET_RESULT_DERIVED..., :num_vessels)

function Base.show(io::IO, r::FleetResult)
    best = r.num_interrupted > 0 ? "unknown, $(r.num_interrupted) vessels not priced" : string(best_reduced_cost(r))
    print(io, "FleetResult(vessels=", length(r.status_codes), ", columns=", num_columns(r),
          ", best_reduced_cost=", best, ", converged=", converged(r), ")")
end

# --------------------------------------------------------------------- fleet

const SCHEDULER_CODES = Dict(:threads => Int32(0), :tbb => Int32(1))
const PARTITIONER_CODES = Dict(:auto => Int32(0), :simple => Int32(1), :static => Int32(2))
const COST_UPDATES = (:shared_sparse, :indexed, :per_vessel)

"""
    PricingFleet(network; dual_matrix = nothing, dual_mapping = nothing, algorithm = :auto,
                 threads = :auto, scheduler = :auto, cost_update = :auto, partitioner = :auto,
                 unconstrained = false, dominance_tolerance = 0.0, num_constraints = nothing,
                 bound_cache_bytes = 2^30)

Prices many vessels on one shared network, in parallel, in one call.

    fleet = PricingFleet(network; dual_matrix = A)
    add_vessels!(fleet; ids = names, source = sources, target = targets,
                 resource_limits = (fuel = tanks,))
    while true
        result = price(fleet, duals)          # one native call, all vessels
        converged(result) && break
        add_to_master(result.coefficient_matrix, result.original_costs)
    end

- `dual_matrix`: shared coefficients `A`, `(num_constraints, num_edges)`, as
  for [`PricingEngine`](@ref). Or `dual_mapping`: an [`IndexedDuals`](@ref)
  (such as [`PortTimeProductDuals`](@ref)).
- `algorithm`: `:dag`, `:rcsp` or `:auto`; one algorithm for the whole fleet.
- `threads`: worker threads, or `:auto` for one per CPU. The calling thread is
  one of them.
- `scheduler`: `:tbb` (a oneTBB work-stealing arena, when available),
  `:threads` (native threads per call claiming vessels from a counter), or
  `:auto` (`:tbb` when available).
- `cost_update`: `:shared_sparse` (one shared array, refreshed from the sparse
  matrix), `:indexed` (refreshed by a flat gather), `:per_vessel` (every
  vessel recomputes its own array, the baseline), or `:auto`.
- `partitioner`: oneTBB range partitioner, `:auto`, `:simple` or `:static`.
- `unconstrained`, `dominance_tolerance`: as for `PricingEngine`. A positive
  `dominance_tolerance` makes pricing heuristic and results never report
  `converged`.
- `num_constraints`: number of master rows when neither `dual_matrix` nor
  `dual_mapping` is given.
- `bound_cache_bytes`: memory budget for the cached resource completion
  bounds (`:rcsp` only).

Calls that change or price a fleet are serialised; [`cancel!`](@ref) may come
from any task or thread while a solve runs.
"""
mutable struct PricingFleet
    ptr::Ptr{Cvoid}
    const network::Network
    const algorithm::Symbol
    const scheduler::Symbol
    const cost_update::Symbol
    const partitioner::Symbol
    const num_constraints::Int
    matrix::Union{Nothing,SparseMatrixCSC{Float64,Int}}
    const mapping::Union{Nothing,DualMapping}
    const exact::Bool
    const lock::ReentrantLock
    const ids::Vector{Any}
    const index::Dict{Any,Int}
    const sources::Vector{Int}
end

function PricingFleet(network::Network; dual_matrix = nothing, dual_mapping = nothing,
                      algorithm = :auto, threads = :auto, scheduler = :auto, cost_update = :auto,
                      partitioner = :auto, unconstrained::Bool = false,
                      dominance_tolerance::Real = 0.0, num_constraints = nothing,
                      bound_cache_bytes::Integer = 2^30)
    resolved = _resolve_algorithm(network, algorithm, unconstrained)
    _require_acyclic(network)
    scheduler = Symbol(scheduler)
    scheduler === :auto && (scheduler = tbb_available() ? :tbb : :threads)
    haskey(SCHEDULER_CODES, scheduler) ||
        throw(ArgumentError("unknown scheduler $(repr(scheduler)); choose :auto, :tbb or :threads"))
    scheduler === :tbb && !tbb_available() && throw(ConfigurationError(
        "scheduler = :tbb was requested, but this build of CelerisRoute has no oneTBB support. " *
        "Rebuild the library with oneTBB, or use scheduler = :threads"))
    partitioner = Symbol(partitioner)
    haskey(PARTITIONER_CODES, partitioner) ||
        throw(ArgumentError("unknown partitioner $(repr(partitioner)); choose :auto, :simple or :static"))
    nthreads = if threads === :auto || threads == "auto" || threads === nothing
        Sys.CPU_THREADS
    else
        threads isa Integer && threads >= 1 ||
            throw(ArgumentError("threads must be a positive integer or :auto, got $(repr(threads))"))
        Int(threads)
    end
    tolerance = _check_dominance_tolerance(dominance_tolerance)
    bound_cache_bytes >= 0 || throw(ArgumentError("bound_cache_bytes must be >= 0"))

    E = num_edges(network)
    dual_matrix !== nothing && dual_mapping !== nothing &&
        throw(ArgumentError("pass either dual_matrix or dual_mapping, not both"))
    cost_update = Symbol(cost_update)
    cost_update === :auto && (cost_update = dual_mapping === nothing ? :shared_sparse : :indexed)
    cost_update in COST_UPDATES || throw(ArgumentError(
        "unknown cost_update $(repr(cost_update)); choose :auto or one of $(collect(COST_UPDATES))"))
    M = nothing
    if dual_mapping !== nothing
        dual_mapping isa DualMapping || throw(ArgumentError(
            "dual_mapping must be an IndexedDuals or a PortTimeProductDuals, got $(typeof(dual_mapping))"))
        num_edges(dual_mapping) == E || throw(ArgumentError(
            "dual_mapping describes $(num_edges(dual_mapping)) edges, but the network has $E"))
        rows = _indexed(dual_mapping).num_constraints
    elseif dual_matrix !== nothing
        M = _as_dual_matrix(dual_matrix, E)
        rows = size(M, 1)
    else
        rows = num_constraints === nothing ? 0 : Int(num_constraints)
        rows >= 0 || throw(ArgumentError("num_constraints must be >= 0"))
        M = spzeros(Float64, rows, E)
    end
    num_constraints === nothing || num_constraints == rows || throw(ArgumentError(
        "num_constraints=$num_constraints contradicts the dual coefficients, which have $rows rows"))

    indexed = cost_update === :indexed || (cost_update === :per_vessel && dual_mapping !== nothing)
    colptr, rowval, nzval = Int64[], Int64[], Float64[]
    w, row, value = 0, Int64[], Float64[]
    if indexed
        pairs = dual_mapping !== nothing ? _indexed(dual_mapping) : _matrix_to_indexed(M)
        w = width(pairs)
        # Row-major per edge, 0-based, -1 where unused.
        row = vec(permutedims(Int64.(pairs.row) .- 1))
        value = vec(permutedims(pairs.coefficient))
    else
        M === nothing && (M = matrix(dual_mapping))
        colptr, rowval, nzval = _zero_based(M)
    end

    out = Ref{Ptr{Cvoid}}(C_NULL)
    GC.@preserve network colptr rowval nzval row value begin
        @cr long cr_fleet_create(_handle(network)::Ptr{Cvoid}, ALGORITHM_CODES[resolved]::Int32,
            Int32(unconstrained)::Int32, Csize_t(rows)::Csize_t,
            (isempty(colptr) ? C_NULL : pointer(colptr))::Ptr{Int64}, rowval::Ptr{Int64},
            nzval::Ptr{Cdouble}, Csize_t(length(nzval))::Csize_t, Csize_t(w)::Csize_t, row::Ptr{Int64},
            value::Ptr{Cdouble}, Csize_t(length(row))::Csize_t, SCHEDULER_CODES[scheduler]::Int32,
            PARTITIONER_CODES[partitioner]::Int32, UInt32(nthreads)::UInt32,
            Int32(cost_update === :per_vessel)::Int32, tolerance::Cdouble,
            UInt64(bound_cache_bytes)::UInt64, out::Ref{Ptr{Cvoid}})::Int32
    end
    fleet = PricingFleet(out[], network, resolved, scheduler, cost_update, partitioner, rows, M,
                         dual_mapping, tolerance == 0.0, ReentrantLock(), Any[], Dict{Any,Int}(), Int[])
    finalizer(f -> _close!(f, :cr_fleet_free), fleet)
    return fleet
end

PricingFleet(graph::Graph; kwargs...) = throw(ArgumentError(
    "PricingFleet needs a compiled network: pass compile(graph)"))

Base.close(f::PricingFleet) = _close!(f, :cr_fleet_free)

function _fleet_query(f::PricingFleet, ::Type{T}, call) where {T}
    out = Ref{T}(zero(T))
    GC.@preserve f call(_handle(f), out)
    return out[]
end

"""
    num_vessels(fleet) -> Int
"""
num_vessels(f::PricingFleet) = Int(_fleet_query(f, Csize_t,
    (p, out) -> @cr cr_fleet_num_vessels(p::Ptr{Cvoid}, out::Ref{Csize_t})::Int32))

Base.length(f::PricingFleet) = num_vessels(f)
num_constraints(f::PricingFleet) = f.num_constraints

"Number of worker slots, the calling thread included."
_threads(f::PricingFleet) = Int(_fleet_query(f, UInt32,
    (p, out) -> @cr cr_fleet_threads(p::Ptr{Cvoid}, out::Ref{UInt32})::Int32))

function Base.getproperty(f::PricingFleet, name::Symbol)
    name === :threads && return _threads(f)
    name === :num_vessels && return num_vessels(f)
    return getfield(f, name)
end

"""
    vessel_ids(fleet) -> Vector

The ids the vessels were registered with, in fleet order.
"""
vessel_ids(f::PricingFleet) = lock(() -> copy(f.ids), f.lock)

"""
    index_of(fleet, vessel_id) -> Int

Position of the vessel registered under `vessel_id`.
"""
function index_of(f::PricingFleet, vessel)
    lock(f.lock) do
        haskey(f.index, vessel) || throw(KeyError(vessel))
        return f.index[vessel]
    end
end

function dual_matrix(f::PricingFleet)
    f.matrix === nothing && (f.matrix = matrix(f.mapping))
    return f.matrix
end

"""
    is_prepared(fleet) -> Bool

Whether [`prepare!`](@ref) covers every vessel added so far.
"""
is_prepared(f::PricingFleet) = _fleet_query(f, Int32,
    (p, out) -> @cr cr_fleet_prepared(p::Ptr{Cvoid}, out::Ref{Int32})::Int32) != 0

"""
    reachable(fleet) -> Vector{Bool}

Per vessel: whether its target can be reached at all (ignoring resources) in
the vessel's own network. Prepares the fleet if needed.
"""
function reachable(f::PricingFleet)
    flags = Vector{UInt8}(undef, num_vessels(f))
    GC.@preserve f flags @cr long cr_fleet_reachable(_handle(f)::Ptr{Cvoid}, flags::Ptr{UInt8},
                                                    Csize_t(length(flags))::Csize_t)::Int32
    return flags .!= 0
end

"""
    memory(fleet) -> NamedTuple

Bytes of native memory held by the fleet: `shared_graph` (belongs to the
network, counted once however many fleets use it), `shared_pricing`,
`vessels`, `bound_cache`, `workspaces`, `results` and `total`.
"""
function memory(f::PricingFleet)
    m = Ref(CFleetMemory(0, 0, 0, 0, 0, 0))
    GC.@preserve f @cr cr_fleet_memory_get(_handle(f)::Ptr{Cvoid}, m::Ref{CFleetMemory})::Int32
    x = m[]
    parts = (shared_graph = Int(x.shared_graph), shared_pricing = Int(x.shared_pricing),
             vessels = Int(x.vessels), bound_cache = Int(x.bound_cache),
             workspaces = Int(x.workspaces), results = Int(x.results))
    return merge(parts, (total = sum(parts),))
end

Base.show(io::IO, f::PricingFleet) = print(io, "PricingFleet(vessels=", num_vessels(f),
    ", algorithm=", repr(f.algorithm), ", scheduler=", repr(f.scheduler), ", threads=", _threads(f),
    ", cost_update=", repr(f.cost_update), ", num_constraints=", f.num_constraints, ")")

# ------------------------------------------------------------- add_vessels!

function _batch_size(values)
    values === nothing && return nothing
    values isa Union{AbstractString,Symbol,AbstractDict,NamedTuple,Real} && return nothing
    values isa AbstractMatrix && return size(values, 1)
    values isa AbstractVector && return length(values)
    return nothing
end

function _vertex_ids(network::Network, values, count::Int, what)
    if values isa Integer || values isa Tuple || values isa NamedTuple
        return fill(Int64(node_id(network, values) - 1), count)
    end
    values isa AbstractVector ||
        throw(ArgumentError("$what must list one vertex id or state per vessel"))
    length(values) == count ||
        throw(ArgumentError("$what describes $(length(values)) vessels, expected $count"))
    return Int64[node_id(network, v) - 1 for v in values]
end

function _per_vessel_values(values, count::Int, what)
    values isa Real && return fill(Float64(values), count)
    values isa AbstractVector && length(values) == count && return Vector{Float64}(values)
    throw(ArgumentError("$what must be a number or one value per vessel ($count)"))
end

# (vessel, column, value) entries of a sparse per-vessel quantity; 1-based
# vessels and columns. Accepts a (count, width) matrix, or one entry per
# vessel: nothing, a Dict(column => value), or a vector of length width.
function _vessel_triplets(values, count::Int, width::Int, what, column)
    vessels, columns, data = Int[], Int[], Float64[]
    values === nothing && return vessels, columns, data
    if values isa AbstractMatrix
        size(values) == (count, width) || throw(ArgumentError(
            "$what has size $(size(values)), expected ($count, $width): one row per vessel and one " *
            "column per $column"))
        rows, cols, vals = findnz(sparse(values))
        keep = vals .!= 0
        return rows[keep], cols[keep], Vector{Float64}(vals[keep])
    end
    values isa AbstractVector || throw(ArgumentError(
        "$what must be a ($count, $width) matrix or a vector with one entry per vessel"))
    length(values) == count ||
        throw(ArgumentError("$what has $(length(values)) entries, expected $count (one per vessel)"))
    for (position, item) in enumerate(values)
        item === nothing && continue
        if item isa AbstractDict
            index = collect(Int, keys(item))
            value = Float64[item[k] for k in keys(item)]
        elseif item isa AbstractVector
            length(item) == width || throw(ArgumentError(
                "$what[$position] has length $(length(item)), expected $width: one entry per $column"))
            index, value = item isa AbstractSparseVector ? findnz(item) :
                           (findall(!iszero, item), Float64[x for x in item if !iszero(x)])
        else
            throw(ArgumentError("$what[$position] must be nothing, a Dict or a vector"))
        end
        if !isempty(index) && (minimum(index) < 1 || maximum(index) > width)
            throw(ArgumentError("$what[$position] refers to a $column outside [1, $width]"))
        end
        append!(vessels, fill(position, length(index)))
        append!(columns, index)
        append!(data, value)
    end
    return vessels, columns, data
end

# Row pointers per vessel (0-based, count + 1) and the arrays sorted to match.
function _group_by_vessel(vessels::Vector{Int}, count::Int, arrays...)
    order = sortperm(vessels; alg = Base.Sort.DEFAULT_STABLE)
    ptr = zeros(Int64, count + 1)
    for v in vessels
        ptr[v+1] += 1
    end
    cumsum!(ptr, ptr)
    return (ptr, (array[order] for array in arrays)...)
end

function _limits(f::PricingFleet, resource_limits, count::Int)
    resource_limits === nothing && return Float64[]
    f.algorithm === :rcsp || throw(ArgumentError(
        "resource_limits only apply to algorithm :rcsp; this fleet uses $(repr(f.algorithm)), " *
        "which ignores resource bounds"))
    # Columns in the native core's order of tracked resources.
    tracked = f.network.native_tracked
    upper = Dict(r.name => r.upper for r in f.network.declared)
    if resource_limits isa Union{AbstractDict,NamedTuple}
        limits = Matrix{Float64}(undef, count, length(tracked))
        for (column, name) in enumerate(tracked)
            limits[:, column] .= upper[name]
        end
        for (name, values) in pairs(resource_limits)
            key = Symbol(name)
            column = findfirst(==(key), tracked)
            column === nothing && throw(ArgumentError(
                "resource $key " * (haskey(upper, key) ?
                    "has no finite upper bound in the graph, so it is not tracked by the solver; " *
                    "declare it with a finite upper (the loosest limit of any vessel) to limit it per vessel" :
                    "is not declared; tracked resources: $tracked")))
            limits[:, column] .= _per_vessel_values(values, count, "resource_limits[$key]")
        end
    else
        given = Matrix{Float64}(resource_limits)
        declared = f.network.tracked
        size(given) == (count, length(declared)) || throw(ArgumentError(
            "resource_limits has size $(size(given)), expected ($count, $(length(declared))): one row " *
            "per vessel and one column per tracked resource $declared; or pass a NamedTuple/Dict " *
            "from resource name to limits"))
        limits = given[:, [findfirst(==(name), declared) for name in tracked]]
    end
    any(x -> isnan(x) || x == -Inf, limits) &&
        throw(ArgumentError("resource limits must be numbers (Inf for no limit)"))
    return vec(permutedims(limits))   # row-major, per vessel
end

"""
    add_vessels!(fleet; ids = nothing, source, target, resource_limits = nothing,
                 fixed_cost = 0.0, fixed_coefficients = nothing, cost_offsets = nothing,
                 forbidden_edges = nothing, edge_mask = nothing, edge_coefficients = nothing)
        -> UnitRange{Int}

Register vessels and return their positions in the fleet. Every argument
takes one value per vessel; only what differs from the shared network is
stored. Either the whole batch is added or, on an error, none of it.

- `ids`: one id per vessel, unique within the fleet (default: positions).
- `source`, `target`: one vertex per vessel (a vector of ids or states), or a
  single vertex shared by the batch.
- `resource_limits`: per-vessel upper bounds of the tracked resources,
  replacing the graph's: `(fuel = tanks,)` with a number or one value per
  vessel, or a `(num_vessels, num_tracked)` matrix. `:rcsp` only.
- `fixed_cost`: a route-level cost (number or one per vessel), such as hire.
- `fixed_coefficients`: route-level master coefficients, such as a 1 in the
  vessel's convexity row: a `(num_vessels, num_constraints)` matrix, or one
  `Dict(row => value)` (or vector) per vessel.
- `cost_offsets`: vessel-specific additions to edge costs: a
  `(num_vessels, num_edges)` matrix or one `Dict(edge => offset)` per vessel.
  An offset of `Inf` forbids the edge.
- `forbidden_edges`: per vessel, the edge ids it must not use (or `nothing`).
- `edge_mask`: a `(num_vessels, num_edges)` Boolean matrix, `true` where a
  vessel may use an edge.
- `edge_coefficients`: vessel-specific master coefficients `B_v` added to the
  shared ones: per vessel a `(num_constraints, num_edges)` matrix or
  `nothing`, or a `Dict` from position in the batch to such a matrix.
"""
function add_vessels!(f::PricingFleet; ids = nothing, source = nothing, target = nothing,
                      resource_limits = nothing, fixed_cost = 0.0, fixed_coefficients = nothing,
                      cost_offsets = nothing, forbidden_edges = nothing, edge_mask = nothing,
                      edge_coefficients = nothing)
    network = f.network
    E = num_edges(network)
    K = f.num_constraints
    (source === nothing || target === nothing) &&
        throw(ArgumentError("add_vessels! requires source and target"))
    ids === nothing || (ids = collect(ids))
    count = something(ids === nothing ? nothing : length(ids), _batch_size(source),
                      _batch_size(target), Some(nothing))
    if count === nothing
        candidates = Any[fixed_cost, forbidden_edges, edge_mask, fixed_coefficients, cost_offsets]
        resource_limits isa Union{AbstractDict,NamedTuple} ? append!(candidates, values(resource_limits)) :
                                                            push!(candidates, resource_limits)
        edge_coefficients isa AbstractDict || push!(candidates, edge_coefficients)
        count = something((_batch_size(c) for c in candidates if _batch_size(c) !== nothing)..., 1)
    end
    sources = _vertex_ids(network, source, count, "source")
    targets = _vertex_ids(network, target, count, "target")
    fixed_costs = _per_vessel_values(fixed_cost, count, "fixed_cost")
    all(isfinite, fixed_costs) || throw(ArgumentError("fixed_cost must be finite"))
    limits = _limits(f, resource_limits, count)

    fixed_vessel, fixed_row, fixed_value =
        _vessel_triplets(fixed_coefficients, count, K, "fixed_coefficients", "master constraint")
    fixed_ptr, fixed_row, fixed_value = _group_by_vessel(fixed_vessel, count, fixed_row, fixed_value)

    offsets = [_vessel_triplets(cost_offsets, count, E, "cost_offsets", "edge")]
    if forbidden_edges !== nothing
        forbidden_edges isa AbstractVector && length(forbidden_edges) == count || throw(ArgumentError(
            "forbidden_edges must have one entry per vessel ($count): a vector of edge ids or nothing"))
        for (position, edges) in enumerate(forbidden_edges)
            edges === nothing && continue
            edges = collect(edges)
            isempty(edges) || eltype(edges) <: Integer ||
                throw(ArgumentError("forbidden_edges[$position] must hold integer edge ids"))
            if !isempty(edges) && (minimum(edges) < 1 || maximum(edges) > E)
                throw(ArgumentError("forbidden_edges[$position] refers to an edge outside [1, $E]"))
            end
            push!(offsets, (fill(position, length(edges)), Vector{Int}(edges), fill(Inf, length(edges))))
        end
    end
    if edge_mask !== nothing
        edge_mask isa AbstractMatrix{Bool} && size(edge_mask) == (count, E) || throw(ArgumentError(
            "edge_mask must be a Boolean matrix of size ($count, $E), true where a vessel may use an edge"))
        masked = findall(!, edge_mask)
        push!(offsets, ([i[1] for i in masked], [i[2] for i in masked], fill(Inf, length(masked))))
    end
    offset_ptr, offset_edge, offset_value = _group_by_vessel(
        reduce(vcat, (o[1] for o in offsets)), count,
        reduce(vcat, (o[2] for o in offsets)), reduce(vcat, (o[3] for o in offsets)))

    coef_vessel, coef_edge, coef_row, coef_value = Int[], Int[], Int[], Float64[]
    if edge_coefficients !== nothing
        items = if edge_coefficients isa AbstractDict
            collect(pairs(edge_coefficients))
        elseif edge_coefficients isa AbstractVector && length(edge_coefficients) == count
            collect(pairs(edge_coefficients))
        else
            throw(ArgumentError("edge_coefficients must have one entry per vessel ($count), or map " *
                                "positions in the batch to matrices"))
        end
        for (position, block) in items
            block === nothing && continue
            1 <= position <= count || throw(ArgumentError("edge_coefficients: no vessel at position $position"))
            size(block) == (K, E) || throw(ArgumentError(
                "edge_coefficients[$position] has size $(size(block)), expected ($K, $E): (num_constraints, num_edges)"))
            rows, edges, vals = findnz(sparse(block))
            keep = vals .!= 0
            append!(coef_vessel, fill(position, sum(keep)))
            append!(coef_edge, edges[keep])
            append!(coef_row, rows[keep])
            append!(coef_value, vals[keep])
        end
    end
    coef_ptr, coef_edge, coef_row, coef_value = _group_by_vessel(coef_vessel, count, coef_edge, coef_row, coef_value)

    fixed_row0 = Int64.(fixed_row) .- 1
    offset_edge0 = Int64.(offset_edge) .- 1
    coef_edge0 = Int64.(coef_edge) .- 1
    coef_row0 = Int64.(coef_row) .- 1
    fixed_value = Vector{Float64}(fixed_value)
    offset_value = Vector{Float64}(offset_value)
    coef_value = Vector{Float64}(coef_value)

    return lock(f.lock) do
        first = length(f.ids) + 1
        vessel_ids = ids === nothing ? collect(first:first+count-1) : ids
        length(vessel_ids) == count || throw(ArgumentError("got $(length(vessel_ids)) ids for $count vessels"))
        seen = Set{Any}()
        for vessel_id in vessel_ids
            (haskey(f.index, vessel_id) || vessel_id in seen) &&
                throw(ArgumentError("vessel id $(repr(vessel_id)) is already used in this fleet"))
            push!(seen, vessel_id)
        end
        native_first = Ref{Csize_t}(0)
        GC.@preserve f sources targets fixed_costs limits fixed_ptr fixed_row0 fixed_value offset_ptr offset_edge0 offset_value coef_ptr coef_edge0 coef_row0 coef_value begin
            spec = Ref(CFleetVessels(count, pointer(sources), pointer(targets), pointer(fixed_costs),
                isempty(limits) ? C_NULL : pointer(limits), length(limits),
                pointer(fixed_ptr), pointer(fixed_row0), pointer(fixed_value), length(fixed_row0),
                pointer(offset_ptr), pointer(offset_edge0), pointer(offset_value), length(offset_edge0),
                pointer(coef_ptr), pointer(coef_edge0), pointer(coef_row0), pointer(coef_value),
                length(coef_edge0)))
            @cr long cr_fleet_add_vessels(_handle(f)::Ptr{Cvoid}, spec::Ref{CFleetVessels},
                                          native_first::Ref{Csize_t})::Int32
        end
        @assert native_first[] + 1 == first
        append!(f.ids, vessel_ids)
        for (position, vessel_id) in enumerate(vessel_ids)
            f.index[vessel_id] = first + position - 1
        end
        append!(f.sources, sources .+ 1)
        first:first+count-1
    end
end

"""
    prepare!(fleet) -> fleet

Build everything that does not depend on the duals: the worker pool, one
workspace per worker, which vessels can reach their target, and the resource
completion bounds (once per distinct target). Optional: the first solve after
a change prepares implicitly; calling it yourself keeps that cost out of the
first pricing iteration.
"""
function prepare!(f::PricingFleet)
    GC.@preserve f @cr long cr_fleet_prepare(_handle(f)::Ptr{Cvoid})::Int32
    return f
end

function _fleet_duals(f::PricingFleet, duals)
    if f.mapping isa PortTimeProductDuals && duals isa AbstractArray && ndims(duals) == 3
        duals = flatten(f.mapping, duals)
    end
    π = _check_duals(duals, f.num_constraints)
    all(isfinite, π) || throw(ArgumentError("duals must be finite"))
    return π
end

"""
    update_duals!(fleet, duals) -> fleet

Set the duals for the next [`solve`](@ref). Called once per column-generation
iteration; in the shared modes this refreshes the single reduced-cost array
every vessel reads, at a cost independent of the number of vessels. With a
[`PortTimeProductDuals`](@ref) mapping without extra constraints, an array of
size `shape` is accepted too.
"""
function update_duals!(f::PricingFleet, duals)
    π = _fleet_duals(f, duals)
    GC.@preserve f π @cr long cr_fleet_update_duals(_handle(f)::Ptr{Cvoid}, π::Ptr{Cdouble},
                                                    Csize_t(length(π))::Csize_t)::Int32
    return f
end

function _solve_arguments(f::PricingFleet, max_paths, tolerance, time_limit)
    k = _check_max_paths(max_paths, "max_paths_per_vessel")
    k > 1 && f.algorithm === :rcsp && throw(_multiple_paths_unsupported())
    limit = time_limit === nothing ? Inf : Float64(time_limit)
    limit >= 0 || throw(ArgumentError("time_limit must be >= 0 seconds"))
    return k, _check_tolerance(tolerance), limit
end

"""
    solve(fleet; max_paths_per_vessel = 1, negative_only = true, tolerance = 1e-9,
          time_limit = nothing) -> FleetResult

Price every vessel with the duals of the last [`update_duals!`](@ref), in one
native call on the fleet's worker threads. Results are stored per vessel, so
the outcome does not depend on the schedule.

- `max_paths_per_vessel`: columns per vessel; `:dag` returns the cheapest
  distinct paths exactly, `:rcsp` supports only 1.
- `negative_only`: return only columns with `reduced_cost < -tolerance`.
- `tolerance`: threshold for `negative_only` and for `converged`.
- `time_limit`: seconds after which unpriced vessels are given up
  (`nothing`: no limit). They are reported as `:interrupted` and the result
  does not claim convergence.

Throws [`BatchPricingError`](@ref) if pricing a vessel failed; the fleet
remains usable.
"""
function solve(f::PricingFleet; max_paths_per_vessel::Integer = 1, negative_only::Bool = true,
               tolerance::Real = 1e-9, time_limit = nothing)
    k, tol, limit = _solve_arguments(f, max_paths_per_vessel, tolerance, time_limit)
    start = time_ns()
    out = Ref{Ptr{Cvoid}}(C_NULL)
    GC.@preserve f @cr long cr_fleet_solve(_handle(f)::Ptr{Cvoid}, k::UInt32,
        Int32(negative_only)::Int32, tol::Cdouble, limit::Cdouble, out::Ref{Ptr{Cvoid}})::Int32
    return _with_result(handle -> _fleet_result(f, handle, start, tol), :cr_fleet_result_free, out)
end

"""
    price(fleet, duals; max_paths_per_vessel = 1, negative_only = true, tolerance = 1e-9,
          time_limit = nothing) -> FleetResult

[`update_duals!`](@ref) and [`solve`](@ref) fused into one native call: the
preferred entry point of a column-generation loop.
"""
function price(f::PricingFleet, duals; max_paths_per_vessel::Integer = 1, negative_only::Bool = true,
               tolerance::Real = 1e-9, time_limit = nothing)
    k, tol, limit = _solve_arguments(f, max_paths_per_vessel, tolerance, time_limit)
    π = _fleet_duals(f, duals)
    start = time_ns()
    out = Ref{Ptr{Cvoid}}(C_NULL)
    GC.@preserve f π @cr long cr_fleet_price(_handle(f)::Ptr{Cvoid}, π::Ptr{Cdouble},
        Csize_t(length(π))::Csize_t, k::UInt32, Int32(negative_only)::Int32, tol::Cdouble,
        limit::Cdouble, out::Ref{Ptr{Cvoid}})::Int32
    return _with_result(handle -> _fleet_result(f, handle, start, tol), :cr_fleet_result_free, out)
end

"""
    cancel!(fleet) -> fleet

Ask a running `solve`/`price` to stop. Safe to call from another task or
thread. Vessels already priced keep their results; the others are reported as
`:interrupted` and the result's `cancelled` is set. No effect when no solve
is running.

On Julia 1.10 and 1.11, garbage collection on other threads waits for a
running solve, so the cancelling task should not allocate heavily; on Julia
1.12 and later native solves run in a GC-safe region.
"""
function cancel!(f::PricingFleet)
    GC.@preserve f @cr cr_fleet_cancel(_handle(f)::Ptr{Cvoid})::Int32
    return f
end

"Test hook: the vessel at `position` fails on every solve; `nothing` switches it off."
function debug_fail_vessel!(f::PricingFleet, position::Union{Integer,Nothing})
    GC.@preserve f @cr cr_fleet_debug_fail_vessel(_handle(f)::Ptr{Cvoid},
        Int64(position === nothing ? -1 : position - 1)::Int64)::Int32
    return f
end

function _fleet_array(handle::Ptr{Cvoid}, ::Type{T}, call) where {T}
    data, len = _array_out(T) do d, l
        call(handle, d, l)
    end
    return data, len
end

function _fleet_result(f::PricingFleet, handle::Ptr{Cvoid}, start::UInt64, tolerance::Float64)
    info = Ref{CFleetResultInfo}()
    @cr cr_fleet_result_info_get(handle::Ptr{Cvoid}, info::Ref{CFleetResultInfo})::Int32
    status = _copy_array(Int8, _fleet_array(handle, Int8, (h, d, l) ->
        @cr cr_fleet_result_status(h::Ptr{Cvoid}, d::Ref{Ptr{Int8}}, l::Ref{Csize_t})::Int32)...)
    count = length(status)
    ids, sources = lock(f.lock) do
        f.ids[1:count], f.sources[1:count]
    end
    if info[].num_failed > 0
        failed = Dict{Int,String}()
        message = Ref{Cstring}()
        for v in 1:count
            @cr cr_fleet_result_error(handle::Ptr{Cvoid}, Csize_t(v - 1)::Csize_t, message::Ref{Cstring})::Int32
            text = unsafe_string(message[])
            isempty(text) || (failed[v] = text)
        end
        details = join(("vessel $(repr(ids[v])): $text" for (v, text) in sort!(collect(failed))), "; ")
        throw(BatchPricingError("$(length(failed)) of $count vessels failed: $details", failed))
    end
    doubles(call) = _copy_array(Float64, _fleet_array(handle, Cdouble, call)...)
    ids1(call) = _copy_ids(_fleet_array(handle, Int64, call)...)
    best = doubles((h, d, l) -> @cr cr_fleet_result_best_reduced_cost(h::Ptr{Cvoid}, d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32)
    seconds = doubles((h, d, l) -> @cr cr_fleet_result_vessel_seconds(h::Ptr{Cvoid}, d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32)
    column_ptr = ids1((h, d, l) -> @cr cr_fleet_result_column_ptr(h::Ptr{Cvoid}, d::Ref{Ptr{Int64}}, l::Ref{Csize_t})::Int32)
    column_vessel = ids1((h, d, l) -> @cr cr_fleet_result_column_vessel(h::Ptr{Cvoid}, d::Ref{Ptr{Int64}}, l::Ref{Csize_t})::Int32)
    original = doubles((h, d, l) -> @cr cr_fleet_result_original_cost(h::Ptr{Cvoid}, d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32)
    reduced = doubles((h, d, l) -> @cr cr_fleet_result_reduced_cost(h::Ptr{Cvoid}, d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32)
    flat = doubles((h, d, l) -> @cr cr_fleet_result_resources(h::Ptr{Cvoid}, d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32)
    edge_ptr = ids1((h, d, l) -> @cr cr_fleet_result_edge_ptr(h::Ptr{Cvoid}, d::Ref{Ptr{Int64}}, l::Ref{Csize_t})::Int32)
    edges = ids1((h, d, l) -> @cr cr_fleet_result_edges(h::Ptr{Cvoid}, d::Ref{Ptr{Int64}}, l::Ref{Csize_t})::Int32)
    coef_ptr = ids1((h, d, l) -> @cr cr_fleet_result_coef_ptr(h::Ptr{Cvoid}, d::Ref{Ptr{Int64}}, l::Ref{Csize_t})::Int32)
    coef_row = ids1((h, d, l) -> @cr cr_fleet_result_coef_row(h::Ptr{Cvoid}, d::Ref{Ptr{Int64}}, l::Ref{Csize_t})::Int32)
    coef_value = doubles((h, d, l) -> @cr cr_fleet_result_coef_value(h::Ptr{Cvoid}, d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32)
    R = length(f.network.columns)
    resources = permutedims(reshape(flat, R, length(reduced)))[:, f.network.native]
    x = info[]
    statistics = FleetStatistics(f.algorithm, f.scheduler, x.threads, x.update_seconds,
        x.solve_seconds, x.assemble_seconds, (time_ns() - start) / 1e9, x.labels.solve_seconds,
        x.labels.labels_created, x.labels.labels_extended, x.labels.labels_dominated,
        x.labels.labels_infeasible, x.labels.max_active_labels, x.labels.pareto_labels)
    return FleetResult(f.network, f.num_constraints, f.exact, ids, sources, status, best, seconds,
                       column_ptr, column_vessel, original, reduced, resources, edge_ptr, edges,
                       coef_ptr, coef_row, coef_value, x.cancelled != 0, x.timed_out != 0,
                       Int(x.num_interrupted), tolerance, statistics, nothing)
end
