# Progress

Work plan: the phases of the design prompt (C ABI, binary distribution, Julia
API, examples, solver-neutral layer, Coluna extension, benchmarks and docs).
Each phase ends with green tests and a commit.

## Done

- **Phase 0: reading.** Notes on where the sources differ from the prompt are
  in [docs/src/notes/reading.md](docs/src/notes/reading.md).
- **Phase 1: C ABI and `price_vessel`** in the C++ repository, branch
  `julia-capi` (commit `a49e398`): `cpp/include/celerisroute/c_api.h`,
  `cpp/bindings/c_api.cpp`, `PricingFleet::price_vessel`, the CMake option
  `CELERISROUTE_BUILD_CAPI`, end-to-end C tests (`cpp/tests/test_c_api.cpp`),
  Python `PricingFleet.price_vessel` with brute-force tests
  (`tests/test_price_vessel.py`), a CI workflow (`.github/workflows/c_api.yml`)
  and docs. Python suite: 450 passed (421 before, 29 new).
- **Phase 2: binary distribution.**
  - Library loading (`src/library.jl`): the preference `libcelerisroute_path`
    first, then `CelerisRoute_jll` when installed. Every C function is called
    through an address looked up once in `__init__`; `cr_abi_version()` is
    checked on load and a mismatch stops loading with instructions.
  - `deps/build_local.jl /path/to/CelerisRoute` builds the C library with CMake,
    runs its tests and writes `LocalPreferences.toml`.
  - `deps/yggdrasil/C/CelerisRoute/build_tarballs.jl`: built locally for
    `x86_64-linux-gnu-cxx11` with GCC 10.2.0 (BinaryBuilder 0.6 on Julia 1.7);
    the resulting library loads, passes the ABI check and solves the README
    example.
- **Phase 3: the Julia API** (`src/`), mirroring the Python package, and the
  ported test suite (`test/`): states, graph, dag, rcsp, pricing, batch, fleet
  (including cancellation from another thread and time limits), sign
  conventions against a JuMP + HiGHS master, allocations, library loading.
  72,470 checks pass on Julia 1.10.12 and 1.13.2 with `--threads=4`.

- **Phase 4: examples and parity.** The five Python examples are ported to
  `examples/*.jl` (JuMP + HiGHS masters instead of SciPy). `test/test_examples.jl`
  runs each and compares the numbers and words of its deterministic lines with
  the Python output recorded in `test/parity/` (`record.sh` regenerates it;
  Python was available here, so the files are real Python runs). The
  three-vessel column-generation example reaches the same optimum (1061) with
  Aurora's and Borealis's routes swapped, a different but equally optimal dual
  solution; the fleet example matches Python line for line. README modelled on
  the Python one; `test/test_readme.jl` runs its code blocks.

- **Phase 5: the solver-neutral layer** (`src/neutral.jl`): `VariableLink`
  (`link!`, `add_variable!`, `finalize!`, `matrix`, `keys`, `variable_index`,
  `edge_reduced_costs`, `variable_values`) and
  `price(fleet, vessel, d̄; link, forbidden_edges, max_paths, negative_only,
  tolerance, time_limit, exclude_fixed)` returning a `VesselPriceResult` with
  `status`, `exact`, `best_reduced_cost`, `lower_bound` and columns carrying
  `values = M x_P`. Tested against brute force with random links and duals, on
  interrupted searches and from parallel tasks. `examples/neutral_cg.jl` is a
  hand-written column-generation loop on a JuMP master using only this layer;
  it reaches the same optimum (1061) as `column_generation.jl`.

