export Platform, RealTimePlatform, add, currenttimemillis, delay, containers, isrunning, start, shutdown
export Container, StandaloneContainer, SlaveContainer, canlocateagent, containsagent, agent, agents
export register, deregister, services, add, agentforservice, agentsforservice, canlocateagent, ps
export name!, state, autoclone, autoclone!, addlistener, removelistener, buildversion
export queuesize!, platformsend, loglevel!, store
export Agent, @agent, name, platform, send, subscribe, unsubscribe, stop, receive, request
export Behavior, done, priority, block, restart, stop, isblocked, OneShotBehavior, CyclicBehavior
export WakerBehavior, TickerBehavior, MessageBehavior, ParameterMessageBehavior, BackoffBehavior, PoissonBehavior
export backoff, tickcount

"""
Base type for platforms. A platform provides the clock and the timing for the
containers that run on it. `RealTimePlatform` is the only platform available.
"""
abstract type Platform end

abstract type Container end

"""
Base type for agents. Agent types are defined with the `@agent` macro, which adds
the fields that an agent needs.
"""
abstract type Agent end

"""
Base type for behaviors. A behavior is added to an agent with `add()`, and carries
out a part of the work of the agent, such as handling a message or running
periodically.
"""
abstract type Behavior end

### fallbacks

name(::Nothing) = "-"
platform(::Nothing) = nothing
currenttimemillis(::Nothing) = round(Int64, time() * 1000)
nanotime(::Nothing) = Int64(time_ns())
delay(::Nothing, millis) = sleep(millis/1000)

"""
    loglevel!(level)

Set log level. Supported levels include `:debug`, `:info`, `:warn`, `:error`, `:none`.
The equivalent Julia `Logging.Debug`, `Logging.Info`, etc levels may also be used.
"""
function loglevel!(level)
  # requires JULIA_DEBUG environment variable to be setup correctly
  (level === Logging.Debug || level === :debug) && return disable_logging(Logging.BelowMinLevel)
  (level === Logging.Info || level === :info) && return disable_logging(Logging.Debug)
  (level === Logging.Warn || level === :warn) && return disable_logging(Logging.Info)
  (level === Logging.Error || level === :error) && return disable_logging(Logging.Warn)
  (level === Logging.AboveMaxLevel || level === :none) && return disable_logging(Logging.Error)
  throw(ArgumentError("Bad loglevel (allowed values are :debug, :info, :warn, :error, :none)"))
end

### realtime platform

"Real-time platform."
Base.@kwdef struct RealTimePlatform <: Platform
  containers = Container[]
  running = Ref(false)
  term = Threads.Condition()
end

function Base.show(io::IO, p::RealTimePlatform)
  print(io, "RealTimePlatform[running=", p.running[], ", containers=", length(p.containers), "]")
end

"""
    currenttimemillis(platform::Platform)

Get current time for the platform, in milliseconds since the Unix epoch (UTC). This
is the same time base as `currentTimeMillis()` in Java. Use it for timestamps, and
use `nanotime()` to measure elapsed time.
"""
currenttimemillis(::RealTimePlatform) = round(Int64, time() * 1000)

"""
    nanotime(platform::Platform)

Get the time in nanoseconds from an arbitrary origin, on a clock that is not affected
by changes to the system time. This is the equivalent of `nanoTime()` in Java. Use it
only to measure elapsed time.
"""
nanotime(::RealTimePlatform) = Int64(time_ns())

"""
    delay(platform::Platform, millis)

Sleep for millis ms on the platform.
"""
delay(::RealTimePlatform, millis) = sleep(millis/1000)

"""
    containers(platform::Platform)

Get list of containers running on the platform.
"""
containers(p::RealTimePlatform) = p.containers

"""
    isrunning(platform::Platform)

Check if platform is running.
"""
isrunning(p::RealTimePlatform) = p.running[]

"""
    buildversion(platform::Platform)

Get build version of the platform.
"""
buildversion(::RealTimePlatform) = VERSION

"""
    add(platform::Platform, container::Container)

Run a container on a platform.
"""
function add(p::RealTimePlatform, c::Container)
  platform(c) === p || throw(ArgumentError("Container bound to another platform"))
  push!(p.containers, c)
  p.running[] && start(c)
  nothing
end

"""
    start(platform::Platform)

Start the platform and all containers running on the platform.
"""
function start(p::RealTimePlatform)
  p.running[] && return p
  @debug "Starting RealTimePlatform..."
  p.running[] = true
  foreach(start, p.containers)
  @debug "RealTimePlatform is running"
  p
end

"""
    shutdown(platform::Platform)

Stop the platform and all containers running on the platform.
"""
function shutdown(p::RealTimePlatform)
  p.running[] || return
  @debug "Stopping RealTimePlatform..."
  foreach(shutdown, p.containers)
  p.running[] = false
  @debug "Stopped RealTimePlatform"
  lock(() -> notify(p.term), p.term)
  nothing
end

"""
    wait(platform::Platform)

Wait for platform to finish running. Blocks until all containers running on
the platform have shutdown.
"""
function Base.wait(p::RealTimePlatform)
  lock(p.term) do
    while isrunning(p)
      wait(p.term)
    end
  end
end

### standalone & slave containers

"Standalone container."
struct StandaloneContainer{T <: Platform} <: Container
  name::Base.RefValue{String}
  platform::T
  agents::Dict{String,Agent}
  topics::Dict{AgentID,Set{Agent}}
  services::Dict{String,Set{AgentID}}
  running::Base.RefValue{Bool}
  initing::Base.RefValue{Bool}
  timeout::Base.RefValue{Int}
  directory_timeout::Base.RefValue{Int}
end

"Slave container."
struct SlaveContainer{T <: Platform} <: Container
  name::Base.RefValue{String}
  platform::T
  agents::Dict{String,Agent}
  topics::Dict{AgentID,Set{Agent}}
  services::Dict{String,Set{AgentID}}
  running::Base.RefValue{Bool}
  initing::Base.RefValue{Bool}
  link::Link
  ownsplatform::Bool
  timeout::Base.RefValue{Int}
  directory_timeout::Base.RefValue{Int}
end

"""
    Container(; timeout, directory_timeout)
    Container(platform::Platform; timeout, directory_timeout)
    Container(platform::Platform, name; timeout, directory_timeout)

Create a standalone container running on a real-time platform (if unspecified).
If a name is not specified, a unique name is randomly generated.

`timeout` is the default timeout in milliseconds for requests and parameter access
by agents in the container. `directory_timeout` is the default timeout for directory
queries, which has no effect in a standalone container as its queries are answered
locally. They default to the values set by `default_timeout()` and
`default_directory_timeout()`.
"""
function Container(p=RealTimePlatform(), name=string(uuid4()); timeout=Fjage.timeout[],
    directory_timeout=Fjage.directory_timeout[]
)
  c = StandaloneContainer(Ref(name), p, Dict{String,Agent}(), Dict{AgentID,Set{Agent}}(),
    Dict{String,Set{AgentID}}(), Ref(false), Ref(false), Ref{Int}(timeout), Ref{Int}(directory_timeout))
  add(p, c)
  c
end

"""
    SlaveContainer(host, port; reconnect=true, ownsplatform=false, timeout, directory_timeout)
    SlaveContainer(host, port, name; ...)
    SlaveContainer(platform::Platform, host, port; ...)
    SlaveContainer(platform::Platform, host, port, name; ...)

Create a slave container running on a real-time platform (if unspecified),
optionally with a specified name. If a name is not specified, a unique name
is randomly generated.

The container connects to the master container when it is started, and `start()`
throws a `ConnectionFailedError` if that single attempt fails. If `reconnect` is
`true`, the container reconnects automatically when an established connection is
lost. While it is reconnecting, messages for remote agents are queued, and queries
to the master container keep waiting until their timeout.

`timeout` is the default timeout in milliseconds for requests and parameter access
by agents in the container, and `directory_timeout` is the default timeout for
queries to the master container, such as `agentforservice()`. They default to the
values set by `default_timeout()` and `default_directory_timeout()`.
"""
SlaveContainer(host, port; kwargs...) = SlaveContainer(RealTimePlatform(), host, port; kwargs...)
SlaveContainer(host, port, name; kwargs...) = SlaveContainer(RealTimePlatform(), host, port, name; kwargs...)

function SlaveContainer(p::Platform, host, port, name=string(uuid4()); reconnect=true, ownsplatform=false,
    timeout=Fjage.timeout[], directory_timeout=Fjage.directory_timeout[]
)
  c = SlaveContainer(Ref(name), p, Dict{String,Agent}(), Dict{AgentID,Set{Agent}}(),
    Dict{String,Set{AgentID}}(), Ref(false), Ref(false), Link(host, port, reconnect), ownsplatform,
    Ref{Int}(timeout), Ref{Int}(directory_timeout))
  add(p, c)
  c
end

"""
    name(container::Container)

Get name of the container.
"""
name(c::Container) = c.name[]

"""
    name!(container::Container, s)

Set name of the container.
"""
name!(c::Container, s::AbstractString) = (c.name[] = s)

function Base.show(io::IO, c::Container)
  print(io, typeof(c), "[name=\"", name(c), "\", running=", c.running[], ", agents=", length(c.agents), "]")
end

"""
    default_timeout(container::Container, millis)

Set the default timeout for requests and parameter access by agents in the container.
"""
default_timeout(c::Container, millis) = (c.timeout[] = millis)

