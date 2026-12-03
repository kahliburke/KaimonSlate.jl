# Values that cross between people's workers (collab_peer.jl): data only. Another person's bytes never
# reach the deserializer, which builds any type it is told to and can run code doing so. This format
# names its types from a fixed list, so decoding builds nothing but plain data: numbers, characters,
# dates, strings, symbols, arrays, tuples, named tuples, pairs, dicts, sets, ranges, and data frames
# when DataFrames is loaded on both sides.
module PlainData

import Dates

const MAGIC = Vector{UInt8}("SLPD1")
"How deeply values may nest."
const MAX_DEPTH = 64

const SCALARS = DataType[Bool, Int8, Int16, Int32, Int64, Int128, UInt8, UInt16, UInt32, UInt64, UInt128,
                         Float16, Float32, Float64, ComplexF16, ComplexF32, ComplexF64, Char,
                         Dates.Date, Dates.DateTime, Dates.Time,
                         Complex{Int64}, Complex{Int32}, Rational{Int64}, Rational{Int32}]
const SCALAR_CODE = Dict{DataType,UInt8}(T => UInt8(i) for (i, T) in enumerate(SCALARS))

# Type descriptors: the element types of arrays, dicts and sets.
const T_SCALAR, T_STRING, T_SYMBOL, T_NOTHING, T_MISSING, T_ANY, T_UNION, T_ARRAY, T_TUPLE, T_NAMED,
      T_DICT, T_PAIR = 0x01:0x0c
# Values.
const V_NOTHING, V_MISSING, V_SCALAR, V_STRING, V_SYMBOL, V_ARRAY, V_TUPLE, V_NAMED, V_DICT, V_PAIR,
      V_SET, V_RANGE, V_STEPRANGE, V_LINRANGE, V_FRAME = 0x01:0x0f

"A value of a type that does not cross: what it is, for the message."
struct Unsupported <: Exception
    what::String
end
Base.showerror(io::IO, e::Unsupported) = print(io, "values of type ", e.what, " do not travel between people's workers: ",
                                               "only plain data does (numbers, text, dates, arrays, tuples, dicts, data frames)")

# ── Writing ──────────────────────────────────────────────────────────────────────────────────────

w_len(io, n) = write(io, Int64(n))
w_str(io, s::AbstractString) = (b = codeunits(String(s)); w_len(io, length(b)); write(io, b))

function w_type(io, @nospecialize(T))
    if T isa DataType && haskey(SCALAR_CODE, T)
        write(io, T_SCALAR, SCALAR_CODE[T])
    elseif T === String
        write(io, T_STRING)
    elseif T === Symbol
        write(io, T_SYMBOL)
    elseif T === Nothing
        write(io, T_NOTHING)
    elseif T === Missing
        write(io, T_MISSING)
    elseif T === Any
        write(io, T_ANY)
    elseif T isa Union
        write(io, T_UNION); w_type(io, T.a); w_type(io, T.b)
    elseif T isa DataType && T <: Array && length(T.parameters) == 2 && T.parameters[2] isa Int
        write(io, T_ARRAY, UInt8(T.parameters[2])); w_type(io, T.parameters[1])
    elseif T isa DataType && T <: NamedTuple && length(T.parameters) == 2 && T.parameters[1] isa Tuple
        names, types = T.parameters
        write(io, T_NAMED); w_len(io, length(names))
        foreach(n -> w_str(io, String(n)), names)
        foreach(t -> w_type(io, t), types.parameters)
    elseif T isa DataType && T <: Tuple && !Base.isvarargtype(last((T.parameters..., Nothing)))
        write(io, T_TUPLE); w_len(io, length(T.parameters))
        foreach(t -> w_type(io, t), T.parameters)
    elseif T isa DataType && T <: Dict && length(T.parameters) == 2
        write(io, T_DICT); w_type(io, T.parameters[1]); w_type(io, T.parameters[2])
    elseif T isa DataType && T <: Pair && length(T.parameters) == 2
        write(io, T_PAIR); w_type(io, T.parameters[1]); w_type(io, T.parameters[2])
    else
        throw(Unsupported(string(T)))
    end
end