- **Phase 6: the Coluna extension** (`ext/CelerisRouteColunaExt/`), loaded
  with Coluna, BlockDecomposition, JuMP and MathOptInterface; the core exports
  a `ColunaPricer` stub that says what to load. Every fact of section 9.1 was
  verified against Coluna 0.8.2 (`docs/src/notes/reading.md`). `:per_vessel`
  mode uses only BlockDecomposition's public callback API; `:batch` mode reads
  the internals isolated in `coluna_internals.jl` (with a version check and a
  fallback). Tests (`test/test_coluna.jl`): optimum equal to the compact
  arc-flow MILP on six random instances; batch mode equal to per-vessel mode
  in objective and in the exact set of submitted columns; interrupted pricing
  (`time_limit = 0`) gives a valid run whose bound never exceeds the optimum;
  a variable fixed to 0 forbids its edges (equal to the MILP with the same
  fix); a positive lower bound throws; stabilisation (`colgen_stabilization =
  1.0`) reaches the same optimum; identical vessels as one subproblem with
  `upper_multiplicity = 2`. `examples/coluna_vessel_routing.jl` reaches 125,
  the compact MILP's optimum. Passes on Julia 1.10 and 1.13.

- **Phase 7: benchmarks, documentation, CI.**
  - `benchmark/python_rows.py` builds the four README instances with the
    Python package's own generators, times Python and exports the arrays;
    `benchmark/run.jl` times Julia on the same arrays and checks the answers.
    On an Intel Core Ultra 7 255H (three runs each): DAG 100k/800k 5.6–6.0 ms
    (Python) vs 5.2 ms (Julia); DAG 1M/8M 65.5–66.4 vs 65.2–65.5 ms; re-price
    100k/794k/200 rows 7.8–8.0 vs 7.7 ms; fleet of 125 vessels, RCSP, 10
    threads 37.1–39.8 vs 36.7–38.1 ms: within noise. Results in
    `benchmark/results/`.
  - `benchmark/coluna_overhead.jl`: per callback, reading reduced costs and
    bounds through BlockDecomposition costs about 1.1 µs per variable and
    dominates on small instances; `Mᵀd̄` and the result objects add 6–8 µs.
  - Documenter site (`docs/`): getting started, modelling, resources, pricing,
    fleet, solver-neutral layer, Coluna integration (with the facts of 9.1 and
    the batch-mode caveat), guarantees, limitations, performance, API
    reference (`checkdocs = :exports`), reading notes. Builds without warnings;
    its examples run at build time.
  - `.github/workflows/CI.yml`: tests on Linux, macOS and Windows for Julia
    1.10 and the latest release, building the C library from the C++
    repository with `deps/build_local.jl`, and a docs job.

## Next

Nothing left inside the two repositories; see the remaining steps below.

## Remaining steps outside this repository

- **Tag a release of the C++ branch.** `julia-capi` is pushed to
  `sharabhshukla/CelerisRoute`. After review, merge it and tag a release
  (for example `v0.2.0`); then set `RELEASE_COMMIT` in `build_tarballs.jl`
  and `CORE_COMMIT` in `src/core_source.jl` to the tagged commit. Until then,
  do not rebase or delete `julia-capi`: `deps/build.jl` checks out
  `CORE_COMMIT`, which must stay reachable on GitHub.
- **Yggdrasil PR.** Copy `deps/yggdrasil/C/CelerisRoute/build_tarballs.jl` to
  `C/CelerisRoute/build_tarballs.jl` in a fork of JuliaPackaging/Yggdrasil,
  remove the `CELERISROUTE_SOURCE` branch (Yggdrasil wants a `GitSource`
  only), and open the PR. Yggdrasil builds every platform in its CI; locally
  only `x86_64-linux-gnu-cxx11` was built.
- **Depend on the JLL.** Once `CelerisRoute_jll` is registered, add it to
  `[deps]` with a `[compat]` pin on the matching version, and replace the
  dynamic lookup in `_find_library` by `using CelerisRoute_jll`. Then delete
  `deps/build.jl` (and `src/core_source.jl`), so installing no longer compiles.
- **Register CelerisRoute.jl** in the General registry (JuliaRegistrator).
- **CI.** `CI.yml` checks out `sharabhshukla/CelerisRoute` at `julia-capi`
  (or change `CELERISROUTE_REF` to the release tag). Once the JLL exists, drop
  the build step and test against the JLL.

