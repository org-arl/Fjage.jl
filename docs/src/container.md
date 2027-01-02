# Agents, Behaviors & Containers

`Fjage.jl` currently supports standalone containers and slave containers.
Standalone containers may be used to deploy Julia-only agent applications.
Slave containers are used to connect to Java master containers that host
multi-language agent applications.

The agents, behaviors and containers API is modeled on the Java version, and
hence the [fjåge developer's guide](https://org-arl.github.io/fjage/)
provides a good introduction to developing agents.

## Example

```julia
using Fjage

@agent struct MyAgent
  count::Int = 0
end

function Fjage.startup(a::MyAgent)
  add(a, TickerBehavior(5000) do a, b
    a.count += 1
    @info "Tick $(a.count)"
  end)
end

# start the agent in a container
c = Container()
add(c, "myagent", MyAgent())
start(c)

# when you've had enough, shutdown the container
sleep(30)
shutdown(c)
```

More examples are available in the
[examples](https://github.com/org-arl/Fjage.jl/tree/master/examples)
folder for reference.

## Slave containers

A slave container connects to its master container when it is started, and `start()`
throws `ConnectionFailedError` if the attempt fails. If the connection is lost later,
the container reconnects automatically, unless it was created with `reconnect=false`.
While it is reconnecting, up to 256 messages for remote agents are queued, and
queries to the master container keep waiting until their timeout. When the queue is
full, `send()` returns `false` and the message is not queued.

The master container may deny a message or a query from the container. A denied
query, or a denied `request()` by an agent, throws `AuthFailureError`.

Queries to the master container (`agentforservice()`, `agentsforservice()`, `ps()`
and `canlocateagent()`) take an optional timeout in milliseconds, and throw
`FjageTimeoutError` if the master container does not respond in time. The default
timeout is 6 seconds, and can be set with the `directory_timeout` keyword when the
container is created, or with `Fjage.default_directory_timeout(container, millis)`.
The default timeout for requests by agents is 1 second, and can be set in the same
way with the `timeout` keyword or `Fjage.default_timeout(container, millis)`.

`canlocateagent()` looks for the agent in every container and gateway connected to
the master container, so `add()` rejects a name that is in use anywhere.

A slave container that is not running does not throw from these queries. It answers
from what it knows locally: `agentforservice()` returns `nothing`,
`agentsforservice()` returns an empty list, `ps()` lists its own agents, and
`canlocateagent()` returns `false`.

## Time

`currenttimemillis()` returns the time in milliseconds since the Unix epoch (UTC), as
in Java. It is used to stamp the `sentAt` field of messages. `Fjage.nanotime()`
returns the time on a clock that is not affected by changes to the system time, and
is the one to use for measuring elapsed time.

## Agent, Behaviors & Container API

```@autodocs
Modules = [Fjage]
Pages   = ["container.jl"]
```
