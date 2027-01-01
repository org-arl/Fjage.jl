export Gateway, agent, topic, agentforservice, agentsforservice
export subscribe, unsubscribe, send, receive, request, drain, Conversation

mutable struct Listener
  const filt::Any
  const priority::Int
  const once::Bool
  const msgs::Vector{Message}
  const arrival::Threads.Condition
  failed::Bool
  error::Any
end

"""
    gw = Gateway([name,] host, port; reconnect=true, timeout, directory_timeout)

Open a new TCP/IP gateway to communicate with fjåge agents from Julia.

A single attempt is made to connect to the master container, and a
`ConnectionFailedError` is thrown if it fails. If `reconnect` is `true`, the gateway
reconnects automatically when an established connection is lost. While it is
reconnecting, up to $(MAX_QUEUE_LEN) outgoing messages are queued, and calls waiting
for a response keep waiting until their timeout.

`timeout` is the default timeout in milliseconds for requests and parameter access,
and `directory_timeout` is the default timeout for directory queries such as
`agentforservice()`. They default to the values set by `default_timeout()` and
`default_directory_timeout()`.
"""
struct Gateway
  agentID::AgentID
  link::Link
  subscriptions::Set{String}
  subscriptions_lock::ReentrantLock
  msgqueue::Vector{Message}
  listeners::Vector{Listener}
  msgs_lock::ReentrantLock # Protects msgqueue, listeners and closed
  closed::Base.RefValue{Union{Nothing,FjageError}}
  timeout::Base.RefValue{Int}
  directory_timeout::Base.RefValue{Int}
  function Gateway(name::AbstractString, host, port::Int; reconnect=true, timeout=Fjage.timeout[],
      directory_timeout=Fjage.directory_timeout[]
  )
    startswith(name, "gateway-") || (name = "gateway-" * name)
    link = Link(host, port, reconnect)
    _open(link)
    gw = new(AgentID(name, false), link, Set{String}(), ReentrantLock(), Message[], Listener[], ReentrantLock(),
      Ref{Union{Nothing,FjageError}}(nothing), Ref{Int}(timeout), Ref{Int}(directory_timeout))
    @async _run(gw)
    gw
  end
end

Gateway(host, port::Int; kwargs...) = Gateway("gateway-" * string(uuid1()), host, port; kwargs...)

Base.show(io::IO, gw::Gateway) = print(io, gw.agentID.name)

"""
    name(gw)

Get the name of the gateway.
"""
name(gw::Gateway) = gw.agentID.name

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

_agents(gw::Gateway) = [gw.agentID.name]
_agents_types(gw::Gateway) = [(gw.agentID.name, "Gateway")]
_subscriptions(gw::Gateway) = @lock gw.subscriptions_lock collect(gw.subscriptions)
_subscribed(gw::Gateway, name) = @lock gw.subscriptions_lock name ∈ gw.subscriptions
_services(gw::Gateway) = String[]
_agentsforservice(gw::Gateway, svc) = String[]
_onclose(gw::Gateway) = _close(gw, ConnectionLostError("connection to master container lost"))
_shutdown(gw::Gateway) = close(gw)
_alive(gw::Gateway) = nothing
_isclosed(gw::Gateway) = gw.link.state === :closed

_deliver(gw::Gateway, msg::Message, relay::Bool) = @lock gw.msgs_lock _dispatch(gw, msg)

function _dispatch(gw::Gateway, msg::Message)
  for l ∈ gw.listeners
    if _accepts(gw, l, msg)
      push!(l.msgs, msg)
      deleteat!(l.msgs, 1:(length(l.msgs) - MAX_QUEUE_LEN))
      notify(l.arrival)
      return
    end
  end
  push!(gw.msgqueue, msg)
  deleteat!(gw.msgqueue, 1:(length(gw.msgqueue) - MAX_QUEUE_LEN))
  nothing
end

function _accepts(gw::Gateway, l::Listener, msg::Message)
  l.failed && return false
  l.once && !isempty(l.msgs) && return false
  try
    _matches(l.filt, msg)
  catch ex
    l.failed = true
    l.error = ex
    notify(l.arrival)
    false
  end
