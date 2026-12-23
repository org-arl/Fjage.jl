"""
Julia-fjåge gateway, standalone container, and slave container.

Notes:
- A `Gateway` may be used from several tasks and threads at the same time.
- The behaviors of an agent run as tasks that take turns. An agent that starts its
  own threads must synchronize them itself.
"""
module Fjage

using Sockets, Base64, UUIDs, Logging, Random
using JSON, MacroTools, PkgVersion
using InteractiveUtils: subtypes

export BLOCKING

"""
Timeout that makes a call wait until a response arrives, however long that takes.
Any negative timeout does the same.
"""
const BLOCKING = -1
const MAX_QUEUE_LEN = 256
const _dropped_msgs = Threads.Atomic{Int}(0)
const VERSION = @PkgVersion.Version

const timeout = Ref(1000)
const directory_timeout = Ref(6000)

"""
    default_timeout(millis)

Set default timeout for requests and parameter access. This timeout is used when not
explicitly specified, by gateways and containers created afterwards. The timeout is
given in milliseconds.
"""
default_timeout(t) = (timeout[] = t)

"""
    default_directory_timeout(millis)

Set default timeout for directory queries, such as `agentforservice()`. This timeout is
used when not explicitly specified, by gateways and containers created afterwards. The
timeout is given in milliseconds.
"""
default_directory_timeout(t) = (directory_timeout[] = t)

include("errors.jl")
include("aid.jl")
include("msg.jl")
include("const.jl")
include("link.jl")
include("gw.jl")
include("container.jl")
include("fsm.jl")
include("coroutine_behavior.jl")
include("conversation.jl")

function __init__()
  _idrng[] = Xoshiro(rand(RandomDevice(), UInt64, 4)...)
  registermessages()
end

end
