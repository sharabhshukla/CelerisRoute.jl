# Graph construction (Graph) and the compiled, immutable Network.

const MAX_VERTICES = 2^32 - 2

"""
    Graph(states::StateSpace)
    Graph(; states = nothing, num_vertices = nothing)

A directed graph under construction. Vertices are the states of a
[`StateSpace`](@ref), or plain integers `1:num_vertices`. Edges are added with
[`add_edge!`](@ref) or [`add_edges!`](@ref) and get consecutive ids starting
at 1, in insertion order. Parallel edges and negative costs are allowed.

[`compile`](@ref) turns the graph into a [`Network`](@ref), the immutable
form the solvers run on. The graph stays editable; a network is a snapshot.

Wherever a vertex is expected, an `Integer` is always a vertex id and a
`Tuple` (or `NamedTuple`) is always a state. In a one-dimensional state space
with integer values, the state `7` is written `(7,)`.
"""
mutable struct Graph
    ptr::Ptr{Cvoid}
    const states::Union{StateSpace,Nothing}
    const declared::Vector{Resource}
    const num_vertices::Int
end

Graph(states::StateSpace) = Graph(; states)

function Graph(; states::Union{StateSpace,Nothing} = nothing,
               num_vertices::Union{Integer,Nothing} = nothing, directed::Bool = true)
    directed || throw(NotImplementedError(
        "undirected graphs are not supported: the solvers require a directed acyclic graph. Model " *
        "an undirected link as two opposite directed edges between time- or phase-expanded states."))
    states === nothing && num_vertices === nothing &&
        throw(ArgumentError("pass either a StateSpace or num_vertices"))
    if num_vertices !== nothing && states !== nothing && num_vertices != length(states)
        throw(ArgumentError("num_vertices=$num_vertices contradicts the state space, which has " *
                            "$(length(states)) states; omit num_vertices"))
    end
    n = states === nothing ? Int(num_vertices) : length(states)
    n < 1 && throw(ArgumentError("a graph needs at least one vertex"))
    n > MAX_VERTICES && throw(ArgumentError(
        "$n vertices exceed the supported maximum of $MAX_VERTICES (vertex ids are 32-bit)"))
    out = Ref{Ptr{Cvoid}}(C_NULL)
    @cr cr_builder_create(UInt64(n)::UInt64, out::Ref{Ptr{Cvoid}})::Int32
    graph = Graph(out[], states, Resource[], n)
    finalizer(g -> _close!(g, :cr_builder_free), graph)
    return graph
end

Base.close(g::Graph) = _close!(g, :cr_builder_free)

"""
    num_vertices(graph_or_network) -> Int
"""
num_vertices(g::Graph) = g.num_vertices

"""
    num_edges(graph_or_network) -> Int
"""
function num_edges(g::Graph)
    out = Ref{UInt32}(0)
    GC.@preserve g @cr cr_builder_num_edges(_handle(g)::Ptr{Cvoid}, out::Ref{UInt32})::Int32
    return Int(out[])
end

"""
    resources(graph_or_network) -> Tuple{Vararg{Resource}}

Resources declared so far, in declaration order.
"""
resources(g::Graph) = Tuple(g.declared)

Base.show(io::IO, g::Graph) = print(io, "Graph(num_vertices=", num_vertices(g), ", num_edges=",
    g.ptr == C_NULL ? "?" : num_edges(g), ", resources=", [r.name for r in g.declared], ")")

# ------------------------------------------------------------------ vertices

function _resolve_vertex(states, n::Int, vertex)
    if vertex isa Integer && !(vertex isa Bool)
        1 <= vertex <= n || throw(InvalidStateError("vertex id $vertex is outside [1, $n]"))
        return Int(vertex)
    end
    states === nothing && throw(ArgumentError(
        "this graph has no StateSpace, so vertices must be integer ids; got $(repr(vertex))"))
    return id(states, vertex)
end

