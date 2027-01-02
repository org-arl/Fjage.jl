export ConversationBehavior

const ReplyChannel = Channel{Union{Message,Nothing,AuthFailureError}}

mutable struct ReplyBehavior{M<:Message,F,O,E} <: Behavior
  agent::Union{Nothing,Agent}
  block::Union{Nothing,Threads.Condition}
  timer::Union{Nothing,Timer}
  done::Bool
  priority::Int
  const request::M
  const replies::ReplyChannel
  const deadline::Float64
  const action::F
  const ontimeout::O
  const onerror::E
  value::Any
  failed::Bool
  ready::Bool
end

mutable struct ConversationBehavior <: Behavior
  agent::Union{Nothing,Agent}
  block::Union{Nothing,Threads.Condition}
  timer::Union{Nothing,Timer}
  done::Bool
  priority::Int
  const filt::Reply{Message}
  const replies::ReplyChannel
  const unread::Vector{Message}
  const action::Any
  const onerror::Any
  denial::Union{Nothing,AuthFailureError}
  task::Union{Nothing,Task}
  interrupts::Int
  value::Any
  failed::Bool
  ready::Bool
end

const BlockBehavior = Union{ReplyBehavior,ConversationBehavior}

"""
    b = request(a::Agent, msg::Message[, timeout::Int]; ontimeout=:warn, onerror=:log) do rsp ... end
    b = request(a::Agent, msg::Message, T[, timeout::Int]; ontimeout=:warn, onerror=:log) do rsp ... end

Send a request, and return at once. The block is called later with the response,
while holding the lock of the agent, as for any behavior. A behavior is added to the
agent to wait for the response, and is returned. `stop(b)` cancels the request.

The arguments are the same as for the blocking `request()`. The timeout counts from
the time of sending. If a message class `T` is specified, the block is called only
with a response of class `T`, and responses of other classes go to the other
behaviors of the agent.

`ontimeout` decides what happens if no response arrives within the timeout:
- `:warn` logs a warning.
- `:ignore` does nothing.
- `:call` calls the block with `nothing`.
- A function `f` is called as `f()`, while holding the lock of the agent.

A request that cannot be sent is treated as one that timed out, without waiting for
the timeout.

The request ends with an error if the block or the `ontimeout` function throws one.
In a slave container, it also ends with an `AuthFailureError`, without calling the
block, if the master container denies the request. `onerror` decides what happens
then:
- `:log` logs the error.
- `:ignore` does nothing.
- A function `f` is called as `f(err)`, while holding the lock of the agent.

In each case, `fetch(b)` throws the error.

The request has priority over the other behaviors of the agent for its response.
Once the request has ended, whether by a response, a timeout or `stop(b)`,
`isready(b)` is `true` and `fetch(b)` gives the value of the block. See `fetch(b)`
for its value after a timeout.

# Examples:
```julia
request(aid, req) do rsp
  @info "got \$(rsp.performative)"
end

request(aid, req, MyRsp, 1000; ontimeout = :call) do rsp
  rsp === nothing && return @warn "no reply"
  @info "got \$(rsp.value)"
end
```
"""
function request(f::Function, a::Agent, msg::Message, timeout::Int=_timeout(a); ontimeout=:warn, onerror=:log)
  _request(f, a, msg, Reply{Message}(msg.messageID), timeout, ontimeout, onerror)
end

function request(f::Function, a::Agent, msg::Message, ::Type{T}, timeout::Int=_timeout(a); ontimeout=:warn,
    onerror=:log
) where T
  _request(f, a, msg, Reply{T}(msg.messageID), timeout, ontimeout, onerror)
end

function _request(f, a::Agent, msg, filt, timeout, ontimeout, onerror)
  _check_ontimeout(ontimeout)
  _check_onerror(onerror)
  replies = ReplyChannel(1)
  b = ReplyBehavior(nothing, nothing, nothing, false, 0, msg, replies, _deadline(timeout), f, ontimeout,
    onerror, nothing, false, false)
  _send_listening(a, b, msg, filt)
end

