"""The four headline rows of the Python README, timed in Python, with the
instances exported so that benchmark/run.jl times Julia on exactly the same
input.

Instances come from the Python package's own benchmark generators
(benchmarks/_common.py, benchmark_pricing.py, benchmark_fleet.py), so they are
the instances behind the published numbers:

  dag_100k   layered DAG, 100,002 vertices, width 100, degree 8 (799,400 edges)
  dag_1m     layered DAG, 1,000,002 vertices, width 100, degree 8 (7,999,400 edges)
  reprice    layered DAG, 100,002 vertices, width 1,000, degree 8 (794,000 edges),
             200 master rows, 2 nonzeros per edge, fresh duals per solve
  fleet      125 vessels, 125 ports, 30 days, RCSP, indexed duals

Run with the Python package installed:

  python benchmark/python_rows.py /path/to/CelerisRoute [--threads 10]

Writes benchmark/instances/*.bin + manifest.json and
benchmark/results/python.json.
"""

from __future__ import annotations

import argparse
import json
import os
import statistics
import sys
import time
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
INSTANCES = HERE / "instances"
RESULTS = HERE / "results"
SEED = 20240607          # the seed of the published DAG and pricing runs
FLEET_SEED = 0           # the seed of the published fleet run
REPEATS = 30
PRICING_SOLVES = 100
FLEET_ITERATIONS = 5


def export(name: str, arrays: dict, manifest: dict, meta: dict | None = None) -> None:
    entry = {"arrays": {}, "meta": meta or {}}
    for key, array in arrays.items():
        array = np.ascontiguousarray(array)
        if array.dtype.kind in "iub":
            array = array.astype("<i8")
        else:
            array = array.astype("<f8")
        file = f"{name}.{key}.bin"
        array.tofile(INSTANCES / file)
        entry["arrays"][key] = {"file": file, "dtype": str(array.dtype), "shape": list(array.shape)}
    manifest[name] = entry