"""
    node_id(graph_or_network, vertex) -> Int

The vertex id of a state (`Tuple` or `NamedTuple`); integer ids are
range-checked and returned as they are.
"""
node_id(g::Graph, vertex) = _resolve_vertex(g.states, g.num_vertices, vertex)

# ------------------------------------------------------------------ editing

"""
    add_resource!(graph, resource::Resource) -> Resource

Declare a resource. See [`Resource`](@ref) for the supported semantics.
"""
function add_resource!(g::Graph, r::Resource)
    any(d -> d.name == r.name, g.declared) &&
        throw(ArgumentError("resource $(r.name) is already declared"))
    GC.@preserve g @cr cr_builder_add_resource(_handle(g)::Ptr{Cvoid}, String(r.name)::Cstring,
        r.lower::Cdouble, r.upper::Cdouble, r.initial::Cdouble, Int32(0)::Int32)::Int32
    push!(g.declared, r)
    return r
end

_negative_increment(name, value) = ArgumentError(
    "resource $name is cumulative, so increments must be >= 0; got $value. Resources that can " *
    "decrease along a path are not supported")

_is_declared(g::Graph, name::Symbol) = any(d -> d.name == name, g.declared)

function _increments(g::Graph, resources)
    names = String[]
    values = Float64[]
    for (name, value) in pairs(resources)
        key = Symbol(name)
        isempty(String(key)) && throw(ArgumentError("resource names must be nonempty"))
        (value isa Real && !(value isa Bool)) ||
            throw(ArgumentError("resource $key: increment must be a real number, got $(repr(value))"))
        _is_declared(g, key) && value < 0 && throw(_negative_increment(key, value))
        push!(names, String(key))
        push!(values, Float64(value))
    end
    return names, values
end

"""
    add_edge!(graph, source, target; cost, resources = (;)) -> Int

Add one edge and return its id. `source` and `target` are vertex ids or
states. `resources` maps resource names to this edge's increment, as a
`NamedTuple` such as `(fuel = 1,)` or a `Dict`; resources not mentioned get
an increment of zero.
"""
function add_edge!(g::Graph, source, target; cost::Real, resources = NamedTuple())
    s = node_id(g, source)
    t = node_id(g, target)
    cost isa Bool && throw(ArgumentError("cost must be a real number, got $cost"))
    names, values = _increments(g, resources)
    src = Ref{Int64}(s - 1)
    dst = Ref{Int64}(t - 1)
    c = Ref{Cdouble}(cost)
    first = Ref{UInt32}(0)
    GC.@preserve g values begin
        columns = [pointer(values, i) for i in eachindex(values)]
        @cr cr_builder_add_edges(_handle(g)::Ptr{Cvoid}, Csize_t(1)::Csize_t, src::Ref{Int64},
            dst::Ref{Int64}, c::Ref{Cdouble}, Csize_t(length(names))::Csize_t, names::Ptr{Cstring},
            columns::Ptr{Ptr{Cdouble}}, first::Ref{UInt32})::Int32
    end
    return Int(first[]) + 1
end

function _value_column(values, count::Int, what)
    if values isa Real
        values isa Bool && throw(ArgumentError("$what must be numeric"))
        return fill(Float64(values), count)
    end
    column = values isa AbstractVector ? values : throw(ArgumentError(
        "$what must be a number or a vector with one entry per edge"))
    length(column) == count ||
        throw(ArgumentError("$what has $(length(column)) entries, expected $count (one per edge)"))
    return convert(Vector{Float64}, column)
end

function _vertex_column(g::Graph, ids, what)
    ids isa AbstractVector{<:Integer} || throw(ArgumentError(
        "$what must be a vector of integer vertex ids; translate states to ids with ids(states, ...)"))
    out = Vector{Int64}(undef, length(ids))
    n = g.num_vertices
    for (i, v) in enumerate(ids)
        1 <= v <= n || throw(InvalidStateError(
            "$what[$i] = $v is outside [1, $n]: not a vertex id of this graph"))
        out[i] = v - 1
    end
    return out
