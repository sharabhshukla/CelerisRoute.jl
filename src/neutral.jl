# The solver-neutral pricing layer: what a branch-and-price framework, or a
# hand-written column-generation loop, needs from a fleet.
#
# A framework describes a pricing subproblem by a handful of variables (a load
# per port and day, the route cost, ...) and hands over their reduced costs d̄.
# A VariableLink says how much using each edge contributes to each variable,
# as a sparse matrix M (variables × edges). Then
#
#     edge reduced costs   c̄ = Mᵀ d̄
#     variable values      M x_P      for a path P with edge incidence x_P
#
# and price(fleet, vessel, d̄; link) prices one vessel with those costs.

"""
    VariableLink(network)

Links the edges of `network` to a small set of subproblem variables: the
quantities a master problem needs per vessel, not one variable per edge.

    link = VariableLink(network)
    link!(link, e, :load, (port, day), q)        # using edge e adds q to variable (:load, (port, day))
    link!(link, e, :routecost, (), edge_cost(network, e))
    finalize!(link)                              # builds M (num_variables × num_edges)

    keys(link)        # variable keys (name, index), in the order of M's rows
    matrix(link)      # M, a SparseMatrixCSC
    length(link)      # number of variables (also CelerisRoute.num_variables(link))

Keys are `(name, index)` with `name` a `Symbol` and `index` a tuple (`()` for a
scalar variable; a single value is wrapped into a one-tuple). Edges and rows
are 1-based. Repeated `link!` calls for the same edge and variable add up.
"""
mutable struct VariableLink
    const network::Network
    const keys::Vector{Tuple{Symbol,Tuple}}
    const index::Dict{Tuple{Symbol,Tuple},Int}
    const rows::Vector{Int}
    const edges::Vector{Int}
    const values::Vector{Float64}
    M::Union{Nothing,SparseMatrixCSC{Float64,Int}}
    const buffers::Vector{Vector{Float64}}           # spare edge-cost vectors
    const lock::ReentrantLock
end

VariableLink(network::Network) = VariableLink(network, Tuple{Symbol,Tuple}[],
    Dict{Tuple{Symbol,Tuple},Int}(), Int[], Int[], Float64[], nothing,
    Vector{Float64}[], ReentrantLock())

_link_key(name, index::Tuple) = (Symbol(name), index)
_link_key(name, index) = (Symbol(name), (index,))

"""
    link!(link, edge, name, index, quantity) -> link

Record that using `edge` adds `quantity` to the variable `(name, index)`.
`index` is a tuple, `()` for a scalar variable.
"""
function link!(link::VariableLink, edge::Integer, name::Union{Symbol,AbstractString}, index,
               quantity::Real)
    link.M === nothing || throw(ArgumentError("the link is finalized; build a new VariableLink to change it"))
    1 <= edge <= num_edges(link.network) ||
        throw(ArgumentError("edge $edge is outside [1, $(num_edges(link.network))]"))
    isfinite(quantity) || throw(ArgumentError("quantity must be finite, got $quantity"))
    key = _link_key(name, index)
    row = get!(link.index, key) do
        push!(link.keys, key)
        length(link.keys)
    end
    push!(link.rows, row)
    push!(link.edges, edge)
    push!(link.values, quantity)
    return link
end

"""
    add_variable!(link, name, index = ()) -> Int

Declare a variable that no edge touches yet (its row of `M` stays empty) and
return its row. `link!` declares variables implicitly.
"""
function add_variable!(link::VariableLink, name::Union{Symbol,AbstractString}, index = ())
    link.M === nothing || throw(ArgumentError("the link is finalized"))
    key = _link_key(name, index)
    return get!(link.index, key) do
        push!(link.keys, key)
        length(link.keys)
    end
end

"""
    finalize!(link) -> link

Build the sparse matrix `M` (variables × edges). Afterwards the link is
read-only and can be shared by tasks pricing different vessels.
"""
function finalize!(link::VariableLink)
    link.M === nothing || return link
    link.M = sparse(link.rows, link.edges, link.values, length(link.keys), num_edges(link.network))
    return link
end

_finalized(link::VariableLink) = link.M === nothing ?
    throw(ArgumentError("call finalize!(link) before pricing with it")) : link.M