end

function _listen(gw::Gateway, filt, priority, once)
  l = Listener(filt, priority, once, Message[], Threads.Condition(gw.msgs_lock), false, nothing)
  idx = findfirst(other -> other.priority > priority, gw.listeners)
  idx === nothing ? push!(gw.listeners, l) : insert!(gw.listeners, idx, l)
  l
end

function _unlisten(gw::Gateway, l::Listener)
  idx = findfirst(other -> other === l, gw.listeners)
  idx === nothing || deleteat!(gw.listeners, idx)
  foreach(msg -> _dispatch(gw, msg), l.msgs)
  empty!(l.msgs)
  nothing
end

function _await(gw::Gateway, l::Listener, filt, deadline)
  timer = nothing
  try
    while true
      idx = findfirst(msg -> _matches(filt, msg), l.msgs)
      idx === nothing || return popat!(l.msgs, idx)
      l.failed && throw(l.error)
      err = gw.closed[]
      err === nothing || throw(err)
      remaining = deadline - _monotonic()
      remaining > 0 || return nothing
      if isfinite(remaining) && (timer === nothing || !isopen(timer))
        timer = Timer(_ -> @lock(l.arrival, notify(l.arrival)), remaining)
      end
      wait(l.arrival)
    end
  finally
    timer === nothing || close(timer)
  end
end

function _query(gw::Gateway, rq, timeout)
  rsp = _ask(gw.link, rq, timeout)
  rsp === nothing && throw(GatewayClosedError("gateway is closed"))
  rsp
end

function _deny(gw::Gateway, id)
  @lock gw.msgs_lock for l ∈ gw.listeners
    l.filt isa Reply && l.filt.id == id || continue
    l.failed = true
    l.error = AuthFailureError("request denied by master container")
    notify(l.arrival)
  end
  nothing
end

function _close(gw::Gateway, err)
  _shut(gw.link, err) || return
  @lock gw.msgs_lock begin
    gw.closed[] = err
    foreach(l -> notify(l.arrival), gw.listeners)
  end
  nothing
end

AgentID(gw::Gateway) = gw.agentID
agent(gw::Gateway, name::AbstractString) = AgentID(name, false, gw)

"""
    agentforservice(gw, svc[, timeout])

Find an agent that provides a named service. Returns `nothing` if no agent provides
the service. Throws `FjageTimeoutError` if the master container does not respond
within `timeout` milliseconds, and `AuthFailureError` if it denies the query.
"""
function agentforservice(gw::Gateway, svc::AbstractString, timeout=gw.directory_timeout[])
  rsp = _query(gw, JsonObject("action" => "agentForService", "service" => svc), timeout)
  haskey(rsp, "agentID") ? AgentID(rsp["agentID"], false, gw) : nothing
end

"""
    agentsforservice(gw, svc[, timeout])

Find all agents that provide a named service. Throws `FjageTimeoutError` if the master
container does not respond within `timeout` milliseconds, and `AuthFailureError` if
it denies the query.
"""
function agentsforservice(gw::Gateway, svc::AbstractString, timeout=gw.directory_timeout[])
  rsp = _query(gw, JsonObject("action" => "agentsForService", "service" => svc), timeout)
  haskey(rsp, "agentIDs") ? [AgentID(a, false, gw) for a ∈ rsp["agentIDs"]] : AgentID[]
end

"""
    agents(gw[, timeout])

Find all agents running on the master container. Throws `FjageTimeoutError` if the
master container does not respond within `timeout` milliseconds, and
`AuthFailureError` if it denies the query.
"""
function agents(gw::Gateway, timeout=gw.directory_timeout[])
  rsp = _query(gw, JsonObject("action" => "agents"), timeout)
  haskey(rsp, "agentIDs") ? [AgentID(a, false, gw) for a ∈ rsp["agentIDs"]] : AgentID[]
end

"""
    canlocateagent(gw, aid[, timeout])

Check if an agent is visible through the gateway. This includes agents running on the
master container, and on any container or gateway connected to it. Throws
`FjageTimeoutError` if the master container does not respond within `timeout`
milliseconds, and `AuthFailureError` if it denies the query.
"""
canlocateagent(gw::Gateway, aid::AgentID, timeout=gw.directory_timeout[]) = canlocateagent(gw, aid.name, timeout)

