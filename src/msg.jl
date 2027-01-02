export Performative, Message, BareMessage, GenericMessage, @message, registermessage, classname, clone, ParameterReq, ParameterRsp, set!

# global variables
const _messageclasses = Dict{String,DataType}()
const _messageclasses_lock = ReentrantLock()

_setmessageclass(classname, T) = @lock _messageclasses_lock _messageclasses[classname] = T
const _idrng = Ref{Xoshiro}()
const _idlock = ReentrantLock()

_newid() = string(@lock _idlock uuid4(_idrng[]))

"An action represented by a message."
module Performative
  const REQUEST = :REQUEST
  const AGREE = :AGREE
  const REFUSE = :REFUSE
  const FAILURE = :FAILURE
  const INFORM = :INFORM
  const CONFIRM = :CONFIRM
  const DISCONFIRM = :DISCONFIRM
  const QUERY_IF = :QUERY_IF
  const NOT_UNDERSTOOD = :NOT_UNDERSTOOD
  const CFP = :CFP
  const PROPOSE = :PROPOSE
  const CANCEL = :CANCEL
end

"Base class for messages transmitted by one agent to another."
abstract type Message <: AbstractDict{Symbol,Any} end

"""
    classname(msg::Message)

Return the fully qualified class name of a message.
"""
function classname end

include("kwdef.jl")

function _message(classname, perf, sdef)
  if @capture(sdef, struct T_ <: P_ fields__ end)
    if T == P
      extra2 = :( Fjage.classname(::Type{$(T)}) = $(classname) )
      T = Symbol("_Concrete" * string(T))
      extra1 = :( $(P)(; kwargs...) = $(T)(; kwargs...) )
    else
      extra1 = :()
      extra2 = :()
    end
    T = esc(T)
    P = esc(P)
    fields .= esc.(fields)
    extra1 = esc(extra1)
    extra2 = esc(extra2)
    push!(fields, :(messageID::String = _newid()))
    push!(fields, :(performative::Symbol = $perf))
    push!(fields, :(sender::Union{AgentID,Nothing} = nothing))
    push!(fields, :(recipient::Union{AgentID,Nothing} = nothing))
    push!(fields, :(inReplyTo::Union{String,Nothing} = nothing))
    push!(fields, :(sentAt::Int64 = 0))
    quote
      @kwdef mutable struct $(T) <: $(P); $(fields...); end
      Fjage.classname(::Type{$(T)}) = $(classname)
      Fjage.classname(::$(T)) = $(classname)
      Fjage._setmessageclass($(classname), $(T))
      $extra1
      $extra2
    end
  elseif @capture(sdef, struct T_ fields__ end)
    T = esc(T)
    fields .= esc.(fields)
    push!(fields, :(messageID::String = _newid()))
    push!(fields, :(performative::Symbol = $perf))
    push!(fields, :(sender::Union{AgentID,Nothing} = nothing))
    push!(fields, :(recipient::Union{AgentID,Nothing} = nothing))
    push!(fields, :(inReplyTo::Union{String,Nothing} = nothing))
    push!(fields, :(sentAt::Int64 = 0))
    quote
      @kwdef mutable struct $(T) <: Message; $(fields...); end
      Fjage.classname(::Type{$(T)}) = $(classname)
      Fjage.classname(::$(T)) = $(classname)
      Fjage._setmessageclass($(classname), $(T))
    end
  else
    @error "Bad message definition"
  end
end

"""
    @message classname [performative] struct mtype [<: supertype]
      fields...
    end

Create a message class from a fully qualified class name. If a performative is not
specified, it is guessed based on the class name. For class names ending with "Req",
the performative is assumed to be REQUEST, and for all other messages, INFORM.

# Examples

```julia-repl
julia> @message "org.arl.fjage.shell.MyShellExecReq" struct MyShellExecReq
         command::String
       end
julia> req = MyShellExecReq(command="ps")
MyShellExecReq:REQUEST[command:"ps"]
```
"""
macro message(classname, perf, sdef)
  _message(classname, perf, sdef)
end

macro message(classname, sdef)
  perf = endswith(classname, "Req") ? :(:REQUEST) : :(:INFORM)
  _message(classname, perf, sdef)
end

"""
    clone(msg::Message)

Return a deep copy of a message, with a new message ID.
"""
function clone(original::Message)
  cloned = deepcopy(original)
  cloned.messageID = _newid()
  return cloned
