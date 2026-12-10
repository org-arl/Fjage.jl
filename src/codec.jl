_inreplyto(msg::Message) = getfield(msg, :inReplyTo)::Union{String,Nothing}
_messageid(msg::Message) = getfield(msg, :messageID)::String

struct _TypeFilter{T} end

_matches(::_TypeFilter{T}, @nospecialize(msg)) where T = msg isa T

function _describe(@nospecialize(ex))
  ex isa FjageError && return getfield(ex, :msg)::String
  ex isa Base.IOError && return "I/O error $(ex.code)"
  String(nameof(typeof(ex)))
end

function _later(f::F, seconds) where F
  timer = Timer(seconds)
  @async begin
    try
      wait(timer)
      f()
    catch
    end
  end
  timer
end

function _fromwire(::Type{T}, @nospecialize(v)) where T
  v isa Nothing && return _from(T, v)
  v isa Bool && return _from(T, v)
  v isa Int64 && return _from(T, v)
  v isa Float64 && return _from(T, v)
  v isa String && return _from(T, v)
  v isa Vector{Any} && return _from(T, v)
  v isa JsonObject && return _from(T, v)
  throw(ArgumentError("unsupported JSON value"))
end

@inline function _from(::Type{T}, v) where T
  v isa String && Symbol <: T && T !== Any && return Symbol(v)
  v isa T && return v
  _conv(Base.nonnothingtype(T), v)
end

@inline _conv(::Type{T}, v) where T = throw(ArgumentError("cannot convert JSON value"))
_conv(::Type{T}, v::Real) where {T<:Real} = convert(T, v)
_conv(::Type{AgentID}, v::String) = AgentID(v)
_conv(::Type{T}, ::Nothing) where {T<:AbstractFloat} = T(NaN)
_conv(::Type{Vector{T}}, v::Vector{Any}) where T = T[_fromwire(T, x) for x ∈ v]
_conv(::Type{Vector{T}}, v::JsonObject) where {T<:Real} = _b64array(T, v)
_conv(::Type{Vector{Complex{T}}}, v::Vector{Any}) where {T<:Real} = _complex(T[_fromwire(T, x) for x ∈ v])
_conv(::Type{Vector{Complex{T}}}, v::JsonObject) where {T<:Real} = _complex(_b64array(T, v))

function _conv(::Type{Dict{String,Any}}, v::JsonObject)
  d = Dict{String,Any}()
  for (k, x) ∈ v
    d[k] = x
  end
  d
end

_complex(v::Vector{T}) where T = Vector(reinterpret(Complex{T}, v))

_retype(::Type{T}, v::Vector{T}) where T = v
function _retype(::Type{T}, v::Vector{S}) where {T,S}
  T <: Integer && S <: Integer && sizeof(T) == sizeof(S) && return Vector{T}(reinterpret(T, v))
  T[x for x ∈ v]
end

function _b64array(::Type{T}, d::JsonObject) where T
  clazz = get(d, "clazz", nothing)
  data = get(d, "data", nothing)
  clazz isa String || throw(ArgumentError("bad array"))
  data isa String || throw(ArgumentError("bad array"))
  bytes = _b64read(data)
  clazz == "[B" && return _retype(T, Vector(reinterpret(Int8, bytes)))
  clazz == "[S" && return _retype(T, Vector(reinterpret(Int16, bytes)))
  clazz == "[I" && return _retype(T, Vector(reinterpret(Int32, bytes)))
  clazz == "[J" && return _retype(T, Vector(reinterpret(Int64, bytes)))
  clazz == "[F" && return _retype(T, Vector(reinterpret(Float32, bytes)))
  clazz == "[D" && return _retype(T, Vector(reinterpret(Float64, bytes)))
  throw(ArgumentError("bad array class"))
end

function _setwire!(msg, name::Symbol, ::Type{F}, @nospecialize(v)) where F
  try
    setfield!(msg, name, _fromwire(F, v))
  catch
    @warn "Error setting field $name"
  end
  nothing
end

@generated function _fillwire!(msg::T, data::JsonObject) where {T<:Message}
  sets = map(fieldnames(T), fieldtypes(T)) do name, F
    key = _jsonkey(name)
    :(haskey(data, $key) && _setwire!(msg, $(QuoteNode(name)), $F, data[$key]))
  end
  quote
    $(sets...)
    msg
  end
end

_inflate(::Type{Tuple{}}, clazz::String, data::JsonObject) = nothing
function _inflate(::Type{TT}, clazz::String, data::JsonObject) where {TT<:Tuple}
  T = Base.tuple_type_head(TT)
  clazz == classname(T) && return _fillwire!(T(), data)
  _inflate(Base.tuple_type_tail(TT), clazz, data)
end

