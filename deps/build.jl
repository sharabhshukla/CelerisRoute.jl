# Run by Pkg when the package is installed or built (`Pkg.build("CelerisRoute")`).
#
# Until CelerisRoute_jll is registered, this fetches the pinned commit of the
# C++ repository (src/core_source.jl) and builds its C library in the
# package's scratch space, where the package finds it at load time. Needs
# git, CMake and a C++20 compiler (GCC ≥ 10, Clang ≥ 14, MSVC 2022). The Boost
# headers are taken from BOOST_ROOT or the system; when neither has them they
# are downloaded (needs Python 3).
#
# Environment variables:
#   CELERISROUTE_SKIP_BUILD=1    do nothing (you set libcelerisroute_path yourself)
#   CELERISROUTE_REBUILD=1       rebuild even if the library is already there
#   CELERISROUTE_WITH_TBB=OFF    build without oneTBB (default AUTO: use if found)
#   CXX, BOOST_ROOT              compiler and Boost location, as for CMake
#
# Pkg runs this in an environment holding only the package's dependencies, so
# it uses git and CMake from PATH rather than stdlibs such as LibGit2.

include(joinpath(@__DIR__, "..", "src", "core_source.jl"))
include(joinpath(@__DIR__, "build_core.jl"))

function fetch_core(source)
    if !isfile(joinpath(source, "cpp", "include", "celerisroute", "c_api.h"))
        rm(source; force = true, recursive = true)
        @info "Fetching $CORE_REPOSITORY at $(CORE_COMMIT[1:12])"
        Sys.which("git") === nothing && error("git is needed to fetch the C++ core and was not found on PATH.")
        run(`git clone --quiet --filter=blob:none $CORE_REPOSITORY $source`)
        run(`git -C $source -c advice.detachedHead=false checkout --quiet $CORE_COMMIT`)
    end
    return source
end

function fetch_boost(source, destination)
    isfile(joinpath(destination, "boost", "version.hpp")) && return destination
    python = something(Sys.which("python3"), Sys.which("python"), Some(nothing))
    python === nothing && error("""
        the Boost headers were not found and Python 3 is not available to download them.
        Install Boost (`apt install libboost-dev`, `brew install boost`, `dnf install boost-devel`)
        or set BOOST_ROOT to a directory containing include/boost, then run
        `import Pkg; Pkg.build("CelerisRoute")`.""")
    run(`$python $(joinpath(source, "scripts", "fetch_boost.py")) $destination`)
    return destination
end

function main()
    if get(ENV, "CELERISROUTE_SKIP_BUILD", "") in ("1", "true")
        @info "CELERISROUTE_SKIP_BUILD is set; not building the C library."
        return
    end
    library = core_built_library()
    if isfile(library) && !(get(ENV, "CELERISROUTE_REBUILD", "") in ("1", "true"))
        @info "CelerisRoute C library already built: $library"
        return
    end
    root = core_build_directory()
    source = fetch_core(joinpath(root, "src"))
    build = joinpath(root, "build")
    boost_root = get(ENV, "BOOST_ROOT", nothing)
    built = try
        build_core(source, build; boost_root)
    catch error
        # Most often the Boost headers are missing: download them and retry once.
        boost_root === nothing || rethrow()
        @warn "Building failed; retrying with downloaded Boost headers." exception = error
        rm(build; force = true, recursive = true)
        build_core(source, build; boost_root = fetch_boost(source, joinpath(root, "boost")))
    end
    mkpath(dirname(library))
    cp(built, library; force = true)
    @info "Built the CelerisRoute C library: $library"
end

main()