def median_ms(samples):
    return 1e3 * statistics.median(samples)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("checkout", help="path of the CelerisRoute C++/Python repository")
    parser.add_argument("--threads", type=int, default=min(10, os.cpu_count() or 1))
    arguments = parser.parse_args()
    sys.path.insert(0, str(Path(arguments.checkout) / "benchmarks"))
    import celerisroute as cr
    from _common import layered_dag
    from benchmark_fleet import build_fleet, build_instance
    from benchmark_pricing import dual_matrix

    INSTANCES.mkdir(exist_ok=True)
    RESULTS.mkdir(exist_ok=True)
    manifest: dict = {}
    results: dict = {"celerisroute": cr.__version__, "tbb": cr.tbb_version(), "rows": {}}

    # ---- DAG shortest paths ---------------------------------------------------
    for name, n in (("dag_100k", 100_000), ("dag_1m", 1_000_000)):
        rng = np.random.default_rng([SEED, n, 100, 8])
        instance = layered_dag(rng, n, 100, 8)
        export(name, {"source": instance.edge_source, "target": instance.edge_target,
                      "cost": instance.cost}, manifest,
               {"num_vertices": instance.num_vertices, "sink": instance.sink})
        network = instance.graph().compile()
        network.solve(instance.source, instance.sink, algorithm="dag")   # warm-up
        samples = []
        for _ in range(REPEATS):
            start = time.perf_counter()
            solution = network.solve(instance.source, instance.sink, algorithm="dag")
            samples.append(time.perf_counter() - start)
        results["rows"][name] = {"vertices": instance.num_vertices, "edges": instance.num_edges,
                                 "median_ms": median_ms(samples), "cost": solution.cost}
        print(f"{name:9s} {instance.num_edges:9d} edges  {median_ms(samples):8.2f} ms")

    # ---- re-pricing with new duals --------------------------------------------
    rng = np.random.default_rng([SEED, 100_000, 1_000, 8, False])
    instance = layered_dag(rng, 100_000, 1_000, 8, num_resources=0)
    matrix = dual_matrix(rng, instance.num_edges)
    duals = [rng.uniform(0.0, 3.0, size=200) for _ in range(PRICING_SOLVES + 1)]
    export("reprice", {"source": instance.edge_source, "target": instance.edge_target,
                       "cost": instance.cost, "indptr": matrix.indptr, "indices": matrix.indices,
                       "data": matrix.data, "duals": np.stack(duals)}, manifest,
           {"num_vertices": instance.num_vertices, "sink": instance.sink, "rows": 200})
    network = instance.graph().compile()
    engine = cr.PricingEngine(network, instance.source, instance.sink, algorithm="dag",
                              dual_matrix=matrix)
    engine.solve(duals[0], negative_only=False)   # warm-up
    samples, best = [], []
    for pi in duals[1:]:
        start = time.perf_counter()
        result = engine.solve(pi, negative_only=False)
        samples.append(time.perf_counter() - start)
        best.append(result.best_reduced_cost)
    results["rows"]["reprice"] = {"vertices": instance.num_vertices, "edges": instance.num_edges,
                                  "median_ms": median_ms(samples), "best": best}
    print(f"{'reprice':9s} {instance.num_edges:9d} edges  {median_ms(samples):8.2f} ms")

    # ---- a fleet of 125 vessels -----------------------------------------------
    fleet_instance = build_instance(125, 30, 125, FLEET_SEED)
    I = fleet_instance
    n = I.num_vessels
    forbidden = [I.forbidden_edges(v) for v in range(n)]
    discounted = [I.discounted_edges(v) for v in range(n)]
    iteration_duals = [I.duals(FLEET_SEED, k) for k in range(FLEET_ITERATIONS + 1)]
    export("fleet", {
        "source": I.edge_source, "target": I.edge_target, "cost": I.cost, "fuel": I.fuel,
        "op_port": I.op_port, "op_day": I.op_day, "op_product": I.op_product,
        "start": I.start, "fuel_limit": I.fuel_limit, "charter": I.charter,
        "forbidden_ptr": np.concatenate([[0], np.cumsum([len(f) for f in forbidden])]),
        "forbidden": np.concatenate(forbidden),
        "discounted_ptr": np.concatenate([[0], np.cumsum([len(d) for d in discounted])]),
        "discounted": np.concatenate(discounted),
        "duals": np.stack(iteration_duals),
    }, manifest, {"num_vertices": I.num_vertices, "sink": I.sink, "ports": I.num_ports,
                  "days": I.num_days, "products": 2, "vessels": n, "fee_discount": 2.0})
    scheduler = "tbb" if cr.tbb_available() else "threads"
    fleet = build_fleet(I, {"algorithm": "rcsp", "threads": arguments.threads,
                            "scheduler": scheduler, "cost_update": "indexed"})
    fleet.price(iteration_duals[0])   # warm-up
    price_samples, total_samples, best = [], [], []
    for pi in iteration_duals[1:]:
        start = time.perf_counter()
        result = fleet.price(pi)
        priced = time.perf_counter()
        _ = result.columns
        _ = result.coefficient_matrix
        done = time.perf_counter()
        price_samples.append(priced - start)
        total_samples.append(done - start)
        best.append(result.best_reduced_costs.tolist())
    results["rows"]["fleet"] = {
        "vertices": I.num_vertices, "edges": I.num_edges, "threads": arguments.threads,
        "scheduler": scheduler, "median_ms": median_ms(price_samples),
        "with_columns_median_ms": median_ms(total_samples), "best": best,
    }
    print(f"{'fleet':9s} {I.num_edges:9d} edges  {median_ms(price_samples):8.2f} ms "
          f"({median_ms(total_samples):.2f} ms with columns), {arguments.threads} threads, {scheduler}")

    (INSTANCES / "manifest.json").write_text(json.dumps(manifest, indent=1))
    (RESULTS / "python.json").write_text(json.dumps(results, indent=1))


if __name__ == "__main__":
    main()