const _B64CHARS = Vector{UInt8}("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

function _b64write(io::IOBuffer, bytes)
  n = length(bytes)
  i = 1
  while i ≤ n
    a = UInt32(bytes[i])
    b = i + 1 ≤ n ? UInt32(bytes[i+1]) : UInt32(0)
    c = i + 2 ≤ n ? UInt32(bytes[i+2]) : UInt32(0)
    w = (a << 16) | (b << 8) | c
    write(io, _B64CHARS[(w >> 18) + 1], _B64CHARS[((w >> 12) & 0x3f) + 1])
    write(io, i + 1 ≤ n ? _B64CHARS[((w >> 6) & 0x3f) + 1] : UInt8('='))
    write(io, i + 2 ≤ n ? _B64CHARS[(w & 0x3f) + 1] : UInt8('='))
    i += 3
  end
end

function _b64value(c::UInt8)
  UInt8('A') ≤ c ≤ UInt8('Z') && return UInt32(c - UInt8('A'))
  UInt8('a') ≤ c ≤ UInt8('z') && return UInt32(c - UInt8('a') + 26)
  UInt8('0') ≤ c ≤ UInt8('9') && return UInt32(c - UInt8('0') + 52)
  c == UInt8('+') && return UInt32(62)
  c == UInt8('/') && return UInt32(63)
  throw(ArgumentError("bad base64"))
end

function _b64read(s::String)
  src = codeunits(s)
  n = length(src)
  while n > 0 && src[n] == UInt8('=')
    n -= 1
  end
  out = Vector{UInt8}(undef, (n * 3) ÷ 4)
  acc = UInt32(0)
  bits = 0
  j = 0
  for i ∈ 1:n
    acc = (acc << 6) | _b64value(src[i])
    bits += 6
    if bits ≥ 8
      bits -= 8
      out[j += 1] = (acc >> bits) % UInt8
    end
  end
  out
end

const _B64Number = Union{Int8,UInt8,Int16,UInt16,Int32,UInt32,Int64,UInt64,Float32,Float64}

_b64class(::Type{<:Union{Int8,UInt8}}) = "[B"
_b64class(::Type{<:Union{Int16,UInt16}}) = "[S"
_b64class(::Type{<:Union{Int32,UInt32}}) = "[I"
_b64class(::Type{<:Union{Int64,UInt64}}) = "[J"
_b64class(::Type{Float32}) = "[F"
_b64class(::Type{Float64}) = "[D"

_skipped(v) = false
_skipped(::Nothing) = true
_skipped(v::AbstractFloat) = isnan(v)

function _writevalue(io::IOBuffer, v::Vector{T}) where {T<:_B64Number}
  print(io, "{\"clazz\":\"", _b64class(T), "\",\"data\":\"")
  _b64write(io, reinterpret(UInt8, v))
  print(io, "\"}")
end

_writevalue(io::IOBuffer, v::AgentID) = JSON.json(io, getfield(v, :istopic) ? "#" * getfield(v, :name) : getfield(v, :name))
_writevalue(io::IOBuffer, v::Symbol) = JSON.json(io, String(v))
_writevalue(io::IOBuffer, v) = JSON.json(io, v)

function _writevalue(io::IOBuffer, v::Vector{Any})
  print(io, '[')
  for (i, x) ∈ pairs(v)
    i == 1 || print(io, ',')
    _writeany(io, x)
  end
  print(io, ']')
end

function _writevalue(io::IOBuffer, v::Vector{Dict{String,Any}})
  print(io, '[')
  for (i, x) ∈ pairs(v)
    i == 1 || print(io, ',')
    _writevalue(io, x)
  end
  print(io, ']')
end

function _writevalue(io::IOBuffer, v::Dict{String,Any})
  print(io, '{')
  first = true
  for (k, x) ∈ v
    first || print(io, ',')
    first = false
    JSON.json(io, k)
    print(io, ':')
    _writeany(io, x)
  end
  print(io, '}')
end

function _writeany(io::IOBuffer, @nospecialize(v))
  v isa Nothing && return print(io, "null")
  v isa Bool && return _writevalue(io, v)
  v isa Int64 && return _writevalue(io, v)
  v isa Int32 && return _writevalue(io, v)
  v isa Float64 && return _writevalue(io, v)
  v isa Float32 && return _writevalue(io, v)
  v isa String && return _writevalue(io, v)
  v isa Symbol && return _writevalue(io, v)
  v isa AgentID && return _writevalue(io, v)
  v isa Vector{String} && return _writevalue(io, v)
  v isa Vector{Float64} && return _writevalue(io, v)
  v isa Vector{Float32} && return _writevalue(io, v)
  v isa Vector{Int64} && return _writevalue(io, v)
  v isa Vector{Int32} && return _writevalue(io, v)
  v isa Vector{UInt8} && return _writevalue(io, v)
  v isa Vector{Any} && return _writevalue(io, v)
  v isa Dict{String,Any} && return _writevalue(io, v)
  throw(ArgumentError("unsupported value in a field of any type"))
end

function _writefield(io::IOBuffer, key::String, v, first::Bool)
  _skipped(v) && return first
  first || print(io, ',')
  print(io, '"', key, "\":")
  _writevalue(io, v)
  false
end

function _writefield(io::IOBuffer, key::String, v::Vector{Complex{T}}, first::Bool) where {T<:_B64Number}
  first = _writefield(io, key, Vector(reinterpret(T, v)), first)
  _writefield(io, key * "__isComplex", true, first)
end

function _writeanyfield(io::IOBuffer, key::String, @nospecialize(v), first::Bool)
  v === nothing && return first
  v isa Float64 && isnan(v) && return first
  v isa Float32 && isnan(v) && return first
  first || print(io, ',')
  print(io, '"', key, "\":")
  _writeany(io, v)
  false
end

_istyped(F) = isconcretetype(F) || (F isa Union && _istyped(F.a) && _istyped(F.b))

@generated function _encode(io::IOBuffer, msg::T) where {T<:Message}
  puts = map(fieldnames(T), fieldtypes(T)) do name, F
    writer = _istyped(F) ? :_writefield : :_writeanyfield
    :(first = $writer(io, $(_jsonkey(name)), getfield(msg, $(QuoteNode(name))), first))
  end
  quote
    print(io, "{\"clazz\":\"", classname(msg), "\",\"data\":{")
    first = true
    $(puts...)
    print(io, "}}")
  end
end