end

"""
    registermessages()
    registermessages(messageclasses)

Register message classes with Fjage. Usually message classes are automatically registered on
creation with `@message`. However, when developing packages, if `@message` is used at the module level,
the types may be precompiled and the code to register the classes may not get executed at runtime.
In such cases, you may need to explicitly call `registermessages()` in the `__init__()` function
for the module.
"""
function registermessages(msg=subtypes(Message))
  for T ∈ msg
    T <: GenericMessage && continue
    if applicable(classname, T)
      s = classname(T)
      _setmessageclass(s, T)
    end
    registermessages(subtypes(T))
  end
end

"""
    registermessage(classname, T)

Register message type `T` under the fully qualified `classname`, so that gateways and
containers serialize instances of `T` with `clazz` set to `classname`, and deserialize
incoming messages with that `clazz` as instances of `T`. Returns `T`.

Message types defined using `@message` are registered automatically, so this function
is only needed for message types defined by other means. `T` must be a concrete subtype
of `Message`, constructible with no arguments (e.g. via `Base.@kwdef`), and must have
the standard message fields (`messageID`, `performative`, `sender`, `recipient`,
`inReplyTo` and `sentAt`). The Julia type hierarchy of `T` is used to represent
the message class hierarchy.

If `classname` is already registered to a different type, a warning is logged and the
registration is replaced.

# Examples

```julia-repl
julia> Base.@kwdef mutable struct MyNtf <: Message
         value::Float64 = 0.0
         messageID::String = string(Fjage.uuid4())
         performative::Symbol = Performative.INFORM
         sender::Union{AgentID,Nothing} = nothing
         recipient::Union{AgentID,Nothing} = nothing
         inReplyTo::Union{String,Nothing} = nothing
         sentAt::Int64 = 0
       end;

julia> registermessage("org.arl.fjage.demo.MyNtf", MyNtf)
MyNtf

julia> classname(MyNtf())
"org.arl.fjage.demo.MyNtf"
```
"""
function registermessage(classname::AbstractString, T::Type{<:Message})
  isconcretetype(T) || throw(ArgumentError("message type $T must be concrete"))
  cname = String(classname)
  old = @lock _messageclasses_lock get(_messageclasses, cname, nothing)
  old === nothing || old === T || @warn "Message class $cname already registered as $old, replacing with $T"
  @eval begin
    Fjage.classname(::Type{$T}) = $cname
    Fjage.classname(::$T) = $cname
  end
  _setmessageclass(cname, T)
  T
end

function _messageclass_lookup(classname::AbstractString)
  T = @lock _messageclasses_lock get(_messageclasses, classname, nothing)
  T === nothing ? GenericMessage{Symbol(classname)} : T
end

# helper function to see if a message matches a filter
function _matches(filt, msg)
  (msg === nothing || filt === nothing) && return true
  if filt isa Type
    return msg isa filt
  elseif typeof(filt) <: Message
    return msg.inReplyTo == filt.messageID
  elseif typeof(filt) <: AbstractString
    return msg.inReplyTo == filt
  elseif typeof(filt) <: Function
    return Base.invokelatest(filt, msg)
  end
  false
end

const REQUEST_PRIORITY = -200

struct Reply{T}
  id::String
end

_matches(filt::Reply{T}, msg::Message) where T = msg isa T && msg.inReplyTo == filt.id

_monotonic() = time_ns() / 1e9
_deadline(timeout) = timeout < 0 ? Inf : _monotonic() + timeout / 1000

function _check_ontimeout(ontimeout)
  ontimeout ∈ (:warn, :ignore, :call) || ontimeout isa Function || throw(ArgumentError(
    "ontimeout must be :warn, :ignore, :call or a function, got $(repr(ontimeout))"))
  nothing
end

function _check_onerror(onerror)
  onerror ∈ (:log, :ignore) || onerror isa Function || throw(ArgumentError(
    "onerror must be :log, :ignore or a function, got $(repr(onerror))"))
  nothing
end

function _timedout(f, ontimeout, owner, req)
  ontimeout === :warn && return @warn "[$(owner)] No reply to $(req)"
  ontimeout === :ignore && return nothing
  ontimeout === :call && return f(nothing)
  ontimeout()
end

_is_symbol_type(::Type{T}) where T = Symbol <: T && T !== Any