"""
    default_directory_timeout(container::Container, millis)

Set the default timeout for directory queries made to the master container by a
slave container. It has no effect in a standalone container.
"""
default_directory_timeout(c::Container, millis) = (c.directory_timeout[] = millis)

_timeout(c::Container) = c.timeout[]
_directory_timeout(c::Container) = c.directory_timeout[]
_directory_timeout(::Nothing) = directory_timeout[]

"""
    platform(container::Container)

Get platform on which the container is running.
"""
platform(c::Container) = c.platform

"""
    isrunning(container::Container)

Check if the container is running.
"""
isrunning(c::Container) = c.running[]

"""
    state(container::Container)

Get a human-readable state of the container.
"""
state(c::Container) = isrunning(c) ? "Running" : "Not running"

"""
    autoclone(container::Container)

Check if the container is configured to automatically clone messages on send.
"""
autoclone(::Container) = false

"""
    autoclone!(container::Container, b)

Configure container to automatically clone (or not clone) messages on send. Currently
auto-cloning is unimplemented, and so `b` can only be `false`.
"""
autoclone!(::Container, b::Bool) = b && throw(ArgumentError("autoclone not supported"))

"""
    addlistener(container::Container, listener)

Add message listener to container. Unimplemented.
"""
addlistener(::Container, listener) = throw(ErrorException("Listeners not supported"))

"""
    removelistener(container::Container, listener)

Remove message listener from container.
"""
removelistener(::Container, listener) = false

"""
    containsagent(container::Container, aid::AgentID)
    containsagent(container::Container, name::AbstractString)

Check if an agent is running in the container.
"""
containsagent(c::Container, aid::AgentID) = name(aid) ∈ keys(c.agents)
containsagent(c::Container, name::AbstractString) = name ∈ keys(c.agents)

"""
    canlocateagent(container::Container, aid::AgentID[, timeout])
    canlocateagent(container::Container, name::AbstractString[, timeout])

Check if an agent is running in the container, or in any of the remote containers.

A slave container asks the master container for the agents in all containers and
gateways connected to it. It throws `FjageTimeoutError` if the master container does
not respond within `timeout` milliseconds, and `AuthFailureError` if it denies the
query. A slave container that is not running only knows its own agents.
"""
canlocateagent(c::StandaloneContainer, a, timeout=nothing) = containsagent(c, a)

function canlocateagent(c::SlaveContainer, aid, timeout=c.directory_timeout[])
  c.running[] || return false
  containsagent(c, aid) && return true
  rsp = _ask(c.link, JsonObject("action" => "agents"), timeout)
  rsp !== nothing && (aid isa AgentID ? name(aid) : aid) ∈ get(rsp, "agentIDs", ())
end

"""
    agent(container::Container, aid::AgentID)
    agent(container::Container, name::AbstractString)

Get the agent ID of an agent specified by name or its agent ID.
"""
agent(c::Container, name::AbstractString) = name ∈ keys(c.agents) ? c.agents[name] : nothing
agent(c::Container, aid::AgentID) = agent(c, name(aid))

"""
    agents(container::Container)

Get list of agents running in the container.
"""
agents(c::Container) = collect(values(c.agents))

"""
    services(container::Container)

Get list of services running in the container.
"""
services(c::Container) = collect(keys(c.services))

"""
    add(container::Container, agent)
    add(container::Container, name, agent)

Run an agent in a container. If the name is not specified, a unique name is randomly
generated. Throws `ArgumentError` if the name is in use.

A running slave container asks the master container whether the name is in use. It
throws `FjageTimeoutError` if the master container does not respond, and
`AuthFailureError` if it denies the query. The agent is not added in either case.
"""
function add(c::Container, name::AbstractString, a::Agent)
  startswith(name, "gateway-") && throw(ArgumentError("Agent names starting with gateway- are reserved"))
  canlocateagent(c, name) && throw(ArgumentError("Duplicate agent name"))
  a._container = c
  a._aid = AgentID(name)
  c.agents[name] = a
  c isa SlaveContainer && isrunning(c) && _update_watch(c)
  if c.running[]
    c.initing[] || _mark_started(a)
    init(a)
  end
  @async _msgloop(a)
  @debug "Added agent $(name)::$(typeof(a))"
  a._aid
end

add(c::Container, a::Agent) = add(c, string(typeof(a)) * "-" * string(uuid4())[1:8], a)

"""
    kill(container::Container, aid::AgentID)
    kill(container::Container, name::AbstractString)
    kill(container::Container, agent::Agent)

Stop an agent running in a container.
"""
function Base.kill(c::Container, aid::AbstractString)
  containsagent(c, aid) || return false
  a = c.agents[aid]
  if c.running[]
    foreach(stop, _behaviors_snapshot(a))
    lock(() -> notify(a._processmsg, false), a._processmsg)
    shutdown(a)
  end
  a._container = nothing
  a._aid = nothing
  _clear_behaviors!(a)
  foreach(kv -> delete!(kv[2], a), c.topics)
  foreach(kv -> delete!(kv[2], AgentID(aid)), c.services)
  delete!(c.agents, aid)
  @debug "Killed agent $(aid)"
  true
end

Base.kill(c::Container, aid::AgentID) = kill(c, name(aid))
Base.kill(c::Container, a::Agent) = kill(c, AgentID(a))

"""
    start(container::Container)

Start a container.
"""
function start(c::StandaloneContainer)
  c.running[] && return c
  if !isrunning(c.platform)
    length(containers(c.platform)) > 1 && throw(ArgumentError("Platform is not running"))
    start(platform(c))
    return c
  end
  @debug "Starting StandaloneContainer..."
  c.running[] = true
  c.initing[] = true
  foreach(kv -> init(kv[2]), c.agents)
  @debug "StandaloneContainer is running"
  c.initing[] = false
  foreach(kv -> _start_behaviors(kv[2]), c.agents)
  c
end

function start(c::SlaveContainer)
  c.running[] && return c
  if !isrunning(c.platform)
    length(containers(c.platform)) > 1 && throw(ArgumentError("Platform is not running"))
    start(platform(c))
    return c
  end
  @debug "Starting SlaveContainer..."
  @debug "SlaveContainer connecting to $(c.link.host):$(c.link.port)..."
  _open(c.link)
  @debug "SlaveContainer connected"
  c.running[] = true
  c.initing[] = true
  foreach(kv -> init(kv[2]), c.agents)
  @debug "SlaveContainer is running"
  # behaviors to be started and c.initing[] reset on _alive()
  @async _run(c)
  c
end

function _alive(c::SlaveContainer)
  c.initing[] || return
  c.initing[] = false
  foreach(kv -> _start_behaviors(kv[2]), c.agents)
end

"""
    shutdown(container::Container)

Stop a container and all agents running in it.
"""
function shutdown(c::StandaloneContainer)
  c.running[] || return
  @debug "Stopping StandaloneContainer..."
  foreach(name -> kill(c, name), keys(c.agents))
  empty!(c.agents)
  empty!(c.topics)
  empty!(c.services)
  c.running[] = false
  @debug "Stopped StandaloneContainer"
  nothing
end

function shutdown(c::SlaveContainer)
  c.running[] || return
  @debug "Stopping SlaveContainer..."
  foreach(name -> kill(c, name), keys(c.agents))
  empty!(c.agents)
  empty!(c.topics)
  empty!(c.services)
  c.running[] = false
  _shut(c.link, nothing)
  @debug "Stopped SlaveContainer"
  if c.ownsplatform
    shutdown(platform(c))
  end
  nothing
end

_onclose(c::SlaveContainer) = shutdown(c)

function _deny(c::SlaveContainer, id)
  err = AuthFailureError("request denied by master container")
  for a ∈ values(c.agents)
    lock(a._processmsg) do
      for (filt, ch, _) ∈ a._listeners
        filt isa Reply && filt.id == id || continue
        try
          isready(ch) || put!(ch, err)
        catch
          # channel closed by a listener that is deregistering
        end
      end
    end
  end
  nothing
end

_shutdown(c::SlaveContainer) = shutdown(platform(c))

"""
    subscribe(c::Container, topic::AgentID, agent::Agent)

Subscribe `agent` running in container `c` to `topic`.
"""
function subscribe(c::StandaloneContainer, t::AgentID, a::Agent)
  t ∈ keys(c.topics) || (c.topics[t] = Set{Agent}())
  push!(c.topics[t], a)
  true
end

"""
    unsubscribe(c::Container, topic::AgentID, agent::Agent)

Unsubscribe `agent` running in container `c` from `topic`.
"""
function unsubscribe(c::StandaloneContainer, a::Agent)
  foreach(t -> delete!(c.topics[t], a), keys(c.topics))
  nothing
end

function unsubscribe(c::StandaloneContainer, t::AgentID, a::Agent)
  t ∈ keys(c.topics) || return false
  delete!(c.topics[t], a)
  true
end

function subscribe(c::SlaveContainer, t::AgentID, a::Agent)
  t.istopic || (t = topic(t))
  t ∈ keys(c.topics) || (c.topics[t] = Set{Agent}())
  push!(c.topics[t], a)
  _update_watch(c)
  true
end

"""
    unsubscribe(c::Container, agent::Agent)

Unsubscribe `agent` running in container `c` from all topics.
"""
function unsubscribe(c::SlaveContainer, a::Agent)
  foreach(t -> delete!(c.topics[t], a), keys(c.topics))
  _update_watch(c)
  nothing
