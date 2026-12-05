# Column-generation pricing engines.
#
# Sign convention. The master is a *minimisation* LP whose rows k = 1..K have
# duals π. A path column has cost c_P and coefficients a_P = ∑_{e ∈ P} A[:, e],
# so its reduced cost is a path length under the edge costs
#
#     reduced_cost[e] = cost[e] - ∑_k π[k] A[k, e]
#
# Pass duals exactly as an LP solver reports them for a minimisation problem
# (JuMP's `dual` for a minimisation model): nonnegative for ≥ rows,
# nonpositive for ≤ rows, free for = rows. For a maximisation master, minimise
# the negated objective instead.

# A private, canonical CSC copy of a (num_constraints × num_edges) matrix:
# sorted row indices, no duplicates, finite values.
function _as_dual_matrix(A, num_edges::Int)
    A isa AbstractMatrix || throw(ArgumentError(
        "dual_matrix must be a matrix of shape (num_constraints, num_edges), got $(typeof(A))"))
    size(A, 2) == num_edges || throw(ArgumentError(
        "dual_matrix has shape $(size(A)), expected (num_constraints, $num_edges): one column per " *
        "edge of the network"))
    M = A isa SparseMatrixCSC ? SparseMatrixCSC{Float64,Int}(copy(A)) : sparse(Matrix{Float64}(A))
    if !_is_canonical(M)
        rows, cols, values = findnz(M)
        M = sparse(rows, cols, values, size(M)...)
    end
    all(isfinite, nonzeros(M)) ||
        throw(ArgumentError("dual_matrix contains NaN or infinite coefficients"))
    return M
end

function _is_canonical(M::SparseMatrixCSC)
    rows = rowvals(M)
    for j in 1:size(M, 2)
        range = nzrange(M, j)
        for k in first(range)+1:last(range)
            rows[k-1] < rows[k] || return false
        end
    end
    return true
end

# The CSC arrays of a canonical matrix, 0-based for the C ABI.
_zero_based(M::SparseMatrixCSC) = (Int64.(M.colptr) .- 1, Int64.(M.rowval) .- 1, Vector{Float64}(M.nzval))

_fixed_length(::Nothing) = 0
_fixed_length(fixed::AbstractDict) = isempty(fixed) ? 0 : maximum(Int, keys(fixed))
_fixed_length(fixed::AbstractVector) = length(fixed)

# (0-based rows, values) of route-level coefficients.
function _fixed_arrays(fixed, num_constraints::Int)
    fixed === nothing && return Int64[], Float64[]
    if fixed isa AbstractDict
        rows = sort!(collect(Int, keys(fixed)))
        values = Float64[fixed[r] for r in rows]
    elseif fixed isa AbstractSparseVector
        length(fixed) == num_constraints || throw(ArgumentError(
            "fixed_coefficients has length $(length(fixed)), expected $num_constraints (one entry " *
            "per master constraint)"))
        rows, values = findnz(fixed)
        values = Vector{Float64}(values)
    elseif fixed isa AbstractVector
        length(fixed) == num_constraints || throw(ArgumentError(
            "fixed_coefficients has length $(length(fixed)), expected $num_constraints (one entry " *
            "per master constraint)"))
        rows = findall(!iszero, fixed)
        values = Float64[fixed[r] for r in rows]
    else
        throw(ArgumentError("fixed_coefficients must be a Dict(row => value), a vector or nothing"))
    end
    if !isempty(rows) && (minimum(rows) < 1 || maximum(rows) > num_constraints)
        throw(ArgumentError("fixed_coefficients refers to a constraint outside [1, $num_constraints]"))
    end
    all(isfinite, values) || throw(ArgumentError("fixed_coefficients must be finite"))
    return Int64.(rows) .- 1, values
end