function _fromjson(::Type{T}, v) where T
  v isa AbstractString && _is_symbol_type(T) && return Symbol(v)
  v isa T && return v
  _convert(Base.nonnothingtype(T), v)
end

_convert(::Type{T}, v) where T = convert(T, v)
_convert(::Type{AgentID}, v::AbstractString) = AgentID(v)
_convert(::Type{T}, ::Nothing) where {T<:AbstractFloat} = T(NaN)
_convert(::Type{Vector{T}}, v::AbstractVector) where T = T[_fromjson(T, x) for x ∈ v]

for (U, S) ∈ ((UInt8, Int8), (UInt16, Int16), (UInt32, Int32), (UInt64, Int64))
  @eval _convert(::Type{Vector{$U}}, v::Vector{$S}) = Vector{$U}(reinterpret($U, v))
  @eval _convert(::Type{Vector{$S}}, v::Vector{$U}) = Vector{$S}(reinterpret($S, v))
  S === Int64 || @eval _convert(::Type{Vector{$U}}, v::Vector{Int64}) = $U[_unsigned($U, $S, x) for x ∈ v]
end

_unsigned(::Type{U}, ::Type{S}, x) where {U,S} = typemin(S) ≤ x < 0 ? x % U : convert(U, x)

function _setfield!(msg::Message, name::Symbol, ::Type{T}, v) where T
  try
    setfield!(msg, name, _fromjson(T, v))
  catch ex
    @warn "Error setting field $name to $v: $ex"
  end
  nothing
end

# immutable dictionary interface for Messages

function Base.get(s::Message, p::Symbol, default)
  hasproperty(s, p) || return default
  v = getproperty(s, p)
  v === nothing && return default
  v
end

Base.getindex(s::Message, p::Symbol) = getproperty(s, p)
Base.keys(s::Message) = fieldnames(typeof(s))
Base.values(s::Message) = getfield.(Ref(s), fieldnames(typeof(s)))
Base.eltype(s::Message) = Pair{Symbol,Any}
Base.length(s::Message) = fieldcount(typeof(s))

function Base.iterate(s::Message)
  f = fieldnames(typeof(s))
  isempty(f) && return nothing
  v = getfield.(Ref(s), f)
  (f[1] => v[1], (f[2:end], v[2:end]))
end

function Base.iterate(s::Message, state)
  isempty(state[1]) && return nothing
  (state[1][1] => state[2][1], (state[1][2:end], state[2][2:end]))
end

# pretty prints arrays without type names
function _repr(x)
  x = repr(x)
  m = match(r"[A-Za-z0-9]+(\[.+\])", x)
  m !== nothing && (x = m[1])
  m = match(r"^\w+(\[.*)$", x)
  m !== nothing && (x = m[1])
  length(x) > 40 && return nothing
  x
end

# pretty printing of messages
function Base.show(io::IO, msg::Message)
  s = classname(msg)
  ndx = findlast(".", s)
  ndx === nothing || (s = s[ndx[1]+1:end])
  p = ""
  data_suffix = ""
  signal_suffix = ""
  suffix = ""
  for k in keys(msg)
    x = msg[k]
    if k == :performative
      s *= ":" * string(x)
    elseif k != :sender && k != :recipient && k != :messageID && k != :inReplyTo && k != :sentAt
      if typeof(x) <: Number
        isnan(x) || (p *= " $k:" * _repr(x))
      elseif typeof(x) == String || typeof(x) <: Array || typeof(x) == Bool
        p *= " $k:" * _repr(x)
      elseif x !== nothing && x !== missing
        suffix = "..."
      end
    end
  end
  length(suffix) > 0 && (p *= " " * suffix)
  length(signal_suffix) > 0 && (p *= " " * signal_suffix)
  length(data_suffix) > 0 && (p *= " " * data_suffix)
  p = strip(p)
  length(p) > 0 && (s *= "[$p]")
  print(io, s)
end

"""
    BareMessage

Message with the standard message fields and no data, such as a plain `AGREE`,
`REFUSE` or `FAILURE` reply. It is the concrete type of the messages created by
`Message()`, and corresponds to the Java class `org.arl.fjage.Message`.

# Examples

```julia-repl
julia> Message(Performative.AGREE) isa BareMessage
true
```
"""
@message "org.arl.fjage.Message" struct BareMessage end