end

function unsubscribe(c::SlaveContainer, t::AgentID, a::Agent)
  t.istopic || (t = topic(t))
  t ∈ keys(c.topics) || return false
  delete!(c.topics[t], a)
  _update_watch(c)
  true
end

"""
    register(c::Container, aid::AgentID, svc::AbstractString)

Register agent `aid` as providing service `svc`.
"""
function register(c::Container, aid::AgentID, svc::AbstractString)
  svc ∈ keys(c.services) || (c.services[svc] = Set{AgentID}())
  push!(c.services[svc], aid)
  true
end

"""
    deregister(c::Container, aid::AgentID)

Deregister agent `aid` from providing any services.
"""
function deregister(c::Container, aid::AgentID)
  foreach(svc -> delete!(c.services[svc], aid), keys(c.services))
  nothing
end

"""
    deregister(c::Container, aid::AgentID, svc::AbstractString)

Deregister agent `aid` from providing service `svc`.
"""
function deregister(c::Container, aid::AgentID, svc::AbstractString)
  svc ∈ keys(c.services) || return false
  delete!(c.services[svc], aid)
  true
end

"""
    agentforservice(c::Container, svc::AbstractString, owner::Agent[, timeout])

Lookup any agent providing the service `svc`, and return an `AgentID` owned
by `owner`. Returns `nothing` if no agent providing specified service found.

A slave container asks the master container. It throws `FjageTimeoutError` if the
master container does not respond within `timeout` milliseconds, and
`AuthFailureError` if it denies the query. A slave container that is not running
returns `nothing`.
"""
function agentforservice(c::StandaloneContainer, svc::AbstractString, owner::Agent, timeout=nothing)
  svc ∈ keys(c.services) || return nothing
  AgentID(name(first(c.services[svc])), false, owner)
end

"""
    agentsforservice(c::Container, svc::AbstractString, owner::Agent[, timeout])

Lookup all agents providing the service `svc`, and return list of `AgentID` owned
by `owner`. Returns an empty list if no agent providing specified service found.

A slave container asks the master container. It throws `FjageTimeoutError` if the
master container does not respond within `timeout` milliseconds, and
`AuthFailureError` if it denies the query. A slave container that is not running
returns an empty list.
"""
function agentsforservice(c::StandaloneContainer, svc::AbstractString, owner::Agent, timeout=nothing)
  svc ∈ keys(c.services) || return AgentID[]
  [AgentID(name(s), false, owner) for s ∈ c.services[svc]]
end

function agentforservice(c::SlaveContainer, svc::AbstractString, owner::Agent, timeout=c.directory_timeout[])
  rsp = _ask(c.link, JsonObject("action" => "agentForService", "service" => svc), timeout)
  rsp !== nothing && haskey(rsp, "agentID") ? AgentID(rsp["agentID"], false, owner) : nothing
end

function agentsforservice(c::SlaveContainer, svc::AbstractString, owner::Agent, timeout=c.directory_timeout[])
  rsp = _ask(c.link, JsonObject("action" => "agentsForService", "service" => svc), timeout)
  rsp !== nothing && haskey(rsp, "agentIDs") ? [AgentID(a, false, owner) for a ∈ rsp["agentIDs"]] : AgentID[]
end

"""
    send(c::Container, msg)

Send message `msg` to recipient specified in the message. Return `true` if the
message is accepted for delivery, `false` otherwise. A message with no recipient
cannot be delivered.
"""
send(c::Container, msg) = send(c, msg, true)
send(c::Container, msg, relay) = msg.recipient !== nothing && _deliver(c, msg, relay)

"""
    ps(c::Container[, timeout])

Get a list of agents running in a container. The list contains tuples of agent
name and agent type. The agent type may be an empty string for agents running in
remote containers, if the containers do not support type query.

A slave container asks the master container. It throws `FjageTimeoutError` if the
master container does not respond within `timeout` milliseconds, and
`AuthFailureError` if it denies the query. A slave container that is not running
lists only its own agents.
"""
ps(c::StandaloneContainer, timeout=nothing) = _agents_types(c)

function ps(c::SlaveContainer, timeout=c.directory_timeout[])
  rsp = _ask(c.link, JsonObject("action" => "agents"), timeout)
  rsp === nothing && return _agents_types(c)
  ids = get(rsp, "agentIDs", nothing)
  ids === nothing && return Tuple{String,String}[]
  types = get(rsp, "agentTypes", nothing)
  types !== nothing && length(types) == length(ids) && return collect(zip(ids, types))
  [(a, "") for a ∈ ids]
end

function _deliver(c::StandaloneContainer, msg::Message)
  c.running[] || return false
  if name(msg.recipient) ∈ keys(c.agents)
    _deliver(c.agents[name(msg.recipient)], msg)
  elseif msg.recipient ∈ keys(c.topics)
    foreach(a -> _deliver(a, msg), c.topics[msg.recipient])
  else
    @debug "Message $(msg) undeliverable"
    return false
  end
  true
end

_deliver(c::StandaloneContainer, msg::Message, relay::Bool) = _deliver(c, msg)

function _deliver(::Nothing, msg::Message)
  @debug "Delivered message $(msg) to nowhere"
  false
end

_agents(c::SlaveContainer) = collect(keys(c.agents))
_agents_types(c::Container) = [(k, string(typeof(v))) for (k, v) ∈ c.agents]
_services(c::SlaveContainer) = collect(keys(c.services))

_islocal(c::Container, t::AgentID) = any(keys(c.agents)) do k
  a = AgentID(k)
  t == a || t == topic(a)
end

_subscribed(c::SlaveContainer, name) = name ∈ _subscriptions(c)

function _subscriptions(c::SlaveContainer)
  ks = filter(k -> !_islocal(c, k), keys(c.topics))
  collect(string.(ks))
end

function _agentsforservice(c::Container, svc::AbstractString)
  svc ∈ keys(c.services) || return AgentID[]
  collect(c.services[svc])
end

function _deliver(c::SlaveContainer, msg::Message, relay::Bool)
  c.running[] || return false
  # message for local agent
  if !istopic(msg.recipient) && name(msg.recipient) ∈ keys(c.agents)
    _deliver(c.agents[name(msg.recipient)], msg)
    return true
  end
  # message for local topics / subscribed remote topics
  if msg.recipient ∈ keys(c.topics)
    if _islocal(c, msg.recipient)
      # we own the topic, so deliver to all local subscribers
      foreach(a -> _deliver(a, msg), c.topics[msg.recipient])
    elseif name(msg.sender) ∈ keys(c.agents)
      # sender is local, so deliver to all local subscribers only on the way out
      relay && foreach(a -> _deliver(a, msg), c.topics[msg.recipient])
    else
      # sender is remote, so deliver to all local subscribers
      foreach(a -> _deliver(a, msg), c.topics[msg.recipient])
    end
  end
  # message to get master container to relay
  if relay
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
    return _transmit(c.link, json) || !isempty(get(c.topics, msg.recipient, ()))
  end
  # undeliverable
  if !istopic(msg.recipient)
    @debug "Message $(msg) undeliverable"
    return false
  end
  true
end

_deliver(c::SlaveContainer, msg::Message) = _deliver(c, msg, true)

### stacktrace pretty printing & auto-reconnection

"""
    logerror(f::Function; level=Logging.Error)
    logerror(f::Function, src; level=Logging.Error)

Run function `f()` and log any errors that occur, at log level `level`.
"""
function logerror(f::Function, src=nothing; level=Logging.Error)
  try
    f()
  catch
    logerror(src; level)
  end
end

"""
    logerror(; level=Logging.Error)
    logerror(src; level=Logging.Error)

Log current exception with a stack trace, at log level `level`.
"""
function logerror(src=nothing; level=Logging.Error)
  io = IOBuffer()
  src === nothing || print(io, "[$src] ")
  # Base.show_exception_stack is a Julia internal that may change between Julia versions
  Base.show_exception_stack(IOContext(io, :limit => true), current_exceptions())
  @logmsg level String(take!(io))
end

reconnect(::Nothing, ex) = false
reconnect(c::StandaloneContainer, ex) = false
function reconnect(c::SlaveContainer, ex)
  c.link.reconnect || return false
  isopen(c.link.sock) && return false
  ex isa Base.IOError || return false
  @warn "Connection lost..."
  true
end

_timeout(a::Agent) = _timeout(container(a))

### agent

