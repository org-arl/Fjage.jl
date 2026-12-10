const JsonObject = JSON.Object{String,Any}

# a question put to the master container, and the place its answer arrives
mutable struct Query
  const json::String
  const cond::Threads.Condition
  answer::Union{Nothing,JsonObject,FjageError}
  done::Bool
end

Query(json) = Query(json, Threads.Condition(), nothing, false)

# connection to a master container, shared by Gateway and SlaveContainer
mutable struct Link
  const host::String
  const port::Int
  const reconnect::Bool
  sock::TCPSocket
  state::Symbol                       # :connecting, :connected, :reconnecting or :closed
  dropwarned::Bool                    # a queue overflow was already reported in this outage
  const outbox::Vector{String}        # lines waiting for a connection
  const pending::Dict{String,Query}   # unanswered queries by id
  const lock::ReentrantLock           # guards sock, state and outbox, and serializes writes
  const pendinglock::ReentrantLock    # guards pending
end

function Link(host, port, reconnect)
  Link(string(host), port, reconnect, TCPSocket(), :closed, false, String[], Dict{String,Query}(),
    ReentrantLock(), ReentrantLock())
end

# make the single first connection attempt
function _open(link::Link)
  sock = try
    connect(link.host, link.port)
  catch ex
    throw(ConnectionFailedError("cannot connect to $(link.host):$(link.port): $(_describe(ex))"))
  end
  lock(link.lock) do
    link.sock = sock
    link.state = :connecting
    link.dropwarned = false
  end
  nothing
end

function _write(link::Link, s)
  @debug ">> $s"
  try
    println(link.sock, s)
    true
  catch
    close(link.sock)
    false
  end
end

function _enqueue(link::Link, s)
  push!(link.outbox, s)
  length(link.outbox) > MAX_QUEUE_LEN || return
  popfirst!(link.outbox)
  link.dropwarned || @warn "Outgoing queue full; dropping oldest messages"
  link.dropwarned = true
end

# send a line to the master, or queue it until connected; false only if the link is closed
function _transmit(link::Link, s)
  lock(link.lock) do
    link.state === :closed && return false
    link.state === :connected && _write(link, s) && return true
    _enqueue(link, s)
    true
  end
end

function _answer(q::Query, answer)
  lock(q.cond) do
    q.done && return
    q.answer = answer
    q.done = true
    notify(q.cond)
  end
end

function _await(q::Query, timeout)
  timedout = FjageTimeoutError("no response from master container")
  timer = timeout > 0 ? _later(() -> _answer(q, timedout), timeout / 1000) : nothing
  try
    answer = lock(q.cond) do
      timeout == 0 && !q.done && return timedout
      while !q.done
        wait(q.cond)
      end
      q.answer
    end
    answer isa FjageError && throw(answer)
    answer
  finally
    timer === nothing || close(timer)
  end
end

# a query that is not sent now is sent by _handshake once connected
function _post(link::Link, id, q::Query)
  lock(link.lock) do
    link.state === :closed && return false
    lock(() -> link.pending[id] = q, link.pendinglock)
    link.state === :connected && _write(link, q.json)
    true
  end
end

# ask the master a question and wait for its answer. Throws FjageTimeoutError if none
# arrives in time, or the error the link closed with. Returns nothing if the link is
# closed, or closes without an error.
function _ask(link::Link, rq, timeout)
  id = _newid()
  q = Query(JSON.json((; id, rq...)))
  _post(link, id, q) || return nothing
  try
    _await(q, timeout)
  finally
    lock(() -> delete!(link.pending, id), link.pendinglock)
  end
end

# close the link, giving `outcome` as the answer to every waiting query; false if already closed
function _shut(link::Link, outcome)
  closing = lock(link.lock) do
    link.state === :closed && return false
    link.state === :connected && _write(link, "{\"alive\": false}")
    link.state = :closed
    empty!(link.outbox)
    close(link.sock)
    true
  end
  closing || return false
  lock(link.pendinglock) do
    foreach(q -> _answer(q, outcome), values(link.pending))
  end
  true
end

function _watch(gw)
  watch = _agents(gw)
  append!(watch, _subscriptions(gw))
  JSON.json((; action="wantsMessagesFor", agentIDs=watch))
end

# update master container about changes to recipient watch list; not queued while
# disconnected, as the handshake sends the current list on every new connection
function _update_watch(gw)
  link = gw.link
  lock(link.lock) do
    link.state === :closed && return false
    link.state === :connected && _write(link, _watch(gw))
    true
  end
