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
  const outbox::Vector{String}        # lines waiting for a connection
  const pending::Dict{String,Query}   # unanswered queries by id
  const lock::ReentrantLock           # guards sock, state and outbox, and serializes writes
  const pendinglock::ReentrantLock    # guards pending
  backlog::Symbol                     # :pending, :none or :closed; what _drain waits on
  const settled::Threads.Condition    # guards backlog, with a lock that is never held during a write
end

function Link(host, port, reconnect)
  Link(string(host), port, reconnect, TCPSocket(), :closed, String[], Dict{String,Query}(),
    ReentrantLock(), ReentrantLock(), :pending, Threads.Condition())
end

# make the single first connection attempt
function _open(link::Link)
  sock = try
    connect(link.host, link.port)
  catch ex
    throw(ConnectionFailedError("cannot connect to $(link.host):$(link.port): $(sprint(showerror, ex))"))
  end
  lock(link.lock) do
    link.sock = sock
    link.state = :connecting
    _mark(link, :pending)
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
  length(link.outbox) < MAX_QUEUE_LEN || return false
  push!(link.outbox, s)
  _mark(link, :pending)
  true
end

# record whether lines are waiting to be written, and wake the tasks waiting in _drain
function _mark(link::Link, backlog)
  @lock link.settled begin
    link.backlog = backlog
    notify(link.settled)
  end
end

# send a line to the master, or queue it until connected; false if the link is closed
# or the queue is full
function _transmit(link::Link, s)
  lock(link.lock) do
    link.state === :closed && return false
    link.state === :connected && _write(link, s) && return true
    _enqueue(link, s)
  end
end

# wait until every line queued for a connection is written; false if the timeout
# expires first or the link is closed
function _drain(link::Link, timeout)
  remaining = _deadline(timeout) - _monotonic()
  wake = _ -> @lock link.settled notify(link.settled)
  timer = isfinite(remaining) ? Timer(wake, max(remaining, 0)) : nothing
  try
    @lock link.settled while true
      link.backlog === :closed && return false
      link.backlog === :none && return true
      timer === nothing || isopen(timer) || return false
      wait(link.settled)
    end
  finally
    timer === nothing || close(timer)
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
  timer = timeout > 0 ? Timer(_ -> _answer(q, timedout), timeout / 1000) : nothing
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
  q = Query(JSON.json(merge!(JsonObject("id" => id), rq)))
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
    _mark(link, :closed)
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
  JSON.json(JsonObject("action" => "wantsMessagesFor", "agentIDs" => watch))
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
function _respond(gw, rq, rsp)
  _transmit(gw.link, JSON.json(merge!(JsonObject("id" => rq["id"], "inResponseTo" => rq["action"]), rsp)))
end

# introduce ourselves on a new connection, then send everything that was waiting for one
function _handshake(gw)
  link = gw.link
  lock(link.lock) do
    link.state === :closed && return
    _write(link, "{\"alive\": true}")
    _write(link, JSON.json(JsonObject("action" => "auth", "name" => name(gw))))
    _write(link, _watch(gw))
    while !isempty(link.outbox) && _write(link, first(link.outbox))
      popfirst!(link.outbox)
    end
    lock(link.pendinglock) do
      foreach(q -> _write(link, q.json), values(link.pending))
    end
    isopen(link.sock) || return
    link.state = :connected
    _mark(link, :none)
  end
end

function _reconnect(link::Link)
  retrying = lock(link.lock) do
    (link.state === :closed || !link.reconnect) && return false
    link.state = :reconnecting
    _mark(link, :pending)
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
  link = gw.link
  q = haskey(json, "id") ? lock(() -> get(link.pending, json["id"], nothing), link.pendinglock) : nothing
  if q !== nothing
    _answer(q, _denied(json) ? AuthFailureError("denied by master container") : json)
  elseif haskey(json, "action")
    action = json["action"]
    if action == "agents"
      at = _agents_types(gw)
      _respond(gw, json, JsonObject("agentIDs" => first.(at), "agentTypes" => last.(at)))
    elseif action == "agentForService"
      alist = _agentsforservice(gw, json["service"])
      _respond(gw, json, isempty(alist) ? JsonObject() : JsonObject("agentID" => first(alist)))
    elseif action == "agentsForService"
      _respond(gw, json, JsonObject("agentIDs" => _agentsforservice(gw, json["service"])))
    elseif action == "services"
      _respond(gw, json, JsonObject("services" => _services(gw)))
    elseif action == "containsAgent"
      _respond(gw, json, JsonObject("answer" => json["agentID"] ∈ _agents(gw)))
    elseif action == "send"
      rcpt = json["message"]["data"]["recipient"]
      if rcpt ∈ _agents(gw) || _subscribed(gw, rcpt)
        try
          _deliver(gw, _inflate(json["message"]), json["relay"])
        catch ex
          @warn ex
        end
      end
    elseif action == "shutdown"
      _shutdown(gw)
    end
  elseif _denied(json) && haskey(json, "id")
    _deny(gw, json["id"])
  elseif get(json, "alive", false) === true
    _transmit(link, "{\"alive\": true}")
    _alive(gw)
  end
end

_denied(json) = get(json, "auth", nothing) === false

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
          showerror(stderr, ex, catch_backtrace())
        end
      end
    catch ex
      link.state === :closed || ex isa Base.IOError || showerror(stderr, ex, catch_backtrace())
    end
    close(link.sock)
    _reconnect(link) || break
  end
  _onclose(gw)
end