"""
The `@agent` macro is used to define a Fjage agent. The macro takes in a `struct`
definition and converts it into an agent definition. The fields in the struct are
treated as agent attributes. Fjage agent types are subtypes of `Fjage.Agent`
and are mutable.

The `struct` definition may include initialization, as supported by the
`Base.@kwdef` macro.

# Examples:
```julia
using Fjage

@agent struct MyAgent
  field1::Int = 1
  field2::String = "hello"
end

abstract type SpecialAgent <: Fjage.Agent end

@agent struct MySpecialAgent <: SpecialAgent
  agentnumber::Int = 007
  licensedtokill::Bool = true
end
```
"""
macro agent(sdef)
  if @capture(sdef, struct T_ <: P_ fields__ end)
    push!(fields, :(_aid::Union{Fjage.AgentID,Nothing} = nothing))
    push!(fields, :(_container::Union{Fjage.Container,Nothing} = nothing))
    push!(fields, :(_behaviors::Set{Fjage.Behavior} = Set{Fjage.Behavior}()))
    push!(fields, :(_listeners::Vector{Tuple{Any,Channel,Int}} = Tuple{Any,Channel,Int}[]))
    push!(fields, :(_msgqueue::Vector{Fjage.Message} = Fjage.Message[]))
    push!(fields, :(_processmsg::Threads.Condition = Threads.Condition()))
    push!(fields, :(_lock::ReentrantLock = ReentrantLock()))
    push!(fields, :(_behaviors_lock::ReentrantLock = ReentrantLock()))
    push!(fields, :(_started::Bool = false))
    push!(fields, :(_running::Set{Fjage.Behavior} = Set{Fjage.Behavior}()))
    :( Base.@kwdef mutable struct $T <: $P; $(fields...); end ) |> esc
  elseif @capture(sdef, struct T_ fields__ end)
    push!(fields, :(_aid::Union{Fjage.AgentID,Nothing} = nothing))
    push!(fields, :(_container::Union{Fjage.Container,Nothing} = nothing))
    push!(fields, :(_behaviors::Set{Fjage.Behavior} = Set{Fjage.Behavior}()))
    push!(fields, :(_listeners::Vector{Tuple{Any,Channel,Int}} = Tuple{Any,Channel,Int}[]))
    push!(fields, :(_msgqueue::Vector{Fjage.Message} = Fjage.Message[]))
    push!(fields, :(_processmsg::Threads.Condition = Threads.Condition()))
    push!(fields, :(_lock::ReentrantLock = ReentrantLock()))
    push!(fields, :(_behaviors_lock::ReentrantLock = ReentrantLock()))
    push!(fields, :(_started::Bool = false))
    push!(fields, :(_running::Set{Fjage.Behavior} = Set{Fjage.Behavior}()))
    :( Base.@kwdef mutable struct $T <: Fjage.Agent; $(fields...); end ) |> esc
  else
    @error "Bad agent definition"
  end
end

Base.show(io::IO, a::Agent) = print(io, typeof(a), "(", something(AgentID(a), "-"), ")")

"""
    init(a::Agent)

Initialization function for an agent. The default implementation calls `setup(a)`,
and adds a `ParameterMessageBehavior` to support agent parameters, a
`MessageBehavior` that calls `processrequest(a, msg)` for REQUEST messages or
`processmessage(a, msg)` for all other messages, and a `OneShotBehavior` that
calls `startup(a)` once the agent is running. An agent may provide a method
if these default behaviors are desired.

# Examples:
```julia
using Fjage

@agent struct MyBareAgent end

function Fjage.init(a::MyBareAgent)
  @info "MyBareAgent init"
end
```
"""
function init(a::Agent)
  @debug "Agent $(AgentID(a)) init"
  setup(a)
  add(a, OneShotBehavior((a, b) -> startup(a)))
  add(a, ParameterMessageBehavior())
  add(a, MessageBehavior() do a, b, msg
    if msg.performative == Performative.REQUEST
      rsp = processrequest(a, msg)
      if rsp === nothing
        send(a, Message(msg, Performative.NOT_UNDERSTOOD))
      else
        send(a, rsp)
      end
    else
      processmessage(a, msg)
    end
  end)
end


@doc """
    setup(a::Agent)

Unless an agent overrides its `init(a)` function, the default behavior for an agent
is to call `setup(a)` during initialization, and `startup(a)` once the agent
is running. Typically, the `setup(a)` function is used to register services, and
the `startup(a)` function is used to lookup services from other agents. Behaviors
may be added in either of the functions.

# Examples:
```julia
using Fjage

@agent struct MyAgent end

function Fjage.setup(a::MyAgent)
  @info "MyAgent setting up"
end

function Fjage.startup(a::MyAgent)
  @info "MyAgent started"
end
```
""" setup
@doc (@doc setup) startup

setup(a::Agent) = nothing
startup(a::Agent) = nothing

"""
    processrequest(a::Agent, req)

Unless an agent overrides its `init(a)` function, the default behavior for an agent
is to add a `MessageBehavior` that calls `processrequest(a, req)` when it
receives any message with a performative `REQUEST`. The return value of the
function must be either `nothing` or a response message. If a response message
is returned, it is sent. If `nothing` is returned, a default response with
performative `NOT_UNDERSTOOD` is sent back. An agent may provide methods to
handle specific messages. For unhandled requests, the default implementation
just returns a `nothing`.

# Examples:
```julia
using Fjage

@message "org.arl.fjage.demo.MySpecialReq" struct MySpecialReq end

@agent struct MyAgent end

function Fjage.processrequest(a::MyAgent, req::MySpecialReq)
  # do something useful with the request here...
  # and return an AGREE response
  Message(req, Performative.AGREE)
end
```
"""
processrequest(@nospecialize(a::Agent), @nospecialize(req)) = nothing

"""
    processmessage(a::Agent, msg)

Unless an agent overrides its `init(a)` function, the default behavior for an agent
is to add a `MessageBehavior` that calls `processmessage(a, msg)` when it
receives any message (with the exception of messages with performative `REQUEST`,
for which `processrequest(a, msg)` is called instead). An agent may provide methods to
handle specific messages.

# Examples:
```julia
using Fjage

@message "org.arl.fjage.demo.MySpecialNtf" struct MySpecialNtf end

@agent struct MyAgent end

function Fjage.processmessage(a::MyAgent, msg::MySpecialNtf)
  # do something useful with the message here...
end
```
"""
processmessage(@nospecialize(a::Agent), @nospecialize(msg)) = nothing

"""
    shutdown(a::Agent)

This function is called when an agent terminates. An agent may provide a
method to handle termination, if desired.

# Examples:
```julia
using Fjage

@agent struct MyAgent end

function Fjage.shutdown(a::MyAgent)
  @info "MyAgent shutting down"
end
```
"""
function shutdown(a::Agent)
  @debug "MyAgent terminated"
end

"""
    stop(a::Agent)
    stop(a::Agent, msg)

Terminates an agent, optionally with an error message to be logged, explaining
the reason for termination.

  # Examples:
```julia
using Fjage

@agent struct MyAgent
  criticalagent::Union{AgentID,Nothing} = nothing
end

function Fjage.startup(a::MyAgent)
  a.criticalagent = agentforservice("CriticalService")
  a.criticalagent === nothing && return stop(a, "Could not find an agent providing CriticalService")
  @info "MyAgent up and running"
end
```
"""
function stop(a::Agent)
  kill(container(a), a)
  nothing
end

function stop(a::Agent, msg)
  @error "Agent $(AgentID(a)) died: $(msg)"
  stop(a)
end

"""
    platform(a::Agent)

Get platform on which the agent's container is running.
"""
platform(a::Agent) = platform(container(a))

"""
    container(a::Agent)

Get container in which the agent is running.
"""
container(a::Agent) = a._container

"""
    AgentID(a::Agent)

Get the `AgentID` of the agent.
"""
AgentID(a::Agent) = a._aid

"""
    name(a::Agent)

Get the name of the agent.
"""
name(a::Agent) = name(a._aid)

"""
    agent(a::Agent, name::AbstractString)

Generate an owned `AgentID` for an agent with the given name.
"""
agent(a::Agent, name::AbstractString) = AgentID(name, false, a)

"""
    currenttimemillis(a::Agent)

Get current time in milliseconds for the agent.
"""
currenttimemillis(a::Agent) = currenttimemillis(platform(a))

"""
    nanotime(a::Agent)

Get current time in nanoseconds for the agent.
"""
nanotime(a::Agent) = nanotime(platform(a))

"""
    delay(a::Agent, millis)

Delay the execution of the agent by `millis` milliseconds.
"""
delay(a::Agent, millis) = delay(platform(a), millis)

# FIXME: support agent-specific log levels
loglevel!(::Agent, level) = loglevel!(level)

"""
    subscribe(a::Agent, topic::AgentID)

Subscribe agent to specified topic.
"""
subscribe(a::Agent, t::AgentID) = subscribe(container(a), t, a)

"""
    unsubscribe(a::Agent, topic::AgentID)

Unsubscribe agent from specified topic.
"""
unsubscribe(a::Agent, t::AgentID) = unsubscribe(container(a), t, a)

"""
    register(a::Agent, svc::AbstractString)

Register agent as providing a specied service.
"""
register(a::Agent, svc::AbstractString) = register(container(a), AgentID(a), svc)

"""
    deregister(a::Agent, svc::AbstractString)

Deregister agent from providing a specied service.
"""
deregister(a::Agent, svc::AbstractString) = deregister(container(a), AgentID(a), svc)

"""
    agentforservice(a::Agent, svc::AbstractString[, timeout])

Find an agent providing a specified service. Returns an owned `AgentID` for the
service provider, if one is found, `nothing` otherwise.

In a slave container, the master container is asked. `FjageTimeoutError` is thrown
if it does not respond within `timeout` milliseconds, and `AuthFailureError` if it
denies the query. The timeout defaults to the container's default timeout for
directory queries.
"""
function agentforservice(a::Agent, svc::AbstractString, timeout=_directory_timeout(container(a)))
  agentforservice(container(a), svc, a, timeout)
end

"""
    agentsforservice(a::Agent, svc::AbstractString[, timeout])

Get a list of agents providing a specified service. Returns a list of owned
`AgentID` for the service providers. The list may be empty if no service providers
are found.

In a slave container, the master container is asked. `FjageTimeoutError` is thrown
if it does not respond within `timeout` milliseconds, and `AuthFailureError` if it
denies the query. The timeout defaults to the container's default timeout for
directory queries.
"""
function agentsforservice(a::Agent, svc::AbstractString, timeout=_directory_timeout(container(a)))
  agentsforservice(container(a), svc, a, timeout)
