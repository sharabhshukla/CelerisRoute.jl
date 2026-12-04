# Pricing callbacks for Coluna.jl branch-and-price, built on the
# solver-neutral layer (VariableLink, price(fleet, vessel, d̄)).
#
# What the callback relies on (verified against Coluna 0.8.2, see
# docs/src/notes/reading.md):
#   - BD.callback_reduced_cost reads the current cost of a variable of the
#     callback's own subproblem; Coluna sets the reduced costs of every
#     subproblem before pricing any of them, and prices them one at a time.
#   - BD.callback_lb / callback_ub are the current bounds of a subproblem
#     variable.
#   - Every callback must submit exactly one BD.PricingDualBound, no larger
#     than the cost of the best submitted column (relative gap 1e-4).
#   - Coluna adds the subproblem's setup variable (value 1, its current cost)
#     to every submitted column and to the dual bound, so the vessel's fixed
#     terms are left out here (exclude_fixed = true).
#   - A subproblem that submits no column and the bound +Inf is INFEASIBLE,
#     and Coluna 0.8 then ends the node even when the lower multiplicity is 0.
#     A vessel without any path therefore submits the finite bound 0, which is
#     a valid lower bound on the minimum over an empty set.
module CelerisRouteColunaExt

using CelerisRoute
using CelerisRoute: PricingFleet, VariableLink, VesselPriceResult, matrix
using Coluna
using BlockDecomposition
using JuMP
using MathOptInterface
using SparseArrays

const BD = BlockDecomposition
const MOI = MathOptInterface

include("coluna_internals.jl")

mutable struct Pricer
    const fleet::PricingFleet
    const link::VariableLink
    const variables::Any
    const vessel_of::Any
    mode::Symbol
    const max_paths::Int
    const time_limit::Float64
    const tolerance::Float64
    model::Union{Nothing,JuMP.Model}
    const vars::Dict{Int,Vector{JuMP.VariableRef}}
    const edges_of::Vector{Vector{Int}}     # per linked variable: edges that move it
    const lock::ReentrantLock
    # :batch mode: per vessel, the reduced costs and forbidden edges it was
    # last priced with, and the result.
    const batch::Dict{Int,Tuple{Vector{Float64},Vector{Int},VesselPriceResult}}
    # Counters, and the submitted columns when `record` is set.
    callbacks::Int
    bounds::Int
    columns::Int
    interrupted::Int
    batch_refreshes::Int
    # Seconds spent per stage, summed over callbacks.
    read_seconds::Float64      # reduced costs and bounds through BlockDecomposition
    price_seconds::Float64     # price(): Mᵀd̄, the native call and the result objects
    native_seconds::Float64    # inside the native solve (part of price_seconds)
    submit_seconds::Float64    # MOI.submit of columns and the dual bound
    const record::Bool
    const submitted::Vector{Tuple{Int,Vector{Pair{Tuple{Symbol,Tuple},Float64}}}}
end

"""
The callable given to `BlockDecomposition.specify!(sp; solver = pricer[v])`.
A `Function`, as BlockDecomposition requires; `vessel` is used only to find the
JuMP model before the first callback.
"""
struct PricerCallback <: Function
    pricer::Pricer
    vessel::Int
end

(cb::PricerCallback)(cbdata) = _callback(cb.pricer, cb.vessel, cbdata)

Base.getindex(p::Pricer, vessel::Integer) = PricerCallback(p, Int(vessel))

function CelerisRoute.ColunaPricer(fleet::PricingFleet, link::VariableLink; variables,
                                   vessel_of = identity, mode::Symbol = :per_vessel,
                                   max_paths::Integer = 1, time_limit::Real = Inf,
                                   tolerance::Real = 1e-9, record::Bool = false,
                                   model::Union{Nothing,JuMP.Model} = nothing)
    mode in (:per_vessel, :batch) ||
        throw(ArgumentError("mode must be :per_vessel or :batch, got $(repr(mode))"))
    link.network === fleet.network ||
        throw(ArgumentError("the link was built on a different network than the fleet's"))
    M = matrix(link)   # throws unless finalized
    edges_of = [Int[] for _ in 1:size(M, 1)]
    for e in 1:size(M, 2), k in nzrange(M, e)
        nonzeros(M)[k] == 0 || push!(edges_of[rowvals(M)[k]], e)
    end
    if mode === :batch && !internals_supported()
        @warn "CelerisRoute: mode = :batch needs Coluna internals that this Coluna version " *
              "($(coluna_version())) does not have as expected; using mode = :per_vessel."
        mode = :per_vessel
    end
    return Pricer(fleet, link, variables, vessel_of, mode, max_paths, time_limit, tolerance, model,
                  Dict{Int,Vector{JuMP.VariableRef}}(), edges_of, ReentrantLock(),
                  Dict{Int,Tuple{Vector{Float64},Vector{Int},VesselPriceResult}}(), 0, 0, 0, 0, 0,
                  0.0, 0.0, 0.0, 0.0, record,
                  Tuple{Int,Vector{Pair{Tuple{Symbol,Tuple},Float64}}}[])