Base.keys(link::VariableLink) = link.keys
Base.length(link::VariableLink) = length(link.keys)

"""
    num_variables(link) -> Int

Number of linked variables. Not exported (JuMP exports a function of the same
name); `length(link)` is the same.
"""
num_variables(link::VariableLink) = length(link.keys)

matrix(link::VariableLink) = _finalized(link)

"""
    variable_index(link, name, index = ()) -> Int

Row of the variable `(name, index)` in `M` and in the reduced-cost vector.
"""
variable_index(link::VariableLink, name, index = ()) = link.index[_link_key(name, index)]

Base.show(io::IO, link::VariableLink) = print(io, "VariableLink(variables=", length(link.keys),
    ", entries=", link.M === nothing ? length(link.values) : nnz(link.M),
    link.M === nothing ? ", not finalized)" : ")")

"""
    edge_reduced_costs(link, variable_reduced_costs) -> Vector{Float64}
    edge_reduced_costs!(out, link, variable_reduced_costs) -> out

`c̄ = Mᵀ d̄`: the reduced cost of every edge, given one reduced cost per
linked variable (in the order of `keys(link)`).
"""
function edge_reduced_costs!(out::AbstractVector{Float64}, link::VariableLink, d̄::AbstractVector{<:Real})
    _finalized(link)
    length(d̄) == length(link.keys) || throw(ArgumentError(
        "got $(length(d̄)) variable reduced costs, expected $(length(link.keys)) (one per linked variable)"))
    # One sparse dot product per edge (a gather over M's columns). Measured on
    # 794,000 edges with two variables each: 1.7 ms, against 5.0 ms for the
    # scatter through an explicit transpose and 1.3 ms for the C++ fleet's
    # own dual update, which price_vessel cannot use (it takes edge costs).
    return mul!(out, transpose(link.M), d̄)
end
@doc (@doc edge_reduced_costs!)
edge_reduced_costs(link::VariableLink, d̄) =
    edge_reduced_costs!(Vector{Float64}(undef, num_edges(link.network)), link, d̄)

function _acquire(link::VariableLink)
    buffer = lock(link.lock) do
        isempty(link.buffers) ? nothing : pop!(link.buffers)
    end
    return buffer === nothing ? Vector{Float64}(undef, num_edges(link.network)) : buffer
end
_release(link::VariableLink, buffer) = lock(() -> push!(link.buffers, buffer), link.lock)

"""
    variable_values(link, edges) -> SparseVector{Float64,Int}

`M x_P`: the value of every linked variable for the path that uses `edges`.
"""
function variable_values(link::VariableLink, edges::AbstractVector{<:Integer})
    M = _finalized(link)
    values = spzeros(size(M, 1))
    for e in edges, k in nzrange(M, e)
        values[rowvals(M)[k]] += nonzeros(M)[k]
    end
    return dropzeros!(values)
end

# ------------------------------------------------------------------ price

# Matches cr_vessel_price_options.
struct CVesselPriceOptions
    tolerance::Cdouble
    time_limit::Cdouble
    max_paths::UInt32
    negative_only::Int32
    exclude_fixed::Int32
    reserved::Int32
end

"""
    VesselColumn

A column of one vessel from [`price(fleet, vessel, d̄)`](@ref price). Every
property of [`FleetColumn`](@ref) (`edges`, `path`, `original_cost`,
`reduced_cost`, `resources`, `coefficients`, `vessel`, ...) is available, and
`values`: the linked variables' values `M x_P` as a `SparseVector` over
`keys(link)` (`nothing` when priced without a link).
"""
struct VesselColumn
    column::FleetColumn
    values::Union{Nothing,SparseVector{Float64,Int}}
end

function Base.getproperty(c::VesselColumn, name::Symbol)
    name === :values && return getfield(c, :values)
    name === :column && return getfield(c, :column)
    return getproperty(getfield(c, :column), name)
end
Base.propertynames(c::VesselColumn) = (:values, propertynames(getfield(c, :column))...)
coefficients(c::VesselColumn) = coefficients(getfield(c, :column))
dense_coefficients(c::VesselColumn) = dense_coefficients(getfield(c, :column))
Base.show(io::IO, c::VesselColumn) = print(io, "VesselColumn(vessel=", repr(c.vessel),
    ", reduced_cost=", c.reduced_cost, ", edges=", length(c.edges), ")")

