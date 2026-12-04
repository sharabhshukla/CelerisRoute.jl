# Per-callback cost of ColunaPricer, split into the work the pricer adds
# around the native solve (reading reduced costs and bounds through
# BlockDecomposition, Mᵀd̄ and the result objects, submitting to Coluna) and
# the native solve itself.
#
#   julia --project=benchmark benchmark/coluna_overhead.jl
#
# Runs branch-and-price on a random fleet instance (test/coluna_instances.jl)
# with 6 vessel types, 4 ports... sized so that each subproblem has a few
# hundred linked variables.

using CelerisRoute, Printf, StableRNGs, SparseArrays, Test
include(joinpath(dirname(@__DIR__), "test", "coluna_instances.jl"))

function overhead(days, types)
    I = random_fleet_instance(7; num_types = types, days)
    model, pricer = solve_with_coluna(I)      # warm-up run compiles everything
    model, pricer = solve_with_coluna(I)
    s = pricer.statistics
    per(x) = 1e6 * x / s.callbacks
    network, arrivals = fleet_network(I)
    @printf("%3d days, %d types: %5d edges, %4d linked variables, %4d callbacks | per callback: read %7.1f us, price %7.1f us (native %7.1f us, Mᵀd̄ + objects %7.1f us), submit %6.1f us\n",
            days, types, num_edges(network), length(fleet_link(network, arrivals)), s.callbacks,
            per(s.read_seconds), per(s.price_seconds), per(s.native_seconds),
            per(s.price_seconds - s.native_seconds), per(s.submit_seconds))
end

for (days, types) in ((10, 3), (30, 4), (60, 6))
    overhead(days, types)
end