end

# respond to master container
function _respond(gw, id, action, rsp)
  _transmit(gw.link, JSON.json((; id, inResponseTo=action, rsp...)))
end

# introduce ourselves on a new connection, then send everything that was waiting for one
function _handshake(gw)
  link = gw.link
  lock(link.lock) do
    link.state === :closed && return
    _write(link, "{\"alive\": true}")
    _write(link, JSON.json((; action="auth", name=name(gw))))
    _write(link, _watch(gw))
    while !isempty(link.outbox) && _write(link, first(link.outbox))
      popfirst!(link.outbox)
    end
    lock(link.pendinglock) do
      foreach(q -> _write(link, q.json), values(link.pending))
    end
    isopen(link.sock) || return
    link.state = :connected
    link.dropwarned = false
  end
end

function _reconnect(link::Link)
  retrying = lock(link.lock) do
    (link.state === :closed || !link.reconnect) && return false
    link.state = :reconnecting
    true
  end
  retrying || return false
  @info "Reconnecting..."
  while link.state !== :closed
    sock = try
      connect(link.host, link.port)
    catch
      sleep(1.0)
      continue
    end
    adopted = lock(link.lock) do
      link.state === :closed && return false
      link.sock = sock
      true
    end
    if adopted
      @info "Reconnected"
    else
      close(sock)
    end
    return adopted
  end
  false
end

function _process(gw, s)
  @debug "<< $s"
  json = try
    JSON.parse(s)
  catch
    isempty(s) || @warn "Failed to parse JSON: $s"
    return
  end
  json isa JsonObject || return
  link = gw.link
  id = get(json, "id", nothing)
  q = id isa String ? lock(() -> get(link.pending, id, nothing), link.pendinglock) : nothing
  action = get(json, "action", nothing)
  if q !== nothing
    _answer(q, json)
  elseif action isa String
    if action == "send"
      _incoming(gw, json)
    elseif action == "shutdown"
      _shutdown(gw)
    elseif id isa String
      _directory(gw, id, action, json)
    end
  elseif get(json, "alive", false) === true
    _transmit(link, "{\"alive\": true}")
    _alive(gw)
  end
end

function _directory(gw, id, action, json)
  if action == "agents"
    at = _agents_types(gw)
    _respond(gw, id, action, (; agentIDs=first.(at), agentTypes=last.(at)))
  elseif action == "agentForService"
    svc = get(json, "service", nothing)
    alist = svc isa String ? _agentsforservice(gw, svc) : String[]
    isempty(alist) ? _respond(gw, id, action, (;)) : _respond(gw, id, action, (; agentID=first(alist)))
  elseif action == "agentsForService"
    svc = get(json, "service", nothing)
    _respond(gw, id, action, (; agentIDs=svc isa String ? _agentsforservice(gw, svc) : String[]))
  elseif action == "services"
    _respond(gw, id, action, (; services=_services(gw)))
  elseif action == "containsAgent"
    aid = get(json, "agentID", nothing)
    _respond(gw, id, action, (; answer=aid isa String && aid ∈ _agents(gw)))
  end
end

function _incoming(gw, json)
  m = get(json, "message", nothing)
  m isa JsonObject || return
  data = get(m, "data", nothing)
  data isa JsonObject || return
  rcpt = get(data, "recipient", nothing)
  rcpt isa String || return
  (rcpt ∈ _agents(gw) || rcpt ∈ _subscriptions(gw)) || return
  try
    msg = _inflate(gw, m)
    if msg isa Message
      _deliver(gw, msg, get(json, "relay", false) === true)
    else
      @debug "Dropped message of unknown class"
    end
  catch ex
    @warn "Failed to deliver message: $(_describe(ex))"
  end
end

# task monitoring incoming JSON messages from master container
function _run(gw)
  link = gw.link
  while true
    try
      _handshake(gw)
      sock = link.sock
      # readline returns "" forever once the peer has closed, so stop at end of stream
      while isopen(sock) && !eof(sock)
        s = strip(readline(sock))
        try
          _process(gw, s)
        catch ex
          @warn "Failed to process incoming JSON: $(_describe(ex))"
        end
      end
    catch ex
      link.state === :closed || ex isa Base.IOError || @warn "Connection failed: $(_describe(ex))"
    end
    close(link.sock)
    _reconnect(link) || break
  end
  _onclose(gw)
end