end

"""
    store(a::Agent)

Return the persistent data store for agent. Currently unimplemented.
"""
store(::Agent) = throw(ErrorException("Persistent store not supported"))

"""
    queuesize!(a::Agent, n)

Set the incoming message queue size for an agent. Currently unimplemented.
"""
function queuesize!(::Agent, n)
  n == MAX_QUEUE_LEN && return nothing
  throw(ArgumentError("Changing queuesize is not supported (queuesize = $MAX_QUEUE_LEN)"))
end

"""
    send(a::Agent, msg::Message)

Send a message from agent `a`. Return `true` if the message is accepted for
delivery, and `false` otherwise. A message with no recipient cannot be delivered.
"""
function send(a::Agent, msg::Message)
  @debug "sending $(msg)"
  msg.recipient === nothing && return false
  msg.sender = AgentID(a)
  msg.sentAt = currenttimemillis(a)
  _deliver(container(a), msg)
end

"""
    platformsend(a::Agent, msg::Message)

Send a message to agents running on all containers on a platform. Currently
unimplemented.
"""
platformsend(::Agent, msg::Message) = throw(ErrorException("platformsend() not supported"))

"""
    receive(a::Agent, timeout::Int=0; priority)
    receive(a::Agent, filt, timeout::Int=0; priority)

Receive a message, optionally matching the specified filter. The call blocks for
at most `timeout` milliseconds, if a message is not available. If multiple
`receive()` calls are concurrently active, the `priority` determines which call
gets the message. Only one of the active `receive()` calls will receive the message.
Returns a message or `nothing`.

If a filter `filt` is specified, only messages matching the filter trigger
this behavior. A filter may be a message class, a message (to match its responses),
a message ID string (to match responses to that message), or a function that takes
the message as an argument and returns `true` to accept, `false` to reject.

If the filter is a message class `T`, which may be a union of message classes, the
result is known to be a `Union{T,Nothing}`.

Lower priority numbers indicate a higher priority.
"""
receive(a::Agent, filt, timeout::Int=0; priority=(filt===nothing ? 0 : -100)) = _receive(a, filt, timeout, priority)
receive(a::Agent, timeout::Int=0) = receive(a, nothing, timeout)
receive(a::Agent, ::Type{T}, timeout::Int=0; priority=-100) where T = _receive(a, T, timeout, priority)::Union{T,Nothing}

function _receive(a::Agent, filt, timeout, priority)
  (container(a) === nothing || !isrunning(container(a))) && return nothing
  m = lock(a._processmsg) do
    for (n, msg) ∈ enumerate(a._msgqueue)
      if _matches(filt, msg) && !_listener_waiting(a, msg, priority)
        deleteat!(a._msgqueue, n)
        return msg
      end
    end
    nothing
  end
  m === nothing || return m
  timeout == 0 && return nothing
  ch = Channel{Union{Message,Nothing}}(1)
  _listen(a, ch, filt, priority)
  if timeout > 0
    @async begin
      delay(a, timeout)
      try
        put!(ch, nothing)
      catch
        # channel already closed; ignore
      end
    end
  end
  lock(() -> notify(a._processmsg, true), a._processmsg)
  msg = take!(ch)
  _stop_listening(a, ch)
  msg
end

"""
    request(a::Agent, msg::Message)
    request(a::Agent, msg::Message, timeout::Int)
    request(a::Agent, msg::Message, T)
    request(a::Agent, msg::Message, T, timeout::Int)

Send a request and wait for a response. If a timeout is specified, the call blocks
for at most `timeout` milliseconds, and a negative timeout blocks until a response
arrives. If no timeout is specified, the default timeout of the agent's container is
used. Returns the response message or `nothing` if no response received. Returns
`nothing` at once if the message cannot be sent. In a slave container, throws
`AuthFailureError` if the master container denies the request.

If a message class `T` is specified, the call waits for a response of class `T`, and
the result is known to be a `Union{T,Nothing}`. `T` may be a union of message classes.
Responses of other classes are not taken by the request, and go to the other
behaviors of the agent.

A request has priority over the other behaviors of the agent, and over calls to
`receive()`, for the responses it waits for.
"""
request(a::Agent, msg::Message, timeout::Int=_timeout(a)) = _request(a, msg, Reply{Message}(msg.messageID), timeout)

function request(a::Agent, msg::Message, ::Type{T}, timeout::Int=_timeout(a)) where T
  _request(a, msg, Reply{T}(msg.messageID), timeout)::Union{T,Nothing}
end

function _request(a::Agent, msg, filt, timeout)
  (container(a) === nothing || !isrunning(container(a))) && return nothing
  if timeout == 0
    send(a, msg)
    return receive(a, filt, 0; priority=REQUEST_PRIORITY)
  end
  ch = ReplyChannel(1)
  _listen(a, ch, filt, REQUEST_PRIORITY)
  if !send(a, msg)
    _stop_listening(a, ch)
    return nothing
  end
  if timeout > 0
    @async begin
      delay(a, timeout)
      try
        put!(ch, nothing)
      catch
        # channel already closed; ignore
      end
    end
  end
  rsp = take!(ch)
  _stop_listening(a, ch)
  rsp isa AuthFailureError && throw(rsp)
  rsp
end

"""
    flush(a::Agent)

Flush agent's incoming message queue.
"""
Base.flush(a::Agent) = lock(() -> empty!(a._msgqueue), a._processmsg)

function _listen(a::Agent, ch::Channel, filt, priority::Int)
  lock(a._processmsg) do
    for (n, (filt1, ch1, p)) ∈ enumerate(a._listeners)
      if p ≥ priority
        insert!(a._listeners, n, (filt, ch, priority))
        return
      end
    end
    push!(a._listeners, (filt, ch, priority))
  end
end

function _dont_listen(a::Agent, ch::Channel)
  lock(a._processmsg) do
    for (n, (filt, ch1, p)) ∈ enumerate(a._listeners)
      if ch === ch1
        deleteat!(a._listeners, n)
        return
      end
    end
  end
end

# stop listening on a channel, and put any messages left behind in it back at the
# front of the queue
#
# The channel is closed before deregistering, so that a sender blocked on a
# `put!` into a full channel is woken (with an exception) rather than deadlocking
# against `_dont_listen` on the `_processmsg` lock (see issue #36). All `put!`s
# into listener channels hold the `_processmsg` lock, so once `_dont_listen`
# returns, no new message can arrive and the channel can be safely drained.
function _stop_listening(a::Agent, ch::Channel)
  close(ch)
  lock(() -> _release(a, ch, Message[]), a._processmsg)
end

function _release(a::Agent, ch::Channel, unread::Vector{Message})
  _dont_listen(a, ch)
  while isready(ch)
    msg = take!(ch)
    msg isa Message && push!(unread, msg)
  end
  prepend!(a._msgqueue, unread)
  empty!(unread)
  notify(a._processmsg, true)
end

function _wake(a::Agent, ch::Channel)
  lock(a._processmsg) do
    isopen(ch) && !isready(ch) && put!(ch, nothing)
  end
  nothing
end

function _listener_waiting(a::Agent, msg::Message, priority::Int)
  lock(a._processmsg) do
    for (filt, ch, p) ∈ a._listeners
      priority ≤ p && return false
      _accepts(filt, msg) && return true
    end
    false
  end
end

function _accepts(filt, msg)
  try
    _matches(filt, msg)
  catch ex
    @warn "Message filter failed: $(ex)"
    false
  end
end

function _deliver(a::Agent, msg::Message)
  @debug "$(a) <<< $(msg)"
  lock(a._processmsg) do
    push!(a._msgqueue, msg)
    while length(a._msgqueue) > MAX_QUEUE_LEN
      popfirst!(a._msgqueue)
      Threads.atomic_add!(_dropped_msgs, 1)
    end
    notify(a._processmsg, true)
  end
end

function _msgloop(a::Agent)
  @debug "Start $(a) message loop"
  lock(a._processmsg) do
    keepgoing = true
    while keepgoing
      # deliver before waiting, since messages may have arrived (and notifications
      # been lost) before this loop started or between sweeps
      try
        @debug "Deliver messages in $(a) [qlen=$(length(a._msgqueue))]"
        filter!(a._msgqueue) do msg
          for (filt, ch, p) ∈ a._listeners
            if _accepts(filt, msg)
              isready(ch) && return true
              try
                put!(ch, msg)
                return false
              catch
                # channel closed by a listener that is deregistering; keep message
                return true
              end
            end
          end
          true
        end
      catch ex
        @warn "Message delivery failed: $(ex)"
      end
      keepgoing = wait(a._processmsg)
    end
  end
  @debug "Stop $(a) message loop"
end

### behaviors

Base.show(io::IO, b::Behavior) = print(io, typeof(b), "/", name(b.agent))

function _add_behavior!(a::Agent, b::Behavior)
  lock(a._behaviors_lock) do
    push!(a._behaviors, b)
    a._started && push!(a._running, b)
    a._started
  end
end

_remove_behavior!(a::Agent, b::Behavior) = lock(() -> delete!(a._behaviors, b), a._behaviors_lock)

