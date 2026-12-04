# Coluna integration

[Coluna.jl](https://github.com/atoptima/Coluna.jl) is a branch-and-price-and-cut
framework on JuMP and [BlockDecomposition.jl](https://github.com/atoptima/BlockDecomposition.jl).
CelerisRoute's package extension `CelerisRouteColunaExt` turns the
[solver-neutral layer](neutral.md) into Coluna pricing callbacks. It loads with
`using Coluna, BlockDecomposition, JuMP`; without them, [`ColunaPricer`](@ref)
says what to load.

## The model

Write the compact model in JuMP with BlockDecomposition: per vessel, the
subproblem variables that the master needs, and master constraints over them.

```julia
using CelerisRoute, BlockDecomposition, Coluna, HiGHS, JuMP

coluna = optimizer_with_attributes(Coluna.Optimizer,
    "params" => Coluna.Params(solver = Coluna.Algorithm.BranchCutAndPriceAlgorithm()),
    "default_optimizer" => HiGHS.Optimizer)
model = BlockModel(coluna)
@axis(vessels, 1:3)
@variable(model, arrive[v in vessels, port in PORTS, day in DAYS], Int, lower_bound = 0)
@variable(model, routecost[v in vessels] >= 0)
@variable(model, skip[r in eachindex(CALLS)] >= 0)
@constraint(model, call[r in eachindex(CALLS)],
    sum(arrive[v, CALLS[r].port, day] for v in vessels for day in CALLS[r].days) + skip[r] >= 1)
@objective(model, Min, sum(routecost) + sum(CALLS[r].penalty * skip[r] for r in eachindex(CALLS)))
@dantzig_wolfe_decomposition(model, decomposition, vessels)
```

Link the network's edges to the same variables, and register one pricer per
subproblem:

```julia
link = VariableLink(network)
for e in 1:num_edges(network)
    link!(link, e, :routecost, (), edge_cost(network, e))
end
for ((port, day), edges) in arrivals, e in edges
    link!(link, e, :arrive, (port, day), 1.0)
end
finalize!(link)

pricer = ColunaPricer(fleet, link;
                      variables = v -> (arrive = arrive[v, :, :], routecost = routecost[v]),
                      vessel_of = spid -> spid)
for (v, sp) in enumerate(BlockDecomposition.getsubproblems(decomposition))
    specify!(sp; lower_multiplicity = 0, upper_multiplicity = 1, solver = pricer[v])
end
optimize!(model)
```

`variables(v)` returns the vessel's JuMP containers keyed like the link: the
link key `(:arrive, (port, day))` is `variables(v).arrive[port, day]`.
`vessel_of(spid)` maps BlockDecomposition's subproblem id (the axis value) to a
fleet position. The complete program is
[`examples/coluna_vessel_routing.jl`](https://github.com/sharabhshukla/CelerisRoute.jl/blob/main/examples/coluna_vessel_routing.jl);
the tests check its optimum, and that of random instances, against the compact
arc-flow MILP solved by HiGHS.

## What a callback does

1. `BD.callback_spid` gives the subproblem; `vessel_of` the vessel.
2. `BD.callback_reduced_cost` reads the reduced cost of each of the vessel's
   linked variables.
3. Every linked variable whose current upper bound (`BD.callback_ub`) is 0
   forbids the edges that move it. A positive lower bound cannot be expressed
   by removing edges and throws an informative error.
4. `price(fleet, v, d̄; link, forbidden_edges, exclude_fixed = true)`: the
   vessel's fixed cost and convexity row are carried by Coluna's setup
   variable, so they are left out here.
5. Every column the search returns is submitted with
   `MOI.submit(model, BD.PricingSolution(cbdata), reduced_cost, variables, values)`;
   Coluna keeps those with a negative reduced cost in the master, convexity
   duals included.
6. Exactly one `BD.PricingDualBound` is submitted: the exact minimum, or the
   resource-relaxed bound after an interrupted search, never more than the
   reduced cost of a submitted column. A vessel with no path at all submits 0
   (see below).

`pricer.statistics` counts callbacks, bounds, columns and interrupted searches,
and the seconds spent reading reduced costs, pricing (of which native), and
submitting.

## Facts about Coluna this relies on

Checked against Coluna 0.8.2 (see the [reading notes](../notes/reading.md)):

1. `BD.callback_reduced_cost(cbdata, x)` reads the current cost on the
   **callback's own subproblem**; a variable of another subproblem fails an
   assertion. The public API cannot read sibling subproblems.
2. Coluna writes reduced costs into every pricing subproblem before solving any
   of them in an iteration.
3. Subproblems are priced one after another; `solve_subproblems_parallel`
   exists but is not used.
4. `BD.callback_lb` / `callback_ub` return the current bounds of a subproblem
   variable.
5. Each callback must submit exactly one dual bound, or Coluna throws
   (`MissingPricingDualBound`, `MultiplePricingDualBounds`). A bound above the
   best submitted column by more than a relative 1e-4 throws
   `IncorrectPricingDualBound`.
6. Coluna appends the subproblem's setup variable (value 1) to every submitted
   column and adds its current cost to the submitted cost and to the bound.
7. With stabilisation, callbacks see reduced costs from the smoothed duals, and
   a misprice loop can call pricing again within one iteration.
8. `BD.callback_spid` returns the subproblem's axis value (wrapped in a
   `BlockDecomposition.AxisId`, which the pricer unwraps).

And one more: a subproblem that submits no column and the bound `+Inf` is
declared infeasible, and Coluna 0.8 then ends the node even when the lower
multiplicity is 0. The pricer therefore submits the finite bound 0 for a vessel
without any path; it is a valid lower bound on the minimum over an empty set.

## Identical vessels

One subproblem with `upper_multiplicity = k` can stand for `k` identical
vessels: map its id to one representative fleet position with `vessel_of`.

## Batch mode

`mode = :batch` prices every subproblem at once, in parallel tasks, on the
first callback of an iteration and serves the others from a cache. Because the
public API reads one subproblem per callback, this mode uses Coluna internals
(`cbdata.form`, the reformulation's `get_dw_pricing_sps`, and
`PricingCallbackData` for each subproblem), isolated in one file with a version
check; when they are not as expected, the pricer falls back to `:per_vessel`
with a warning.

A cached result is used only when the callback's own subproblem still has
exactly the reduced costs and bounds the result was priced with; otherwise every
subproblem is read and priced again. That is correct under stabilisation, where
pricing can run twice in one iteration. The tests check that batch mode
submits exactly the same columns as per-vessel mode.

!!! warning "When batch mode pays off"
    Batch mode parallelises the native solves, which helps when they dominate:
    many vessels with expensive resource-constrained searches. Reading reduced
    costs through BlockDecomposition costs about a microsecond per variable,
    and a refresh reads every subproblem, so with cheap subproblems
    `:per_vessel` is as fast. Batch mode depends on Coluna internals and may
    stop working with a new Coluna version; it then falls back.
