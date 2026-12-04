# Performance

Julia and Python call the same native code, so the same work should take the
same time. The benchmarks in
[`benchmark/`](https://github.com/sharabhshukla/CelerisRoute.jl/tree/main/benchmark)
check that on the four headline rows of the Python README, on **identical
instances**: `benchmark/python_rows.py` builds them with the Python package's
own benchmark generators (the instances behind its published numbers), times
the Python side and exports them; `benchmark/run.jl` loads the same arrays,
times the Julia side and checks that it returns the same answers.

## Julia next to Python

Intel Core Ultra 7 255H (16 cores), Fedora 44, GCC 16.2, oneTBB 2022.3, Julia
1.10.12, Python 3.13, both on one locally built core. Medians of 30 solves (DAG
rows), 100 solves with fresh duals (re-price) and 5 pricing iterations after a
warm-up (fleet); time as seen from the calling language.

| task | size | Python | Julia | Julia / Python |
|---|---|---:|---:|---:|
| Shortest path on a DAG | 100,002 vertices, 799,400 edges | 5.59–6.02 ms | 5.20–5.21 ms | 0.87–0.93 |
| Shortest path on a DAG | 1,000,002 vertices, 7,999,400 edges | 65.5–66.4 ms | 65.2–65.5 ms | 0.99 |
| Re-price with new duals (DAG) | 100,002 vertices, 794,000 edges, 200 master rows | 7.79–7.99 ms | 7.70–7.75 ms | 0.97–0.99 |
| Price a fleet of 125 vessels (RCSP, 10 threads) | 22,501 vertices, 87,584 edges | 37.1–39.8 ms | 36.7–38.1 ms | 0.94–1.03 |

Ranges are over three runs of each. The differences are within measurement
noise; on the 100k-vertex DAG the Julia call is a few hundred microseconds
lighter than the Python one around the same native solve. (The Python README's
numbers come from an Apple M4 and are lower on both sides.)

## Allocations

After warm-up a re-price allocates only its result: 0.8 KiB on a 72-edge
network and 2.4 KiB on a 318,000-edge network, where the path is 40 times
longer (`test/test_allocations.jl`).

## The solver-neutral layer

``\bar c = M^\top \bar d`` is a sparse gather in Julia: 1.7 ms on 794,000 edges
with two linked variables each, against 1.3 ms for the C++ fleet's own dual
update on the same matrix (one thread).

## Coluna callbacks

`benchmark/coluna_overhead.jl` splits the time of a `ColunaPricer` callback
(per-vessel mode, averages per callback):

| instance | edges | linked variables | read reduced costs and bounds | `price` | of which native solve | submit |
|---|---:|---:|---:|---:|---:|---:|
| 10 days, 3 vessel types | 75 | 25 | 27.5 µs | 24.3 µs | 18.6 µs | 8.8 µs |
| 30 days, 4 vessel types | 255 | 85 | 84.3 µs | 24.5 µs | 19.1 µs | 7.8 µs |
| 60 days, 6 vessel types | 525 | 175 | 191.9 µs | 68.7 µs | 61.1 µs | 9.9 µs |

Reading reduced costs through BlockDecomposition's public callback API costs
about 1.1 µs per variable, and dominates on these small instances. The pricer
itself adds `Mᵀd̄` and the result objects, about 6–8 µs. Keep the linked
variables to what the master needs.
