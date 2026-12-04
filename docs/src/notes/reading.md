# Reading notes: where the sources differ from the design prompt

Phase 0 read the C++/Python repository (`sharabhshukla/CelerisRoute` at
`30ab9fa`), Coluna.jl 0.8.2 (`25cbba1`) and BlockDecomposition.jl 1.15.1.
This page records what differs from, or sharpens, the design prompt.

## CelerisRoute (C++ core and Python package)

- **`Network.solve` has no `max_paths` in Python.** Only engines and fleets
  return K best paths. The C ABI adds `max_paths` to `cr_network_solve`
  (DAG only, using the core's `solve_dag_k_best` on the compiled CSR), and the
  Julia `solve(network, ...; max_paths = k)` returns a vector of solutions
  when `k > 1`.
- **Cycles are `std::invalid_argument` in the core.** There is no separate
  exception type for cycles, infeasible configurations or unimplemented
  features: the core throws `std::invalid_argument` and the Python layer
  raises the specific errors after its own checks. The C ABI shim therefore
  performs those checks itself (acyclicity, algorithm resolution, `max_paths`
  with RCSP, oneTBB availability) and maps them to `CR_ERR_CYCLE`,
  `CR_ERR_NOT_IMPLEMENTED` and `CR_ERR_CONFIGURATION`.
- **Resource declarations live in Python, not in the builder.** The native
  `GraphBuilder` only takes declarations at `compile`. The C ABI keeps the
  declared resources in the `cr_builder` handle (`cr_builder_add_resource`)
  and reports undeclared names at `cr_builder_compile`, as Python does.
- **`PricingEngine.reduced_costs` is NumPy code in Python.** The engine only
  stores the pruned matrix. The `cr_engine` handle keeps a copy of the dual
  matrix to offer `cr_engine_reduced_costs`.
- **`PricingFleet` already has a private `price_vessel`.** The public
  `price_vessel` of the prompt is an overload of the same name; the private
  one prices a vessel for a whole-fleet solve.
- **`price_vessel` and fixed coefficients.** With `exclude_fixed = false` the
  vessel's fixed coefficients enter the reduced cost with the fleet's
  current duals (zero before the first `update_duals`); there are no other
  duals to price them with, since the caller supplies edge costs only.
- **`price_vessel` and `time_limit`.** The limit applies to the
  resource-constrained search. A DAG solve is linear and always completes.
  `cancel()` does not reach `price_vessel` calls.
- **`price_vessel` statuses.** Besides `Optimal`, `Infeasible` and
  `Interrupted`, it reports `Unreachable` when no path exists at all (also
  after per-call forbidden edges); that answer is exact even if the
  resource-constrained search was interrupted, because the DAG relaxation
  proves it.
- **Baseline test failure with the Intel compiler.** In this environment the
  shell exports `CXX=icpx`, whose default `-fp-model=fast` makes
  `test_completion_bound_keeps_paths_exactly_at_the_limit` fail by one ulp
  on an unchanged checkout. With GCC the whole suite passes. All builds here
  use `CXX=g++`.

## Coluna 0.8.2

Every fact in section 9.1 of the prompt was checked against the source:

1. `BD.callback_reduced_cost` → `MOI.get(..., PricingVariableCost)` →
   `getcurcost(cbdata.form, varid)`, which asserts that the variable belongs
   to the callback's formulation (`src/MathProg/varconstr.jl:39`). Confirmed.
2. `run_colgen_iteration!` calls `update_sp_vars_red_costs!` for every
   pricing subproblem before solving any (`src/ColGen/ColGen.jl`). Confirmed.
3. `solve_subproblems_parallel` exists in `ColumnGeneration`
   (`src/Algorithm/colgen.jl:81`) but nothing reads it; subproblems are
   iterated one after another. Confirmed.
4. `callback_lb`/`callback_ub` return `getcurlb`/`getcurub` of the callback's
   formulation. Confirmed.
5. `run!(::UserOptimize, ...)` throws `MissingPricingDualBound` or
   `MultiplePricingDualBounds` unless exactly one bound is submitted, and
   `IncorrectPricingDualBound` when `gap(pb, db) < -1e-4`; that gap is
   **relative** (`diff / abs(db)`), not absolute. Confirmed, with that
   precision.
6. `_submit_pricing_solution` appends the setup variable with value 1 and adds
   its current cost; `_submit_dual_bound` adds the same setup cost to the
   bound. Confirmed.
7. With smoothing, `run_colgen_iteration!` recomputes reduced costs from the
   stabilised duals and repeats pricing while `check_misprice` holds.
   Confirmed.
8. `callback_spid` returns `ann_per_form[uid].axis_index_value`. Confirmed.

Two further facts the extension depends on:

- **A subproblem without any path ends the node.** When a callback submits
  no column and the bound `+Inf`, the result is `INFEASIBLE`, and
  `run_colgen_iteration!` then stops with an infeasible subproblem, even when
  the subproblem's lower multiplicity is 0 (a `TODO` in the source says so).
  `ColunaPricer` therefore submits the finite bound `0.0` when a vessel has
  no path: it is a valid lower bound on the minimum over an empty set, and it
  lets Coluna carry on without that vessel.
- **Column reduced costs are recomputed by Coluna.** Without stabilisation
  the submitted cost plus the setup cost is the column's value; with
  stabilisation Coluna recomputes the value from the true reduced costs. The
  submitted cost must still be the reduced cost of the submitted variables
  under the callback's costs.

## Julia

- `@ccall gc_safe = true` exists in Julia 1.12 and later (checked on 1.13.2)
  and is a syntax error on 1.10. The package selects the form at load time.