end

"""
    add_edges!(graph, sources, targets; cost, resources = (;)) -> UnitRange{Int}

Add many edges from vectors of vertex ids (use [`ids`](@ref) to translate
states in bulk) and return their ids. `cost` and every resource column are
vectors of the same length, or numbers applied to every edge. Either every
edge is added or, on an error, none.

    add_edges!(graph, ids(states; day = 1:29, port = "Dubai"),
               ids(states; day = 2:30, port = "Dubai"); cost = 1.0, resources = (fuel = 0,))
"""
function add_edges!(g::Graph, sources, targets; cost, resources = NamedTuple())
    s = _vertex_column(g, sources, "sources")
    t = _vertex_column(g, targets, "targets")
    length(s) == length(t) || throw(ArgumentError(
        "sources has $(length(s)) entries but targets has $(length(t)); they must describe the same edges"))
    count = length(s)
    c = _value_column(cost, count, "cost")
    names = String[]
    columns = Vector{Float64}[]
    for (name, values) in pairs(resources)
        key = Symbol(name)
        column = _value_column(values, count, "resource $key")
        if _is_declared(g, key) && !isempty(column) && minimum(column) < 0
            throw(_negative_increment(key, minimum(column)))
        end
        push!(names, String(key))
        push!(columns, column)
    end
    first = Ref{UInt32}(0)
    GC.@preserve g s t c columns begin
        pointers = [pointer(column) for column in columns]
        @cr long cr_builder_add_edges(_handle(g)::Ptr{Cvoid}, Csize_t(count)::Csize_t, s::Ptr{Int64},
            t::Ptr{Int64}, c::Ptr{Cdouble}, Csize_t(length(names))::Csize_t, names::Ptr{Cstring},
            pointers::Ptr{Ptr{Cdouble}}, first::Ref{UInt32})::Int32
    end
    start = Int(first[]) + 1
    return start:start+count-1
end

# ------------------------------------------------------------------ compile

"""
    compile(graph) -> Network

Validate the graph and freeze it into a [`Network`](@ref): edges sorted into
compressed adjacency, every declared resource checked, and acyclicity
determined (with a cached topological order). A cyclic graph still compiles,
so it can be inspected with [`find_cycle`](@ref), but cannot be solved.
"""
function compile(g::Graph)
    out = Ref{Ptr{Cvoid}}(C_NULL)
    GC.@preserve g @cr long cr_builder_compile(_handle(g)::Ptr{Cvoid}, out::Ref{Ptr{Cvoid}})::Int32
    return Network(out[], g.states, Tuple(g.declared))
end

# ------------------------------------------------------------------ Network

"""
    Network

A compiled, immutable graph: the object the solvers run on. Obtained from
[`compile`](@ref). Safe to share between tasks and threads.
"""
mutable struct Network
    ptr::Ptr{Cvoid}
    const states::Union{StateSpace,Nothing}
    const declared::Tuple{Vararg{Resource}}
    const columns::Vector{Symbol}   # every resource, in declaration order
    const native::Vector{Int}       # native column (1-based) of each entry of `columns`
    const tracked::Vector{Symbol}   # columns with a finite upper bound, declaration order
    const native_tracked::Vector{Symbol}   # the same in native order (per-vessel limits)
    const num_vertices::Int
    const num_edges::Int
    const acyclic::Bool
    # Lazily filled copies of the edge arrays (1-based ids).
    edge_source::Union{Nothing,Vector{Int}}
    edge_target::Union{Nothing,Vector{Int}}
    edge_cost::Union{Nothing,Vector{Float64}}
end