"""
    PricingEngine(network, source, target; algorithm = :auto, dual_matrix = nothing,
                  fixed_cost = 0.0, fixed_coefficients = nothing, unconstrained = false,
                  dominance_tolerance = 0.0, name = nothing)

Repeatedly prices paths between a fixed `source` and `target`.

Construction prunes the network to the part that lies on some
source–target path, lays it out in topological order and stores the matching
columns of `dual_matrix` next to it. Each [`solve`](@ref) then rewrites one
array of reduced edge costs and runs the solver.

- `dual_matrix`: `A` of shape `(num_constraints, num_edges(network))`;
  `A[k, e]` is the coefficient of edge `e` in master row `k` (1-based). Dense
  or sparse; converted once. `nothing` means no edge enters any row.
- `fixed_cost`: a route-level cost added to every column's `original_cost`.
- `fixed_coefficients`: route-level master coefficients added to every
  column, such as a 1 in the vehicle's convexity row: a vector of length
  `num_constraints`, a `SparseVector`, or a `Dict(row => value)`. Its dual
  contribution is part of every reduced cost.
- `unconstrained`, `dominance_tolerance`, `algorithm`: as for
  [`solve(::Network, ...)`](@ref solve). Keep `dominance_tolerance = 0` for
  exact pricing.
- `name`: optional label used in error messages of batch solves.

Concurrent calls to `solve` on the same engine are serialised. To price
several subproblems in parallel use [`BatchPricingEngine`](@ref).
"""
mutable struct PricingEngine
    ptr::Ptr{Cvoid}
    const network::Network
    const source::Int
    const target::Int
    const algorithm::Symbol
    const num_constraints::Int
    const dual_matrix::SparseMatrixCSC{Float64,Int}
    const fixed_cost::Float64
    const name::Union{Nothing,String}
    const reachable::Bool
    const active_vertices::Int
    const active_edges::Int
end

function PricingEngine(network::Network, source, target; algorithm = :auto, dual_matrix = nothing,
                       fixed_cost::Real = 0.0, fixed_coefficients = nothing,
                       unconstrained::Bool = false, dominance_tolerance::Real = 0.0,
                       name::Union{Nothing,AbstractString} = nothing)
    resolved = _resolve_algorithm(network, algorithm, unconstrained)
    _require_acyclic(network)
    s = node_id(network, source)
    t = node_id(network, target)
    isfinite(fixed_cost) || throw(ArgumentError("fixed_cost must be finite"))
    tolerance = _check_dominance_tolerance(dominance_tolerance)
    E = num_edges(network)
    A = dual_matrix === nothing ? spzeros(Float64, _fixed_length(fixed_coefficients), E) :
        _as_dual_matrix(dual_matrix, E)
    K = size(A, 1)
    fixed_rows, fixed_values = _fixed_arrays(fixed_coefficients, K)
    colptr, rowval, nzval = _zero_based(A)
    out = Ref{Ptr{Cvoid}}(C_NULL)
    GC.@preserve network colptr rowval nzval fixed_rows fixed_values begin
        @cr long cr_engine_create(_handle(network)::Ptr{Cvoid}, UInt32(s - 1)::UInt32,
            UInt32(t - 1)::UInt32, ALGORITHM_CODES[resolved]::Int32, Int32(unconstrained)::Int32,
            Csize_t(K)::Csize_t, Csize_t(E)::Csize_t, colptr::Ptr{Int64}, rowval::Ptr{Int64},
            nzval::Ptr{Cdouble}, Csize_t(length(nzval))::Csize_t, Float64(fixed_cost)::Cdouble,
            fixed_rows::Ptr{Int64}, fixed_values::Ptr{Cdouble}, Csize_t(length(fixed_rows))::Csize_t,
            tolerance::Cdouble, out::Ref{Ptr{Cvoid}})::Int32
    end
    reachable = Ref{Int32}(0)
    vertices = Ref{UInt32}(0)
    edges = Ref{UInt32}(0)
    @cr cr_engine_info(out[]::Ptr{Cvoid}, C_NULL::Ptr{Int32}, C_NULL::Ptr{Csize_t},
        reachable::Ref{Int32}, vertices::Ref{UInt32}, edges::Ref{UInt32})::Int32
    engine = PricingEngine(out[], network, s, t, resolved, K, A, Float64(fixed_cost),
                           name === nothing ? nothing : String(name), reachable[] != 0,
                           vertices[], edges[])
    finalizer(e -> _close!(e, :cr_engine_free), engine)
    return engine
end

PricingEngine(graph::Graph, args...; kwargs...) = throw(ArgumentError(
    "PricingEngine needs a compiled network: pass compile(graph)"))

