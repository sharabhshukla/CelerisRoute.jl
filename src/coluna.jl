# The Coluna integration lives in the package extension CelerisRouteColunaExt
# (ext/), loaded when Coluna, BlockDecomposition, JuMP and MathOptInterface
# are. The core only declares the entry point.

"""
    ColunaPricer(fleet, link; variables, vessel_of = identity, mode = :per_vessel,
                 max_paths = 1, time_limit = Inf, tolerance = 1e-9)

Pricing callbacks for [Coluna.jl](https://github.com/atoptima/Coluna.jl)
branch-and-price, one per Dantzig–Wolfe subproblem, that price the vessels
of `fleet` with the variables of `link`. Needs the package extension:
`using Coluna, BlockDecomposition, JuMP` first.

    pricer = ColunaPricer(fleet, link;
                          variables = v -> (load = load[v, :, :], routecost = routecost[v]),
                          vessel_of = spid -> spid)
    for (v, sp) in enumerate(BlockDecomposition.getsubproblems(decomposition))
        BlockDecomposition.specify!(sp; lower_multiplicity = 0, upper_multiplicity = 1,
                                    solver = pricer[v])
    end

- `variables(v)`: the JuMP variables of vessel `v`'s subproblem, as a
  `NamedTuple` (or `Dict`) of containers keyed like the link: the link key
  `(:load, (port, day))` is `variables(v).load[port, day]`, and `(:routecost, ())`
  is `variables(v).routecost`.
- `vessel_of(spid)`: the fleet position priced for the subproblem with
  BlockDecomposition id `spid`. Several identical vessels can be one
  subproblem with `upper_multiplicity = k`; map it to one representative.
- `mode`: `:per_vessel` (default) uses only BlockDecomposition's public
  callback API. `:batch` prices every subproblem in parallel tasks on the
  first callback of an iteration and serves the others from a cache; it reads
  Coluna internals and falls back to `:per_vessel` with a warning when they
  are not as expected.
- `max_paths`, `time_limit` (seconds per pricing call, for the
  resource-constrained search), `tolerance`: as for
  [`price`](@ref price(::PricingFleet, ::Integer, ::AbstractVector{<:Real})).

Each callback reads the reduced costs of the vessel's variables, forbids the
edges of every linked variable whose current upper bound is 0 (a positive
lower bound is not expressible as a path restriction and throws), prices the
vessel without its fixed terms (Coluna's setup variable carries them), submits
the columns, and submits exactly one dual bound: the exact minimum, or the
resource-relaxed bound after an interrupted or heuristic search, never more
than the reduced cost of a submitted column.
"""
function ColunaPricer(args...; kwargs...)
    throw(ErrorException(
        "ColunaPricer needs the Coluna extension of CelerisRoute: load Coluna and " *
        "BlockDecomposition (and JuMP) first, for example `using Coluna, BlockDecomposition, JuMP`"))
end
