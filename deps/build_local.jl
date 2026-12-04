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

using Libdl, TOML

const PACKAGE_UUID = "4b0d049b-e5c1-4714-a87a-8274559d33e2"

function main(args)
    positional = filter(a -> !startswith(a, "--"), args)
    length(positional) == 1 || error("usage: julia deps/build_local.jl /path/to/CelerisRoute")
    checkout = abspath(only(positional))
    isfile(joinpath(checkout, "cpp", "include", "celerisroute", "c_api.h")) ||
        error("$checkout is not a checkout of CelerisRoute with the C ABI (cpp/include/celerisroute/c_api.h)")
    project_arg = findfirst(a -> startswith(a, "--project="), args)
    project = project_arg === nothing ? dirname(@__DIR__) : abspath(split(args[project_arg], "=", limit = 2)[2])

    compiler = get(ENV, "CXX", "")
    if occursin(r"icpx|icx|icpc", basename(compiler))
        @warn "CXX=$compiler defaults to fast floating-point math; building with g++ instead."
        compiler = Sys.which("g++") === nothing ? "c++" : "g++"
    end
    env = copy(ENV)
    isempty(compiler) || (env["CXX"] = compiler)

    build = joinpath(checkout, "build", "julia-capi")
    configure = `cmake -S $checkout -B $build -DCMAKE_BUILD_TYPE=Release
                 -DCELERISROUTE_BUILD_PYTHON=OFF -DCELERISROUTE_BUILD_CAPI=ON
                 -DCELERISROUTE_WITH_TBB=$(get(ENV, "CELERISROUTE_WITH_TBB", "AUTO"))`
    run(setenv(configure, env))
    run(setenv(`cmake --build $build --config Release --parallel`, env))
    run(setenv(`ctest --test-dir $build --build-config Release --output-on-failure`, env))

    name = "celerisroute_c"
    candidates = [joinpath(build, "lib$name.$(Libdl.dlext)"),
                  joinpath(build, "Release", "$name.$(Libdl.dlext)"),
                  joinpath(build, "$name.$(Libdl.dlext)")]
    library = findfirst(isfile, candidates)
    library === nothing && error("built library not found in $build")
    path = candidates[library]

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