_behaviors_snapshot(a::Agent) = lock(() -> collect(a._behaviors), a._behaviors_lock)

function _clear_behaviors!(a::Agent)
  lock(a._behaviors_lock) do
    empty!(a._behaviors)
    a._started = false
  end
end

_mark_started(a::Agent) = lock(() -> a._started = true, a._behaviors_lock)

function _start_behaviors(a::Agent)
  bs = lock(a._behaviors_lock) do
    a._started = true
    union!(a._running, a._behaviors)
    collect(a._behaviors)
  end
  foreach(b -> _launch(a, b), bs)
end

function _launch(a::Agent, b::Behavior)
  @async try
    action(b)
  finally
    lock(() -> delete!(a._running, b), a._behaviors_lock)
  end
end

function _isrunning(b::Behavior)
  a = b.agent
  a !== nothing && lock(() -> b ∈ a._running, a._behaviors_lock)
end

"""
    add(a::Agent, b::Behavior)

Add a behavior to an agent.
"""
function add(a::Agent, b::Behavior)
  (b.agent === nothing && !done(b)) || throw(ArgumentError("Behavior already running"))
  c = container(a)
  (c === nothing || !isrunning(c)) && throw(ArgumentError("Agent not running"))
  b.agent = a
  @debug "Add $(typeof(b)) to agent $(a._aid)"
  _add_behavior!(a, b) && _launch(a, b)
  b
end

"""
    agent(b::Behavior)

Get the agent owning the behavior.
"""
agent(b::Behavior) = b.agent

"""
    done(b::Behavior)

Check if a behavior is completed.
"""
done(b::Behavior) = b.done

"""
    priority(b::Behavior)

Get the priority associated with a behavior.
"""
priority(b::Behavior) = b.priority

"""
    isblocked(b::Behavior)

Check if a behavior is currently blocked.
"""
isblocked(b::Behavior) = b.block !== nothing

"""
    block(b::Behavior)
    block(b::Behavior, millis)

Marks a behavior as blocked, and prevents it from running until it is restarted
using `restart(b)`. If `millis` is specified, the behavior is automatically
restarted after `millis` milliseconds.
"""
function block(b::Behavior)
  done(b) && return
  b.block === nothing || return
  b.block = Threads.Condition()
  nothing
end

function block(b::Behavior, millis)
  done(b) && return
  b.block === nothing || return
  b.block = Threads.Condition()
  t = Timer(millis/1000)
  b.timer = t
  @async begin
    try
      wait(t)
    finally
      if b.timer === t
        b.timer = nothing
        restart(b)
      end
    end
  end
  nothing
end

# b.block and b.timer are plain fields that may be written from multiple threads;
# the identity checks against a locally captured copy, performed while holding the
# condition's lock, are what make the block/restart/reset protocol safe.

"""
    restart(b::Behavior)

Restart a blocked behavior, previous blocked by `block(b)`.
"""
function restart(b::Behavior)
  b.block === nothing && return
  t = b.timer
  if t !== nothing
    close(t)
    return nothing
  end
  _release_block(b)
end

# release anyone waiting on a behavior's block condition
function _release_block(b::Behavior)
  oblock = b.block
  oblock === nothing && return
  lock(oblock) do
    b.block === oblock && (b.block = nothing)
    notify(oblock)
  end
  nothing
end

# wait until a behavior is no longer blocked (or is done)
function _wait_for_restart(b::Behavior)
  while !done(b)
    oblock = b.block
    oblock === nothing && return
    lock(oblock) do
      b.block === oblock && wait(oblock)
    end
  end
  nothing
end

"""
    reset(b::Behavior)

Resets a behavior that has ended, so that it may be reused later by adding it to
an agent. Throws an `ArgumentError` if the behavior is still running. A behavior
that is stopped or done ends at its next opportunity, and has ended once `agent(b)`
returns `nothing`.
"""
function reset(b::Behavior)
  _isrunning(b) && throw(ArgumentError("Behavior is still running"))
  b.agent === nothing || _remove_behavior!(b.agent, b)
  t = b.timer
  t === nothing || close(t)
  _release_block(b)
  b.agent = nothing
  b.timer = nothing
  b.done = false
  nothing
end

Base.reset(b::Behavior) = reset(b)

"""
    stop(b::Behavior)

Terminates a behavior at the next opportunity. A callback of the behavior that is
running when `stop` is called is not interrupted.
"""
function stop(b::Behavior)
  b.done = true
  restart(b)
  nothing
end

"""
    action(b::Behavior)

The action function for a behavior is repeatedly called when a behavior runs.
Typically, each type of `Behavior` provides an `action` method that implements
its intended behavior.
"""
function action end

# wrapper to ensure that behavior callbacks are atomic for the agent
function _mutex_call(f, a, b...)
  lock(a._lock) do
    f(a, b...)
  end
end

mutable struct OneShotBehavior <: Behavior
  agent::Union{Nothing,Agent}
  block::Union{Nothing,Threads.Condition}
  timer::Union{Nothing,Timer}
  done::Bool
  priority::Int
  onstart::Union{Nothing,Function}
  action::Union{Nothing,Function}
  onend::Union{Nothing,Function}
end

"""
    OneShotBehavior(action)

Create a one-shot behavior that runs exactly once at the earliest available
opportunity. The `action(a::Agent, b::Behavior)` function is called when the
behavior runs. The `onstart` and `onend` fields in the behavior may be set
to functions that are called when the behavior is initialized and terminates.
Both functions are called with similar parameters as `action`.

# Examples:
```julia
using Fjage

@agent struct MyAgent end

function Fjage.startup(a::MyAgent)
  add(a, OneShotBehavior() do a, b
    @info "OneShotBehavior just ran"
  end)
end
```
"""
OneShotBehavior(action) = OneShotBehavior(nothing, nothing, nothing, false, 0, nothing, action, nothing)

function action(b::OneShotBehavior)
  try
    b.onstart === nothing || _mutex_call(b.onstart, b.agent, b)
    _wait_for_restart(b)
    b.action === nothing || _mutex_call(b.action, b.agent, b)
    b.onend === nothing || _mutex_call(b.onend, b.agent, b)
  catch ex
    reconnect(container(b.agent), ex) || logerror(b.agent)
  end
  b.done = true
  _remove_behavior!(b.agent, b)
  b.agent = nothing
end

mutable struct CyclicBehavior <: Behavior
  agent::Union{Nothing,Agent}
  block::Union{Nothing,Threads.Condition}
  timer::Union{Nothing,Timer}
  done::Bool
  priority::Int
  onstart::Union{Nothing,Function}
  action::Union{Nothing,Function}
  onend::Union{Nothing,Function}
end

"""
    CyclicBehavior(action)

Create a cyclic behavior that runs repeatedly at the earliest available
opportunity. The `action(a::Agent, b::Behavior)` function is called when the
behavior runs. The `onstart` and `onend` fields in the behavior may be set
to functions that are called when the behavior is initialized and terminates.
Both functions are called with similar parameters as `action`.

The running of cyclic behaviors may be controlled using `block(b)`, `restart(b)`
and `stop(b)`.

# Examples:
```julia
using Fjage

@agent struct MyAgent end

function Fjage.startup(a::MyAgent)
  add(a, CyclicBehavior() do a, b
    @info "CyclicBehavior running..."
  end)
end
```
"""
CyclicBehavior(action) = CyclicBehavior(nothing, nothing, nothing, false, 0, nothing, action, nothing)

function action(b::CyclicBehavior)
  try
    b.onstart === nothing || _mutex_call(b.onstart, b.agent, b)
    while !b.done
      if b.block === nothing
        try
          b.action === nothing || _mutex_call(b.action, b.agent, b)
        catch ex
          reconnect(container(b.agent), ex) || logerror(b.agent)
        end
        yield()
      else
        _wait_for_restart(b)
      end
    end
    b.onend === nothing || _mutex_call(b.onend, b.agent, b)
  catch ex
    reconnect(container(b.agent), ex) || logerror(b.agent)
  end
  b.done = true
  _remove_behavior!(b.agent, b)
  b.agent = nothing
end

mutable struct WakerBehavior <: Behavior
  agent::Union{Nothing,Agent}
  millis::Int64
  block::Union{Nothing,Threads.Condition}
  timer::Union{Nothing,Timer}
  done::Bool
  priority::Int
  onstart::Union{Nothing,Function}
  action::Union{Nothing,Function}
  onend::Union{Nothing,Function}
end

"""
    WakerBehavior(action, millis)

Create a behavior that runs exactly once after `millis` milliseconds.
The `action(a::Agent, b::Behavior)` function is called when the
behavior runs. The `onstart` and `onend` fields in the behavior may be set
to functions that are called when the behavior is initialized and terminates.
Both functions are called with similar parameters as `action`.

# Examples:
```julia
using Fjage

@agent struct MyAgent end

function Fjage.startup(a::MyAgent)
  add(a, WakerBehavior(5000) do a, b
    @info "Awake after 5 seconds!"
  end)
end
```
"""
WakerBehavior(action, millis::Int64) = WakerBehavior(nothing, millis, nothing, nothing, false, 0, nothing, action, nothing)