"""
    VesselPriceResult <: AbstractVector{VesselColumn}

The outcome of [`price(fleet, vessel, d̄)`](@ref price): the vessel's columns,
cheapest reduced cost first, and

- `status`: `:optimal`, `:unreachable`, `:infeasible`, or `:interrupted` when
  the time limit stopped the search
- `exact`: whether the search ran to completion with an exact algorithm
- `best_reduced_cost`: the exact minimum reduced cost when `exact`; the best
  found by a completed heuristic search; `NaN` when interrupted; `Inf` when no
  path exists
- `lower_bound`: always a valid lower bound on the minimum reduced cost:
  `best_reduced_cost` when exact, otherwise the minimum with the resource
  limits ignored. This is what a branch-and-price framework may submit as the
  subproblem's dual bound.
- `statistics`: [`SolveStatistics`](@ref)
"""
struct VesselPriceResult <: AbstractVector{VesselColumn}
    columns::Vector{VesselColumn}
    status::Symbol
    exact::Bool
    best_reduced_cost::Float64
    lower_bound::Float64
    statistics::SolveStatistics
end

Base.size(r::VesselPriceResult) = size(r.columns)
Base.getindex(r::VesselPriceResult, i::Int) = r.columns[i]
Base.IndexStyle(::Type{VesselPriceResult}) = IndexLinear()
Base.show(io::IO, r::VesselPriceResult) = print(io, "VesselPriceResult(columns=", length(r.columns),
    ", status=", repr(r.status), ", exact=", r.exact, ", best_reduced_cost=", r.best_reduced_cost,
    ", lower_bound=", r.lower_bound, ")")
Base.show(io::IO, ::MIME"text/plain", r::VesselPriceResult) = show(io, r)

"""
    price(fleet, vessel, reduced_costs; link = nothing, forbidden_edges = nothing,
          max_paths = 1, negative_only = true, tolerance = 1e-9, time_limit = Inf,
          exclude_fixed = false) -> VesselPriceResult

Price one vessel (by position in the fleet) with reduced costs of your own,
on the calling task's thread. With a finalized [`VariableLink`](@ref),
`reduced_costs` holds one reduced cost per linked variable and the edge
costs are `c̄ = Mᵀ d̄`; every column then carries `values = M x_P`. Without a
link, `reduced_costs` holds one reduced cost per edge (`Inf` removes an edge).

The fleet's shared reduced costs are not used. The vessel's `cost_offsets`
and forbidden edges still apply; its `edge_coefficients` do not enter the
costs, which are taken as final. `forbidden_edges` removes more edges for
this call only. `exclude_fixed = true` leaves out the vessel's `fixed_cost`
and `fixed_coefficients` (priced with the duals of the last `update_duals!`,
zero before the first), for frameworks that price those terms themselves.
`time_limit` (seconds) applies to the resource-constrained search; a DAG
solve always completes.

Calls for different vessels may run in parallel tasks.
"""
function price(f::PricingFleet, vessel::Integer, reduced_costs::AbstractVector{<:Real};
               link::Union{Nothing,VariableLink} = nothing, forbidden_edges = nothing,
               max_paths::Integer = 1, negative_only::Bool = true, tolerance::Real = 1e-9,
               time_limit::Real = Inf, exclude_fixed::Bool = false)
    E = num_edges(f.network)
    k = _check_max_paths(max_paths)
    k > 1 && f.algorithm === :rcsp && throw(_multiple_paths_unsupported())
    tol = _check_tolerance(tolerance)
    time_limit >= 0 || throw(ArgumentError("time_limit must be >= 0 seconds"))
    if link !== nothing
        link.network === f.network ||
            throw(ArgumentError("the link was built on a different network than the fleet's"))
        costs = edge_reduced_costs!(_acquire(link), link, reduced_costs)
    else
        length(reduced_costs) == E || throw(ArgumentError(
            "reduced_costs has length $(length(reduced_costs)), expected $E (one per edge); pass " *
            "link = ... to price with variable reduced costs"))
        costs = reduced_costs isa Vector{Float64} ? reduced_costs : Vector{Float64}(reduced_costs)
    end
    forbidden = forbidden_edges === nothing ? Int64[] : Int64[e - 1 for e in forbidden_edges]
    options = Ref(CVesselPriceOptions(tol, Float64(time_limit), k, negative_only, exclude_fixed, 0))
    out = Ref{Ptr{Cvoid}}(C_NULL)
    try
        GC.@preserve f costs forbidden @cr long cr_fleet_price_vessel(_handle(f)::Ptr{Cvoid},
            Csize_t(vessel - 1)::Csize_t, costs::Ptr{Cdouble}, Csize_t(length(costs))::Csize_t,
            forbidden::Ptr{Int64}, Csize_t(length(forbidden))::Csize_t,
            options::Ref{CVesselPriceOptions}, out::Ref{Ptr{Cvoid}})::Int32
    finally
        link === nothing || _release(link, costs)
    end
    return _with_result(handle -> _vessel_result(f, Int(vessel), handle, link),
                        :cr_vessel_result_free, out)
