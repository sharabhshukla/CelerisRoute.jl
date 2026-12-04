# Named, multidimensional state spaces with deterministic integer ids.
#
# A StateSpace is the Cartesian product of named dimensions, e.g. day × port
# × cargo. Every state has a dense integer id: its mixed-radix position with
# the last dimension varying fastest (as in the Python package), plus one,
# because vertex ids are 1-based in Julia. The product itself is never
# materialised.

struct Dimension
    name::Symbol
    values::AbstractVector
    # Position (0-based) of every value; empty for integer ranges, whose
    # lookups are arithmetic.
    lookup::Dict{Any,Int}
    range::Union{Nothing,AbstractRange{<:Integer}}
end

_preview(values) = join((repr(v) for v in Iterators.take(values, 6)), ", ") *
                   (length(values) > 6 ? ", ... ($(length(values)) values)" : "")

function Dimension(name::Symbol, values)
    if values isa AbstractString || values isa Symbol
        throw(ArgumentError("dimension $name must be a collection of values, got the single value " *
                            "$(repr(values)); wrap it in a vector to make it one value"))
    end
    if values isa AbstractRange{<:Integer}
        isempty(values) && throw(ArgumentError("dimension $name is empty; every dimension needs a value"))
        return Dimension(name, values, Dict{Any,Int}(), values)
    end
    collected = collect(values)
    collected isa AbstractVector ||
        throw(ArgumentError("dimension $name: the values must form a vector, got $(typeof(values))"))
    isempty(collected) && throw(ArgumentError("dimension $name is empty; every dimension needs a value"))
    lookup = Dict{Any,Int}()
    for (position, value) in enumerate(collected)
        if value isa AbstractFloat && isnan(value)
            throw(ArgumentError("dimension $name: NaN cannot be used as a state value"))
        end
        known = get(lookup, value, nothing)
        if known !== nothing
            throw(ArgumentError("dimension $name contains a duplicate: $(repr(value)) at position " *
                                "$position equals $(repr(collected[known + 1])) at position $(known + 1)"))
        end
        lookup[value] = position - 1
    end
    return Dimension(name, collected, lookup, nothing)
end

Base.length(d::Dimension) = length(d.values)

_invalid(d::Dimension, value) = InvalidStateError(
    "$(repr(value)) is not a value of dimension $(d.name) (valid: $(_preview(d.values)))")

# 0-based position of a value.
function _index(d::Dimension, value)
    r = d.range
    if r !== nothing
        if value isa Integer && !(value isa Bool)
            offset = value - first(r)
            position, remainder = divrem(offset, step(r))
            (remainder == 0 && 0 <= position < length(r)) && return Int(position)
        end
        throw(_invalid(d, value))
    end
    position = get(d.lookup, value, nothing)
    position === nothing && throw(_invalid(d, value))
    return position
end

_value(d::Dimension, position::Integer) = d.values[position + 1]

"""
    StateSpace(; name = values, ...)
    StateSpace(name => values, ...)

The Cartesian product of named dimensions; every combination is one vertex.

    states = StateSpace(day = 1:30, port = ["Dubai", "Mumbai", "Singapore"], cargo = ["empty", "full"])
    length(states)                                    # 180
    id(states, (4, "Mumbai", "full"))                 # 22
    id(states; day = 4, port = "Mumbai", cargo = "full")
    decode(states, 22)                                # (4, "Mumbai", "full")

Values may be any objects usable as dictionary keys and must be distinct
within a dimension under `isequal` (so `1` and `1.0` count as duplicates).
NaN is rejected. Ranges of integers are kept symbolic.

A state is a `Tuple` in dimension order, or a `NamedTuple`. Its **id is
1-based**: the mixed-radix position with the *last* dimension varying
fastest, plus one. That is the Python package's id plus one, and it depends
only on the order of dimensions and values, so it is stable across runs.
"""
struct StateSpace
    dimensions::Vector{Dimension}
    by_name::Dict{Symbol,Int}
    strides::Vector{Int}
    size::Int
end

StateSpace(; dimensions...) = _state_space(Tuple(pairs(dimensions)))
StateSpace(items::Pair...) = _state_space(items)

function _state_space(items)
    isempty(items) &&
        throw(ArgumentError("a StateSpace needs at least one dimension, e.g. StateSpace(day = 1:5)"))
    dims = Dimension[]
    by_name = Dict{Symbol,Int}()
    for (name, values) in items
        key = Symbol(name)
        isempty(String(key)) && throw(ArgumentError("dimension names must be nonempty"))
        haskey(by_name, key) && throw(ArgumentError("dimension $key is defined more than once"))
        by_name[key] = length(dims) + 1
        push!(dims, Dimension(key, values))
    end
    strides = ones(Int, length(dims))
    for i in length(dims)-1:-1:1
        strides[i] = Base.checked_mul(strides[i+1], length(dims[i+1]))
    end
    total = Base.checked_mul(strides[1], length(dims[1]))
    return StateSpace(dims, by_name, strides, total)
end

"""
    dimension_names(states) -> Tuple{Vararg{Symbol}}

Dimension names in definition order.
"""
dimension_names(s::StateSpace) = Tuple(d.name for d in s.dimensions)

"""
    dimensions(states) -> NamedTuple

The values of every dimension (vectors, or ranges where ranges were given).
"""
dimensions(s::StateSpace) = NamedTuple{dimension_names(s)}(Tuple(d.values for d in s.dimensions))

