# Benchmarks

Julia and Python on identical instances: the four headline rows of the Python
README, built with the Python package's own benchmark generators.

```bash
# 1. Time Python and export the instances (needs the Python package installed)
python benchmark/python_rows.py /path/to/CelerisRoute --threads 10

# 2. Time Julia on the same instances; prints both side by side
julia --project=benchmark -e 'using Pkg; Pkg.develop(path="."); Pkg.instantiate()'
julia --project=benchmark benchmark/run.jl --threads 10

# Per-callback cost of ColunaPricer
julia --project=benchmark benchmark/coluna_overhead.jl
```

`results/python.json`, `results/julia.json` and `results/comparison.md` hold
the last recorded run (see the performance page of the documentation for
the machine and the method).