function w_value(io, @nospecialize(v), depth::Int = 0)
    depth > MAX_DEPTH && throw(Unsupported("nested more than $MAX_DEPTH deep"))
    T = typeof(v)
    if v === nothing
        write(io, V_NOTHING)
    elseif v === missing
        write(io, V_MISSING)
    elseif haskey(SCALAR_CODE, T)
        write(io, V_SCALAR, SCALAR_CODE[T]); write(io, Ref(v))
    elseif v isa String || v isa SubString{String}
        write(io, V_STRING); w_str(io, v)
    elseif v isa Symbol
        write(io, V_SYMBOL); w_str(io, String(v))
    elseif v isa UnitRange && haskey(SCALAR_CODE, eltype(v)) && eltype(v) <: Integer
        write(io, V_RANGE, SCALAR_CODE[eltype(v)]); write(io, Ref(first(v))); write(io, Ref(last(v)))
    elseif v isa StepRange && haskey(SCALAR_CODE, eltype(v)) && eltype(v) <: Integer && typeof(step(v)) === eltype(v)
        write(io, V_STEPRANGE, SCALAR_CODE[eltype(v)]); write(io, Ref(first(v))); write(io, Ref(step(v))); write(io, Ref(last(v)))
    elseif (v isa LinRange || v isa StepRangeLen) && eltype(v) === Float64
        write(io, V_LINRANGE); write(io, Float64(first(v))); write(io, Float64(last(v))); w_len(io, length(v))
    elseif v isa Array
        E = eltype(v)
        write(io, V_ARRAY); w_type(io, E); write(io, UInt8(ndims(v)))
        foreach(d -> w_len(io, d), size(v))
        if haskey(SCALAR_CODE, E)
            write(io, v)
        else
            for x in v
                w_value(io, x, depth + 1)
            end
        end
    elseif v isa NamedTuple
        write(io, V_NAMED); w_len(io, length(v))
        foreach(n -> w_str(io, String(n)), keys(v))
        foreach(x -> w_value(io, x, depth + 1), values(v))
    elseif v isa Tuple
        write(io, V_TUPLE); w_len(io, length(v))
        foreach(x -> w_value(io, x, depth + 1), v)
    elseif v isa Pair
        write(io, V_PAIR); w_value(io, v.first, depth + 1); w_value(io, v.second, depth + 1)
    elseif v isa Dict
        write(io, V_DICT); w_type(io, keytype(v)); w_type(io, valtype(v)); w_len(io, length(v))
        for (k, x) in v
            w_value(io, k, depth + 1); w_value(io, x, depth + 1)
        end
    elseif v isa Set
        write(io, V_SET); w_type(io, eltype(v)); w_len(io, length(v))
        foreach(x -> w_value(io, x, depth + 1), v)
    elseif v isa AbstractArray && !_is_frame(v)
        w_value(io, collect(v), depth)
    elseif _is_frame(v)
        cols = _frame_columns(v)
        write(io, V_FRAME); w_len(io, length(cols))
        for (n, c) in cols
            w_str(io, n); w_value(io, collect(c), depth + 1)
        end
    else
        throw(Unsupported(string(T)))
    end
    return nothing
end

"""
    encode(v) -> Vector{UInt8}

`v` as plain data, or an `Unsupported` error naming the type that does not cross.
"""
function encode(@nospecialize(v))
    io = IOBuffer()
    write(io, MAGIC)
    w_value(io, v)
    return take!(io)
end

# ── Reading ──────────────────────────────────────────────────────────────────────────────────────

struct Bad <: Exception
    why::String
end
Base.showerror(io::IO, e::Bad) = print(io, "the value sent is not plain data: ", e.why)

# A count of things each written in a byte or more, so no more than the bytes left.
function r_len(io)
    n = read(io, Int64)
    0 <= n <= bytesavailable(io) || throw(Bad("a length past the end of the data"))
    return Int(n)
end
function r_str(io)
    n = read(io, Int64)
    (0 <= n <= bytesavailable(io)) || throw(Bad("a string past the end of the data"))
    return String(read(io, n))
end
# A scalar as written: its bytes, whatever its type (Char and Dates types included).
r_bits(io, ::Type{T}) where {T} = (r = Ref{T}(); unsafe_read(io, r, sizeof(T)); r[])

function r_scalar_type(io)
    c = read(io, UInt8)
    1 <= c <= length(SCALARS) || throw(Bad("no scalar type $c"))
    return SCALARS[c]
end

function r_type(io, depth::Int = 0)
    depth > MAX_DEPTH && throw(Bad("types nested too deep"))
    t = read(io, UInt8)
    t == T_SCALAR && return r_scalar_type(io)
    t == T_STRING && return String
    t == T_SYMBOL && return Symbol
    t == T_NOTHING && return Nothing
    t == T_MISSING && return Missing
    t == T_ANY && return Any
    t == T_UNION && return Union{r_type(io, depth + 1), r_type(io, depth + 1)}
    if t == T_ARRAY
        n = Int(read(io, UInt8))
        return Array{r_type(io, depth + 1), n}
    elseif t == T_NAMED
        n = r_len(io)
        names = Tuple(Symbol(r_str(io)) for _ in 1:n)
        types = Tuple{(r_type(io, depth + 1) for _ in 1:n)...}
        return NamedTuple{names, types}
    elseif t == T_TUPLE
        n = r_len(io)
        return Tuple{(r_type(io, depth + 1) for _ in 1:n)...}
    elseif t == T_DICT
        return Dict{r_type(io, depth + 1), r_type(io, depth + 1)}
    elseif t == T_PAIR
        return Pair{r_type(io, depth + 1), r_type(io, depth + 1)}
    end
    throw(Bad("no type tag $t"))
