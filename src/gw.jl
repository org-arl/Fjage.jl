export Gateway, agent, topic, agentforservice, agentsforservice
export subscribe, unsubscribe, send, receive, request

"""
    gw = Gateway([name,] host, port; reconnect=true, timeout, directory_timeout)

Open a new TCP/IP gateway to communicate with fjåge agents from Julia.

A single attempt is made to connect to the master container, and a
`ConnectionFailedError` is thrown if it fails. If `reconnect` is `true`, the gateway
reconnects automatically when an established connection is lost. While it is
reconnecting, outgoing messages are queued, and calls waiting for a response keep
waiting until their timeout.

`timeout` is the default timeout in milliseconds for requests and parameter access,
and `directory_timeout` is the default timeout for directory queries such as
`agentforservice()`. They default to the values set by `default_timeout()` and
`default_directory_timeout()`.
"""
struct Gateway{M}
  agentID::AgentID
  link::Link
  subscriptions::Set{String}
  msgqueue::Vector{Message}
  tasks_waiting_for_msg::Vector{Tuple{Task,Int}}
  msgqueue_lock::ReentrantLock # Protects both msgqueue and tasks_waiting_for_msg
  timeout::Base.RefValue{Int}
  directory_timeout::Base.RefValue{Int}
  function Gateway{M}(name::AbstractString, host, port::Int; reconnect=true, timeout=Fjage.timeout[],
      directory_timeout=Fjage.directory_timeout[]
  ) where M
    startswith(name, "gateway-") || (name = "gateway-" * name)
    link = Link(host, port, reconnect)
    _open(link)
    gw = new{M}(AgentID(name, false), link, Set{String}(), Message[], Tuple{Task,Int}[], ReentrantLock(),
      Ref{Int}(timeout), Ref{Int}(directory_timeout))
    @async _run(gw)
    gw
  end
end

Gateway{M}(host, port::Int; kwargs...) where M = Gateway{M}("gateway-" * _newid(), host, port; kwargs...)
Gateway(args...; kwargs...) = Gateway{Nothing}(args...; kwargs...)

Base.show(io::IO, gw::Gateway) = print(io, name(gw.agentID))

"""
    name(gw)

Get the name of the gateway.
"""
name(gw::Gateway) = name(gw.agentID)

"""
    default_timeout(gw::Gateway, millis)

Set the default timeout for requests and parameter access through the gateway.
"""
default_timeout(gw::Gateway, millis) = (gw.timeout[] = millis)

"""
    default_directory_timeout(gw::Gateway, millis)

Set the default timeout for directory queries through the gateway.
"""
default_directory_timeout(gw::Gateway, millis) = (gw.directory_timeout[] = millis)

_timeout(gw::Gateway) = gw.timeout[]

_agents(gw::Gateway) = [name(gw.agentID)]
_agents_types(gw::Gateway) = [(name(gw.agentID), "Gateway")]
_subscriptions(gw::Gateway) = gw.subscriptions
_services(gw::Gateway) = String[]
_agentsforservice(gw::Gateway, svc) = String[]
_onclose(gw::Gateway) = _close(gw, ConnectionLostError("connection to master container lost"))
_shutdown(gw::Gateway) = close(gw)
_alive(gw::Gateway) = nothing
_isclosed(gw::Gateway) = gw.link.state === :closed

function _deliver(gw::Gateway, @nospecialize(msg::Message), relay::Bool)
  lock(gw.msgqueue_lock) do
    waiting = gw.tasks_waiting_for_msg
    idx = 1
    while idx ≤ length(waiting)
      # Check if message matches the filter. This has to happen on the receiver
      # task because this task may run in a different world age. The receiver
      # replies true if it took the message, false if it did not, and nothing
      # if its filter threw and it has stopped waiting.
      schedule(waiting[idx][1], (current_task(), msg))
      taken = wait()
      if taken === false
        idx += 1
      else
        deleteat!(waiting, idx)
        taken === true && return
      end
    end
    push!(gw.msgqueue, msg::Message)
    deleteat!(gw.msgqueue, 1:(length(gw.msgqueue) - MAX_QUEUE_LEN))
  end
end

function _query(gw::Gateway, rq, timeout)
  rsp = _ask(gw.link, rq, timeout)
  rsp === nothing && throw(GatewayClosedError("gateway is closed"))
  rsp
end

function _close(gw::Gateway, err)
  _shut(gw.link, err) || return
  lock(gw.msgqueue_lock) do
    for (task, _) ∈ gw.tasks_waiting_for_msg
      schedule(task, err)
    end
    empty!(gw.tasks_waiting_for_msg)
  end
  nothing
