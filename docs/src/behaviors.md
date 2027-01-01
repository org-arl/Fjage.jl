# Coroutine & FSM Behaviors

Most behaviors call a function each time something happens, and the function must
return quickly, since the agent is locked while it runs. The behaviors on this page
suit work that takes several steps over time: a function that pauses, a request that
waits for its replies, and a finite state machine.

## Coroutine behaviors

A `CoroutineBehavior` calls its function once. The function may pause by calling
`delay(b, millis)`. The agent is locked while the function runs, and unlocked during
each pause, so the other behaviors of the agent run in the meantime:

```julia
add(a, CoroutineBehavior() do a, b
  for i ∈ 1:3
    @info "Step $i"
    delay(b, 500)
  end
end)
```

Since other behaviors run during a pause, the state of the agent may change across a
call to `delay()`. Anything read from the agent before the call may be out of date
after it.

`stop(b)` takes effect at the pause in progress, or at the next one. The call to
`delay()` then throws a `FjageInterruptException` instead of returning, which ends the
function. Its `finally` blocks run. A function that catches exceptions around a pause
must rethrow this exception, or it carries on after the behavior is stopped:

```julia
add(a, CoroutineBehavior() do a, b
  try
    delay(b, 500)
    dosomething(a)
  catch ex
    ex isa FjageInterruptException && rethrow()
    @warn "Something went wrong" exception=ex
  end
end)
```

## Non-blocking requests

A call to `request()` in a behavior blocks until the reply arrives or the timeout
expires, and the agent stays locked all that time. A request with a `do` block does
not block. It sends the request and returns at once, and the block is called later
with the reply:

```julia
request(aid, req) do rsp
  @info "got $(rsp.performative)"
end
```

The block is an ordinary callback, called while the agent is locked. Every blocking
form of `request()` has this form too, with the same arguments. With a message class,
the block is called only with a reply of that class, and replies of other classes go
to the other behaviors of the agent:

```julia
request(aid, req, MyRsp, 1000) do rsp
  @info "got $(rsp.value)"
end
```

If no reply arrives in time, the block is not called, and a warning is logged. The
`ontimeout` keyword changes this. `ontimeout = :ignore` does nothing,
`ontimeout = :call` calls the block with `nothing`, and `ontimeout = f` calls the
function `f()`:

```julia
request(aid, req, 1000; ontimeout = :call) do rsp
  rsp === nothing && return @warn "no reply"
  @info "got $(rsp.performative)"
end
```

The call returns a behavior, and `stop(b)` on it cancels the request.

The value of the block is kept in the behavior. `isready(b)` tells whether the request
has ended, and `fetch(b)` then gives the value of the block. Another behavior can use
this to pick up the result later:

```julia
b = request(rsp -> rsp.temperature, device, TemperatureReq())

add(a, TickerBehavior(1000) do a, t
  isready(b) && update(a, fetch(b))
end)
```

`fetch(b)` does not wait. It throws an `ArgumentError` if the request has not ended,
so check `isready(b)` first. If the block threw an error, `fetch(b)` throws it.

An error that ends the request is logged. This is an error thrown by the block or by
the `ontimeout` function, or an `AuthFailureError` if the master container of a slave
container denies the request. The `onerror` keyword changes this. `onerror = :ignore`
does nothing, and `onerror = f` calls the function `f(err)`:

```julia
request(aid, req; onerror = err -> @warn "request failed" err) do rsp
  @info "got $(rsp.performative)"
end
```

`send(aid, req) do b ... end` takes the same keyword for an error thrown by its block.

`isready(b)` is also `true` once the request has timed out or has been stopped. The
value that `fetch(b)` gives is then:

| Outcome | Value of `fetch(b)` |
|---|---|
| Stopped with `stop(b)` | `nothing` |
| Timeout with `ontimeout = :warn` or `:ignore` | `nothing` |
| Timeout with `ontimeout = :call` | Value of the block, called with `nothing` |
| Timeout with `ontimeout = f` | Value of `f()` |

In the example above, a timeout therefore calls `update()` with `nothing`. With
`:warn` or `:ignore`, a timeout cannot be told apart from a block that returned
`nothing`. To tell them apart, use `:call` or a function, and return a value that the
block does not return for a reply:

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

A request has priority over the other behaviors of the agent for its reply. This
holds for the blocking `request()` too. A `MessageBehavior` or a call to `receive()`
whose filter matches the reply does not get it, unless it was given a higher
priority explicitly.

## Conversations

Some requests get several replies, such as an `AGREE` followed by notifications. A
`send()` with a `do` block sends the request and returns at once. The block runs
later, and reads the replies one at a time with `receive(b, ...)`, where `b` is the
`ConversationBehavior` passed to the block:

```julia
send(aid, req) do b
  rsp = receive(b, BareMessage, 1000)
  rsp === nothing && return @warn "no reply"
  rsp.performative == Performative.AGREE || return @warn "refused"
  while true
    ntf = receive(b, ProgressNtf, 10000)
    ntf === nothing && return @warn "gave up waiting"
    ntf.progress >= 100 && break
  end
  @info "task complete"
end
```

`receive(b, ...)` works like `receive()` on an agent. It returns the oldest unread
reply that matches the class or the filter function given, skips replies that do not
match, and returns `nothing` only on timeout. Without a timeout it does not wait, so
in practice every call in a block needs a timeout.

Every reply to the request that arrives before the block ends belongs to the block,
whether the block is waiting for it or not. Replies that the block did not read are
handed back to the agent when the block ends, in the order they arrived, and are
then processed like any other message. `isready(b)` and `fetch(b)` give the value of
the block once it has ended, as for a request with a single reply.

A block keeps at most 256 unread replies. If more arrive before the block reads them,
the oldest are dropped. The queue of the agent holds 256 messages too, and drops its
oldest messages when it is full. Replies handed back by a block are the oldest in the
queue, so they are the first to be dropped if the queue is full.

The block runs like the function of a `CoroutineBehavior`. The agent is locked while
it runs, and unlocked while it waits in `receive(b, ...)`. `stop(b)` ends the block at
its next wait with a `FjageInterruptException`, which a `catch` around a wait must
rethrow.

## State machines

A `FSMBehavior` is a finite state machine. Its states are defined with `@states`, and
the behavior with `@fsm`. Methods of `onenter()`, `action()`, `onexit()` and
`onevent()` for a state say what the behavior does in that state:

```julia
@states TICK TOCK

@fsm struct GrandfatherClock
  initialstate = TICK
  ticks::Int = 0
end

function Fjage.onenter(a::Agent, b::GrandfatherClock, state::typeof(TICK))
  b.ticks += 1
  after(b, 0.5) do
    nextstate!(b, TOCK)
  end
end

function Fjage.onenter(a::Agent, b::GrandfatherClock, state::typeof(TOCK))
  after(b, 0.5) do
    nextstate!(b, TICK)
  end
end

add(a, GrandfatherClock())
```

`trigger!(b, event)` calls the `onevent()` method for the current state before it
returns. That method must not wait using `delay()` or `receive(b, ...)` on a coroutine
or conversation behavior that called `trigger!`, and those calls throw if it does.

## API

```@autodocs
Modules = [Fjage]
Pages   = ["coroutine_behavior.jl", "conversation.jl", "fsm.jl"]
```
