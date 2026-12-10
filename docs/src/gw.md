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
- A timeout for directory queries (`agents()`, `services()`, `containsagent()`,
  `agentforservice()`, `agentsforservice()`), which is 6 seconds unless configured.

They can be set for a gateway when it is created, or later:
```julia
julia> gw = Gateway("localhost", 1100; timeout=2000, directory_timeout=10000);
julia> Fjage.default_timeout(gw, 5000)
julia> Fjage.default_directory_timeout(gw, 15000)
```

`Fjage.default_timeout(millis)` and `Fjage.default_directory_timeout(millis)` set the
values used by gateways and containers created afterwards.

## Connection

A gateway makes a single attempt to connect to the master container when it is
created, and throws `ConnectionFailedError` if the attempt fails. If an established
connection is lost, the gateway reconnects automatically, unless it was created with
`reconnect=false`. While it is reconnecting:

- `send()` queues outgoing messages and returns `true`. The queue holds up to 256
  messages. When it is full, the oldest message is dropped and a warning is logged.
- Calls that are waiting for a response keep waiting until their timeout. Directory
  queries that are still waiting are sent again once the connection is restored.

When a gateway is closed, or loses its connection with `reconnect=false`, every
waiting call fails with `GatewayClosedError` or `ConnectionLostError`. After that,
`send()`, `subscribe()` and `unsubscribe()` return `false`, `close()` and `flush()`
do nothing, and all other calls throw `GatewayClosedError`.

## Gateway API documentation

```@autodocs
Modules = [Fjage]
Pages   = ["gw.jl"]
```