Base.close(e::PricingEngine) = _close!(e, :cr_engine_free)

"""
    is_target_reachable(engine) -> Bool

Whether any path (ignoring resources) leads from source to target.
"""
is_target_reachable(e::PricingEngine) = e.reachable

"""
    num_active_vertices(engine) -> Int

Vertices on some source–target path: the size of the pruned subgraph.
"""
num_active_vertices(e::PricingEngine) = e.active_vertices

"""
    num_active_edges(engine) -> Int

Edges on some source–target path.
"""
num_active_edges(e::PricingEngine) = e.active_edges

"""
    num_constraints(engine_or_fleet) -> Int

Number of master constraints, the expected length of the dual vector.
"""
num_constraints(e::PricingEngine) = e.num_constraints

"""
    dual_matrix(engine_or_fleet) -> SparseMatrixCSC{Float64,Int}

The coefficient matrix `A` (rows are master constraints, columns are edges).
Treat it as read-only.
"""
dual_matrix(e::PricingEngine) = e.dual_matrix

function Base.show(io::IO, e::PricingEngine)
    print(io, "PricingEngine(")
    e.name === nothing || print(io, "name=", repr(e.name), ", ")
    print(io, "source=", e.source, ", target=", e.target, ", algorithm=", repr(e.algorithm),
          ", num_constraints=", e.num_constraints, ", active_edges=", e.active_edges, "/",
          num_edges(e.network), ")")
end

function _check_duals(duals, num_constraints::Int)
    duals isa AbstractVector{<:Real} ||
        throw(ArgumentError("duals must be a vector of real numbers, got $(typeof(duals))"))
    length(duals) == num_constraints || throw(ArgumentError(
        "duals has length $(length(duals)), expected $num_constraints: one dual value per master " *
        "constraint (row of dual_matrix)"))
    return duals isa Vector{Float64} ? duals : Vector{Float64}(duals)
end

"""
    reduced_costs(engine, duals) -> Vector{Float64}

Reduced cost of every edge of the network, `edge_cost(network) - A' * duals`.
For inspection and testing; `solve` computes the same on its pruned
subgraph.
"""
function reduced_costs(e::PricingEngine, duals)
    π = _check_duals(duals, e.num_constraints)
    return edge_cost(e.network) .- e.dual_matrix' * π
end

"""
    solve(engine, duals; max_paths = 1, negative_only = true, tolerance = 1e-9) -> PricingResult

Price paths for the given dual values (one per master constraint).

- `max_paths`: maximum number of columns. With `:dag` the result holds the
  `max_paths` cheapest *distinct* paths by reduced cost, exactly; with
  `:rcsp` only 1 is supported.
- `negative_only`: return only columns with `reduced_cost < -tolerance`; with
  `false` the best paths are returned whatever their sign.
- `tolerance`: threshold for `negative_only`; use your LP solver's
  optimality tolerance.

The [`PricingResult`](@ref) holds columns in nondecreasing order of reduced
cost. When it is empty and `best_reduced_cost >= -tolerance`, the duals admit
no improving column: the termination certificate of column generation (exact
for `dominance_tolerance == 0`).
"""
function solve(e::PricingEngine, duals; max_paths::Integer = 1, negative_only::Bool = true,
               tolerance::Real = 1e-9)
    π = _check_duals(duals, e.num_constraints)
    k = _check_max_paths(max_paths)
    k > 1 && e.algorithm === :rcsp && throw(_multiple_paths_unsupported())
    tol = _check_tolerance(tolerance)
    start = time_ns()
    out = Ref{Ptr{Cvoid}}(C_NULL)
    GC.@preserve e π @cr long cr_engine_solve(_handle(e)::Ptr{Cvoid}, π::Ptr{Cdouble},
        Csize_t(length(π))::Csize_t, k::UInt32, Int32(negative_only)::Int32, tol::Cdouble,
        out::Ref{Ptr{Cvoid}})::Int32
    return _with_result(handle -> _pricing_result(e, handle, start), :cr_pricing_result_free, out)
end

