# Loading the native library and calling it.
#
# The library is found at load time, in this order:
#   1. the preference `libcelerisroute_path` (set_library_path!, or
#      deps/build_local.jl, which writes LocalPreferences.toml);
#   2. `CelerisRoute_jll.libcelerisroute_c` when CelerisRoute_jll is installed;
#   3. the library deps/build.jl built from the pinned C++ commit when Pkg
#      installed the package (src/core_source.jl).
#
# Every C function is called through a pointer looked up once in __init__.
# Calls go through `@cr`, which also checks the returned status and turns a
# failure into a typed Julia exception.

"ABI version of the C library this package was written against."
const ABI_VERSION = Int32(1)

"Package id of the binary package, used once it is installed."
const JLL = Base.PkgId(Base.UUID("c2bfaf4a-8451-5ecc-9e1c-bfc2f7ee0b07"), "CelerisRoute_jll")

const PREFERENCE = "libcelerisroute_path"

# Path of the library in use ("" until __init__ found one).
const libcelerisroute = Ref{String}("")
const _library_handle = Ref{Ptr{Cvoid}}(C_NULL)

# Every function name used by `@cr`, registered while this module is defined,
# and its address in the loaded library, filled by __init__.
const _SYMBOLS = Symbol[]
const _POINTERS = Ptr{Cvoid}[]

function _symbol_index(name::Symbol)
    index = findfirst(==(name), _SYMBOLS)
    index === nothing || return index
    push!(_SYMBOLS, name)
    return length(_SYMBOLS)
end

@inline function _pointer(index::Int)
    pointers = _POINTERS
    if index <= length(pointers)
        pointer = @inbounds pointers[index]
        pointer == C_NULL || return pointer
    end
    return _late_pointer(index)
end

# A name first used after __init__ (a call expanded at run time).
const _late_lock = ReentrantLock()

@noinline function _late_pointer(index::Int)
    _library_handle[] == C_NULL &&
        throw(ErrorException("the CelerisRoute native library is not loaded: " * _load_problem[]))
    lock(_late_lock) do
        length(_POINTERS) < length(_SYMBOLS) && append!(_POINTERS, fill(C_NULL, length(_SYMBOLS) - length(_POINTERS)))
        _POINTERS[index] = Libdl.dlsym(_library_handle[], _SYMBOLS[index])
        return _POINTERS[index]
    end
end

const _load_problem = Ref{String}("it was not found")

const _GC_SAFE = VERSION >= v"1.12"

"""
    @cr function_name(arg::Type, ...)::ReturnType
    @cr long function_name(arg::Type, ...)::ReturnType

Call a `cr_` function of the native library through its cached address. A
call whose return type is `Int32` is checked: a nonzero status throws the
matching Julia exception with the library's message. `long` marks a call that
may run for a long time; on Julia 1.12 and later it is made with
`gc_safe = true`, so garbage collection on other threads need not wait for it.
"""
macro cr(expr)
    return _cr(expr, false)
end

macro cr(long, expr)
    long === :long || throw(ArgumentError("@cr: expected `long`, got $long"))
    return _cr(expr, true)
end

function _cr(expr, long::Bool)
    (expr isa Expr && expr.head === :(::)) ||
        throw(ArgumentError("@cr needs a return type: @cr f(args...)::T"))
    call, rettype = expr.args
    name = call.args[1]::Symbol
    index = _symbol_index(name)
    target = Expr(:call, Expr(:$, :($(GlobalRef(@__MODULE__, :_pointer))($index))),
                  call.args[2:end]...)
    ccall_expr = if long && _GC_SAFE
        Expr(:macrocall, Symbol("@ccall"), LineNumberNode(0), :(gc_safe = true),
             Expr(:(::), target, rettype))
    else
        Expr(:macrocall, Symbol("@ccall"), LineNumberNode(0), Expr(:(::), target, rettype))
    end
    if rettype === :Int32 && startswith(String(name), "cr_") && name ∉ _UNCHECKED
        return esc(:($(GlobalRef(@__MODULE__, :_check))($ccall_expr)))
    end
    return esc(ccall_expr)
