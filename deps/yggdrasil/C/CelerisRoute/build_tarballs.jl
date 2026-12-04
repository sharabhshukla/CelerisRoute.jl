# BinaryBuilder recipe for CelerisRoute_jll: the C ABI library of the
# CelerisRoute C++20 core (https://github.com/sharabhshukla/CelerisRoute).
#
# Meant for Yggdrasil at C/CelerisRoute/build_tarballs.jl. To build it locally
# for the host platform from a checkout instead of the tagged release:
#
#     CELERISROUTE_SOURCE=/path/to/CelerisRoute julia build_tarballs.jl --debug --verbose
#
# and to deploy a JLL package into ~/.julia/dev for testing CelerisRoute.jl:
#
#     CELERISROUTE_SOURCE=/path/to/CelerisRoute julia build_tarballs.jl --deploy=local

using BinaryBuilder, Pkg

name = "CelerisRoute"
version = v"0.1.0"

# The release that contains the C ABI (ABI version 1). Update the commit when
# the C++ repository tags it.
const RELEASE_COMMIT = "a49e398c37ba23a64f35aad36c1755f2c8415f66"

sources = if haskey(ENV, "CELERISROUTE_SOURCE")
    Any[DirectorySource(ENV["CELERISROUTE_SOURCE"]; target = "CelerisRoute")]
else
    Any[GitSource("https://github.com/sharabhshukla/CelerisRoute.git", RELEASE_COMMIT)]
end

# C++20 with <shared_mutex> and <span> needs a newer SDK than the default on
# x86_64 macOS.
push!(sources,
      ArchiveSource("https://github.com/phracker/MacOSX-SDKs/releases/download/10.15/MacOSX10.15.sdk.tar.xz",
                    "2408d07df7f324d3beea818585a6d990ba99587c218a3969f924dfcc4de93b62"))

script = raw"""
if [[ "${target}" == x86_64-apple-darwin* ]]; then
    pushd ${WORKSPACE}/srcdir/MacOSX10.*.sdk
    rm -rf /opt/${target}/${target}/sys-root/System
    cp -ra usr/* "/opt/${target}/${target}/sys-root/usr/."
    cp -ra System "/opt/${target}/${target}/sys-root/."
    export MACOSX_DEPLOYMENT_TARGET=10.15
    popd
fi

cd ${WORKSPACE}/srcdir/CelerisRoute*

# Only header-only Boost is used (Boost.Graph); boost_jll provides the headers.
cmake -S . -B build \
    -DCMAKE_INSTALL_PREFIX=${prefix} \
    -DCMAKE_TOOLCHAIN_FILE=${CMAKE_TARGET_TOOLCHAIN} \
    -DCMAKE_BUILD_TYPE=Release \
    -DCELERISROUTE_BUILD_PYTHON=OFF \
    -DCELERISROUTE_BUILD_CAPI=ON \
    -DCELERISROUTE_WITH_TBB=OFF \
    -DBUILD_TESTING=OFF \
    -DBOOST_ROOT=${prefix}
cmake --build build --parallel ${nproc}
cmake --install build
"""

# Linux (glibc and musl) x86_64 and aarch64, macOS x86_64 and aarch64,
# Windows x86_64. The C ABI exposes no C++ types, but the library links
# libstdc++, so the C++ string ABI is part of the platform.
platforms = filter(supported_platforms()) do p
    (Sys.islinux(p) && arch(p) in ("x86_64", "aarch64")) ||
        (Sys.isapple(p) && arch(p) in ("x86_64", "aarch64")) ||
        (Sys.iswindows(p) && arch(p) == "x86_64")
end
platforms = expand_cxxstring_abis(platforms)

products = [
    LibraryProduct("libcelerisroute_c", :libcelerisroute_c),
]

dependencies = [
    BuildDependency(PackageSpec(name = "boost_jll", version = v"1.79.0")),
    # libstdc++ and libgcc_s on the platforms where the system ones may be too old.
    Dependency(PackageSpec(name = "CompilerSupportLibraries_jll",
                           uuid = "e66e0078-7015-5450-92f7-15fbd957f2ae")),
]

# GCC 10 compiles the core (checked: GCC 10.2.0 for x86_64-linux-gnu-cxx11);
# see PROGRESS.md of CelerisRoute.jl for the versions tried.
build_tarballs(ARGS, name, version, sources, script, platforms, products, dependencies;
               julia_compat = "1.10", preferred_gcc_version = v"10")