"""
    BackoffBehavior(action, millis)

Create a behavior that runs after `millis` milliseconds. The
`action(a::Agent, b::Behavior)` function is called when the
behavior runs. The behavior may be scheduled to re-run in `t` milliseconds
by calling `backoff(b, t)`.

The `onstart` and `onend` fields in the behavior may be set to functions that
are called when the behavior is initialized and terminates. Both functions are
called with similar parameters as `action`.

The `BackoffBehavior` constructor is simply syntactic sugar for a `WakerBehavior`
that is intended to be rescheduled often using `backoff()`.

# Examples:
```julia
using Fjage

@agent struct MyAgent end

function Fjage.startup(a::MyAgent)
  # a behavior that will run for the first time in 5 seconds, and subsequently
  # every 2 seconds
  add(a, BackoffBehavior(5000) do a, b
    @info "Backoff!"
    backoff(b, 2000)
  end)
end
```
"""
BackoffBehavior(action, millis::Int64) = WakerBehavior(nothing, millis, nothing, nothing, false, 0, nothing, action, nothing)

function action(b::WakerBehavior)
  try
    b.onstart === nothing || _mutex_call(b.onstart, b.agent, b)
    while !b.done
      block(b, b.millis)
      _wait_for_restart(b)
      if !b.done
        b.done = true
        b.action === nothing || _mutex_call(b.action, b.agent, b)
      end
    end
    b.onend === nothing || _mutex_call(b.onend, b.agent, b)
  catch ex
    reconnect(container(b.agent), ex) || logerror(b.agent)
  end
  b.done = true
  _remove_behavior!(b.agent, b)
  b.agent = nothing
end

"""
    backoff(b::WakerBehavior, millis)

Schedule the behavior to re-run in `millis` milliseconds.
"""
function backoff(b::WakerBehavior, millis::Int64)
  b.done = false
  b.millis = millis
end

mutable struct TickerBehavior <: Behavior
  agent::Union{Nothing,Agent}
  millis::Int64
  block::Union{Nothing,Threads.Condition}
  timer::Union{Nothing,Timer}
  done::Bool
  priority::Int
  onstart::Union{Nothing,Function}
  action::Union{Nothing,Function}
  onend::Union{Nothing,Function}
  ticks::Int64
end

"""
    TickerBehavior(action, millis)

Create a behavior that runs periodically every `millis` milliseconds. The ticks
keep to a fixed schedule, so the time taken by the action does not delay later
ticks. If the action takes longer than the period, one tick runs as soon as the
action ends, any other missed ticks are skipped, and the schedule then resumes.
The `action(a::Agent, b::Behavior)` function is called when the
behavior runs. The `onstart` and `onend` fields in the behavior may be set
to functions that are called when the behavior is initialized and terminates.
Both functions are called with similar parameters as `action`.

# Examples:
```julia
using Fjage

@agent struct MyAgent end

function Fjage.startup(a::MyAgent)
  add(a, TickerBehavior(5000) do a, b
    @info "Tick!"
  end)
end
```
"""
TickerBehavior(action, millis::Int64) = TickerBehavior(nothing, millis, nothing, nothing, false, 0, nothing, action, nothing, 0)

"""
    tickcount(b::TickerBehavior)

Get the number of times a `TickerBehavior` has ticked (its `action()` has been
called).
"""
tickcount(b::TickerBehavior) = b.ticks

function action(b::TickerBehavior)
  try
    b.onstart === nothing || _mutex_call(b.onstart, b.agent, b)
    due = nanotime(b.agent) + b.millis * 1_000_000
    while !b.done
      block(b, max(cld(due - nanotime(b.agent), 1_000_000), 0))
      _wait_for_restart(b)
      b.ticks += 1
      try
        b.done || b.action === nothing || _mutex_call(b.action, b.agent, b)
      catch ex
        reconnect(container(b.agent), ex) || logerror(b.agent)
      end
      period = b.millis * 1_000_000
      due += period
      late = nanotime(b.agent) - due
      late > 0 && (due += period * fld(late, period))
    end
    b.onend === nothing || _mutex_call(b.onend, b.agent, b)
  catch ex
    reconnect(container(b.agent), ex) || logerror(b.agent)
  end
  b.done = true
  _remove_behavior!(b.agent, b)
  b.agent = nothing
end

mutable struct PoissonBehavior <: Behavior
  agent::Union{Nothing,Agent}
  millis::Int64
  block::Union{Nothing,Threads.Condition}
  timer::Union{Nothing,Timer}
  done::Bool
  priority::Int
  onstart::Union{Nothing,Function}
  action::Union{Nothing,Function}
  onend::Union{Nothing,Function}
  ticks::Int64
end

"""
    PoissonBehavior(action, millis)

Create a behavior that runs randomly, on an averge once every `millis` milliseconds.
The `action(a::Agent, b::Behavior)` function is called when the
behavior runs. The `onstart` and `onend` fields in the behavior may be set
to functions that are called when the behavior is initialized and terminates.
Both functions are called with similar parameters as `action`.

# Examples:
```julia
using Fjage

@agent struct MyAgent end

function Fjage.startup(a::MyAgent)
  add(a, PoissonBehavior(5000) do a, b
    @info "PoissonBehavior ran!"
  end)
end
```
"""
PoissonBehavior(action, millis::Int64) = PoissonBehavior(nothing, millis, nothing, nothing, false, 0, nothing, action, nothing, 0)

"""
    tickcount(b::PoissonBehavior)

Get the number of times a `PoissonBehavior` has ticked (its `action()` has been
called).
"""
tickcount(b::PoissonBehavior) = b.ticks

function action(b::PoissonBehavior)
  try
    b.onstart === nothing || _mutex_call(b.onstart, b.agent, b)
    while !b.done
      block(b, round(Int64, b.millis * randexp()))
      _wait_for_restart(b)
      b.ticks += 1
      try
        b.done || b.action === nothing || _mutex_call(b.action, b.agent, b)
      catch ex
        reconnect(container(b.agent), ex) || logerror(b.agent)
      end
    end
    b.onend === nothing || _mutex_call(b.onend, b.agent, b)
  catch ex
    reconnect(container(b.agent), ex) || logerror(b.agent)
  end
  b.done = true
  _remove_behavior!(b.agent, b)
  b.agent = nothing
end

mutable struct MessageBehavior{T<:Message} <: Behavior
  agent::Union{Nothing,Agent}
  filt::Any
  block::Union{Nothing,Threads.Condition}
  timer::Union{Nothing,Timer}
  done::Bool
  priority::Int
  onstart::Union{Nothing,Function}
  action::Union{Nothing,Function}
  onend::Union{Nothing,Function}
  channel::Union{Nothing,Channel}
end

"""
    MessageBehavior(action)
    MessageBehavior(action, filt)
    MessageBehavior(action, T, filt)

Create a behavior that runs every time a message arrives.
The `action(a::Agent, b::Behavior, msg)` function is called when a
message arrives. The `onstart` and `onend` fields in the behavior may be set
to functions that are called when the behavior is initialized and terminates.
Both functions are called with similar parameters as `action`.

If a filter `filt` is specified, only messages matching the filter trigger
this behavior. A filter may be a message class or a function that takes the
message as an argument and returns `true` to accept, `false` to reject.

If a message class `T` is specified along with a filter `filt`, only messages
of class `T` that match the filter trigger this behavior. This allows several
behaviors to share the messages of one class, for example by the value of a field.

The behavior is a `MessageBehavior{T}`, where `T` is the class of the messages it
handles. `T` is the message class used as the filter, which may be a union of
message classes, and `Message` if the filter is not a message class.

If multiple `MessageBehavior` that match a message are active, only one of them
will receive the message. The behavior to receive is the message is chosen based
on its `priority` field. Messages with filters are given higher default priority
than ones without filters.

The default `init()` for an agent automatically adds a `MessageBehavior` to
dispatch messages to a `processrequest()` or `processmessage()` method. An
agent may therefore process messages by providing methods for those functions.
However, if an agent provides its own `init()` method, it should use
`MessageBehavior` to handle incoming messages.

# Examples:
```julia
using Fjage

@message "org.arl.fjage.demo.MySpecialNtf" struct MySpecialNtf end

@agent struct MyAgent end

function Fjage.init(a::MyAgent)
  add(a, MessageBehavior(MySpecialNtf) do a, b, msg
    @info "Got a special message: \$msg"
  end)
  add(a, MessageBehavior() do a, b, msg
    @info "Got a not-so-special message: \$msg"
  end)
end
```
"""
MessageBehavior(action) = MessageBehavior(action, nothing)
MessageBehavior(action, filt) = MessageBehavior{_messagetype(filt)}(nothing, filt, nothing, nothing, false, (filt===nothing ? 0 : -100), nothing, action, nothing, nothing)

function MessageBehavior(action, ::Type{T}, filt) where {T<:Message}
  MessageBehavior{T}(nothing, msg -> msg isa T && _matches(filt, msg), nothing, nothing, false, -100, nothing, action, nothing, nothing)
end

_messagetype(filt) = Message
_messagetype(::Type{T}) where {T<:Message} = T

function action(b::MessageBehavior{T}) where T
  ch = Channel{Union{T,Nothing}}(1)
  b.channel = ch
  try
    b.onstart === nothing || _mutex_call(b.onstart, b.agent, b)
    _listen(b.agent, ch, b.filt, b.priority)
    while !b.done
      try
        lock(() -> notify(b.agent._processmsg, true), b.agent._processmsg)
        msg = take!(ch)
        msg === nothing || b.action === nothing ||  _mutex_call(b.action, b.agent, b, msg)
      catch ex
        reconnect(container(b.agent), ex) || logerror(b.agent)
      end
    end
    b.onend === nothing || _mutex_call(b.onend, b.agent, b)
  catch ex
    reconnect(container(b.agent), ex) || logerror(b.agent)
  finally
    _stop_listening(b.agent, ch)
    b.channel = nothing
  end
  b.done = true
  _remove_behavior!(b.agent, b)
  b.agent = nothing