end

function Base.getproperty(p::Pricer, name::Symbol)
    name === :statistics && return (callbacks = getfield(p, :callbacks), bounds = getfield(p, :bounds),
        columns = getfield(p, :columns), interrupted = getfield(p, :interrupted),
        batch_refreshes = getfield(p, :batch_refreshes), read_seconds = getfield(p, :read_seconds),
        price_seconds = getfield(p, :price_seconds), native_seconds = getfield(p, :native_seconds),
        submit_seconds = getfield(p, :submit_seconds))
    return getfield(p, name)
end

Base.show(io::IO, p::Pricer) = print(io, "ColunaPricer(mode=", repr(p.mode), ", vessels=",
    CelerisRoute.num_vessels(p.fleet), ", variables=", length(p.link), ", callbacks=", p.callbacks, ")")

# ------------------------------------------------------------------ variables

_element(container, ::Tuple{}) = container
_element(container, index::Tuple) = container[index...]

function _container(vars, name::Symbol)
    vars isa NamedTuple && return haskey(vars, name) ? vars[name] : nothing
    vars isa AbstractDict && return get(vars, name, get(vars, String(name), nothing))
    throw(ArgumentError("variables(v) must return a NamedTuple or a Dict of JuMP containers"))
end

# The JuMP variables of a vessel, in the order of the link's variables. Built
# once per vessel.
function vessel_vars(p::Pricer, v::Int)
    lock(p.lock) do
        get!(p.vars, v) do
            vars = p.variables(v)
            refs = Vector{JuMP.VariableRef}(undef, length(p.link))
            for (j, (name, index)) in enumerate(keys(p.link))
                container = _container(vars, name)
                container === nothing && throw(ArgumentError(
                    "variables($v) has no entry $(repr(name)), but the link has variable ($(repr(name)), $index)"))
                x = try
                    _element(container, index)
                catch error
                    throw(ArgumentError("variables($v).$name[$(join(repr.(index), ", "))] does not exist: " *
                                        sprint(showerror, error)))
                end
                x isa JuMP.VariableRef || throw(ArgumentError(
                    "variables($v).$name[$(join(repr.(index), ", "))] is a $(typeof(x)), not a JuMP variable"))
                refs[j] = x
            end
            refs
        end
    end
end

function _model(p::Pricer, vessel::Int)
    model = p.model
    model === nothing || return model
    refs = vessel_vars(p, vessel)
    isempty(refs) && throw(ArgumentError("the link has no variables; pass model = ... to ColunaPricer"))
    model = JuMP.owner_model(first(refs))
    p.model = model
    return model
end

# Edges forbidden by the current bounds of the vessel's variables: every edge
# that moves a variable fixed to 0. A positive lower bound cannot be enforced
# on a path and is reported.
function _forbidden(p::Pricer, refs, upper, lower)
    forbidden = Int[]
    for (j, x) in enumerate(refs)
        if lower(x) > 0
            throw(ArgumentError(
                "CelerisRoute.ColunaPricer: the subproblem variable $(JuMP.name(x)) has the lower bound " *
                "$(lower(x)) > 0 in this node. A lower bound on a path variable cannot be expressed by " *
                "removing edges; branch on master constraints instead, or model the requirement in the network"))
        end
        upper(x) == 0 && append!(forbidden, p.edges_of[j])
    end
    return unique!(sort!(forbidden))
end

function _price(p::Pricer, v::Int, d̄, forbidden)
    return CelerisRoute.price(p.fleet, v, d̄; link = p.link, forbidden_edges = forbidden,
                              max_paths = p.max_paths, negative_only = false,
                              tolerance = p.tolerance, time_limit = p.time_limit, exclude_fixed = true)
