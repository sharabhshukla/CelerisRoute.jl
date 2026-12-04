# Independent pure-Julia reference implementations used to check the solvers
# (a port of the Python package's tests/_reference.py). Nothing here calls the
# native core for anything but graph construction, so a bug in the solvers
# cannot hide behind itself.

using CelerisRoute
using StableRNGs
using Random

struct Instance
    num_vertices::Int
    source::Vector{Int}       # 1-based vertex ids, by edge
    target::Vector{Int}
    cost::Vector{Float64}
    resources::Dict{Symbol,Vector{Float64}}
    upper::Dict{Symbol,Float64}
end

CelerisRoute.num_edges(i::Instance) = length(i.source)

function build(instance::Instance)
    graph = Graph(num_vertices = instance.num_vertices)
    for name in sort!(collect(keys(instance.upper)))
        add_resource!(graph, Resource(name; upper = instance.upper[name]))
    end
    add_edges!(graph, instance.source, instance.target; cost = instance.cost,
               resources = NamedTuple(instance.resources))
    return compile(graph)
end

"""
Random DAG with parallel edges, a hidden vertex order and integer-valued data.
Integer values keep every path sum exact in floating point, so costs can be
compared with `==` and ties are real ties.
"""
function random_dag(rng, num_vertices::Int, num_edges::Int; cost_low = -4, cost_high = 9,
                    num_resources = 0, resource_high = 6, tightness = 0.5)
    order = randperm(rng, num_vertices)        # order[i]: vertex at topological position i
    low = rand(rng, 1:num_vertices-1, num_edges)
    high = [rand(rng, l+1:num_vertices) for l in low]
    source = order[low]
    target = order[high]
    cost = Float64.(rand(rng, cost_low:cost_high, num_edges))
    resources = Dict{Symbol,Vector{Float64}}()
    upper = Dict{Symbol,Float64}()
    for r in 0:num_resources-1
        name = Symbol("r$r")
        resources[name] = Float64.(rand(rng, 0:resource_high, num_edges))
        # Roughly `tightness` times what a typical medium-length path consumes.
        upper[name] = ceil(tightness * resource_high * max(2, num_vertices ÷ 3))
    end
    return Instance(num_vertices, source, target, cost, resources, upper)
end

"Every directed source–target path, as a vector of edge ids (DFS)."
function enumerate_paths(instance::Instance, source::Int, target::Int)
    out = Dict{Int,Vector{Int}}()
    for (edge, u) in enumerate(instance.source)
        push!(get!(out, u, Int[]), edge)
    end
    paths = Vector{Vector{Int}}()
    stack = Int[]
    function visit(u)
        u == target && push!(paths, copy(stack))   # a DAG may continue past the target
        for edge in get(out, u, Int[])
            push!(stack, edge)
            visit(instance.target[edge])
            pop!(stack)
        end
    end
    visit(source)
    return paths
end

function path_cost(instance::Instance, edges, cost = instance.cost)
    total = 0.0
    for edge in edges
        total += cost[edge]
    end
    return total
end

function path_resource(instance::Instance, edges, name::Symbol)
    total = 0.0
    for edge in edges
        total += instance.resources[name][edge]
    end
    return total
end

"Running totals stay within the upper bounds after every edge."
function is_feasible(instance::Instance, edges)
    for (name, limit) in instance.upper
        total = 0.0
        for edge in edges
            total += instance.resources[name][edge]
            total > limit && return false
        end
    end
    return true
end

function best_cost(instance::Instance, paths; feasible_only::Bool, cost = instance.cost)
    candidates = [p for p in paths if !feasible_only || is_feasible(instance, p)]
    isempty(candidates) && return Inf
    return minimum(path_cost(instance, p, cost) for p in candidates)
end

"Check that `edges` is a contiguous source–target walk."
function check_path(instance::Instance, edges, source::Int, target::Int)
    at = source
    for edge in edges
        instance.source[edge] == at || return false
        at = instance.target[edge]
    end
    return at == target
end