end

function stop(b::MessageBehavior)
  b.done = true
  a = b.agent
  ch = b.channel
  a === nothing || ch === nothing || _wake(a, ch)
  nothing
end

### parameters

"""
    ParameterMessageBehavior()

`ParameterMessageBehavior` simplifies the task of an agent wishing to support
parameters via `ParameterReq` and `ParameterRsp` messages. An agent providing
parameters can advertise its parameters by providing an implementation for the
`params(a)` method (or `params(a, ndx)` method for indexed parameters). The
method returns a list of name-symbol pairs. Each entry represents a parameter
with the specified name, and dispatched using the specified symbol. A request may
refer to the parameter by its full name, or by the part of the name after its last
dot (`param1` for `MyAgent.param1`). The symbol is not matched against requests,
and need not be the same as the name. Get and set
requests for the parameter are dispatched to `get(a, Val(symbol))` and
`set(a, Val(symbol), value)` methods (or `get(a, Val(symbol), ndx)` and
`set(a, Val(symbol), ndx, value)` for indexed parameters). If the method isn't
defined, and an agent struct field with the same name is present, it is used to
back the parameter.

Setters should return the value that is set, so that it can be sent back to the
requesting agent. If a setter returns `nothing`, the actual value is fetched using
the getter and then sent to the requesting agent.

An agent may choose to avoid advertising specific parameters by defining
`isunlisted(Val(symbol))` method for the parameter to return `true`.
Similarly, an agent may choose to mark a parameter as read-only by defining the
`isreadonly(Val(symbol))` method for the parameter to return `true`.

Parameter change events may be captured by defining a
`onparamchange(a::Agent, b::Behavior, param, ndx, value)` method for the parameter.

The default `init()` for an agent automatically adds a `ParameterMessageBehavior` to
dispatch handle parameters for an agent, and so an agent can benefit from this
behavior without explicitly adding it. If an agent provides its own `init()`
method and wishes to support parameters, it should add this behavior during `init()`.

# Examples:
```julia
using Fjage

@agent struct MyAgent
  param1::Int = 1
  param2::Float64 = 0.0
  secret::String = "top secret message"
  x::Int = 2
end

Fjage.params(a::MyAgent) = [
  "MyAgent.param1" => :param1,    # backed by a.param1
  "MyAgent.param2" => :param2,    # backed by a.param2, but readonly
  "MyAgent.X" => :X,              # backed by getter and setter
  "MyAgent.Y" => :Y,              # backed by getter only, so readonly
  "MyAgent.secret" => :secret     # backed by a.secret, but unlisted
]

Fjage.isreadonly(a::MyAgent, ::Val{:param2}) = true
Fjage.isunlisted(a::MyAgent, ::Val{:secret}) = true

Fjage.get(a::MyAgent, ::Val{:X}) = a.x
Fjage.set(a::MyAgent, ::Val{:X}, value) = (a.x = clamp(value, 0, 10))
Fjage.get(a::MyAgent, ::Val{:Y}) = a.x + 27
```
"""
ParameterMessageBehavior() = MessageBehavior(_paramreq_action, ParameterReq)

params(a::Agent) = Pair{String,Symbol}[]
params(a::Agent, ndx) = Pair{String,Symbol}[]

Fjage.get(a::Agent, ::Val{:type}) = string(typeof(a))
Fjage.get(a::Agent, ::Val{:name}) = string(AgentID(a))
Fjage.get(a::Agent, ::Val{:title}) = string(AgentID(a))
Fjage.get(a::Agent, ::Val{:description}) = ""

onparamchange(a::Agent, b::Behavior, p, ndx, v) = nothing

function set end
function isreadonly end
function isunlisted end

function _isunlisted(a::Agent, p, ndx)
  try
    return ndx < 0 ? isunlisted(a, Val(p)) : isunlisted(a, Val(p), ndx)
  catch end
  try
    return ndx < 0 ? isunlisted(a, p) : isunlisted(a, p, ndx)
  catch end
  false
end

function _logged(f, a::Agent, args...)
  try
    f(a, args...)
  catch ex
    reconnect(container(a), ex) || logerror(a; level=Logging.Warn)
    missing
  end
end

function _paramcall(f, a::Agent, p, args...)
  for q ∈ (Val(p), p)
    applicable(f, a, q, args...) && return _logged(f, a, q, args...)
  end
  missing
end

_hasparamcall(f, a::Agent, p, args...) = applicable(f, a, Val(p), args...) || applicable(f, a, p, args...)

function _isreadonly(a::Agent, p, ndx...)
  isro = _paramcall(isreadonly, a, p, ndx...)
  isro === missing || return isro
  isempty(methods(set, [typeof(a), Val{p}, typeof.(ndx)..., Any]))
end

function _get(a::Agent, p)
  _hasparamcall(get, a, p) && return _paramcall(get, a, p), _isreadonly(a, p)
  hasfield(typeof(a), p) && return getfield(a, p), false
  missing, _isreadonly(a, p)
end

_get(a::Agent, p, ndx::Int) = _paramcall(get, a, p, ndx), _isreadonly(a, p, ndx)

function _setters(a::Agent, p, ndx...)
  [(q, m) for q ∈ (Val(p), p) for m ∈ methods(set, [typeof(a), typeof(q), typeof.(ndx)..., Any])]
end

# relies on Julia internals that may change between Julia versions: Method.sig,
# Base.unwrap_unionall and TypeVar.ub
function _valuetype(m::Method)
  T = Base.unwrap_unionall(m.sig).parameters[end]
  T isa TypeVar ? T.ub : T
end

function _tryconvert(T, v)
  try
    convert(T, v)
  catch
    missing
  end
end

function _callsetter(a::Agent, setters, p, ndx, v)
  _hasparamcall(set, a, p, ndx..., v) && return _paramcall(set, a, p, ndx..., v)
  for (q, m) ∈ setters
    cv = _tryconvert(_valuetype(m), v)
    cv === missing && continue
    applicable(set, a, q, ndx..., cv) && return _logged(set, a, q, ndx..., cv)
  end
  missing
end

function _set(a::Agent, p, v)
  setters = _setters(a, p)
  isempty(setters) || return _callsetter(a, setters, p, (), v)
  hasfield(typeof(a), p) || return missing
  cv = _tryconvert(fieldtype(typeof(a), p), v)
  cv === missing ? missing : setfield!(a, p, cv)
end

_set(a::Agent, p, ndx::Int, v) = _callsetter(a, _setters(a, p, ndx), p, (ndx,), v)

function _paramreq_action(a::Agent, b::MessageBehavior, msg::ParameterReq)
  # resolve requests
  ndx = something(msg.index, -1)
  plist = ndx < 0 ? params(a) : params(a, ndx)
  req = Tuple{String,Symbol,Any}[]
  preqs = something(msg.requests, ())
  if msg.param === nothing && isempty(preqs)
    push!(req, ("title", :title, nothing))
    push!(req, ("description", :description, nothing))
    for kv ∈ plist
      _isunlisted(a, kv[2], ndx) || push!(req, (kv..., nothing))
    end
  else
    if msg.param !== nothing
      rr = _resolve(plist, msg.param, ndx)
      rr === nothing || push!(req, (rr[1], rr[2], msg.value))
    end
    for r ∈ preqs
      rr = _resolve(plist, r["param"], ndx)
      rr === nothing || push!(req, (rr[1], rr[2], "value" ∈ keys(r) ? r["value"] : nothing))
    end
  end
  # perform requests
  rsp = Pair{String,Any}[]
  ro = String[]
  for (q, p, v) ∈ req
    try
      if v === nothing   # get
        x, isro = ndx < 0 ? _get(a, p) : _get(a, p, ndx)
        x === missing && continue
        push!(rsp, q => x)
        isro && push!(ro, q)
      else # set
        isro = false
        x = ndx < 0 ? _set(a, p, v) : _set(a, p, ndx, v)
        if x === missing || x === nothing
          x, isro = ndx < 0 ? _get(a, p) : _get(a, p, ndx)
        end
        x === missing && continue
        push!(rsp, q => x)
        isro && push!(ro, q)
        onparamchange(a, b, q, ndx, x)
      end
    catch ex
      reconnect(container(a), ex) || logerror(a)
    end
  end
  rmsg = ParameterRsp(performative=Performative.INFORM, inReplyTo=msg.messageID, recipient=msg.sender, readonly=ro, index=ndx)
  length(rsp) > 0 && ((rmsg.param, rmsg.value) = popfirst!(rsp))
  length(rsp) > 0 && (rmsg.values = Dict(rsp))
  send(a, rmsg)
end

function _resolve(plist, p, ndx)
  psym = Symbol(p)
  psym === :name && return p, psym
  psym === :type && return p, psym
  psym === :title && return p, psym
  psym === :description && return p, psym
  n = findfirst(kv -> kv[1] == p, plist)
  n === nothing && (n = findfirst(kv -> _shortname(kv[1]) == p, plist))
  n === nothing ? nothing : (plist[n][1], plist[n][2])
end

_shortname(s) = last(rsplit(s, '.'; limit=2))