end

# --------------------------------------------------------------- the callback

# BD.callback_spid returns the axis value wrapped in a BD.AxisId; vessel_of
# receives the value itself (the `t` of `@axis(types, 1:T)`).
_axis_value(spid::BD.AxisId) = spid.indice
_axis_value(spid) = spid
_vessel(p::Pricer, spid) = Int(p.vessel_of(_axis_value(spid)))

function _callback(p::Pricer, vessel::Int, cbdata)
    model = _model(p, vessel)
    v = _vessel(p, BD.callback_spid(cbdata, model))
    refs = vessel_vars(p, v)
    start = time_ns()
    d̄ = Float64[BD.callback_reduced_cost(cbdata, x) for x in refs]
    forbidden = _forbidden(p, refs, x -> BD.callback_ub(cbdata, x), x -> BD.callback_lb(cbdata, x))
    read = time_ns()
    lock(() -> p.read_seconds += (read - start) / 1e9, p.lock)
    if p.mode === :batch
        result = _batch_result(p, model, cbdata, v, d̄, forbidden)
    else
        result = _price(p, v, d̄, forbidden)
        lock(p.lock) do
            p.price_seconds += (time_ns() - read) / 1e9
            p.native_seconds += result.statistics.solve_time
        end
    end
    start = time_ns()
    _submit(p, model, cbdata, v, refs, result)
    lock(() -> p.submit_seconds += (time_ns() - start) / 1e9, p.lock)
    return
end

function _submit(p::Pricer, model, cbdata, v::Int, refs, result::VesselPriceResult)
    best = Inf
    submitted = 0
    for column in result
        # Every column the search returned goes to Coluna, which keeps those
        # with a negative reduced cost in the master (convexity duals included).
        values = column.values
        rows, amounts = findnz(values)
        MOI.submit(model, BD.PricingSolution(cbdata), column.reduced_cost, refs[rows], amounts)
        best = min(best, column.reduced_cost)
        submitted += 1
        p.record && lock(p.lock) do
            push!(p.submitted, (v, sort!([keys(p.link)[r] => a for (r, a) in zip(rows, amounts)])))
        end
    end
    bound = result.lower_bound
    # No path at all: +Inf would make Coluna declare the node infeasible even
    # when the vessel may stay idle; 0 is valid for an empty minimum as well.
    isfinite(bound) || (bound = submitted == 0 ? 0.0 : best)
    bound = min(bound, best)
    MOI.submit(model, BD.PricingDualBound(cbdata), bound)
    lock(p.lock) do
        p.callbacks += 1
        p.bounds += 1
        p.columns += submitted
        result.status === :interrupted && (p.interrupted += 1)
    end
    return
end

# ------------------------------------------------------------------ batch mode

# A vessel's result depends only on its own reduced costs and forbidden
# edges. A callback whose subproblem still has the costs and bounds of the
# cached result is served from the cache. Any other callback (the first of an
# iteration, or a repeated pricing under stabilisation) reads every
# subproblem and prices them all in parallel tasks. No iteration counter is
# involved, so a misprice loop that prices twice within one iteration is safe.
function _batch_result(p::Pricer, model, cbdata, v::Int, d̄, forbidden)
    lock(p.lock) do
        cached = get(p.batch, v, nothing)
        if cached !== nothing && cached[1] == d̄ && cached[2] == forbidden
            return cached[3]
        end
        snapshot = try
            subproblem_snapshot(p, model, cbdata)
        catch error
            @warn "CelerisRoute: reading Coluna internals failed ($(sprint(showerror, error))); " *
                  "switching to mode = :per_vessel."
            p.mode = :per_vessel
            return _price(p, v, d̄, forbidden)
        end
        start = time_ns()
        tasks = [Threads.@spawn (w, costs, removed, _price(p, w, costs, removed))
                 for (w, (costs, removed)) in snapshot]
        empty!(p.batch)
        for task in tasks
            w, costs, removed, result = fetch(task)
            p.batch[w] = (costs, removed, result)
            p.native_seconds += result.statistics.solve_time
        end
        p.price_seconds += (time_ns() - start) / 1e9
        p.batch_refreshes += 1
        return p.batch[v][3]
    end
end

end # module