end

AgentID(gw::Gateway) = gw.agentID
agent(gw::Gateway, name::AbstractString) = AgentID(name, false, gw)

"""
    agentforservice(gw, svc[, timeout])

Find an agent that provides a named service. Returns `nothing` if no agent provides
the service. Throws `FjageTimeoutError` if the master container does not respond
within `timeout` milliseconds.
"""
function agentforservice(gw::Gateway, svc::AbstractString, timeout=gw.directory_timeout[])
  rsp = _query(gw, (; action="agentForService", service=String(svc)), timeout)
  aid = get(rsp, "agentID", nothing)
  aid isa String ? AgentID(aid, false, gw) : nothing
end

"""
    agentsforservice(gw, svc[, timeout])

Find all agents that provide a named service. Throws `FjageTimeoutError` if the master
container does not respond within `timeout` milliseconds.
"""
function agentsforservice(gw::Gateway, svc::AbstractString, timeout=gw.directory_timeout[])
  rsp = _query(gw, (; action="agentsForService", service=String(svc)), timeout)
  _agentids(gw, get(rsp, "agentIDs", nothing))
end

"""
    agents(gw[, timeout])

Find all agents running on the master container. Throws `FjageTimeoutError` if the
master container does not respond within `timeout` milliseconds.
"""
function agents(gw::Gateway, timeout=gw.directory_timeout[])
  rsp = _query(gw, (; action="agents"), timeout)
  _agentids(gw, get(rsp, "agentIDs", nothing))
end

"""
    containsagent(gw, aid[, timeout])

Check if an agent is visible through the gateway. This includes agents running on the
master container, and on any container connected to it. Throws `FjageTimeoutError` if
the master container does not respond within `timeout` milliseconds.
"""
containsagent(gw::Gateway, aid::AgentID, timeout=gw.directory_timeout[]) = containsagent(gw, aid.name, timeout)

function containsagent(gw::Gateway, aid::AbstractString, timeout=gw.directory_timeout[])
  rsp = _query(gw, (; action="agents"), timeout)
  String(aid) ∈ _strings(get(rsp, "agentIDs", nothing))
end

"""
    services(gw[, timeout])

Find all services available on the master container. Throws `FjageTimeoutError` if
the master container does not respond within `timeout` milliseconds.
"""
function services(gw::Gateway, timeout=gw.directory_timeout[])
  rsp = _query(gw, (; action="services"), timeout)
  _strings(get(rsp, "services", nothing))
end

"""
    subscribe(gw, topic)

Subscribe to receive all messages sent to the given topic. Returns `false` if the
gateway is closed.
"""
function subscribe(gw::Gateway, aid::AgentID)
  _isclosed(gw) && return false
  push!(gw.subscriptions, string(topic(gw, aid)))
  _update_watch(gw)
end

"""
    unsubscribe(gw, topic)

Unsubscribe from receiving messages sent to the given topic. Returns `false` if the
gateway is closed, or was not subscribed to the topic.
"""
function unsubscribe(gw::Gateway, aid::AgentID)
  _isclosed(gw) && return false
  k = string(topic(gw, aid))
  k ∈ gw.subscriptions || return false
  delete!(gw.subscriptions, k)
  _update_watch(gw)
end

"""
    close(gw)

Close a gateway connection to the master container. Calls waiting on the gateway
fail with `GatewayClosedError`. Closing a closed gateway does nothing.
"""
Base.close(gw::Gateway) = _close(gw, GatewayClosedError("gateway closed"))

# encodes Julia arrays as Base64 representation
_array(v::AbstractArray{T}) where {T <: Union{Int8,UInt8}} = JsonObject(
  "clazz" => "[B",
  "data" => base64encode(reinterpret(UInt8, v))
)
_array(v::AbstractArray{T}) where {T <: Union{Int16,UInt16}} = JsonObject(
  "clazz" => "[S",
  "data" => base64encode(reinterpret(UInt8, v))
)
_array(v::AbstractArray{T}) where {T <: Union{Int32,UInt32}} = JsonObject(
  "clazz" => "[I",
  "data" => base64encode(reinterpret(UInt8, v))
)
_array(v::AbstractArray{T}) where {T <: Union{Int64,UInt64}} = JsonObject(
  "clazz" => "[J",
  "data" => base64encode(reinterpret(UInt8, v))
)
_array(v::AbstractArray{Float32}) = JsonObject(
  "clazz" => "[F",
  "data" => base64encode(reinterpret(UInt8, v))
)
_array(v::AbstractArray{Float64}) = JsonObject(
  "clazz" => "[D",
  "data" => base64encode(reinterpret(UInt8, v))
)

