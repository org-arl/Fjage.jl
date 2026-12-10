# Gateway binary

This example compiles a small Fjage.jl gateway program into a standalone binary
with `juliac --trim`. It lives on the branch `static-compile-prototype`, which
also changes the package source so that the gateway can be compiled. The branch
was made from `typed-decoding`, which holds the work of pull requests #65, #66
and #67.

This note explains how to build and run the example, what had to change to make
it compile, and what work remains toward two goals for Fjage.jl: static
compilation of applications that use it, and faster message handling.

## Caveats

- This branch is a reference. It is never to be merged.
- The source changes were written to get past the checker in `juliac --trim`,
  not to the standard of the package. Each change needs a proper design, tests
  and review before it is adopted, one at a time, on another branch.
- The branch removes the call to `registermessages()` from `__init__`. A message
  type defined in a precompiled package may therefore not be registered.
- Only the gateway compiles. Agents, behaviors and containers do not.
- `uv_readcb.jl` is a copy of a function from Julia 1.13.4, with one change. It
  overwrites a method in Base, and may not work with another Julia version.
- The example was built and run on macOS on Apple silicon only.
- The checker and JuliaC are experimental, and their behavior may change.

## Build and run

The example needs Julia 1.13 and the JuliaC app, which provides the `juliac`
command. It was built with JuliaC 0.3.12.

Build the binary from this folder:

```sh
juliac --output-exe gateway --project . --trim=safe --experimental ./main.jl
```

The checker should report no errors. The binary is about 4 MB.

The binary needs a fjåge master container with a shell agent on port 5081. The
test suite of the package has one. Start it from the `test` folder, after
`make test` has fetched the jars once:

```sh
java -cp "$(find lib -name '*.jar' | tr '\n' ':')" org.arl.fjage.shell.GroovyBoot etc/initrc.groovy
```

Then run the binary, giving the host of the master:

```sh
./gateway 127.0.0.1
```

It prints the replies to three requests:

```
shell reply: AGREE
listing: directory=true bytes=57
language: Groovy
```

The number of bytes depends on the folder that the master runs in.

The host defaults to `localhost`. On a machine where `localhost` resolves to the
IPv6 address `::1`, the connection is refused, because the master listens on
IPv4 only. Giving `127.0.0.1` avoids this.

`main.jl` is the program. `uv_readcb.jl` is the workaround for socket reads that
is described under External problems.

## Goals

Fjage.jl is type unstable at its edges, because a call such as `receive()` cannot
know which message type it will return. This has two costs. Code that handles a
message pays for run-time lookups, and an application cannot be compiled ahead of
time with `juliac --trim`, which needs every call to be resolved at compile time.

The first cost is small. A message already pays for JSON parsing, a socket read,
locks and a task switch, which together are far larger than one run-time lookup.
The second cost is the real obstacle, and most of the remaining work serves it.

## Current state

The caller can state the type it expects, and the compiler infers the result:

```julia
rsp = request(gw, req, Union{TxFrameNtf,BareMessage})
ntf = receive(a, RxFrameNtf, 1000)
mtu = get(phy, :MTU, Int)
fc = set!(phy, :fc, 12000, Float64)
```

A `MessageBehavior{T}` carries the type of the messages it handles. An incoming
message is decoded field by field according to the declared type of each field,
by code generated once for each message type.

The untyped forms of these calls remain, as do `<<`, the property notation on an
`AgentID`, and `GenericMessage`. They are meant for interactive use.

Without the changes on this branch, the package does not compile with
`juliac --trim`. With them, the gateway does. The container side has not been
tried.

## Trial results

A minimal gateway program was compiled with `juliac --trim=safe`, using JuliaC
0.3.12, Julia 1.13.4 and JSON.jl 1.13.4 on an Apple silicon Mac. The program
opens a `Gateway`, finds the shell agent, and sends three requests with typed
replies: a `ShellExecReq`, a `GetFileReq` whose reply carries a byte array, and a
`ParameterReq` whose reply has a field of any type.

Against the unchanged package, the checker reports 93 errors. Against this
branch, with the changes listed under Gateway changes, it reports none. The
binary gives the same output as normal Julia when run against a Java fjåge
master.

The existing test suite passed with these source changes, including the 129
Java-backed tests, so the interactive path still works.

## Checker behavior

These rules were learned from the trial. They apply to any further work.

- A value typed as the abstract `Message` that is tested with `isa` before use is
  accepted.
