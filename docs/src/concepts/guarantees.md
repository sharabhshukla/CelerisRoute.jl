# Conventions and guarantees

The fine print: sign conventions, what "exact" means, and what is safe to do
from several tasks.

## Reduced costs and dual signs

For a minimisation master with columns ``x_P \ge 0``, cost ``c_P`` and
constraint coefficients ``a_P``, a pricing engine computes

```math
\bar c_P = c_P - \pi^\top a_P, \qquad
c_P = \text{fixed\_cost} + \sum_{e \in P} c_e, \qquad
a_P = \text{fixed\_coefficients} + \sum_{e \in P} A_{\cdot e}
```

``\pi`` must be the usual LP duals of a minimisation problem: the change of the
optimal objective per unit of right-hand side.

| master row | sign of its dual |
|---|---|
| `>=` | ``\pi_k \ge 0`` |
| `<=` | ``\pi_k \le 0`` |
| `=` | free |

JuMP's `dual(constraint)` of a minimisation model has this sign; the test suite
checks that ``c_P - \pi^\top a_P`` equals JuMP's `reduced_cost` of every column.
For a maximisation master, minimise the negated objective instead.

For a fleet, with ``B_v`` the optional coefficients of vessel ``v`` and
``o_v`` its cost offsets, the reduced cost of edge ``e`` is

```math
\bar c_{v,e} = c_e + o_{v,e} - \sum_k \pi_k (A_{ke} + B_{v,ke})
```

The solver-neutral layer computes ``\bar c = M^\top \bar d`` from the reduced
costs ``\bar d`` of linked variables, adds the vessel's offsets and removes its
forbidden edges.

## The pricing certificate

`PricingResult.best_reduced_cost` is the exact minimum reduced cost over all
feasible source–target paths, whether or not a column is returned.

* If `best_reduced_cost >= -tolerance`, no path prices out and column
  generation has converged for that subproblem.
* `negative_only = true` (the default) returns only columns with
  `reduced_cost < -tolerance`.
* With one convexity row `= 1` per subproblem,
  ``z_\text{RMP} + \sum_s \min(0, \bar c^{\,*}_s)`` is a valid lower bound on the
  master optimum in every iteration (tested against the full master).

`converged(result)` is the same statement for a whole fleet: every vessel was
priced exactly and none has a reduced cost below `-tolerance`. It is false
whenever a vessel was interrupted by a time limit or a cancellation.

`price(fleet, vessel, d̄)` reports `exact` and a `lower_bound` that is always
valid: the exact minimum, or after an interrupted or heuristic search the
minimum with resource limits ignored. The Coluna pricer submits that bound and
never claims more.

!!! warning "Exact only with `dominance_tolerance = 0`"
    That is the default. A positive `dominance_tolerance` prunes more labels and
    turns the resource-constrained search into a heuristic; a fleet then never
    reports `converged`, and `price` never reports `exact`.

## What "exact" covers

**Negative costs.** The DAG algorithm relaxes edges in topological order, so
negative costs are handled without restriction.

**Negative costs with resources.** Labels are processed in the order
(topological rank, cost); on a DAG every label of a vertex exists before any of
them is extended, which keeps the algorithm exact with negative reduced costs.

**Dominance.** A label dominates another at the same vertex when its cost and
every bounded resource are no larger. Of two equal labels one survives.

**Completion bounds.** A label is discarded at creation when its consumption
plus the least consumption of any path to the target exceeds the bound. This
never removes a feasible path; the test carries a relative margin of `1e-9`.

**Feasibility.** Comparisons are exact floating-point comparisons: a total
equal to `upper` is feasible.

**Determinism.** Ties are broken deterministically: the same input gives the
same path on every run, thread count and scheduler.

## Threads

| object | from several tasks |
|---|---|
| `Network` | immutable, share freely; concurrent `solve` calls use separate workspaces |
| `PricingEngine` | owns its workspace; concurrent calls on one engine are serialised |
| `BatchPricingEngine` | starts at most `min(threads, length(engines))` native threads |
| `PricingFleet` | calls that change or price it are serialised; `cancel!` never blocks; `price(fleet, vessel, ...)` for different vessels runs in parallel |
| `VariableLink` | read-only once finalized; share freely |

Long native calls use `@ccall gc_safe = true` on Julia 1.12 and later, so
garbage collection on other threads does not wait for them. On Julia 1.10 and
1.11 a garbage collection triggered on another thread waits until the call
returns; `cancel!` does not allocate, so a canceller that only calls `cancel!`
works on every version.

## How this is tested

Every solver is compared with independent brute-force path enumeration on
random graphs (a port of the Python package's reference). The fleet tests check
every scheduler and cost-update mode against the same enumeration and against
one engine per vessel; they cover time limits, cancellation from another
thread and concurrent calls on one fleet. The Coluna tests compare
branch-and-price with the compact arc-flow MILP.
