# Every access to Coluna internals, used by mode = :batch only. The public
# callback API reads one subproblem per callback; batch mode needs all of
# them at once. Checked against Coluna 0.8.2:
#
#   cbdata.form                       the callback's subproblem (Formulation{DwSp})
#   form.parent_formulation           its master; the master's parent is the reformulation
#   MathProg.get_dw_pricing_sps(r)    Dict(FormId => subproblem formulation)
#   MathProg.PricingCallbackData(sp)  a callback data object for any subproblem, so the
#                                     public BD.callback_* readers work on it
#
# If any of these is missing, ColunaPricer falls back to mode = :per_vessel.

coluna_version() = pkgversion(Coluna)

function internals_supported()
    version = coluna_version()
    version === nothing && return false
    (version.major, version.minor) == (0, 8) || return false
    MathProg = Coluna.MathProg
    return isdefined(MathProg, :get_dw_pricing_sps) && isdefined(MathProg, :PricingCallbackData) &&
           hasfield(MathProg.PricingCallbackData, :form) &&
           hasfield(MathProg.Formulation, :parent_formulation) &&
           hasmethod(MathProg.PricingCallbackData, Tuple{MathProg.Formulation})
end

"""
For every pricing subproblem of the reformulation the callback belongs to:
`(vessel, (reduced costs of its linked variables, edges forbidden by bounds))`,
in a deterministic order.
"""
function subproblem_snapshot(p, model, cbdata)
    MathProg = Coluna.MathProg
    master = cbdata.form.parent_formulation
    reformulation = master.parent_formulation
    subproblems = MathProg.get_dw_pricing_sps(reformulation)
    snapshot = Tuple{Int,Tuple{Vector{Float64},Vector{Int}}}[]
    for (_, sp) in sort!(collect(subproblems); by = first)
        data = MathProg.PricingCallbackData(sp)
        w = _vessel(p, BD.callback_spid(data, model))
        refs = vessel_vars(p, w)
        d̄ = Float64[BD.callback_reduced_cost(data, x) for x in refs]
        forbidden = _forbidden(p, refs, x -> BD.callback_ub(data, x), x -> BD.callback_lb(data, x))
        push!(snapshot, (w, (d̄, forbidden)))
    end
    return snapshot
end