function _pricing_result(e::PricingEngine, handle::Ptr{Cvoid}, start::UInt64,
                         total::Union{Nothing,Float64} = nothing)
    network = e.network
    status = Ref{Int32}(0)
    best = Ref{Cdouble}(0)
    count = Ref{Csize_t}(0)
    @cr cr_pricing_result_status(handle::Ptr{Cvoid}, status::Ref{Int32})::Int32
    @cr cr_pricing_result_best_reduced_cost(handle::Ptr{Cvoid}, best::Ref{Cdouble})::Int32
    @cr cr_pricing_result_num_columns(handle::Ptr{Cvoid}, count::Ref{Csize_t})::Int32
    columns = Vector{Column}(undef, count[])
    edges = Ref{Ptr{UInt32}}(C_NULL)
    num_edges_ = Ref{Csize_t}(0)
    original = Ref{Cdouble}(0)
    reduced = Ref{Cdouble}(0)
    values = Ref{Ptr{Cdouble}}(C_NULL)
    num_values = Ref{Csize_t}(0)
    rows = Ref{Ptr{Int64}}(C_NULL)
    coefficients = Ref{Ptr{Cdouble}}(C_NULL)
    num_coefficients = Ref{Csize_t}(0)
    for i in eachindex(columns)
        @cr cr_pricing_result_column(handle::Ptr{Cvoid}, Csize_t(i - 1)::Csize_t,
            edges::Ref{Ptr{UInt32}}, num_edges_::Ref{Csize_t}, original::Ref{Cdouble},
            reduced::Ref{Cdouble}, values::Ref{Ptr{Cdouble}}, num_values::Ref{Csize_t},
            rows::Ref{Ptr{Int64}}, coefficients::Ref{Ptr{Cdouble}},
            num_coefficients::Ref{Csize_t})::Int32
        columns[i] = Column(network, e.source, e.num_constraints, _copy_ids(edges[], num_edges_[]),
                            original[], reduced[],
                            _resource_tuple(network, _copy_array(Float64, values[], num_values[])),
                            _copy_ids(rows[], num_coefficients[]),
                            _copy_array(Float64, coefficients[], num_coefficients[]))
    end
    update = Ref{Cdouble}(0)
    solve_time = Ref{Cdouble}(0)
    reconstruct = Ref{Cdouble}(0)
    labels = Ref(CSolveStats())
    @cr cr_pricing_result_stats(handle::Ptr{Cvoid}, update::Ref{Cdouble}, solve_time::Ref{Cdouble},
        reconstruct::Ref{Cdouble}, labels::Ref{CSolveStats})::Int32
    statistics = PricingStatistics(e.algorithm, update[], solve_time[], reconstruct[],
                                   something(total, (time_ns() - start) / 1e9), labels[])
    return PricingResult(columns, _status(status[]), best[], statistics)
end

# ---------------------------------------------------------------- batch

"""
    BatchPricingEngine(engines; threads = nothing)

Solves many [`PricingEngine`](@ref)s in one call on native threads.

    batch = BatchPricingEngine([engine_a, engine_b, engine_c])
    results = solve_batch(batch, duals)     # results[i] belongs to engines[i]

Each engine owns its workspace, so engines share no mutable state and
`results[i]` always belongs to `engines[i]` whatever the thread schedule: the
output is identical to solving the engines one by one. `threads` is the
default thread count of `solve_batch` (`nothing`: one per engine, at most one
per CPU).
"""
struct BatchPricingEngine
    engines::Vector{PricingEngine}
    threads::Union{Nothing,Int}

    function BatchPricingEngine(engines::AbstractVector; threads::Union{Nothing,Integer} = nothing)
        list = PricingEngine[]
        for (position, engine) in enumerate(engines)
            engine isa PricingEngine || throw(ArgumentError(
                "engines[$position] is a $(typeof(engine)), expected a PricingEngine"))
            push!(list, engine)
        end
        length(unique(objectid, list)) == length(list) || throw(ArgumentError(
            "the same PricingEngine appears more than once in engines; build one engine per subproblem"))
        new(list, _check_threads(threads))
    end
end

function _check_threads(threads)
    threads === nothing && return nothing
    threads >= 1 || throw(ArgumentError("threads must be at least 1, got $threads"))
    return Int(threads)
end

Base.length(b::BatchPricingEngine) = length(b.engines)

