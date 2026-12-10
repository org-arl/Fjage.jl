export AgentID, topic, name, owner, istopic, send, request

"An identifier for an agent or a topic."
struct AgentID
  name::String
  istopic::Bool
  owner::Any
end

"""
    aid = AgentID(name[, istopic])
    aid = AgentID(name[, owner])
    aid = AgentID(name[, istopic[, owner]])

Create an AgentID, optionally with an owner.
"""
AgentID(name::AbstractString, owner=nothing) = name[1] == '#' ? AgentID(name[2:end], true, owner) : AgentID(name, false, owner)
AgentID(name::AbstractString, istopic::Bool) = AgentID(name, istopic, nothing)

"""
    aid = topic([owner,] name[, subtopic])

Creates an AgentID for a named topic, optionally owned by an owner. AgentIDs that are
associated with gateways/agents can be used directly in `send()` and `request()` calls.
"""
topic(name::AbstractString) = AgentID(name, true)
topic(aid::AgentID) = getfield(aid, :istopic) ? aid : AgentID(getfield(aid, :name)*"__ntf", true)
topic(aid::AgentID, topic2::AbstractString) = AgentID(getfield(aid, :name)*"__"*topic2*"__ntf", true)
topic(owner, name::AbstractString) = AgentID(name, true, owner)
topic(owner, aid::AgentID) = getfield(aid, :istopic) ? aid : AgentID(getfield(aid, :name)*"__ntf", true, owner)
topic(owner, aid::AgentID, topic2::AbstractString) = AgentID(getfield(aid, :name)*"__"*topic2*"__ntf", true, owner)

name(aid::AgentID) = getfield(aid, :name)
owner(aid::AgentID) = getfield(aid, :owner)
istopic(aid::AgentID) = getfield(aid, :istopic)

# AgentIDs are equal irrespective of their owner if other fields are the same
Base.:(==)(x::AgentID, y::AgentID) = getfield(x, :name) == getfield(y, :name) && getfield(x, :istopic) == getfield(y, :istopic)
Base.hash(x::AgentID, h::UInt) = hash(getfield(x, :name), hash(getfield(x, :istopic), h))

"""
    send(aid, msg)

Send a message via the gateway to the specified agent. The agentID (`aid`) specified
must be an "owned" agentID obtained from the `agent(gw, name)` function or returned by the
`agentforservice(gw, service)` function.
"""
function send(aid::AgentID, msg)
  getfield(aid, :owner) === nothing && throw(ArgumentError("cannot send message to an unowned agentID"))
  msg.recipient = aid
  send(getfield(aid, :owner), msg)
end

"""
    rsp = request(aid, msg[, timeout])
    rsp = request(aid, msg, T[, timeout])

Send a request via the gateway to the specified agent, and wait for a response. The response is returned.
The agentID (`aid`) specified must be an "owned" agentID obtained from the `agent(gw, name)` function
or returned by the `agentforservice(gw, service)` function. The timeout is specified in milliseconds,
and defaults to the default timeout of the owner (1 second unless configured).

If a message type `T` is specified, the result is known to be a `Union{T,Nothing}`.
`T` may be a union of message types. A response that is not of type `T` is discarded,
and `nothing` is returned.
"""
function request(aid::AgentID, msg, timeout=_timeout(getfield(aid, :owner)))
  getfield(aid, :owner) === nothing && throw(ArgumentError("cannot send message to an unowned agentID"))
  msg.recipient = aid
  request(getfield(aid, :owner), msg, timeout)
end

request(aid::AgentID, msg, ::Type{T}, timeout=_timeout(getfield(aid, :owner))) where T = _expect(request(aid, msg, timeout), T)

_timeout(::Nothing) = timeout[]

# response to a request made while displaying an agentID, or nothing if there is none
function _peek(aid::AgentID, req)
  try
    aid << req
  catch ex
    ex isa FjageError || rethrow()
    nothing
  end
end

function Base.show(io::IO, ::MIME"text/plain", aid::AgentID)
  if getfield(aid, :owner) !== nothing
    rsp = _peek(aid, ParameterReq())
    if rsp !== nothing
      println(io, rsp)
      return
    end
  end
  print(io, getfield(aid, :istopic) ? "#"*getfield(aid, :name) : getfield(aid, :name))
end

function Base.show(io::IO, aid::AgentID)
  print(io, getfield(aid, :istopic) ? "#"*getfield(aid, :name) : getfield(aid, :name))
end

JSON.lower(aid::AgentID) = getfield(aid, :istopic) ? "#"*getfield(aid, :name) : getfield(aid, :name)

"""
    rsp = aid << msg

Send a request via the gateway to the specified agent, and wait for a response.
"""
Base.:<<(aid::AgentID, msg) = request(aid, msg)