- A generated function is accepted. The function that fills the fields of a
  message needed changes only in the calls it makes.
- Every path is checked, including one that never runs. Guarding a call such as
  `registermessages()` with a run-time condition does not help. The call must be
  absent from the code that the application reaches.
- The checker stops at a call it cannot resolve, and does not look inside it. One
  error can therefore hide many others. Compiling each part separately, with
  concrete inputs, shows them all.
- A call that passes an untyped value fails, unless the value is first narrowed
  with `isa`, or the parameter that receives it is marked `@nospecialize`.
- A call that always throws is left as a run-time lookup, and fails. A helper
  whose only job is to throw must be marked `@inline`.
- A closure that captures a type held in a variable, such as a filter of type
  `Type`, fails. Wrapping the type in a parametric struct, as in
  `_TypeFilter{T}()`, fixes it.
- `Base.invokelatest` is accepted, and works in the binary, when the type of the
  function is known at the call.
- Logging macros, `ReentrantLock`, `Threads.Condition`, `Channel`, `@async`, and
  a bare `wait()` matched with `schedule(task, value)` are all accepted and work.
- Passing the checker does not prove that the binary works. One failure was found
  only at run time, and is listed under External problems.

## Gateway changes

Each part of the gateway path that failed has a fix on this branch that was
compiled and run. The new code is in `src/codec.jl`, and the changed code is in
`src/gw.jl`, `src/link.jl`, `src/msg.jl`, `src/aid.jl` and `src/Fjage.jl`.

| Part | Problem | Fix |
|---|---|---|
| Field decoding | `_fill!` passes untyped values to `convert` | Test the value against the seven types that the parser returns, then convert with typed methods |
| Encoding | `_prepare` and `JSON.json` work on untyped values | A generated writer that writes each field by its declared type |
| Message lookup | A dictionary lookup, then a call on an unknown type | A chain of class name comparisons over a tuple of known types |
| Start-up | `registermessages()` uses `subtypes`, and the seed of the ID generator uses a splat | Remove the call, and pass the four seed values one by one |
| Header reads | `msg.inReplyTo` on an abstract `Message` | `getfield` with a type assertion |
| `AgentID` fields | The property notation makes `aid.name` untyped, even inside the package | `getfield` inside the package |
| Incoming JSON | Every read from the parsed object is untyped | An `isa` test after each read |
| Outgoing protocol lines | A `JsonObject` with untyped values cannot be written | `JSON.json` on a named tuple |
| Message queue | `Some(msg)` on an abstract message | Return the message, `nothing`, or a marker value |
| Error printing | `showerror` and string interpolation of a caught exception | A function that tests for known exception types and otherwise gives the type name |
| Query timeout | `Timer(callback, t)` fails in Base | `Timer(t)` and a task that waits on it |

The seven types that `JSON.parse` returns are `Nothing`, `Bool`, `Int64`,
`Float64`, `String`, `Vector{Any}` and `JSON.Object{String,Any}`.

A field declared with the type `Any`, such as `ParameterReq.value`, cannot be
written by its declared type. This branch writes such a field by testing the
value against a fixed list of 17 types, and throws for any other. On receipt,
such a field keeps the raw parsed value, so an array inside it is not decoded.

## Known message types

A compiled application must state which message types it expects to receive,
because the lookup by class name has to be fixed when the application is built.

On this branch, `Gateway` has a type parameter that holds the list:

```julia
gw = Gateway{Tuple{GetFileRsp,BareMessage,ParameterRsp}}("localhost", 5081)
```

A message of a class outside the list is dropped with a debug log. A plain
`Gateway("localhost", 5081)` keeps the dictionary lookup, `GenericMessage`, and
the untyped JSON code. The two paths are separated by dispatch on the type
parameter, so a compiled application never reaches the dynamic one. No submodule
or package extension was needed to keep them apart.

Whether a type parameter is the right way to pass the list is a design choice
that is still open. The same choice will be needed for a container.

## External problems

These problems lie outside Fjage.jl. Each has a workaround.