# One validated dual vector per engine, or a single shared one.
function _split_duals(b::BatchPricingEngine, duals)
    engines = b.engines
    if duals isa AbstractVector{<:Real}
        for (position, engine) in enumerate(engines)
            engine.num_constraints == length(duals) || throw(ArgumentError(
                "engines[$position]: the shared duals vector has length $(length(duals)), but " *
                "this engine has $(engine.num_constraints) constraints; pass one dual vector per engine instead"))
        end
        return [Vector{Float64}(duals)]
    end
    rows = duals isa AbstractMatrix ? collect(eachrow(duals)) :
           duals isa AbstractVector ? duals :
           throw(ArgumentError("duals must be one vector shared by all engines, or one vector per " *
                               "engine (a matrix with one row per engine or a vector of vectors)"))
    length(rows) == length(engines) || throw(ArgumentError(
        "got $(length(rows)) dual vectors for $(length(engines)) engines; pass one per engine, or a " *
        "single vector to share"))
    return [try
                Vector{Float64}(_check_duals(row, engine.num_constraints))
            catch error
                error isa ArgumentError || rethrow()
                throw(ArgumentError("engines[$position]: $(error.msg)"))
            end for (position, (engine, row)) in enumerate(zip(engines, rows))]
end

"""
    solve_batch(batch, duals; max_paths_per_engine = 1, threads = nothing,
                negative_only = true, tolerance = 1e-9) -> Vector{PricingResult}

Solve every engine once. `duals` is one vector shared by all engines (which
must then agree on the number of constraints), or one vector per engine: a
matrix with one row per engine or a vector of vectors. `max_paths_per_engine`,
`negative_only` and `tolerance` are as for `solve(engine, ...)`. At most
`threads` native threads run (default: the batch's, else one per engine up
to the number of CPUs), each engine on one thread.

Throws [`BatchPricingError`](@ref) if any engine fails; the others still run
to completion.
"""
function solve_batch(b::BatchPricingEngine, duals; max_paths_per_engine::Integer = 1,
                     threads::Union{Nothing,Integer} = nothing, negative_only::Bool = true,
                     tolerance::Real = 1e-9)
    k = _check_max_paths(max_paths_per_engine, "max_paths_per_engine")
    tol = _check_tolerance(tolerance)
    count = _check_threads(threads)
    count === nothing && (count = b.threads)
    engines = b.engines
    isempty(engines) && return PricingResult[]
    k > 1 && any(e -> e.algorithm === :rcsp, engines) && throw(_multiple_paths_unsupported())
    vectors = _split_duals(b, duals)
    count === nothing && (count = min(length(engines), Sys.CPU_THREADS))
    start = time_ns()
    results = fill(Ptr{Cvoid}(C_NULL), length(engines))
    try
        GC.@preserve engines vectors begin
            handles = [_handle(e) for e in engines]
            pointers = [pointer(v) for v in vectors]
            lengths = Csize_t[length(v) for v in vectors]
            @cr long cr_solve_batch(handles::Ptr{Ptr{Cvoid}}, Csize_t(length(engines))::Csize_t,
                pointers::Ptr{Ptr{Cdouble}}, lengths::Ptr{Csize_t}, Csize_t(length(vectors))::Csize_t,
                k::UInt32, Int32(negative_only)::Int32, tol::Cdouble, UInt32(count)::UInt32,
                results::Ptr{Ptr{Cvoid}})::Int32
        end
        failed = Dict{Int,String}()
        message = Ref{Cstring}()
        for (i, handle) in enumerate(results)
            @cr cr_pricing_result_error(handle::Ptr{Cvoid}, message::Ref{Cstring})::Int32
            text = unsafe_string(message[])
            isempty(text) || (failed[i] = text)
        end
        if !isempty(failed)
            details = join(("engines[$i]" * (engines[i].name === nothing ? "" : " ($(repr(engines[i].name)))") *
                            ": $text" for (i, text) in sort!(collect(failed))), "; ")
            throw(BatchPricingError("$(length(failed)) of $(length(engines)) pricing engines failed: $details",
                                    failed))
        end
        elapsed = (time_ns() - start) / 1e9
        return [_pricing_result(engine, handle, start, elapsed) for (engine, handle) in zip(engines, results)]
    finally
        foreach(handle -> _free(:cr_pricing_result_free, handle), results)
    end
end