end

# Int32-returning functions that return a value rather than a status.
const _UNCHECKED = (:cr_abi_version, :cr_tbb_available)

# ------------------------------------------------------------------ errors

const _LAST_ERROR = _symbol_index(:cr_last_error)

@inline _check(status::Int32) = status == 0 ? nothing : _throw_status(status)

@noinline function _throw_status(status::Int32)
    message = unsafe_string(@ccall $(_pointer(_LAST_ERROR))()::Cstring)
    status == 1 && throw(ArgumentError(message))
    status == 2 && throw(CyclicGraphError(message, Int[]))
    status == 3 && throw(ConfigurationError(message))
    status == 4 && throw(NotImplementedError(message))
    throw(NativeError(status, message))
end

# ------------------------------------------------------------------ loading

"""
    set_library_path!(path)
    set_library_path!(nothing)

Use the native library at `path` instead of the one from `CelerisRoute_jll`,
or go back to the default with `nothing`. Stored as the preference
`$PREFERENCE` in the active project's `LocalPreferences.toml`; takes effect
after Julia restarts. `deps/build_local.jl` builds the library from a checkout
of the C++ repository and calls this for you.
"""
function set_library_path!(path::Union{AbstractString,Nothing})
    if path === nothing
        Preferences.delete_preferences!(@__MODULE__, PREFERENCE; force = true)
    else
        isfile(path) || throw(ArgumentError("no file at $path"))
        Preferences.set_preferences!(@__MODULE__, PREFERENCE => abspath(path); force = true)
    end
    @info "CelerisRoute: library path preference updated; restart Julia to use it."
    return nothing
end

"Path of the native library in use."
library_path() = libcelerisroute[]

function _find_library()
    path = Preferences.load_preference(@__MODULE__, PREFERENCE, nothing)
    if path !== nothing
        isfile(path) || error("""
            the preference $PREFERENCE points to $path, which does not exist.
            Rebuild it with deps/build_local.jl, or reset it with
            CelerisRoute.set_library_path!(nothing).""")
        return String(path)
    end
    if Base.locate_package(JLL) !== nothing
        jll = Base.require(JLL)
        return String(getproperty(jll, :libcelerisroute_c_path))
    end
    for depot in DEPOT_PATH
        path = core_built_library(depot)
        isfile(path) && return path
    end
    error("""
        no native library found. The preference $PREFERENCE is not set,
        CelerisRoute_jll is not installed, and no library was built by Pkg.
        Build it with `import Pkg; Pkg.build("CelerisRoute")` (needs CMake and a
        C++20 compiler; the log is in the package's deps/build.log), or from a
        checkout of $CORE_REPOSITORY with

            julia deps/build_local.jl /path/to/CelerisRoute

        or point to an existing build with CelerisRoute.set_library_path!(path).""")
end

"""
    check_abi_version(found)

Throw an error unless the native library's ABI version `found` is the one
this package was written for.
"""
function check_abi_version(found::Integer)
    found == ABI_VERSION && return nothing
    error("""
        the native library $(libcelerisroute[]) has ABI version $found, but this
        version of CelerisRoute.jl needs ABI version $ABI_VERSION. Install the
        matching CelerisRoute_jll, or rebuild the library with
        `Pkg.build("CelerisRoute")` (deps/build.jl builds commit $(CORE_COMMIT[1:12])).""")
end

function _load_library()
    path = _find_library()
    handle = Libdl.dlopen(path; throw_error = true)
    libcelerisroute[] = path
    _library_handle[] = handle
    version = Libdl.dlsym(handle, :cr_abi_version; throw_error = false)
    version === nothing && error("$path is not a CelerisRoute C library (no cr_abi_version)")
    check_abi_version(ccall(version, Int32, ()))
    resize!(_POINTERS, length(_SYMBOLS))
    for (i, name) in enumerate(_SYMBOLS)
        pointer = Libdl.dlsym(handle, name; throw_error = false)
        pointer === nothing && error("$path has no function $name; is it older than this package?")
        _POINTERS[i] = pointer
    end
    return nothing
end