"Generic message type that can carry arbitrary name-value pairs as data."
Base.@kwdef mutable struct GenericMessage{T} <: Message
  __data__::Dict{Symbol,Any} = Dict{Symbol,Any}()
  messageID::String = _newid()
  performative::Symbol = Performative.INFORM
  sender::Union{AgentID,Nothing} = nothing
  recipient::Union{AgentID,Nothing} = nothing
  inReplyTo::Union{String,Nothing} = nothing
  sentAt::Int64 = 0
end

Fjage.classname(::Type{GenericMessage{T}}) where T = string(T)
Fjage.classname(::GenericMessage{T}) where T = string(T)

GenericMessage(args...) = GenericMessage{Symbol("org.arl.fjage.GenericMessage")}(args...)
GenericMessage(clazz::AbstractString, perf::Symbol=Performative.INFORM; kwargs...) = GenericMessage{Symbol(clazz)}(; performative=perf, kwargs...)

# adds notation message.field

function Base.getproperty(s::GenericMessage, p::Symbol)
  hasfield(typeof(s), p) && return getfield(s, p)
  haskey(s.__data__, p) && return s.__data__[p]
  clazz = classname(s)
  ndx = findlast(".", clazz)
  ndx === nothing || (clazz = clazz[ndx[1]+1:end])
  error("message $(clazz) has no field $(p)")
end

function Base.setproperty!(s::GenericMessage, p::Symbol, v)
  if hasfield(typeof(s), p)
    setfield!(s, p, v)
  else
    s.__data__[p] = v
  end
end


# dictionary interface for GenericMessages

function Base.get(s::GenericMessage, p::Symbol, default)
  hasfield(typeof(s), p) && return getfield(s, p)
  haskey(s.__data__, p) && return s.__data__[p]
  default
end

function Base.keys(s::GenericMessage)
  k = Set(keys(s.__data__))
  for f ∈ fieldnames(typeof(s))
    f == :__data__ && continue
    push!(k, f)
  end
  k
end

function Base.values(s::GenericMessage)
  v = Any[]
  for k ∈ keys(s)
    push!(v, s[k])
  end
  v
end

Base.length(s::GenericMessage) = fieldcount(typeof(s)) - 1 + length(s.__data__)

function Base.iterate(s::GenericMessage)
  f = keys(s)
  fiter = iterate(f)
  fiter === nothing && return nothing
  v = values(s)
  (fiter[1] => first(v), (fiter[2], 2))
end

function Base.iterate(s::GenericMessage, (fstate, vndx))
  f = keys(s)
  fiter = iterate(f, fstate)
  fiter === nothing && return nothing
  v = values(s)
  (fiter[1] => v[vndx], (fiter[2], vndx+1))
end

"""
    msg = Message([perf])
    msg = Message(inreplyto[, perf])

Create a message with just a performative (`perf`) and no data. If the performative
is not specified, it defaults to INFORM. If the inreplyto is specified, the message
`inReplyTo` and `recipient` fields are set accordingly.
"""
Message(perf::Symbol=Performative.INFORM) = BareMessage(performative=perf)
Message(inreplyto::Message, perf::Symbol=Performative.INFORM) = BareMessage(performative=perf, inReplyTo=inreplyto.messageID, recipient=inreplyto.sender)

"Parameter request message."
@message "org.arl.fjage.param.ParameterReq" struct ParameterReq
  index::Int = -1
  param::Union{String,Nothing} = nothing
  value::Union{Any,Nothing} = nothing
  requests::Union{Vector{Dict{String,Any}},Nothing} = nothing
end

"Parameter response message."
@message "org.arl.fjage.param.ParameterRsp" struct ParameterRsp
  index::Int = -1
  param::Union{String,Nothing} = nothing
  value::Union{Any,Nothing} = nothing
  values::Union{Dict{String,Any},Nothing} = nothing
  readonly::Vector{String} = String[]
end

# convenience methods and pretty printing for parameters

function ParameterReq(vals...; index=-1)
  req = ParameterReq(index=index)
  qlist = Pair{String,Any}[]
  for v ∈ vals
    if v isa String
      push!(qlist, Pair{String,Any}(v, nothing))
    elseif v isa Symbol
      push!(qlist, Pair{String,Any}(string(v), nothing))
    elseif v isa Pair
      push!(qlist, Pair{String,Any}(string(v[1]), v[2]))
    end
  end
  if length(qlist) > 0
    q = popfirst!(qlist)
    req.param = q[1]
    req.value = q[2]
    if length(qlist) > 0
      req.requests = Dict{String,Any}[]
      for q ∈ qlist
        push!(req.requests, Dict{String,Any}("param" => q[1], "value" => q[2]))
      end
    end
  end
  req