function Network(ptr::Ptr{Cvoid}, states, declared)
    n = Ref{UInt32}(0)
    e = Ref{UInt32}(0)
    a = Ref{Int32}(0)
    count = Ref{Csize_t}(0)
    @cr cr_network_num_vertices(ptr::Ptr{Cvoid}, n::Ref{UInt32})::Int32
    @cr cr_network_num_edges(ptr::Ptr{Cvoid}, e::Ref{UInt32})::Int32
    @cr cr_network_is_acyclic(ptr::Ptr{Cvoid}, a::Ref{Int32})::Int32
    @cr cr_network_num_resources(ptr::Ptr{Cvoid}, count::Ref{Csize_t})::Int32
    columns = Symbol[]
    tracked = Symbol[]
    for column in 0:Int(count[])-1
        name = Ref{Cstring}()
        is_tracked = Ref{Int32}(0)
        @cr cr_network_resource_info(ptr::Ptr{Cvoid}, Csize_t(column)::Csize_t, name::Ref{Cstring},
            C_NULL::Ptr{Cdouble}, C_NULL::Ptr{Cdouble}, C_NULL::Ptr{Cdouble}, C_NULL::Ptr{Int32},
            is_tracked::Ref{Int32})::Int32
        push!(columns, Symbol(unsafe_string(name[])))
        is_tracked[] != 0 && push!(tracked, columns[end])
    end
    # Every column is declared (compile rejects undeclared names); report
    # them in declaration order, whatever order the edges introduced them in.
    names = Symbol[r.name for r in declared]
    native = Int[findfirst(==(name), columns) for name in names]
    network = Network(ptr, states, declared, names, native,
                      Symbol[name for name in names if name in tracked], tracked, n[], e[],
                      a[] != 0, nothing, nothing, nothing)
    finalizer(x -> _close!(x, :cr_network_free), network)
    return network
end

Base.close(n::Network) = _close!(n, :cr_network_free)

num_vertices(n::Network) = n.num_vertices
num_edges(n::Network) = n.num_edges
resources(n::Network) = n.declared

"""
    is_acyclic(network) -> Bool

Whether the network is a DAG. Only acyclic networks can be solved.
"""
is_acyclic(n::Network) = n.acyclic

"""
    tracked_resources(network) -> Tuple{Vararg{Symbol}}

Names of the resources that constrain paths (finite upper bound).
"""
tracked_resources(n::Network) = Tuple(n.tracked)

function _network_ids(f, n::Network)
    data, len = GC.@preserve n _array_out(UInt32) do d, l
        f(_handle(n), d, l)
    end
    return GC.@preserve n _copy_ids(data, len)
end

"""
    edge_source(network) -> Vector{Int}
    edge_source(network, edge) -> Int

Source vertex id of every edge (indexed by edge id), or of one edge. The
vector is shared; do not modify it.
"""
function edge_source(n::Network)
    cached = n.edge_source
    cached === nothing || return cached
    ids = _network_ids(n) do p, d, l
        @cr cr_network_edge_source(p::Ptr{Cvoid}, d::Ref{Ptr{UInt32}}, l::Ref{Csize_t})::Int32
    end
    n.edge_source = ids
    return ids
end
edge_source(n::Network, edge::Integer) = edge_source(n)[edge]

"""
    edge_target(network) -> Vector{Int}
    edge_target(network, edge) -> Int

Target vertex id of every edge, or of one edge. The vector is shared; do not
modify it.
"""
function edge_target(n::Network)
    cached = n.edge_target
    cached === nothing || return cached
    ids = _network_ids(n) do p, d, l
        @cr cr_network_edge_target(p::Ptr{Cvoid}, d::Ref{Ptr{UInt32}}, l::Ref{Csize_t})::Int32
    end
    n.edge_target = ids
    return ids
end
edge_target(n::Network, edge::Integer) = edge_target(n)[edge]

