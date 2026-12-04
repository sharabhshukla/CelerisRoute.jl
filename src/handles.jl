# Native handles. Every object that owns a C handle keeps it in a `ptr` field,
# frees it in a finalizer, and offers `close` for deterministic release.
# Calls that pass a handle are wrapped in GC.@preserve by the caller, so the
# owning object cannot be finalized while native code uses it.

"""
    close(x)

Release the native memory of a `Graph`, `Network`, `PricingEngine` or
`PricingFleet` now instead of when the garbage collector finalizes it. The
object cannot be used afterwards. Networks share their topology with the
engines and fleets built on them, which stay usable.
"""
function _close!(x, free::Symbol)
    p = x.ptr
    x.ptr = C_NULL
    p == C_NULL || _free(free, p)
    return nothing
end

# Called by finalizers too, so it must not throw or yield.
function _free(free::Symbol, p::Ptr{Cvoid})
    index = _symbol_index_known(free)
    index == 0 && return nothing
    pointer = index <= length(_POINTERS) ? _POINTERS[index] : C_NULL
    pointer == C_NULL || ccall(pointer, Cvoid, (Ptr{Cvoid},), p)
    return nothing
end

_symbol_index_known(name::Symbol) = something(findfirst(==(name), _SYMBOLS), 0)

# Register the free functions while the module is defined, so _free never has
# to look one up at run time.
foreach(_symbol_index, (:cr_builder_free, :cr_network_free, :cr_engine_free, :cr_fleet_free,
                        :cr_solution_free, :cr_pricing_result_free, :cr_fleet_result_free,
                        :cr_vessel_result_free))

@inline function _handle(x)
    p = x.ptr
    p == C_NULL && throw(ArgumentError("this $(nameof(typeof(x))) has been closed"))
    return p
end

# Runs `body(handle)` on a fresh result handle and frees it afterwards.
function _with_result(body, free::Symbol, out::Ref{Ptr{Cvoid}})
    try
        return body(out[])
    finally
        _free(free, out[])
    end
end

# Copies of native arrays. Results are copied out of their handles so that no
# Julia array ever points into freed native memory.
_copy_array(::Type{T}, data::Ptr, len::Integer) where {T} =
    len == 0 ? T[] : copy(unsafe_wrap(Array, Ptr{T}(data), Int(len)))

# The same, shifted from 0-based ids to 1-based ones.
function _copy_ids(data::Ptr{T}, len::Integer) where {T<:Integer}
    out = Vector{Int}(undef, len)
    len == 0 && return out
    source = unsafe_wrap(Array, data, Int(len))
    @inbounds for i in eachindex(out)
        out[i] = Int(source[i]) + 1
    end
    return out
end

function _array_out(f, ::Type{T}) where {T}
    data = Ref{Ptr{T}}(C_NULL)
    len = Ref{Csize_t}(0)
    f(data, len)
    return data[], Int(len[])
end