end

"""
    get!(p::ParameterReq, param)

Request parameter `param` to be fetched.

# Examples

```julia-repl
julia> p = ParameterReq(index=1)
ParameterReq[index=1]
julia> get!(p, "modulation")
ParameterReq[index=1 modulation=?]
julia> get!(p, "fec")
ParameterReq[index=1 modulation=? ...]
```
"""
function Base.get!(p::ParameterReq, param)
  param = string(param)
  if p.param === nothing
    p.param = param
  else
    p.requests === nothing && (p.requests = Dict{String,Any}[])
    push!(p.requests, Dict{String,Any}("param" => param))
  end
  p
end

"""
    set!(p::ParameterReq, param, value)

Request parameter `param` to be set to `value`.

# Examples

```julia-repl
julia> p = ParameterReq(index=1)
ParameterReq[index=1]
julia> set!(p, "modulation", "ofdm")
ParameterReq[index=1 modulation=ofdm]
julia> set!(p, "fec", 1)
ParameterReq[index=1 modulation=ofdm ...]
```
"""
function set!(p::ParameterReq, param, value)
  param = string(param)
  if p.param === nothing
    p.param = param
    p.value = value
  else
    p.requests === nothing && (p.requests = Dict{String,Any}[])
    push!(p.requests, Dict{String,Any}("param" => param, "value" => value))
  end
  p
end

"""
    get(p::ParameterRsp, param)

Extract parameter `param` from a parameter response message.
"""
function Base.get(p::ParameterRsp, key)
  v = _lookup(p, key)
  v === nothing ? nothing : something(v)
end

# parameter names match with or without their qualifier
_sameparam(a, b) = a == b || endswith(a, "." * b) || endswith(b, "." * a)

# value of a parameter in a response wrapped in Some, or nothing if the response lacks it
function _lookup(p::ParameterRsp, key)
  skey = string(key)
  p.param !== nothing && _sameparam(p.param, skey) && return Some(p.value)
  vals = p.values
  if vals !== nothing
    for (k, v) ∈ vals
      _sameparam(k, skey) && return Some(v)
    end
  end
  nothing
end

function Base.show(io::IO, p::ParameterReq)
  print(io, "ParameterReq[")
  if p.index !== nothing && p.index ≥ 0
    print(io, "index=", p.index)
    p.param === nothing || print(io, ' ')
  end
  p.param === nothing || print(io, p.param, '=', (p.value === nothing ? "?" : string(p.value)))
  p.requests === nothing || print(io, " ...")
  print(io, ']')
end

function Base.show(io::IO, p::ParameterRsp)
  print(io, "ParameterRsp[")
  if p.index !== nothing && p.index ≥ 0
    print(io, "index=", p.index)
    p.param === nothing || print(io, ' ')
  end
  p.param === nothing || print(io, p.param, '=', p.value)
  p.values === nothing || print(io, " ...")
  print(io, ']')
end

function Base.println(io::IO, p::ParameterRsp)
  plist = Pair{String,Any}[]
  if p.param !== nothing
    x = p.param
    occursin(".", x) || (x = "." * x)
    push!(plist, x => p.value)
    vs = p.values
    if vs !== nothing
      for v ∈ vs
        x = v[1]
        occursin(".", x) || (x = "." * x)
        push!(plist, x => v[2])
      end
    end
  end
  sort!(plist; by=(x -> x[1]))
  let n = findfirst(x -> x[1] == ".title", plist)
    n === nothing || println(io, "« ", plist[n][2], " »\n")
  end
  let n = findfirst(x -> x[1] == ".description", plist)
    n === nothing || plist[n][2] == "" || println(io, plist[n][2], "\n")
  end
  prefix = ""
  ro = p.readonly === nothing ? String[] : p.readonly
  for (k, v) ∈ plist
    k === ".type" && continue
    k === ".name" && continue
    k === ".title" && continue
    k === ".description" && continue
    ks = split(k, '.')
    cprefix = join(ks[1:end-1], '.')
    if cprefix != prefix
      prefix != "" && println(io)
      prefix = cprefix
      println(io, '[', cprefix, ']')
    end
    println(io, "  ", ks[end], k ∈ ro ? " ⤇ " : " = ", v)
  end
end