## Decisions

- **Installing from the repository URL builds the core.** So that
  `Pkg.add(url = ...)` works before the JLL exists, `deps/build.jl` (run by
  Pkg on install) clones the C++ repository at `CORE_COMMIT` and builds the C
  library in the package's scratch space,
  `<depot>/scratchspaces/<uuid>/core-<commit>/lib`. `_find_library` looks
  there third, after the preference and the JLL. Pkg runs build scripts in an
  environment holding only the package's dependencies, so the script uses
  `git` and `cmake` from `PATH`, not LibGit2. When the build fails with no
  `BOOST_ROOT`, it retries once with Boost headers downloaded by the core's
  `scripts/fetch_boost.py`. Tested with a clean depot on Linux; the retry path
  and macOS/Windows are untested.

- **Environment compiler.** The shell exports `CXX=icpx` (Intel oneAPI),
  whose default `-fp-model=fast` breaks one exactness test of the C++ core by
  one ulp on an unchanged checkout. Everything here is built with GCC;
  `deps/build_local.jl` refuses Intel compilers and falls back to `g++`.
- **The JLL is not yet a hard dependency.** `CelerisRoute_jll` does not exist
  in any registry, and a `[deps]` entry Pkg cannot resolve would make the
  package uninstallable. Until registration, `_find_library` loads the JLL by
  its UUID (`c2bfaf4a-8451-5ecc-9e1c-bfc2f7ee0b07`, computed by BinaryBuilder)
  when it is installed, and otherwise requires the preference. Switching to a
  hard dependency is a three-line change (see above).
- **BinaryBuilder runs on Julia 1.7.** On Julia 1.10.12, Pkg's `fixup_ext!`
  calls `abspath(nothing)` while BinaryBuilder installs cross-platform
  dependencies; Yggdrasil itself runs BinaryBuilder on Julia 1.7, which works.