# fallback for other types
_array(v) = v

# prepares a message to be sent to the server
function _prepare(msg::Message)
  data = JSON.Object{Symbol,Any}()
  for k ∈ keys(msg)
    v = msg[k]
    # multidimensional arrays are serialized in Fortran memory order
    if v isa AbstractArray{<:Complex}
      data[k] = _array(reinterpret(real(eltype(v)), vec(transpose(v))))
      data[Symbol(string(k) * "__isComplex")] = true
    elseif v isa AbstractArray
      data[k] = _array(vec(transpose(v)))
    elseif v !== nothing && !(v isa AbstractFloat && isnan(v))
      k === :performative && (k = :perf)
      k === :messageID && (k = :msgID)
      data[k] = v
    end
  end
  classname(msg), data
end

# converts Base64 encoded arrays to Julia arrays
function _b64toarray(v)
  try
    dtype = v["clazz"]
    if dtype == "[B"  # byte array
      dtype = Int8
    elseif dtype == "[S"  # short array
      dtype = Int16
    elseif dtype == "[I"  # integer array
      dtype = Int32
    elseif dtype == "[J"  # long array
      dtype = Int64
    elseif dtype == "[F"  # float array
      dtype = Float32
    elseif dtype == "[D"  # double array
      dtype = Float64
    else
      return v
    end
    return Array{dtype}(reinterpret(dtype, base64decode(v["data"])))
  catch ex
    return v
  end
end

_decode(v) = v
_decode(v::Vector{Any}) = _narrow(map!(_decode, v, v))

function _decode(d::JSON.Object)
  clazz = get(d, "clazz", nothing)
  clazz isa AbstractString && startswith(clazz, "[") && return _b64toarray(d)
  for (k, v) ∈ d
    w = _decode(v)
    if w isa Vector{<:Real} && iseven(length(w)) && get(d, k * "__isComplex", false) === true
      w = Vector(reinterpret(Complex{eltype(w)}, w))
      delete!(d, k * "__isComplex")
    end
    w === v || (d[k] = w)
  end
  d
end

function _narrow(v::Vector{Any})
  isempty(v) && return v
  T = mapreduce(typeof, _commontype, v)
  T === Any ? v : convert(Vector{T}, v)
end

function _commontype(S, T)
  S === T && return S
  S <: Union{Int64,Float64} && T <: Union{Int64,Float64} ? Float64 : Any
end

_jsonkey(name::Symbol) = name === :performative ? "perf" : name === :messageID ? "msgID" : String(name)
_fieldname(key) = key == "perf" ? :performative : key == "msgID" ? :messageID : Symbol(key)

@generated function _fill!(msg::T, data) where {T<:Message}
  sets = map(fieldnames(T), fieldtypes(T)) do name, F
    key = _jsonkey(name)
    :(haskey(data, $key) && _setfield!(msg, $(QuoteNode(name)), $F, data[$key]))
  end
  quote
    $(sets...)
    msg
  end
end

function _fill!(msg::GenericMessage, data)
  for (k, v) ∈ data
    name = _fieldname(k)
    if name !== :__data__ && hasfield(typeof(msg), name)
      _setfield!(msg, name, fieldtype(typeof(msg), name), v)
    else
      msg.__data__[name] = v
    end
  end
  msg
end

_inflate(json) = _fill!(_messageclass_lookup(json["clazz"])(), _decode(json["data"]))
_inflate(owner, json::JsonObject) = _inflate(json)

function _inflate(::Gateway{M}, json::JsonObject) where {M<:Tuple}
  clazz = get(json, "clazz", nothing)
  data = get(json, "data", nothing)
  clazz isa String || return nothing
  data isa JsonObject || return nothing
  _inflate(M, clazz, data)
end

function _strings(@nospecialize(v))
  v isa Vector{Any} || return String[]
  String[x for x ∈ v if x isa String]
end

_agentids(gw::Gateway, @nospecialize(v)) = AgentID[AgentID(a, false, gw) for a ∈ _strings(v)]

function send(gw::Gateway{M}, msg) where {M<:Tuple}
  msg.sender = gw.agentID
  io = IOBuffer()
  print(io, "{\"action\":\"send\",\"relay\":true,\"message\":")
  _encode(io, msg)
  print(io, '}')
  _transmit(gw.link, String(take!(io)))
end

struct _Pending end

