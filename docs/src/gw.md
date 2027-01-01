# Gateway

## Example usage

In Julia REPL:
```julia
julia> using Fjage
julia> gw = Gateway("localhost", 1100);
julia> shell = agentforservice(gw, "org.arl.fjage.shell.Services.SHELL")
shell
julia> shell.language
"Groovy"
julia> request(gw, ShellExecReq(recipient=shell, command="ps"))
AGREE
julia> request(shell, ShellExecReq(command="ps"))
AGREE
julia> shell << ShellExecReq(command="ps")
AGREE
julia> close(gw)
```

For more information, see [fjåge gateway API specifications](https://github.com/org-arl/fjage/blob/master/gateways/Gateways.md).

## Parameters

Agent parameters can be read and changed with `get()` and `set!()` on an agentID:
```julia
julia> get(shell, "language")
"Groovy"
julia> a = agent(gw, "myagent");
julia> set!(a, "x", 7)
7
julia> set!(a, "z", 14; index=1)      # indexed parameter
14
julia> get(a)                         # all parameters, as a dictionary
```

`set!()` returns the value reported by the agent, which may differ from the requested
value. Both functions throw an error if the agent does not respond, or does not have
the parameter. The error types are listed on the Errors page.

Both functions accept a type as the last argument. The value is then converted to
that type, and the type of the result is known to the caller:
```julia
julia> get(shell, "language", Symbol)
:Groovy
```
A `ProtocolError` is thrown if the value cannot be converted, or if the parameter has
no value and the type does not include `Nothing`.

The property notation (`shell.language`, `a[1].z = 14`) is a shorthand for the
same operations. It returns `nothing` when the parameter cannot be read, and logs a
warning when it cannot be set.

## Timeouts

Timeouts are in milliseconds. A timeout of 0 does not block, and a negative timeout
(such as `BLOCKING`) blocks until a response arrives. A gateway has two default
timeouts, which are used when a call does not specify one:

- A timeout for requests and parameter access (`request()`, `<<`, `get()`, `set!()`),
  which is 1 second unless configured.
- A timeout for directory queries (`agents()`, `services()`, `canlocateagent()`,
  `agentforservice()`, `agentsforservice()`), which is 6 seconds unless configured.

They can be set for a gateway when it is created, or later:
```julia
julia> gw = Gateway("localhost", 1100; timeout=2000, directory_timeout=10000);
julia> Fjage.default_timeout(gw, 5000)
julia> Fjage.default_directory_timeout(gw, 15000)
```

`Fjage.default_timeout(millis)` and `Fjage.default_directory_timeout(millis)` set the
values used by gateways and containers created afterwards.

## Non-blocking requests

`request()` blocks the calling task until the reply arrives or the timeout expires. A
request with a `do` block does not block. It sends the request and returns a `Task`
at once. The block is called later, in that task, with the reply:

```julia
t = request(shell, ShellExecReq(command="ps")) do rsp
  rsp.performative
end
fetch(t)    # waits for the block, and returns its value
```

This makes it easy to send several requests and collect the replies later:

```julia
tasks = [request(rsp -> rsp.value, aid, req) for req ∈ reqs]
values = fetch.(tasks)
```

Every blocking form of `request()` has this form too, with the same arguments. With a
message type, the block is called only with a reply of that type, and replies of other
types stay in the queue for a later `receive()`.

If no reply arrives in time, the block is not called, a warning is logged, and the
value of the task is `nothing`. The `ontimeout` keyword changes this.
`ontimeout = :ignore` does nothing, `ontimeout = :call` calls the block with
`nothing`, and `ontimeout = f` calls the function `f()`.

Some requests get several replies, such as an `AGREE` followed by notifications. A
`send()` with a `do` block sends the request and returns a `Task` at once. The block
runs in that task, and reads the replies one at a time with `receive(c, ...)`, where
`c` is the `Conversation` passed to the block:

```julia
errormonitor(send(aid, req) do c
  rsp = receive(c, BareMessage, 1000)
  rsp === nothing && return @warn "no reply"
  rsp.performative == Performative.AGREE || return @warn "refused"
  ntf = receive(c, MyNtf, 10000)
  ntf === nothing && return @warn "gave up waiting"
  @info "task complete"
end)
```

`receive(c, ...)` works like `receive()` on a gateway. It returns the oldest unread
reply that matches the type or the filter function given, skips replies that do not
match, and returns `nothing` only on timeout. Every reply to the request that arrives
before the block ends belongs to the block. Replies that the block did not read are
put back in the queue of the gateway when the block ends. A block keeps at most 256
unread replies. If more arrive before the block reads them, the oldest are dropped.

An error thrown by a block fails its task, and the gateway does not log it. The error
is seen by `wait(t)` or `fetch(t)`. If nothing waits for the task, wrap the call in
`errormonitor()`, as above, so that the error is printed. If the gateway is closed
while a block is waiting, `GatewayClosedError` is thrown inside the task. A block
cannot be canceled. It ends when its code returns, or at its timeout.

A block may use the gateway, for example to send another request. No lock is held
while a block runs, so any data that a block shares with the rest of the program is
the caller's responsibility.

## Tasks and threads

A gateway may be used from several tasks, on one or more threads, at the same time.
When several calls wait for messages, an incoming message goes to a waiting
`request()` or block that it is a reply for, before a plain `receive()`. Among the
others, it goes to the call that has waited the longest and whose filter accepts it.

Filter functions passed to `receive()` are called while the gateway is delivering a
message, so they should be quick, and should not use the gateway.

## Connection

A gateway makes a single attempt to connect to the master container when it is
created, and throws `ConnectionFailedError` if the attempt fails. If an established
connection is lost, the gateway reconnects automatically, unless it was created with
`reconnect=false`. While it is reconnecting:

- `send()` queues outgoing messages and returns `true`. The queue holds up to 256
  messages. When it is full, `send()` returns `false` and the message is not queued.
  `request()` returns `nothing` at once, as it cannot send its message.
- `drain()` waits until the queued messages are written to the connection.
- Calls that are waiting for a response keep waiting until their timeout. Directory
  queries that are still waiting are sent again once the connection is restored.

When a gateway is closed, or loses its connection with `reconnect=false`, every
waiting call fails with `GatewayClosedError` or `ConnectionLostError`. After that,
`send()`, `subscribe()` and `unsubscribe()` return `false`, `close()` and `flush()`
do nothing, and all other calls throw `GatewayClosedError`. Messages that are still
queued are discarded, so call `drain()` before `close()` if they must be sent. This
includes messages sent right after the gateway is created, since it queues messages
for a short time while it completes its connection.

The master container may deny a message or a query from the gateway. A denied
`request()`, `get()`, `set!()` or directory query throws `AuthFailureError`.

## Gateway API documentation

```@autodocs
Modules = [Fjage]
Pages   = ["gw.jl"]
```
