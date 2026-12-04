# Resource declarations for resource-constrained shortest paths.

const SUPPORTED_SENSES = (:cumulative,)

"""
    Resource(name; upper = Inf, lower = 0.0, initial = 0.0, sense = :cumulative)

A quantity accumulated along a path and kept within `[lower, upper]`.

One kind of resource is supported, `sense = :cumulative`:

* a path starts with `initial` units;
* traversing an edge adds that edge's increment (`resources = (name = x,)` in
  [`add_edge!`](@ref)), which must be **nonnegative**;
* a path is feasible only if the running total stays `<= upper` after every
  edge.

Because increments are nonnegative and `lower <= initial` is required, the
lower bound can never be violated; it is accepted for symmetry and
validated, but a minimum consumption (`lower > initial`) is not expressible.

A resource with `upper = Inf` is accumulated and reported on solutions but
constrains nothing and adds no work to the solver.

Comparisons are exact: a path whose total equals `upper` is feasible. If
increments are not exactly representable (such as multiples of 0.1) and
paths can hit the limit exactly, add a little slack to `upper` or scale to
integers.

Other senses throw a [`NotImplementedError`](@ref).
"""
struct Resource
    name::Symbol
    lower::Float64
    upper::Float64
    initial::Float64
    sense::Symbol

    function Resource(name::Union{Symbol,AbstractString}; lower::Real = 0.0, upper::Real = Inf,
                      initial::Real = 0.0, sense::Union{Symbol,AbstractString} = :cumulative)
        key = Symbol(name)
        isempty(String(key)) && throw(ArgumentError("a resource name must be nonempty"))
        kind = Symbol(sense)
        kind in SUPPORTED_SENSES || throw(NotImplementedError(
            "resource $key: sense=$(repr(kind)) is not supported; this version implements only " *
            "$(collect(SUPPORTED_SENSES)) (additive, nonnegative increments, upper-bounded)"))
        for (field, value) in ((:lower, lower), (:upper, upper), (:initial, initial))
            value isa Bool && throw(ArgumentError("resource $key: $field must be a real number, got $value"))
            isnan(value) && throw(ArgumentError("resource $key: $field must not be NaN"))
        end
        isinf(initial) && throw(ArgumentError("resource $key: initial must be finite"))
        lower > upper && throw(ArgumentError("resource $key: lower ($lower) exceeds upper ($upper)"))
        lower <= initial <= upper || throw(ArgumentError(
            "resource $key: initial ($initial) must lie within [lower, upper] = [$lower, $upper]"))
        return new(key, Float64(lower), Float64(upper), Float64(initial), kind)
    end
end

"""
    is_constraining(resource) -> Bool

True when the resource has a finite upper bound, so it limits paths.
"""
is_constraining(r::Resource) = isfinite(r.upper)

function Base.show(io::IO, r::Resource)
    print(io, "Resource(", repr(r.name))
    r.upper == Inf || print(io, "; upper=", r.upper)
    r.lower == 0 || print(io, ", lower=", r.lower)
    r.initial == 0 || print(io, ", initial=", r.initial)
    print(io, ")")
end
