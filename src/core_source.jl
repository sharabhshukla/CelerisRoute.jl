# The commit of the C++ repository this package is built against, and where
# deps/build.jl puts the library it builds from it. Included by the package
# and by deps/build.jl, so it uses nothing but Base.

"Repository of the C++ core."
const CORE_REPOSITORY = "https://github.com/sharabhshukla/CelerisRoute"

"Commit of the C++ core whose C ABI this package was written against."
const CORE_COMMIT = "a49e398c37ba23a64f35aad36c1755f2c8415f66"

"File name of the C library on this platform."
const CORE_LIBRARY_NAME = Sys.iswindows() ? "celerisroute_c.dll" :
                          Sys.isapple() ? "libcelerisroute_c.dylib" : "libcelerisroute_c.so"

# deps/build.jl builds in the package's scratch space of the first depot,
# one directory per core commit.
core_build_directory(depot::AbstractString = first(DEPOT_PATH)) =
    joinpath(depot, "scratchspaces", "4b0d049b-e5c1-4714-a87a-8274559d33e2", "core-" * CORE_COMMIT[1:12])

core_built_library(depot::AbstractString = first(DEPOT_PATH)) =
    joinpath(core_build_directory(depot), "lib", CORE_LIBRARY_NAME)
