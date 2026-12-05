# Building the C library from a checkout of the C++ repository. Shared by
# deps/build.jl (run by Pkg on install) and deps/build_local.jl.

using Libdl

# Compilers that default to fast floating-point math (Intel's icpx) break the
# solvers' exactness; use the system g++ instead.
function core_build_env()
    compiler = get(ENV, "CXX", "")
    if occursin(r"icpx|icx|icpc", basename(compiler))
        @warn "CXX=$compiler defaults to fast floating-point math; building with g++ instead."
        compiler = Sys.which("g++") === nothing ? "c++" : "g++"
    end
    env = copy(ENV)
    isempty(compiler) || (env["CXX"] = compiler)
    return env
end

"""
    build_core(checkout, build; boost_root = nothing, test = true)

Configure and build the C library of `checkout` in `build` with CMake, run its
C tests, and return the path of the built library.
"""
function build_core(checkout, build; boost_root = nothing, test = true)
    Sys.which("cmake") === nothing &&
        error("CMake is needed to build the CelerisRoute C library and was not found on PATH.")
    env = core_build_env()
    boost = boost_root === nothing ? String[] : ["-DBOOST_ROOT=$boost_root"]
    configure = `cmake -S $checkout -B $build -DCMAKE_BUILD_TYPE=Release
                 -DCELERISROUTE_BUILD_PYTHON=OFF -DCELERISROUTE_BUILD_CAPI=ON
                 -DCELERISROUTE_WITH_TBB=$(get(ENV, "CELERISROUTE_WITH_TBB", "AUTO")) $boost`
    run(setenv(configure, env))
    run(setenv(`cmake --build $build --config Release --parallel`, env))
    test && run(setenv(`ctest --test-dir $build --build-config Release --output-on-failure`, env))

    name = "celerisroute_c"
    candidates = [joinpath(build, "lib$name.$(Libdl.dlext)"),
                  joinpath(build, "Release", "$name.$(Libdl.dlext)"),
                  joinpath(build, "$name.$(Libdl.dlext)")]
    library = findfirst(isfile, candidates)
    library === nothing && error("built library not found in $build")
    return candidates[library]
end