"""
    edge_cost(network) -> Vector{Float64}
    edge_cost(network, edge) -> Float64

Cost of every edge (indexed by edge id), or of one edge. The vector is
shared; do not modify it.
"""
function edge_cost(n::Network)
    cached = n.edge_cost
    cached === nothing || return cached
    data, len = GC.@preserve n _array_out(Cdouble) do d, l
        @cr cr_network_edge_cost(_handle(n)::Ptr{Cvoid}, d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32
    end
    costs = GC.@preserve n _copy_array(Float64, data, len)
    n.edge_cost = costs
    return costs
end
edge_cost(n::Network, edge::Integer) = edge_cost(n)[edge]

"""
    topological_order(network) -> Vector{Int}

Vertex ids in a topological order. Deterministic: among the vertices that
are ready, the one that became ready first (ties by smaller id) comes first.
"""
function topological_order(n::Network)
    _require_acyclic(n)
    return _network_ids(n) do p, d, l
        @cr cr_network_topological_order(p::Ptr{Cvoid}, d::Ref{Ptr{UInt32}}, l::Ref{Csize_t})::Int32
    end
end

"""
    edge_resource(network, name) -> Vector{Float64}

Increment of resource `name` on every edge (a copy).
"""
function edge_resource(n::Network, name::Union{Symbol,AbstractString})
    position = findfirst(==(Symbol(name)), n.columns)
    position === nothing && throw(KeyError(Symbol(name)))
    column = n.native[position]
    data, len = GC.@preserve n _array_out(Cdouble) do d, l
        @cr cr_network_edge_resource(_handle(n)::Ptr{Cvoid}, Csize_t(column - 1)::Csize_t,
                                     d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32
    end
    return GC.@preserve n _copy_array(Float64, data, len)
end

"""
    find_cycle(network) -> Union{Vector{Int},Nothing}

One directed cycle as vertex ids `[v1, ..., vk]` (`vk → v1` closes it), or
`nothing` when the network is acyclic.
"""
function find_cycle(n::Network)
    n.acyclic && return nothing
    return _network_ids(n) do p, d, l
        @cr cr_network_cycle(p::Ptr{Cvoid}, d::Ref{Ptr{UInt32}}, l::Ref{Csize_t})::Int32
    end
end

node_id(n::Network, vertex) = _resolve_vertex(n.states, n.num_vertices, vertex)

"""
    decode(network, vertex_id)

The state of a vertex id, or the id itself when the network has no state
space.
"""
function decode(n::Network, vertex::Integer)
    v = _resolve_vertex(nothing, n.num_vertices, vertex)
    return n.states === nothing ? v : decode(n.states, v)
end

Base.show(io::IO, n::Network) = print(io, "Network(num_vertices=", n.num_vertices, ", num_edges=",
    n.num_edges, ", acyclic=", n.acyclic, ", resources=[", join(repr.(n.columns), ", "), "])")

"""
    with_costs(network, costs) -> Network

A network with the same topology and resources but new edge costs. The
topology is shared, not copied. For repeated dual updates use a
[`PricingEngine`](@ref), which updates costs natively.
"""
function with_costs(n::Network, costs)
    values = _value_column(costs, n.num_edges, "costs")
    out = Ref{Ptr{Cvoid}}(C_NULL)
    GC.@preserve n values @cr cr_network_with_costs(_handle(n)::Ptr{Cvoid}, values::Ptr{Cdouble},
        Csize_t(length(values))::Csize_t, out::Ref{Ptr{Cvoid}})::Int32
    return Network(out[], n.states, n.declared)
end

# ------------------------------------------------------------------ solving

function _require_acyclic(n::Network)
    n.acyclic && return nothing
    cycle = something(find_cycle(n), Int[])
    shown = cycle[1:min(end, 8)]
    rendered = join((n.states === nothing ? string(v) : repr(decode(n.states, v)) for v in shown), " → ")
    length(cycle) > length(shown) && (rendered *= " → …")
    throw(CyclicGraphError(
        "the graph contains a directed cycle, but the solvers require an acyclic graph. A cycle " *
        "of length $(length(cycle)): $rendered → (back to start). Break cycles by expanding " *
        "states with a monotone component such as time or phase.", cycle))
end

const ALGORITHM_CODES = Dict(:dag => Int32(0), :rcsp => Int32(1), :auto => Int32(2))

function _algorithm_code(algorithm)
    key = Symbol(algorithm)
    haskey(ALGORITHM_CODES, key) ||
        throw(ArgumentError("unknown algorithm $(repr(algorithm)); choose :auto, :dag or :rcsp"))
    return ALGORITHM_CODES[key]
end

# Resolves :auto and checks `unconstrained`; shared by solve, engines and
# fleets. Returns :dag or :rcsp.
function _resolve_algorithm(n::Network, algorithm, unconstrained::Bool)
    _algorithm_code(algorithm)
    name = Symbol(algorithm)
    constrained = !isempty(n.tracked)
    name === :auto && return constrained && !unconstrained ? :rcsp : :dag
    if name === :rcsp
        unconstrained && throw(ArgumentError(
            "unconstrained = true contradicts algorithm = :rcsp; use algorithm = :dag to ignore " *
            "the resource bounds"))
        return :rcsp
    end
    constrained && !unconstrained && throw(ArgumentError(
        "algorithm = :dag ignores resource bounds, but this graph constrains $(n.tracked). Use " *
        "algorithm = :rcsp (or :auto) to respect them, or pass unconstrained = true to ignore " *
        "them deliberately"))
    return :dag
end

function _check_dominance_tolerance(tolerance::Real)
    (tolerance >= 0 && isfinite(tolerance)) ||
        throw(ArgumentError("dominance_tolerance must be a finite number >= 0"))
    return Float64(tolerance)
end

function _check_max_paths(max_paths::Integer, name = "max_paths")
    max_paths >= 1 || throw(ArgumentError("$name must be at least 1, got $max_paths"))
    return UInt32(max_paths)
end

function _check_tolerance(tolerance::Real)
    (tolerance >= 0 && isfinite(tolerance)) ||
        throw(ArgumentError("tolerance must be a finite number >= 0"))
    return Float64(tolerance)
end

# Final resource values in native column order -> NamedTuple in declaration order.
_resource_tuple(n::Network, values::AbstractVector{Float64}) =
    isempty(values) ? NamedTuple() : NamedTuple{Tuple(n.columns)}(Tuple(values[i] for i in n.native))

"""
    solve(network, source, target; algorithm = :auto, unconstrained = false,
          dominance_tolerance = 0.0, max_paths = 1) -> Solution

Minimum-cost path from `source` to `target` (vertex ids or states).

- `algorithm`: `:dag` is the unconstrained shortest path
  (`boost::dag_shortest_paths`); `:rcsp` the resource-constrained one
  (`boost::r_c_shortest_paths`), exact but its work grows with the number of
  nondominated labels; `:auto` (default) is `:rcsp` if some resource has a
  finite upper bound, else `:dag`.
- `unconstrained`: explicitly ignore resource bounds. Required to run `:dag`
  on a graph with constraining resources; the reported `resources` may then
  exceed their bounds.
- `dominance_tolerance`: slack for RCSP dominance tests. The default 0 is
  exact; a positive value turns the algorithm into a heuristic.
- `max_paths`: with `max_paths > 1` (`:dag` only) the result is a vector of
  the `max_paths` cheapest distinct paths, cheapest first.

The status is `:optimal`, `:unreachable` (no path at all) or `:infeasible`
(paths exist but all violate a resource bound). Throws
[`CyclicGraphError`](@ref) if the graph has a directed cycle.
"""
function solve(n::Network, source, target; algorithm = :auto, unconstrained::Bool = false,
               dominance_tolerance::Real = 0.0, max_paths::Integer = 1)
    name = _resolve_algorithm(n, algorithm, unconstrained)
    _require_acyclic(n)
    s = node_id(n, source)
    t = node_id(n, target)
    tolerance = _check_dominance_tolerance(dominance_tolerance)
    k = _check_max_paths(max_paths)
    k > 1 && name === :rcsp && throw(_multiple_paths_unsupported())
    out = Ref{Ptr{Cvoid}}(C_NULL)
    GC.@preserve n @cr long cr_network_solve(_handle(n)::Ptr{Cvoid}, UInt32(s - 1)::UInt32,
        UInt32(t - 1)::UInt32, ALGORITHM_CODES[name]::Int32, Int32(unconstrained)::Int32,
        tolerance::Cdouble, k::UInt32, out::Ref{Ptr{Cvoid}})::Int32
    solutions = _with_result(:cr_solution_free, out) do handle
        count = Ref{Csize_t}(0)
        @cr cr_solution_count(handle::Ptr{Cvoid}, count::Ref{Csize_t})::Int32
        [_solution(n, s, name, handle, i) for i in 0:Int(count[])-1]
    end
    return k == 1 ? only(solutions) : filter(sol -> sol.found, solutions)
end

function _solution(n::Network, source::Int, algorithm::Symbol, handle::Ptr{Cvoid}, i::Int)
    index = Csize_t(i)
    status = Ref{Int32}(0)
    cost = Ref{Cdouble}(0)
    stats = Ref(CSolveStats())
    @cr cr_solution_status(handle::Ptr{Cvoid}, index::Csize_t, status::Ref{Int32})::Int32
    @cr cr_solution_cost(handle::Ptr{Cvoid}, index::Csize_t, cost::Ref{Cdouble})::Int32
    @cr cr_solution_stats(handle::Ptr{Cvoid}, index::Csize_t, stats::Ref{CSolveStats})::Int32
    edges, count = _array_out(UInt32) do d, l
        @cr cr_solution_edges(handle::Ptr{Cvoid}, index::Csize_t, d::Ref{Ptr{UInt32}}, l::Ref{Csize_t})::Int32
    end
    values, len = _array_out(Cdouble) do d, l
        @cr cr_solution_resources(handle::Ptr{Cvoid}, index::Csize_t, d::Ref{Ptr{Cdouble}}, l::Ref{Csize_t})::Int32
    end
    return Solution(n, source, _status(status[]), cost[], _copy_ids(edges, count),
                    _resource_tuple(n, _copy_array(Float64, values, len)),
                    SolveStatistics(algorithm, stats[]), nothing, nothing)
end

_multiple_paths_unsupported() = NotImplementedError(
    "max_paths > 1 is not implemented for algorithm :rcsp: the Boost RCSP backend returns the " *
    "Pareto front of nondominated paths, which does not contain the 2nd, 3rd, ... cheapest " *
    "feasible paths in general, so an exact K-best answer cannot be derived from it. Use " *
    "max_paths = 1 (exact), or algorithm :dag (exact K best paths) if the pricing problem has " *
    "no binding resources.")

# ------------------------------------------------------------------ functional entry points

_as_network(n::Network) = n
_as_network(g::Graph) = compile(g)

"""
    shortest_path(network_or_graph, source, target; unconstrained = false) -> Solution

Unconstrained minimum-cost path on a DAG (`boost::dag_shortest_paths`), the
same as `solve(network, source, target; algorithm = :dag)`. A `Graph` is
compiled first; compile once yourself for repeated solves.
"""
shortest_path(n::Union{Network,Graph}, source, target; unconstrained::Bool = false) =
    solve(_as_network(n), source, target; algorithm = :dag, unconstrained)

"""
    resource_shortest_path(network_or_graph, source, target; dominance_tolerance = 0.0) -> Solution

Minimum-cost path that respects every resource bound
(`boost::r_c_shortest_paths`), the same as
`solve(network, source, target; algorithm = :rcsp)`. Exact for the default
`dominance_tolerance = 0`.
"""
resource_shortest_path(n::Union{Network,Graph}, source, target; dominance_tolerance::Real = 0.0) =
    solve(_as_network(n), source, target; algorithm = :rcsp, dominance_tolerance)