"""
    b = send(a::Agent, msg::Message; onerror=:log) do b ... end

Send a request, and return at once. The block runs later, and reads the replies to
the request one at a time using `receive(b, ...)`, where `b` is the
`ConversationBehavior` passed to the block. This suits a request that gets several
replies. The behavior is added to the agent, and is returned.

Every reply to the request that arrives before the block ends belongs to the block,
which has priority over the other behaviors of the agent for them. Replies that the
block did not read are handed back to the agent when the block ends. Once the block
has ended, `isready(b)` is `true` and `fetch(b)` gives its value.

At most $(MAX_QUEUE_LEN) unread replies are kept. If more arrive before the block
reads them, the oldest are dropped.

If the block throws an error, `onerror` decides what happens, as for
`request(a, msg) do rsp ... end`. In a slave container, `receive(b, ...)` throws an
`AuthFailureError` in the block if the master container denies the request.

If the message cannot be sent, the block still runs, and gets no replies.

# Examples:
```julia
send(aid, req) do b
  rsp = receive(b, BareMessage, 1000)
  rsp === nothing && return @warn "no reply"
  rsp.performative == Performative.AGREE || return @warn "refused"
  ntf = receive(b, MyNtf, 10000)
  ntf === nothing && return @warn "gave up waiting"
  @info "done"
end
```
"""
function send(f::Function, a::Agent, msg::Message; onerror=:log)
  _check_onerror(onerror)
  filt = Reply{Message}(msg.messageID)
  b = ConversationBehavior(nothing, nothing, nothing, false, 0, filt, ReplyChannel(1), Message[], f, onerror,
    nothing, nothing, 0, nothing, false, false)
  _send_listening(a, b, msg, filt)
end

function _send_listening(a::Agent, b, msg, filt)
  c = container(a)
  (c === nothing || !isrunning(c)) && throw(ArgumentError("Agent not running"))
  _listen(a, b.replies, filt, REQUEST_PRIORITY)
  try
    send(a, msg) || _wake(a, b.replies)
    add(a, b)
  catch
    _unlisten(a, b.replies, Message[])
    rethrow()
  end
end

function _unlisten(a::Agent, replies::ReplyChannel, unread)
  lock(a._processmsg) do
    close(replies)
    _release(a, replies, unread)
  end
  nothing
end

"""
    isready(b)

Check if the block of a request made with `request(a, msg) do rsp ... end` or
`send(a, msg) do b ... end` has ended, so that `fetch(b)` gives its value. This is
also `true` once a request has timed out or has been stopped.
"""
Base.isready(b::BlockBehavior) = b.ready

"""
    fetch(b)

Get the value of the block of a request made with `request(a, msg) do rsp ... end` or
`send(a, msg) do b ... end`. Unlike `fetch()` on a task, this function does not wait.
It throws an `ArgumentError` if the block has not ended, so check `isready(b)` first.

If the block threw an error, this function throws it. If the request was stopped,
the value is `nothing`. If a request made with `request()` timed out, the value
depends on its `ontimeout`:
- `:warn` or `:ignore`: `nothing`, since the block was not called.
- `:call`: the value of the block, which was called with `nothing`.
- A function `f`: the value of `f()`.

With `:warn` or `:ignore`, a timeout cannot be told apart from a block that returned
`nothing`. To tell them apart, use `:call` or a function, and return a value that
the block does not return for a response.

# Examples:
```julia
b = request(device, TemperatureReq(); ontimeout = () -> missing) do rsp
  rsp.temperature
end

add(a, TickerBehavior(1000) do a, t
  isready(b) || return
  temperature = fetch(b)
  ismissing(temperature) ? warn_no_reading(a) : update(a, temperature)
end)
```
"""
function Base.fetch(b::BlockBehavior)
  b.ready || throw(ArgumentError("the block has not ended; check isready(b) before fetch(b)"))
  b.failed && throw(b.value)
  b.value
end

function _conclude(b::BlockBehavior, a::Agent)
  b.done = true
  _remove_behavior!(a, b)
  b.agent = nothing
  b.ready = true
  nothing
end

function _fail(b::BlockBehavior, a::Agent, ex)
  b.value = ex
  b.failed = true
  onerror = b.onerror
  onerror === :ignore && return
  if onerror === :log
    reconnect(container(a), ex) || logerror(a)
  else
    logerror(() -> lock(() -> onerror(ex), a._lock), a)
  end
end

function stop(b::BlockBehavior)
  b.done = true
  a = b.agent
  a === nothing || _wake(a, b.replies)
  restart(b)
  nothing
end

function action(b::ReplyBehavior)
  a = b.agent
  remaining = b.deadline - _monotonic()
  timer = isfinite(remaining) ? Timer(_ -> _wake(a, b.replies), max(remaining, 0)) : nothing
  unread = Message[]
  try
    rsp = take!(b.replies)
    if done(b)
      rsp isa Message && push!(unread, rsp)
    elseif rsp isa AuthFailureError
      throw(rsp)
    elseif rsp === nothing
      b.value = lock(() -> _timedout(b.action, b.ontimeout, a, b.request), a._lock)
    else
      b.value = lock(() -> b.action(rsp), a._lock)
    end
  catch ex
    _fail(b, a, ex)
  finally
    timer === nothing || close(timer)
    _unlisten(a, b.replies, unread)
  end
  _conclude(b, a)