- **Socket reads.** `Base.uv_readcb`, in `stream.jl`, receives a raw pointer and
  knows the stream only as the abstract `LibuvStream`. It then calls an inner
  function that Julia selects at run time. The checker rejects this. A binary
  built with `--trim=unsafe-warn` connects and writes, but fails with a
  `MethodError` when the first data arrives. The same code is in Julia 1.13.4,
  1.14.0-beta1 and the master branch, and no report of it was found in the Julia
  issue tracker. The workaround is to replace `Base.uv_readcb` with a copy that
  tests the stream type (`TCPSocket`, `PipeEndpoint`, `TTY`) before the inner
  call. The copy is about 50 lines of Base internals, so it must match the Julia
  version. It has to live in the application, because a package may not
  overwrite a Base method during precompilation. A small fix in Base would
  remove the need for it.
- **Base64.** The `Base64` standard library keeps its stream in an abstractly
  typed field, so both `base64encode` and `base64decode` fail the checker. A
  hand-written encoder and decoder, about 40 lines together, pass and work.
- **Timers with callbacks.** `Timer(callback, t)` fails, because the code in Base
  that reports an error in the callback writes to the abstract `stderr`. A plain
  `Timer(t)` works.
- **Tasks that capture nothing.** A task whose body uses no variable from outside,
  such as `@async (sleep(1); 1)`, passes the checker, but fails with a
  `MethodError` when the binary runs. A task that captures at least one variable
  works. This looks like a compiler bug. The package has not been searched for
  such tasks.
- **JSON.jl.** `JSON.parse(text)` into an untyped object works, as do
  `JSON.parse(text, T)` and `JSON.json(x)` for a struct or named tuple with
  concrete field types. Writing an object with untyped values fails, and so does
  indexing a lazy value, as in `JSON.lazy(text)["clazz"]`.
- **Standard streams.** `readline(stdin)` and printing to `stderr` fail, because
  both are typed as the abstract `IO`. `Core.stdout` and `Core.stderr` work.

## Behavior typing

This part has not been tried with the compiler.

Every behavior type stores its callbacks and its agent in abstractly typed
fields:

```julia
agent::Union{Nothing,Agent}
onstart::Union{Nothing,Function}
action::Union{Nothing,Function}
onend::Union{Nothing,Function}
```

The compiler therefore cannot resolve a call such as `action(agent, b, msg)`,
even in a `MessageBehavior{T}` where the message type is known. This applies to
all behavior types in `src/container.jl`, and to `CoroutineBehavior`, whose
`action` field is typed as `Any`. An `FSMBehavior` in `src/fsm.jl` has no callback
fields, since it calls `onenter`, `onexit` and `onevent` as ordinary methods, but
its `agent` field is abstract in the same way.

The natural fix is to add type parameters for the action and the agent. Two
things make this hard, and they need one design for all behaviors:

- A behavior is created before it is added to an agent, so the type of the agent
  is not known when the behavior is constructed.
- `onstart` and `onend` are assigned after construction, as in
  `b.onstart = (a, b) -> ...`. A field whose type is a parameter cannot be
  reassigned to a function of another type.

All behavior callbacks are called through `_mutex_call`, so the call itself
changes in one place.

This is the largest piece of the remaining work, and it changes the type of every
behavior.

## Dynamic parts

These parts of the package rely on run-time lookups by design. A compiled
application must not reach them.

- **Message registry.** `_messageclasses` maps a class name to a `DataType`, and
  `_inflate` constructs the type it finds. This branch replaces this with a
  chain of comparisons over the known message types, for a gateway that states
  them.
- **Registration.** `registermessages()` walks `subtypes(Message)` and uses
  `applicable`. `registermessage()` uses `@eval`. The call to
  `registermessages()` in `__init__` is reached by every application, so it must
  go. It exists for message types defined in precompiled packages, whose
  registration at definition is otherwise lost. A replacement for that case is
  needed.
- **`GenericMessage`.** A message of an unregistered class becomes a
  `GenericMessage{Symbol(clazz)}`, which creates a type at run time. A compiled
  application does not use `GenericMessage`, and drops such a message.
- **Function filters.** `_matches` calls a filter function with
  `Base.invokelatest`. This compiles and works, so it needs no change.
- **Property notation.** `phy.MTU` on an `AgentID` sends a `ParameterReq` and
  returns a value of any type. The typed `get` and `set!` are the replacement.
  Because the notation is defined by a `getproperty` method, it also makes plain
  field reads such as `aid.name` untyped. Code inside the package must use
  `getfield`.