function canlocateagent(gw::Gateway, aid::AbstractString, timeout=gw.directory_timeout[])
  rsp = _query(gw, JsonObject("action" => "agents"), timeout)
  aid ∈ get(rsp, "agentIDs", ())
end

"""
    containsagent(gw, aid[, timeout])

Deprecated. Use `canlocateagent(gw, aid[, timeout])` instead.
"""
function containsagent(gw::Gateway, aid, timeout=gw.directory_timeout[])
  Base.depwarn("`containsagent(gw, aid)` is deprecated, use `canlocateagent(gw, aid)` instead.", :containsagent)
  canlocateagent(gw, aid, timeout)
end

"""
    services(gw[, timeout])

Find all services available on the master container. Throws `FjageTimeoutError` if
the master container does not respond within `timeout` milliseconds, and
`AuthFailureError` if it denies the query.
"""
function services(gw::Gateway, timeout=gw.directory_timeout[])
  rsp = _query(gw, JsonObject("action" => "services"), timeout)
  haskey(rsp, "services") ? Vector{String}(rsp["services"]) : String[]
end

"""
    subscribe(gw, topic)

Subscribe to receive all messages sent to the given topic. Returns `false` if the
gateway is closed.
"""
function subscribe(gw::Gateway, aid::AgentID)
  _isclosed(gw) && return false
  @lock gw.subscriptions_lock push!(gw.subscriptions, string(topic(gw, aid)))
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
  subscribed = @lock gw.subscriptions_lock begin
    k ∈ gw.subscriptions && (delete!(gw.subscriptions, k); true)
  end
  subscribed && _update_watch(gw)
end

"""
    close(gw)

Close a gateway connection to the master container. Calls waiting on the gateway
fail with `GatewayClosedError`. Messages that are queued while the gateway is
connecting or reconnecting are discarded, so call `drain(gw)` first if they must be
sent. Closing a closed gateway does nothing.
"""
Base.close(gw::Gateway) = _close(gw, GatewayClosedError("gateway closed"))

"""
    drain(gw[, timeout])

Wait until all outgoing messages queued before the call are written to the
connection. Messages are only queued while the gateway is connecting or
reconnecting, so the call returns at once when the gateway is connected. A new
gateway is still connecting for a short time after it is created. The timeout is
specified in
milliseconds, and defaults to 5 seconds. A negative timeout waits until the gateway
reconnects or is closed.

Returns `true` if the messages were all written, and `false` if the timeout expires
first or the gateway is closed. `true` does not mean that the messages were
delivered. Messages that were not written when the timeout expires stay in the queue.
"""
drain(gw::Gateway, timeout=5000) = _drain(gw.link, timeout)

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
    k === :sentAt && v == 0 && continue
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
      dtype = UInt8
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