end

"""
    ConversationBehavior

The behavior that runs the block of `send(a, msg) do b ... end`, and is passed to
the block. The block reads the replies to the request using `receive(b, ...)`.

The agent is locked while the block runs, and unlocked while the block waits in
`receive(b, ...)`, as in a `CoroutineBehavior` that calls `delay()`. The state of the
agent may therefore change across a call to `receive(b, ...)`.

The behavior ends when the block returns. If the behavior is stopped using `stop(b)`,
it ends at the `receive(b, ...)` call in progress, or at the next one. That call
throws a `FjageInterruptException`, so the rest of the block is skipped, but its
`finally` blocks run. A block that catches exceptions around a call to
`receive(b, ...)` must rethrow this exception. If the behavior is stopped before it
starts, the block is never called.
"""
ConversationBehavior

function action(b::ConversationBehavior)
  a = b.agent
  b.task = current_task()
  try
    _wait_for_restart(b)
    done(b) || (b.value = lock(() -> b.action(b), a._lock))
  catch ex
    ex isa FjageInterruptException || _fail(b, a, ex)
  finally
    _unlisten(a, b.replies, b.unread)
  end
  b.task = nothing
  _conclude(b, a)
end

"""
    msg = receive(b::ConversationBehavior[, filt][, timeout::Int])

Receive a reply to the request of a conversation. The oldest unread reply that
matches the filter is returned. Replies that do not match are skipped, and stay
available for a later `receive(b, ...)`.

The filter may be a message class, which may be a union of message classes, or a
function that takes a message and returns `true` or `false`. The timeout is
specified in milliseconds. If no timeout is specified, the call does not wait. If a
negative timeout is specified, the call waits until a matching reply arrives.
Returns `nothing` if no matching reply arrives within the timeout. In a slave
container, throws `AuthFailureError` if the master container denied the request.

The lock of the agent is released while this function waits, and taken again
before it returns.

If the behavior is stopped using `stop(b)`, this function does not return. Instead,
it ends the block by throwing a `FjageInterruptException` that the behavior handles.
Once the behavior is stopped, every call to this function throws. If the block calls
this function again after a call that threw, an error is logged.

This function may only be called from within the block. It throws an `ArgumentError`
if called from any other task, or from an event handler of a `FSMBehavior` that the
block called using `trigger!`.
"""
receive(b::ConversationBehavior, timeout::Int=0) = _receive(b, nothing, timeout)
receive(b::ConversationBehavior, filt, timeout::Int=0) = _receive(b, filt, timeout)
receive(b::ConversationBehavior, ::Type{T}, timeout::Int=0) where T = _receive(b, T, timeout)::Union{T,Nothing}

function _receive(b::ConversationBehavior, filt, timeout)
  current_task() === b.task || throw(ArgumentError("receive() called outside the block of the ConversationBehavior"))
  _handling_event() && throw(ArgumentError("receive() called from an event handler of a FSMBehavior"))
  a = b.agent
  deadline = _deadline(timeout)
  while true
    _collect(b)
    done(b) && _interrupt(b, "receive()")
    b.denial === nothing || throw(b.denial)
    idx = findfirst(msg -> _matches(filt, msg), b.unread)
    idx === nothing || return popat!(b.unread, idx)
    remaining = deadline - _monotonic()
    remaining > 0 || return nothing
    timer = isfinite(remaining) ? Timer(_ -> _wake(a, b.replies), remaining) : nothing
    unlock(a._lock)
    msg = try
      take!(b.replies)
    finally
      lock(a._lock)
      timer === nothing || close(timer)
    end
    _keep(b, msg)
  end
end

function _collect(b::ConversationBehavior)
  a = b.agent
  lock(a._processmsg) do
    while isready(b.replies)
      _keep(b, take!(b.replies))
    end
    filter!(a._msgqueue) do msg
      mine = _matches(b.filt, msg) && !_listener_waiting(a, msg, REQUEST_PRIORITY)
      mine && _keep(b, msg)
      !mine
    end
  end
  nothing
end

_keep(::ConversationBehavior, ::Nothing) = nothing
_keep(b::ConversationBehavior, err::AuthFailureError) = (b.denial = err; nothing)

function _keep(b::ConversationBehavior, msg::Message)
  push!(b.unread, msg)
  while length(b.unread) > MAX_QUEUE_LEN
    popfirst!(b.unread)
    Threads.atomic_add!(_dropped_msgs, 1)
  end
  nothing
end
