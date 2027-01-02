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
topic(aid::AgentID) = aid.istopic ? aid : AgentID(aid.name*"__ntf", true)
topic(aid::AgentID, topic2::AbstractString) = AgentID(aid.name*"__"*topic2*"__ntf", true)
topic(owner, name::AbstractString) = AgentID(name, true, owner)
topic(owner, aid::AgentID) = aid.istopic ? aid : AgentID(aid.name*"__ntf", true, owner)
topic(owner, aid::AgentID, topic2::AbstractString) = AgentID(aid.name*"__"*topic2*"__ntf", true, owner)

name(aid::AgentID) = aid.name

"""
    owner(aid::AgentID)

Return the gateway or agent that owns the AgentID, or `nothing` if it has no owner.
"""
owner(aid::AgentID) = aid.owner

"""
    istopic(aid::AgentID)

Return `true` if the AgentID names a topic, and `false` if it names an agent.
"""
istopic(aid::AgentID) = aid.istopic

# AgentIDs are equal irrespective of their owner if other fields are the same
Base.:(==)(x::AgentID, y::AgentID) = x.name == y.name && x.istopic == y.istopic
Base.hash(x::AgentID, h::UInt) = hash(x.name, hash(x.istopic, h))

"""
    send(aid, msg)

Send a message via the gateway to the specified agent. The agentID (`aid`) specified
must be an "owned" agentID obtained from the `agent(gw, name)` function or returned by the
`agentforservice(gw, service)` function. Returns `false` if the agentID has no owner.
"""
function send(aid::AgentID, msg)
  aid.owner === nothing && return false
  msg.recipient = aid
  send(aid.owner, msg)
end

"""
    rsp = request(aid, msg[, timeout])
    rsp = request(aid, msg, T[, timeout])

Send a request via the gateway to the specified agent, and wait for a response. The response is returned.
The agentID (`aid`) specified must be an "owned" agentID obtained from the `agent(gw, name)` function
or returned by the `agentforservice(gw, service)` function. The timeout is specified in milliseconds,
and defaults to the default timeout of the owner (1 second unless configured). Throws
`ArgumentError` if the agentID has no owner.

If a message type `T` is specified, the call waits for a response of type `T`, and
the result is known to be a `Union{T,Nothing}`. `T` may be a union of message types.
Responses of other types are not taken by the request.
"""
function request(aid::AgentID, msg, timeout=_timeout(aid.owner))
  aid.owner === nothing && throw(ArgumentError("cannot send message to an unowned agentID"))
  msg.recipient = aid
  request(aid.owner, msg, timeout)
end

function request(aid::AgentID, msg, ::Type{T}, timeout=_timeout(aid.owner)) where T
  aid.owner === nothing && throw(ArgumentError("cannot send message to an unowned agentID"))
  msg.recipient = aid
  request(aid.owner, msg, T, timeout)
end

"""
    request(aid, msg[, timeout]; ontimeout=:warn) do rsp ... end
    request(aid, msg, T[, timeout]; ontimeout=:warn) do rsp ... end

Send a request to the specified agent, and return at once. The block is called later
with the response. The agentID (`aid`) must be an "owned" agentID. See the same form
of `request()` for a gateway or an agent, whichever owns the agentID, for details,
and for the `onerror` keyword that an agent also takes.
"""
function request(f::Function, aid::AgentID, msg, args...; kwargs...)
  aid.owner === nothing && throw(ArgumentError("cannot send message to an unowned agentID"))
  msg.recipient = aid
  request(f, aid.owner, msg, args...; kwargs...)
end

"""
    send(aid, msg) do b ... end

Send a request to the specified agent, and return at once. The block runs later, and
reads the replies to the request using `receive(b, ...)`. The agentID (`aid`) must be
an "owned" agentID. See the same form of `send()` for a gateway or an agent, whichever
owns the agentID, for details.
"""
function send(f::Function, aid::AgentID, msg; kwargs...)
  aid.owner === nothing && throw(ArgumentError("cannot send message to an unowned agentID"))
  msg.recipient = aid
  send(f, aid.owner, msg; kwargs...)
end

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
  if aid.owner !== nothing
    rsp = _peek(aid, ParameterReq())
    if rsp !== nothing
      println(io, rsp)
      return
    end
  end
  print(io, aid.istopic ? "#"*aid.name : aid.name)
end

function Base.show(io::IO, aid::AgentID)
  print(io, aid.istopic ? "#"*aid.name : aid.name)
end

JSON.lower(aid::AgentID) = aid.istopic ? "#"*aid.name : aid.name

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
`FjageTimeoutError` if the agent does not respond in time, `ProtocolError` if the
response is not a `ParameterRsp`, `AuthFailureError` if the master container denies
the request, and `ArgumentError` if the agentID has no owner.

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

Throws `ArgumentError` if `param` or `value` is `nothing`, since the agent takes a
request without a value as a request to get the parameter. The other errors are as
in `get(aid, param)`.

If a type `T` is specified, the reported value is converted to a `T` as in
`get(aid, param, T)`. A `ProtocolError` for a value that cannot be converted is
thrown after the parameter has been set.
"""
function set!(aid::AgentID, param, value; index=-1, timeout=_timeout(getfield(aid, :owner)))
  param === nothing && throw(ArgumentError("parameter name must be specified"))
  value === nothing && throw(ArgumentError("parameter value must be specified"))
  rsp = _paramrequest(aid, ParameterReq(; param=string(param), value, index), timeout)
  _paramvalue(rsp, string(param))
end

function set!(aid::AgentID, param, value, ::Type{T}; index=-1, timeout=_timeout(getfield(aid, :owner))) where T
  _typed(T, set!(aid, param, value; index, timeout), param, "was set to")
end

function _typed(::Type{T}, v, param, verb) where T
  v === nothing && !(Nothing <: T) && throw(ProtocolError(_mismatch(T, v, param, verb)))
  try
    return _fromjson(T, v)::T
  catch ex
    ex isa InterruptException && rethrow()
    cause = first(eachline(IOBuffer(sprint(showerror, ex))))
    throw(ProtocolError("$(_mismatch(T, v, param, verb)): $cause"))
  end
end

_mismatch(T, v, param, verb) = "parameter $param $verb $(repr(v)), not a $T"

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
  if aid.owner !== nothing
    rsp = _peek(aid, ParameterReq(index=getfield(iaid, :ndx)))
    if rsp !== nothing
      println(io, rsp)
      return
    end
  end
  print(io, "$(getfield(getfield(iaid, :aid), :name))[$(getfield(iaid, :ndx))]")
end
