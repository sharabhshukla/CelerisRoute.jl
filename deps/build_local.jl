# Builds the CelerisRoute C library from a checkout of the C++ repository and
# points CelerisRoute.jl at it.
#
#     julia deps/build_local.jl /path/to/CelerisRoute [--project=/path/to/env]
#
# Needs CMake, a C++20 compiler and the Boost headers (`apt install
# libboost-dev`, `brew install boost`, or BOOST_ROOT pointing at them). The
# library is built in Release mode under <checkout>/build/julia-capi and the
# preference `libcelerisroute_path` is written to LocalPreferences.toml of the
# CelerisRoute.jl project (or the project given with --project). Set CXX to
# choose the compiler; compilers that default to fast floating-point math
# (such as Intel's icpx) break the solvers' exactness and are rejected.
#
# Installing the package with Pkg does not need this script: deps/build.jl
# fetches the pinned commit of the C++ repository and builds it.

using TOML

include(joinpath(@__DIR__, "build_core.jl"))

function main(args)
    positional = filter(a -> !startswith(a, "--"), args)
    length(positional) == 1 || error("usage: julia deps/build_local.jl /path/to/CelerisRoute")
    checkout = abspath(only(positional))
    isfile(joinpath(checkout, "cpp", "include", "celerisroute", "c_api.h")) ||
        error("$checkout is not a checkout of CelerisRoute with the C ABI (cpp/include/celerisroute/c_api.h)")
    project_arg = findfirst(a -> startswith(a, "--project="), args)
    project = project_arg === nothing ? dirname(@__DIR__) : abspath(split(args[project_arg], "=", limit = 2)[2])

    path = build_core(checkout, joinpath(checkout, "build", "julia-capi"))

    # Written directly, so this script does not need the package loaded.
    preferences = joinpath(project, "LocalPreferences.toml")
    data = isfile(preferences) ? TOML.parsefile(preferences) : Dict{String,Any}()
    section = get!(data, "CelerisRoute", Dict{String,Any}())
    section["libcelerisroute_path"] = path
    open(io -> TOML.print(io, data), preferences, "w")
    @info "Built $path and wrote the preference to $preferences. Restart Julia to use it."
    return path
end

main(ARGS)