"""
    send(gw, msg)

Send a message via the gateway to the specified agent. The `recipient` field of the message must be
populated with an agentID. Returns `true` if the message is accepted for transmission,
which includes being queued while the gateway is reconnecting, and `false` if the
gateway is closed.
"""
function send(gw::Gateway, msg)
  msg.sender = gw.agentID
  clazz, data = _prepare(msg)
  json = JSON.json(JsonObject(
    "action" => "send",
    "relay" => true,
    "message" => JsonObject(
      "clazz" => clazz,
      "data" => data
    )
  ))
  _transmit(gw.link, json)
end

"""
    msg = receive(gw[, filter][, timeout])

Receive an incoming message from other agents or topics. Timeout is specified in
milliseconds. If no timeout is specified, the call is non-blocking. If a negative timeout
is specified, the call is blocking until a message is available. Returns `nothing` if
no message arrives within the timeout. Throws `GatewayClosedError` if the gateway is
closed, or closes while waiting.

If a `filter` is specified, only messages matching the filter are retrieved. A filter
may be a message type, a message, a message ID or a function. If it is a message type,
only messages of that type or a subtype are retrieved. If it is a message, any message
whose `inReplyTo` field is set to the `msgID` of the specified message is retrieved. If
it is a message ID (a string), any message whose `inReplyTo` field is set to it is
retrieved. If it is a function, it must take in a message and return `true` or `false`.
A message for which it returns `true` is retrieved.

If the filter is a message type `T`, which may be a union of message types, the
result is known to be a `Union{T,Nothing}`.
"""
receive(gw::Gateway, timeout::Int=0) = receive(gw, msg->true, timeout)
receive(gw::Gateway, filt, timeout=0) = _receive(gw, filt, timeout)
receive(gw::Gateway, ::Type{T}, timeout=0) where T = _receive(gw, _TypeFilter{T}(), timeout)::Union{T,Nothing}

const receive_counter = Threads.Atomic{Int}(0)

function _receive(gw::Gateway, filt, timeout)
  receive_id = (receive_counter[] += 1)
  found = lock(gw.msgqueue_lock) do
    _isclosed(gw) && throw(GatewayClosedError("gateway is closed"))
    for (idx, msg) ∈ pairs(gw.msgqueue)
      _matches(filt, msg) && return popat!(gw.msgqueue, idx)
    end
    timeout == 0 && return nothing
    if timeout > 0
      @async begin
        sleep(timeout/1e3)
        lock(gw.msgqueue_lock) do
          for (idx, (_, id)) ∈ pairs(gw.tasks_waiting_for_msg)
            # We must identify the receive to remove from the waiting list
            # based on the receive ID and not the task because the task which
            # started this one may have had its previous receive satisfied and
            # is waiting for a new receive.
            if id == receive_id
              deleteat!(gw.tasks_waiting_for_msg, idx)
              schedule($(current_task()), nothing)
              break
            end
          end
        end
      end
    end
    push!(gw.tasks_waiting_for_msg, (current_task(), receive_id))
    _Pending()
  end
  found isa _Pending || return found
  while true
    woken = wait()
    woken === nothing && return nothing
    woken isa FjageError && throw(woken)
    woken isa Tuple{Task,Message} || continue
    delivery_task = woken[1]
    msg = woken[2]
    matched = try
      _matches(filt, msg)
    catch
      schedule(delivery_task, nothing)
      rethrow()
    end
    schedule(delivery_task, matched)
    matched && return msg
  end
end

"""
    rsp = request(gw, msg[, timeout])
    rsp = request(gw, msg, T[, timeout])

Send a request via the gateway to the specified agent, and wait for a response. The response is returned.
The `recipient` field of the request message (`msg`) must be populated with an agentID. The timeout
is specified in milliseconds, and defaults to the gateway's default timeout (1 second
unless configured). Returns `nothing` if no response arrives within the timeout. Throws
`GatewayClosedError` if the gateway is closed, or closes while waiting.

If a message type `T` is specified, the result is known to be a `Union{T,Nothing}`.
`T` may be a union of message types. A response that is not of type `T` is discarded,
and `nothing` is returned. To tell such a response from a timeout, include its type
in `T`, for example `Union{MyRsp,BareMessage}`.
"""
function request(gw::Gateway, msg, timeout=gw.timeout[])
  send(gw, msg) || throw(GatewayClosedError("gateway is closed"))
  receive(gw, msg, timeout)
end

request(gw::Gateway, msg, ::Type{T}, timeout=gw.timeout[]) where T = _expect(request(gw, msg, timeout), T)

"""
    flush(gw)

Flush the incoming message queue.
"""
function Base.flush(gw::Gateway)
  lock(gw.msgqueue_lock) do
    empty!(gw.msgqueue)
  end
  nothing
end