"""
    send(gw, msg)

Send a message via the gateway to the specified agent. The `recipient` field of the message must be
populated with an agentID. Returns `true` if the message is accepted for transmission,
which includes being queued while the gateway is reconnecting. Returns `false` if the
message has no recipient, if the gateway is closed, or if the gateway is reconnecting
and its queue of outgoing messages is full.
"""
function send(gw::Gateway, msg)
  msg.recipient === nothing && return false
  msg.sender = gw.agentID
  clazz, data = _prepare(msg)
  json = JSON.json(JsonObject(
    "id" => msg.messageID,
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
receive(gw::Gateway, timeout::Int=0) = _receive(gw, nothing, timeout)
receive(gw::Gateway, filt, timeout=0) = _receive(gw, filt, timeout)
receive(gw::Gateway, ::Type{T}, timeout=0) where T = _receive(gw, T, timeout)::Union{T,Nothing}

function _receive(gw::Gateway, filt, timeout)
  @lock gw.msgs_lock begin
    _isclosed(gw) && throw(GatewayClosedError("gateway is closed"))
    idx = findfirst(msg -> _matches(filt, msg), gw.msgqueue)
    idx === nothing || return popat!(gw.msgqueue, idx)
    timeout == 0 && return nothing
    l = _listen(gw, filt, 0, true)
    try
      _await(gw, l, nothing, _deadline(timeout))
    finally
      _unlisten(gw, l)
    end
  end
end

"""
    rsp = request(gw, msg[, timeout])
    rsp = request(gw, msg, T[, timeout])

Send a request via the gateway to the specified agent, and wait for a response. The response is returned.
The `recipient` field of the request message (`msg`) must be populated with an agentID. The timeout
is specified in milliseconds, and defaults to the gateway's default timeout (1 second
unless configured). Returns `nothing` if no response arrives within the timeout. If
the gateway is reconnecting and its queue of outgoing messages is full, the request
is not sent, and `nothing` is returned at once.

Throws `GatewayClosedError` if the gateway is closed, or closes while waiting,
`AuthFailureError` if the master container denies the request, and `ArgumentError`
if the message has no recipient.

If a message type `T` is specified, the call waits for a response of type `T`, and
the result is known to be a `Union{T,Nothing}`. `T` may be a union of message types.
Responses of other types are not taken by the request, and stay in the queue for a
later `receive()`.
"""
request(gw::Gateway, msg, timeout=gw.timeout[]) = _request(gw, msg, Reply{Message}(msg.messageID), timeout)

function request(gw::Gateway, msg, ::Type{T}, timeout=gw.timeout[]) where T
  _request(gw, msg, Reply{T}(msg.messageID), timeout)::Union{T,Nothing}
end

function _request(gw::Gateway, msg, filt, timeout)
  l, sent = _send_listening(gw, msg, filt, true)
  try
    @lock gw.msgs_lock _await(gw, l, nothing, _deadline(sent ? timeout : 0))
  finally
    @lock gw.msgs_lock _unlisten(gw, l)
  end
end

# listen for the replies to a message, then send it. The second value returned is false
# if the message was not sent because the outgoing queue is full.
function _send_listening(gw::Gateway, msg, filt, once)
  msg.recipient === nothing && throw(ArgumentError("message has no recipient"))
  l = @lock gw.msgs_lock begin
    _isclosed(gw) && throw(GatewayClosedError("gateway is closed"))
    _listen(gw, filt, REQUEST_PRIORITY, once)
  end
  try
    sent = send(gw, msg)
    if !sent && _isclosed(gw)
      throw(GatewayClosedError("gateway is closed"))
    end
    l, sent
  catch
    @lock gw.msgs_lock _unlisten(gw, l)
    rethrow()
  end
end

"""
    task = request(gw, msg[, timeout]; ontimeout=:warn) do rsp ... end
    task = request(gw, msg, T[, timeout]; ontimeout=:warn) do rsp ... end

Send a request via the gateway, and return at once. The block is called later with
the response, in a background task that is returned. `fetch(task)` gives the value of
the block. An error thrown by the block fails the task, and is not logged, so wrap
the call in `errormonitor()` if nothing waits for the task.

The arguments are the same as for the blocking `request()`. The timeout counts from
the time of sending. If a message type `T` is specified, the block is called only
with a response of type `T`, and responses of other types stay in the queue.

`ontimeout` decides what happens if no response arrives within the timeout:
- `:warn` logs a warning, and the value of the task is `nothing`.
- `:ignore` does nothing, and the value of the task is `nothing`.
- `:call` calls the block with `nothing`.
- A function `f` is called as `f()`, and its value is the value of the task.

If the gateway is closed while waiting, the task fails with a `GatewayClosedError`.
If the master container denies the request, the task fails with an
`AuthFailureError`. A request that is not sent because the queue of outgoing messages
is full is treated as one that timed out. A request cannot be canceled.

# Examples:
```julia
tasks = map(reqs) do req
  request(aid, req) do rsp
    rsp.performative
  end
end
performatives = fetch.(tasks)

errormonitor(request(aid, req, 1000; ontimeout = :call) do rsp
  rsp === nothing && return @warn "no reply"
  @info "got \$(rsp.performative)"
end)
```
"""
function request(f::Function, gw::Gateway, msg::Message, timeout=gw.timeout[]; ontimeout=:warn)
  _request(f, gw, msg, Reply{Message}(msg.messageID), timeout, ontimeout)
end

function request(f::Function, gw::Gateway, msg::Message, ::Type{T}, timeout=gw.timeout[]; ontimeout=:warn) where T
  _request(f, gw, msg, Reply{T}(msg.messageID), timeout, ontimeout)
end

function _request(f, gw::Gateway, msg, filt, timeout, ontimeout)
  _check_ontimeout(ontimeout)
  l, sent = _send_listening(gw, msg, filt, true)
  deadline = _deadline(sent ? timeout : 0)
  @async begin
    rsp = try
      @lock gw.msgs_lock _await(gw, l, nothing, deadline)
    finally
      @lock gw.msgs_lock _unlisten(gw, l)
    end
    rsp === nothing ? _timedout(f, ontimeout, gw, msg) : f(rsp)
  end
end

"""
    Conversation

The messages received in reply to a request sent with `send(gw, msg) do c ... end`.
It is passed to the block, which reads the replies using `receive(c, ...)`.
"""
struct Conversation
  gw::Gateway
  listener::Listener
end

Base.show(io::IO, c::Conversation) = print(io, "Conversation/", c.gw)

"""
    task = send(gw, msg) do c ... end

Send a request via the gateway, and return at once. The block runs in a background
task that is returned, and reads the replies to the request one at a time using
`receive(c, ...)`, where `c` is the `Conversation` passed to the block. This suits
a request that gets several replies.

Every reply to the request that arrives before the block ends belongs to the block.
Replies that the block did not read are put back in the queue of the gateway when
the block ends.

At most $(MAX_QUEUE_LEN) unread replies are kept. If more arrive before the block
reads them, the oldest are dropped.

`fetch(task)` gives the value of the block. An error thrown by the block fails the
task, and is not logged, so wrap the call in `errormonitor()` if nothing waits for
the task. If the gateway is closed while the block waits for a reply, `receive(c, ...)`
throws a `GatewayClosedError`. If the master container denies the request,
`receive(c, ...)` throws an `AuthFailureError`. If the request is not sent because
the queue of outgoing messages is full, the block runs but gets no replies.

# Examples:
```julia
errormonitor(send(aid, req) do c
  rsp = receive(c, BareMessage, 1000)
  rsp === nothing && return @warn "no reply"
  rsp.performative == Performative.AGREE || return @warn "refused"
  ntf = receive(c, MyNtf, 10000)
  ntf === nothing && return @warn "gave up waiting"
  @info "done"
end)
```
"""
function send(f::Function, gw::Gateway, msg::Message)
  l, _ = _send_listening(gw, msg, Reply{Message}(msg.messageID), false)
  @async try
    f(Conversation(gw, l))
  finally
    @lock gw.msgs_lock _unlisten(gw, l)
  end
end

"""
    msg = receive(c::Conversation[, filter][, timeout])

Receive a reply to the request of a conversation. The oldest unread reply that
matches the filter is returned. Replies that do not match are skipped, and stay
available for a later `receive(c, ...)`.

The filter may be a message type, which may be a union of message types, or a
function that takes a message and returns `true` or `false`. The timeout is
specified in milliseconds. If no timeout is specified, the call does not wait. If a
negative timeout is specified, the call waits until a matching reply arrives.
Returns `nothing` if no matching reply arrives within the timeout. Throws
`GatewayClosedError` if the gateway is closed, or closes while waiting, and
`AuthFailureError` if the master container denied the request.
"""
receive(c::Conversation, timeout::Int=0) = _receive(c, nothing, timeout)
receive(c::Conversation, filt, timeout=0) = _receive(c, filt, timeout)
receive(c::Conversation, ::Type{T}, timeout=0) where T = _receive(c, T, timeout)::Union{T,Nothing}

_receive(c::Conversation, filt, timeout) = @lock c.gw.msgs_lock _await(c.gw, c.listener, filt, _deadline(timeout))

"""
    flush(gw)

Flush the incoming message queue.
"""
function Base.flush(gw::Gateway)
  @lock gw.msgs_lock empty!(gw.msgqueue)
  nothing
end