end

function _vessel_result(f::PricingFleet, vessel::Int, handle::Ptr{Cvoid}, link)
    status = Ref{Int32}(0)
    exact = Ref{Int32}(0)
    best = Ref{Cdouble}(0)
    bound = Ref{Cdouble}(0)
    stats = Ref(CSolveStats())
    @cr cr_vessel_result_summary(handle::Ptr{Cvoid}, status::Ref{Int32}, exact::Ref{Int32},
        best::Ref{Cdouble}, bound::Ref{Cdouble}, stats::Ref{CSolveStats})::Int32
    doubles(call) = _copy_array(Float64, _fleet_array(handle, Cdouble, call)...)
    ids1(call) = _copy_ids(_fleet_array(handle, Int64, call)...)
    original = doubles((h, d, l) -> @cr cr_vessel_result_original_cost(h::Ptr{Cvoid}, d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32)
    reduced = doubles((h, d, l) -> @cr cr_vessel_result_reduced_cost(h::Ptr{Cvoid}, d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32)
    flat = doubles((h, d, l) -> @cr cr_vessel_result_resources(h::Ptr{Cvoid}, d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32)
    edge_ptr = ids1((h, d, l) -> @cr cr_vessel_result_edge_ptr(h::Ptr{Cvoid}, d::Ref{Ptr{Int64}}, l::Ref{Csize_t})::Int32)
    edges = ids1((h, d, l) -> @cr cr_vessel_result_edges(h::Ptr{Cvoid}, d::Ref{Ptr{Int64}}, l::Ref{Csize_t})::Int32)
    coef_ptr = ids1((h, d, l) -> @cr cr_vessel_result_coef_ptr(h::Ptr{Cvoid}, d::Ref{Ptr{Int64}}, l::Ref{Csize_t})::Int32)
    coef_row = ids1((h, d, l) -> @cr cr_vessel_result_coef_row(h::Ptr{Cvoid}, d::Ref{Ptr{Int64}}, l::Ref{Csize_t})::Int32)
    coef_value = doubles((h, d, l) -> @cr cr_vessel_result_coef_value(h::Ptr{Cvoid}, d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32)
    network = f.network
    R = length(network.columns)
    vessel_id, source = lock(() -> (f.ids[vessel], f.sources[vessel]), f.lock)
    columns = Vector{VesselColumn}(undef, length(reduced))
    for c in eachindex(columns)
        path = edges[edge_ptr[c]:edge_ptr[c+1]-1]
        span = coef_ptr[c]:coef_ptr[c+1]-1
        column = Column(network, source, f.num_constraints, path, original[c], reduced[c],
                        _resource_tuple(network, view(flat, (c-1)*R+1:c*R)),
                        coef_row[span], coef_value[span])
        columns[c] = VesselColumn(FleetColumn(column, vessel_id, vessel),
                                  link === nothing ? nothing : variable_values(link, path))
    end
    return VesselPriceResult(columns, _status(status[]), exact[] != 0, best[], bound[],
                             SolveStatistics(f.algorithm, stats[]))
end