- **Errors.** Plain bad input throws Julia's `ArgumentError` (the C ABI's
  `CR_ERR_INVALID_ARGUMENT`); library-specific errors are subtypes of
  `CelerisRouteError`: `InvalidStateError`, `CyclicGraphError` (with the
  witness cycle, as Python's `CyclicGraphError`), `BatchPricingError`,
  `NotImplementedError`, `ConfigurationError` (the prompt's "infeasible
  configuration", such as `:tbb` without oneTBB) and `NativeError`.
- **Results are copied out of native handles.** The C ABI returns pointers
  into result handles so a caller can wrap them without copying. The Julia
  side copies them (shifting ids to 1-based anyway) and frees the handle at
  once, so no Julia array ever points into freed memory. The cost is linear in
  the result size; `test_allocations.jl` shows a re-price allocates 0.8 KiB on
  a 72-edge network and 2.4 KiB on a 318,000-edge one.
- **Names not exported.** `num_constraints` and `shape` are exported by JuMP
  too; exporting them would make both ambiguous for every user who loads JuMP
  (and the Coluna path always does). They are available as
  `CelerisRoute.num_constraints` / `engine.num_constraints` and
  `CelerisRoute.shape` / `size(states)`. The same will apply to
  `num_variables` of the solver-neutral layer.
- **Resources are reported in declaration order.** Python reports them in the
  native column order (the order edges first used them), which is invisible
  there because dicts compare without order. Julia's `NamedTuple`s compare
  with order, so `resources`, `Solution.resources`, `Column.resources` and the
  columns of `FleetResult.resources` follow the order of `add_resource!`. A
  matrix of per-vessel `resource_limits` also uses that order.
- **1-based everywhere.** State ids are the Python ids plus one. Vertex, edge,
  row and vessel indices are 1-based; `FleetResult.column_ptr`, `edge_ptr` and
  `coefficient_ptr` are 1-based like `SparseMatrixCSC.colptr`, so
  `coefficient_matrix` is built from them directly. `IndexedDuals` uses row
  `0` for "no row" (Python: `-1`).
- **`PortTimeProductDuals` rows are column-major** (`LinearIndices(shape)`),
  so a Julia array of size `shape` can be passed as duals as it is; Python
  numbers them in C order for the same reason.
- **`Network.solve(...; max_paths = k)`** exists in Julia (DAG only, returns a
  vector of solutions) although Python's `Network.solve` has no `max_paths`;
  the C ABI uses the core's `solve_dag_k_best`.
- **`c̄ = Mᵀ d̄` is computed in Julia** with `mul!(c̄, transpose(M), d̄)`, a
  gather of one sparse dot product per edge. Measured on 794,000 edges with
  two linked variables each (one thread): 1.7 ms; the scatter through an
  explicit transpose took 5.0 ms; the C++ fleet's dual update on the same
  matrix 1.3 ms. The C++ path is not usable as it is: `price_vessel` takes
  caller-supplied edge costs, so it would need a second fleet and another ABI
  entry to save 0.4 ms per callback.
- **`price(fleet, vessel, ...)` takes the vessel's position**, like Python's
  `PricingFleet.price_vessel`; ids can be integers too, so `index_of` maps
  ids to positions.
- **ColunaPricer submits every column the search returns**, not only those
  with a negative subproblem reduced cost (the prompt's step 5). Coluna adds
  the convexity duals itself and keeps a column only when its master reduced
  cost is negative (`push_in_set!`); a column with a positive subproblem cost
  can still improve when a lower-multiplicity row has a positive dual.
  Submitting the best column also makes the subproblem's status `OPTIMAL`
  (primal and dual bound meet) instead of `OTHER_LIMIT`.
- **A vessel without any path submits the dual bound 0, not +Inf.** Coluna
  0.8 turns "no column and bound +Inf" into an infeasible subproblem and ends
  the node, even with `lower_multiplicity = 0` (a `TODO` in its source).
  0 is a valid lower bound on the minimum over an empty set.
- **`vessel_of` receives the axis value.** `BD.callback_spid` returns a
  `BlockDecomposition.AxisId`; the pricer unwraps it, so `vessel_of = spid -> spid`
  works for `@axis(vessels, 1:n)`.
- **Bounds of subproblem variables.** A variable whose current upper bound is
  0 forbids every edge that moves it; a positive lower bound throws. Other
  bounds (an upper bound of 1 on a variable a path could move twice) are not
  expressible as removed edges and are not enforced; Coluna 0.8 branches by
  adding master constraints, which reach the pricer through the reduced costs.
- **Coluna has no `MOI.Silent`**; the tests redirect its log instead.
- **GCC 10 is the minimum.** GCC 9.1 fails on `<span>`; GCC 10.2 builds the
  library (BinaryBuilder, x86_64-linux-gnu).
- **Batch-mode cache.** The prompt asks to key the cache on a hash of every
  subproblem's reduced costs. A vessel's result depends only on its own
  reduced costs and forbidden edges, so the cache is validated per callback by
  exact comparison of the callback's own subproblem with the costs the cached
  result was priced with; any mismatch re-reads and re-prices every
  subproblem. This is exact rather than hashed, never relies on an iteration
  counter (so stabilisation's repeated pricing is safe), and reads one
  subproblem per cached callback instead of all of them.
- **Benchmarks use exported instances.** RCSP running times vary by orders of
  magnitude between random instances, so a Julia port of the generators with a
  different random number generator would not measure the same work. The
  instances are generated by the Python package's own generators and exported
  as raw arrays; both languages time exactly the same input.
- **Garbage collection during native calls.** Long calls use
  `@ccall gc_safe = true` on Julia 1.12 and later. On 1.10 and 1.11 a plain
  `@ccall` is used: garbage collection triggered on another thread waits until
  the solve returns. `cancel!` itself does not allocate, so a canceller task
  that only spins on `cancel!` works on every version (tested).