"""
    get(aid[, param]; index=-1, timeout)
    get(aid, param, T; index=-1, timeout)

Get the value of parameter `param` from the agent. If `param` is not specified (or is
`nothing`), a dictionary of all parameters reported by the agent is returned. The
`index` is passed to the agent unchanged for indexed parameters. The timeout is in
milliseconds, and defaults to the default timeout of the owner of the agentID.

Returns `nothing` only if the agent reports the parameter with no value. Throws
`ParameterUnavailableError` if the agent's response does not contain the parameter,
`FjageTimeoutError` if the agent does not respond in time, and `ProtocolError` if the
response is not a `ParameterRsp`.

If a type `T` is specified, the value is converted to a `T` in the same way as a
message field of that type, and the result is known to be a `T`. Throws
`ProtocolError` if the value cannot be converted, or if the agent reports the
parameter with no value and `T` does not include `Nothing`.

# Examples

```julia-repl
julia> shell = agentforservice(gw, "org.arl.fjage.shell.Services.SHELL");
julia> get(shell, "language")
"Groovy"
julia> get(shell, "language", Symbol)
:Groovy
```
"""
function Base.get(aid::AgentID, param=nothing; index=-1, timeout=_timeout(getfield(aid, :owner)))
  if param === nothing
    rsp = _paramrequest(aid, ParameterReq(; index), timeout)
    return _paramvalues(rsp)
  end
  rsp = _paramrequest(aid, ParameterReq(; param=string(param), index), timeout)
  _paramvalue(rsp, string(param))
end

function Base.get(aid::AgentID, param, ::Type{T}; index=-1, timeout=_timeout(getfield(aid, :owner))) where T
  _typed(T, get(aid, param; index, timeout), param, "is")
end

"""
    set!(aid, param, value; index=-1, timeout)
    set!(aid, param, value, T; index=-1, timeout)

Set parameter `param` of the agent to `value`, and return the value reported by the
agent. The reported value may differ from the requested one, for example if the agent
adjusts it. The `index` and `timeout` are as in `get(aid, param)`.

Throws `ParameterUnavailableError` if the agent's response does not contain the
parameter, `FjageTimeoutError` if the agent does not respond in time, and
`ProtocolError` if the response is not a `ParameterRsp`.

If a type `T` is specified, the reported value is converted to a `T` as in
`get(aid, param, T)`. A `ProtocolError` for a value that cannot be converted is
thrown after the parameter has been set.
"""
function set!(aid::AgentID, param, value; index=-1, timeout=_timeout(getfield(aid, :owner)))
  param === nothing && throw(ArgumentError("parameter name must be specified"))
  rsp = _paramrequest(aid, ParameterReq(; param=string(param), value, index), timeout)
  _paramvalue(rsp, string(param))
end

function set!(aid::AgentID, param, value, ::Type{T}; index=-1, timeout=_timeout(getfield(aid, :owner))) where T
  _typed(T, set!(aid, param, value; index, timeout), param, "was set to")
end

function _typed(::Type{T}, v, param, verb) where T
  if v !== nothing || Nothing <: T
    try
      return _fromjson(T, v)::T
    catch
    end
  end
  throw(ProtocolError("parameter $param $verb $(repr(v)), not a $T"))
end

function _paramrequest(aid::AgentID, req, timeout)
  rsp = request(aid, req, timeout)
  rsp === nothing && throw(FjageTimeoutError("no response from $(getfield(aid, :name))"))
  rsp isa ParameterRsp || throw(ProtocolError("expected ParameterRsp, got $(classname(rsp))"))
  rsp
end

function _paramvalue(rsp, param)
  v = _lookup(rsp, param)
  v === nothing && throw(ParameterUnavailableError("parameter $param is unavailable"))
  something(v)
end

function _paramvalues(rsp)
  vals = Dict{String,Any}()
  rsp.param === nothing || (vals[rsp.param] = rsp.value)
  rsp.values === nothing || merge!(vals, rsp.values)
  vals
end

# add notation AgentID.property

function Base.getproperty(aid::AgentID, p::Symbol; ndx=-1)
  hasfield(AgentID, p) && return getfield(aid, p)
  getfield(aid, :owner) === nothing && return nothing
  try
    get(aid, p; index=ndx)
  catch ex
    ex isa FjageError || rethrow()
    nothing
  end
end

function Base.setproperty!(aid::AgentID, p::Symbol, value; ndx=-1)
  hasfield(AgentID, p) && return setfield!(aid, p, value)
  name = getfield(aid, :name)
  if getfield(aid, :owner) === nothing
    @warn "Unable to set $(name).$(p): unowned agent"
    return
  end
  try
    v = set!(aid, p, value; index=ndx)
    v != value && @warn "$(name).$(p) set to $(v)"
  catch ex
    ex isa FjageError || rethrow()
    @warn "Unable to set $(name).$(p): $(ex.msg)"
  end
  nothing
end

struct _IndexedAgentID
  aid::AgentID
  ndx::Int64
end

Base.getindex(aid::AgentID, ndx::Int64) = _IndexedAgentID(aid, ndx)
Base.getproperty(iaid::_IndexedAgentID, p::Symbol) = Base.getproperty(getfield(iaid, :aid), p, ndx=getfield(iaid, :ndx))
Base.setproperty!(iaid::_IndexedAgentID, p::Symbol, v) = Base.setproperty!(getfield(iaid, :aid), p, v, ndx=getfield(iaid, :ndx))

function Base.show(io::IO, iaid::_IndexedAgentID)
  aid = getfield(iaid, :aid)
  if getfield(aid, :owner) !== nothing
    rsp = _peek(aid, ParameterReq(index=getfield(iaid, :ndx)))
    if rsp !== nothing
      println(io, rsp)
      return
    end
  end
  print(io, "$(getfield(getfield(iaid, :aid), :name))[$(getfield(iaid, :ndx))]")
end