- **`AgentID.owner`.** This field is typed as `Any`, so every call through an
  owned `AgentID` is unresolved. This covers `send(aid, msg)`,
  `request(aid, msg)`, and the typed `get` and `set!`. The trial program avoids
  them by setting `recipient` and calling `request(gw, ...)`. Giving `AgentID` a
  type parameter for the owner would fix this, but message fields such as
  `sender::Union{AgentID,Nothing}` would then become abstract.
- **Other untyped fields.** Each agent keeps its listeners as
  `Vector{Tuple{Any,Channel,Int}}`. A container keeps its agents as
  `Dict{String,Agent}`.

## Lazy parsing

This work is for speed, not for static compilation.

Decoding a message with no payload takes about 5.3 µs. The time is spread over
several steps:

| Step | Time |
|---|---|
| `JSON.parse` of the line | 0.8 µs |
| Decoding the values in the parsed object | 2.6 µs |
| Setting the fields of the message | 1.1 µs |

About 1 µs of the second step is spent just walking the parsed object, which
JSON.jl stores in a form that is slow to iterate and to search.

JSON.jl has a lazy parser, `JSON.lazy`, which reads values from the text on
demand. With it, the decoder could read the class name first, and then read each
field straight into its declared type, with no intermediate object.

Indexing a lazy value does not pass the checker in `juliac --trim`. A design that
uses the lazy parser would need another way to reach a key, or would be limited
to applications that are not compiled.

For a message with 100,000 floats, decoding takes about 1.1 ms, of which parsing
is 0.5 ms and base64 decoding most of the rest. Both are needed. The weak point
there is memory: about 4.4 MB is allocated for 0.8 MB of data, because the array
is copied several times.

Encoding a message with no payload takes about 4.2 µs in the package as it
stands. It builds an intermediate object and then writes it. The generated writer
on this branch writes the JSON text directly, and has not been timed.

These figures were measured on an Apple silicon Mac with Julia 1.13.4.

## Known limits

These are unchanged, and are recorded so that they are not mistaken for
regressions:

- A matrix field is sent flattened, with no shape, and is not restored on
  receipt.
- A scalar `NaN` in a float field is not sent, so the receiver gets its default.
  A scalar `Inf` makes `send` throw. `NaN` and `Inf` inside numeric arrays work.
- A message of a Java subclass that Julia does not know arrives as a
  `GenericMessage`, even if Julia knows the parent class, because the wire format
  carries no parent class.
- A method that is redefined after an agent starts, such as `processrequest`,
  takes effect when the agent is restarted. This is accepted for interactive use.
- A `CoroutineBehavior` runs its action as one long call, so it sees the methods
  that existed when it started.

## Next steps

The gateway changes come first, since they are proven. They can be turned into
proper changes one at a time, each with tests, on another branch, in roughly
the order of the table under Gateway changes. The design of the known message types and the fate of
`registermessages()` should be settled before the decoding and lookup changes.

The container comes next. A trial program with a `StandaloneContainer` and one
agent, compiled part by part, will show its blockers. Behavior typing and
`AgentID.owner` are expected to be the main ones.

The socket read problem is worth reporting to the Julia project, since the
workaround depends on Base internals.

## Open questions

- How should an application state its known message types: a type parameter on
  `Gateway` and the containers, or something else?
- What replaces the call to `registermessages()` in `__init__` for message types
  defined in precompiled packages?
- How should `AgentID.owner` be typed, given that message fields hold agent IDs?
- How should a behavior be typed, given that it is created before it has an
  agent, and that `onstart` and `onend` are assigned later?
- Should the `Sockets` workaround be shipped by Fjage.jl for applications to
  include, or left to each application?
- Should the hand-written base64 code replace the `Base64` standard library for
  all use, or only on the compiled path?
- How should a field of any type be handled on the compiled path, beyond a fixed
  list of value types?

## Unverified claims

- A function filter defined after an agent starts failed on Julia 1.12 and 1.13
  before it was fixed in #66. Julia 1.10 and 1.11 are expected to behave the same
  way, but this was not tested.
- The trial ran on macOS only. Linux and Windows were not tested.
- The trial did not run on Julia 1.12, because JuliaC could not be set up there.
- In the binary, only requests and replies from the main task were run.
  `subscribe`, topics, reconnection, matrices, complex arrays, and use of the
  gateway from several tasks were compiled where the trial program reaches them,
  but were not run.
- The container, agents, behaviors and `SlaveContainer` were not compiled.
- The search for an existing report of the socket read problem covered the Julia
  issue tracker and two web searches. A report under other wording may exist.