"""
    shape(states) -> Tuple{Vararg{Int}}

Number of values per dimension. `size(states)` is the same; `length(states)`
is the total number of states (Python's `states.size`).
"""
shape(s::StateSpace) = Tuple(length(d) for d in s.dimensions)
Base.size(s::StateSpace) = shape(s)
Base.length(s::StateSpace) = s.size

function Base.show(io::IO, s::StateSpace)
    print(io, "StateSpace(", join(("$(d.name)=$(length(d))" for d in s.dimensions), ", "),
          "; size=", s.size, ")")
end

function Base.:(==)(a::StateSpace, b::StateSpace)
    dimension_names(a) == dimension_names(b) &&
        all(isequal(collect(x.values), collect(y.values)) for (x, y) in zip(a.dimensions, b.dimensions))
end

# ------------------------------------------------------------------ encode

function _components(s::StateSpace, state::NamedTuple)
    names = keys(state)
    if length(names) != length(s.dimensions) || any(n -> !haskey(s.by_name, n), names)
        missing_names = [d.name for d in s.dimensions if !(d.name in names)]
        unknown = [n for n in names if !haskey(s.by_name, n)]
        details = String[]
        isempty(missing_names) || push!(details, "missing $(missing_names)")
        isempty(unknown) || push!(details, "unknown $(unknown)")
        throw(InvalidStateError("a state needs exactly the dimensions $(collect(dimension_names(s))): " *
                                join(details, ", ")))
    end
    return Tuple(state[d.name] for d in s.dimensions)
end

function _components(s::StateSpace, state::Tuple)
    length(state) == length(s.dimensions) && return state
    throw(InvalidStateError("state $(repr(state)) has $(length(state)) components, expected " *
                            "$(length(s.dimensions)) ($(join(dimension_names(s), ", ")))"))
end

_components(s::StateSpace, state::AbstractDict) =
    _components(s, NamedTuple{Tuple(Symbol(k) for k in keys(state))}(Tuple(values(state))))

_components(s::StateSpace, state) = throw(ArgumentError(
    "a state must be a Tuple with one component per dimension ($(join(dimension_names(s), ", "))), " *
    "got $(typeof(state))"))

"""
    id(states, state) -> Int
    id(states; dimension = value, ...) -> Int

The (1-based) id of one state, given as a `Tuple` in dimension order, a
`NamedTuple`, or keyword arguments. Throws `InvalidStateError` for a state
outside the space.
"""
function id(s::StateSpace, state)
    components = _components(s, state)
    total = 0
    for (d, stride, value) in zip(s.dimensions, s.strides, components)
        total += _index(d, value) * stride
    end
    return total + 1
end

function id(s::StateSpace; named...)
    isempty(named) && throw(ArgumentError(
        "no state given; pass a tuple like id(states, (...)) or one keyword per dimension " *
        "($(join(dimension_names(s), ", ")))"))
    return id(s, NamedTuple(named))
end

# Positions of a column of values, broadcastable.
_positions(d::Dimension, column::AbstractArray) = map(v -> _index(d, v), column)
_positions(d::Dimension, column) = _index(d, column)

"""
    ids(states, columns...) -> Vector{Int}
    ids(states; dimension = column, ...) -> Vector{Int}

Ids of many states at once: one vector of values per dimension, in dimension
order or by name. A single value is broadcast against the others.

    ids(states; day = 1:29, port = "Dubai", cargo = "full")
"""
function ids(s::StateSpace, columns...)
    length(columns) == length(s.dimensions) || throw(InvalidStateError(
        "ids needs one column per dimension ($(join(dimension_names(s), ", "))), got $(length(columns))"))
    positions = map(_positions, s.dimensions, columns)
    total = broadcast((p...) -> 1 + sum(p .* Tuple(s.strides)), positions...)
    return total isa Integer ? [total] : vec(collect(Int, total))
end

function ids(s::StateSpace; named...)
    names = keys(named)
    if length(names) != length(s.dimensions) || any(n -> !haskey(s.by_name, n), names)
        throw(InvalidStateError("ids needs exactly the dimensions $(collect(dimension_names(s))), " *
                                "got $(collect(names))"))
    end
    return ids(s, (named[d.name] for d in s.dimensions)...)
end

Base.in(state, s::StateSpace) = try
    id(s, state)
    true
catch error
    error isa Union{InvalidStateError,ArgumentError} || rethrow()
    false
end

# ------------------------------------------------------------------ decode

"""
    decode(states, id) -> Tuple

The state (a tuple of dimension values) with the given 1-based id.
"""
function decode(s::StateSpace, state_id::Integer)
    1 <= state_id <= s.size || throw(InvalidStateError("state id $state_id is outside [1, $(s.size)]"))
    remainder = Int(state_id) - 1
    return Tuple(begin
        position, remainder = divrem(remainder, stride)
        _value(d, position)
    end for (d, stride) in zip(s.dimensions, s.strides))
end

"""
    decode_many(states, ids) -> Vector{Tuple}

States for a vector of ids, in the same order.
"""
decode_many(s::StateSpace, state_ids) = [decode(s, i) for i in state_ids]

Base.iterate(s::StateSpace, i::Int = 1) = i > s.size ? nothing : (decode(s, i), i + 1)
Base.eltype(::Type{StateSpace}) = Tuple