end

function r_value(io, depth::Int = 0)
    depth > MAX_DEPTH && throw(Bad("values nested too deep"))
    t = read(io, UInt8)
    t == V_NOTHING && return nothing
    t == V_MISSING && return missing
    if t == V_SCALAR
        T = r_scalar_type(io)
        return r_bits(io, T)
    elseif t == V_STRING
        return r_str(io)
    elseif t == V_SYMBOL
        return Symbol(r_str(io))
    elseif t == V_RANGE
        T = r_scalar_type(io)
        T <: Integer || throw(Bad("a range of $T"))
        return r_bits(io, T):r_bits(io, T)
    elseif t == V_STEPRANGE
        T = r_scalar_type(io)
        T <: Integer || throw(Bad("a range of $T"))
        a, s, b = r_bits(io, T), r_bits(io, T), r_bits(io, T)
        return a:s:b
    elseif t == V_LINRANGE
        a, b, n = read(io, Float64), read(io, Float64), read(io, Int64)
        0 <= n <= 2^40 || throw(Bad("a range of $n points"))
        return range(a, b; length = n)
    elseif t == V_ARRAY
        E = r_type(io, depth + 1)
        nd = Int(read(io, UInt8))
        dims = Tuple(read(io, Int64) for _ in 1:nd)
        n = try
            foldl(Base.checked_mul, dims; init = 1)
        catch
            throw(Bad("an array too large"))
        end
        all(>=(0), dims) || throw(Bad("an array with a negative size"))
        if haskey(SCALAR_CODE, E)
            n * sizeof(E) <= bytesavailable(io) || throw(Bad("an array past the end of the data"))
            a = Array{E}(undef, dims)
            read!(io, a)
            return a
        end
        n <= bytesavailable(io) || throw(Bad("an array past the end of the data"))
        a = Array{E}(undef, dims)
        for i in 1:n
            a[i] = _as(E, r_value(io, depth + 1))
        end
        return a
    elseif t == V_NAMED
        n = r_len(io)
        names = Tuple(Symbol(r_str(io)) for _ in 1:n)
        return NamedTuple{names}(Tuple(r_value(io, depth + 1) for _ in 1:n))
    elseif t == V_TUPLE
        n = r_len(io)
        return Tuple(r_value(io, depth + 1) for _ in 1:n)
    elseif t == V_PAIR
        return r_value(io, depth + 1) => r_value(io, depth + 1)
    elseif t == V_DICT
        K, V = r_type(io, depth + 1), r_type(io, depth + 1)
        n = r_len(io)
        d = Dict{K,V}()
        for _ in 1:n
            k = _as(K, r_value(io, depth + 1))
            d[k] = _as(V, r_value(io, depth + 1))
        end
        return d
    elseif t == V_SET
        E = r_type(io, depth + 1)
        n = r_len(io)
        return Set{E}(_as(E, r_value(io, depth + 1)) for _ in 1:n)
    elseif t == V_FRAME
        n = r_len(io)
        cols = [(r_str(io), r_value(io, depth + 1)) for _ in 1:n]
        all(c -> c[2] isa AbstractVector, cols) || throw(Bad("a data frame column that is not a vector"))
        return _make_frame(cols)
    end
    throw(Bad("no value tag $t"))
end

# A value read into a container of element type `E`: it must be one, as it was when written.
_as(::Type{E}, x) where {E} = x isa E ? x : throw(Bad("a $(typeof(x)) where a $E belongs"))

"""
    decode(bytes) -> value

The value `bytes` (from [`encode`](@ref)) holds. Builds only the types this format names; anything
else, or bytes that are not this format, throws.
"""
function decode(bytes::AbstractVector{UInt8})
    io = IOBuffer(bytes)
    length(bytes) >= length(MAGIC) && read(io, length(MAGIC)) == MAGIC || throw(Bad("it does not start as plain data does"))
    v = r_value(io)
    eof(io) || throw(Bad("bytes after the value"))
    return v
end

# ── Data frames, when DataFrames is loaded ───────────────────────────────────────────────────────

function _dataframes()
    for (k, m) in Base.loaded_modules
        k.name == "DataFrames" && return m
    end
    return nothing
end

function _is_frame(v)
    D = _dataframes()
    D === nothing && return false
    return v isa Base.invokelatest(getglobal, D, :DataFrame)
end

_frame_columns(v) = [(String(n), Base.invokelatest(getindex, v, !, n)) for n in Base.invokelatest(names, v)]

function _make_frame(cols)
    D = _dataframes()
    D === nothing && throw(Bad("a data frame, and DataFrames is not loaded on this worker"))
    ctor = Base.invokelatest(getglobal, D, :DataFrame)
    return Base.invokelatest(ctor, [Symbol(n) => c for (n, c) in cols]; copycols = false)
end

end # module PlainData
