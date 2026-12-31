# Messages

Messages are data containers that carry information between agents. When
interacting with Java/Groovy agents, messages are mapped to Java/Groovy
message classes with fields with the same name as the keys in the message.

Message types are defined using the `@message` macro. For example:
```julia
@message "org.arl.fjage.shell.ShellExecReq" struct ShellExecReq
  command::Union{String,Nothing} = nothing
  ans::Bool = false
end
```
defines a `ShellExecReq` message type that maps to a Java class with the
package `org.arl.fjage.shell.ShellExecReq`.

All messages are mutable. The `@message` macro also automatically adds a few fields:

- `performative::Symbol`
- `messageID::String`
- `inReplyTo::String`
- `sender::AgentID`
- `recipient::AgentID`
- `sentAt::Int64`

Messages can subtype other messages:
```julia
julia> abstract type MyAbstractMessage <: Message end

julia> @message "org.arl.fjage.demo.MyConcreteMessage" struct MyConcreteMessage <: MyAbstractMessage
        a::Int
      end

julia> MyConcreteMessage(a=1)
MyConcreteMessage:INFORM[a:1]

julia> MyConcreteMessage(a=1) isa MyAbstractMessage
true
```

It is also possible to have a concrete message type that can also be a supertype
of another message:
```julia
julia> abstract type SomeMessage <: Message end

julia> @message "org.arl.fjage.demo.SomeMessage" struct SomeMessage <: SomeMessage
        a::Int
      end

julia> @message "org.arl.fjage.demo.SomeExtMessage" struct SomeExtMessage <: SomeMessage
        a::Int
        b::Int
      end

julia> SomeMessage(a=1) isa SomeMessage
true

julia> SomeExtMessage(a=1, b=2) isa SomeMessage
true
```

Performatives are guessed automatically based on message classname. By default,
the performative is `Performative.INFORM`. If a message classname ends with a
`Req`, the default performative changes to `Performative.REQUEST`. Performatives
may be overridden at declaration or at construction (and are mutable):
```julia
julia> @message "org.arl.fjage.demo.SomeReq" struct SomeReq end;
julia> @message "org.arl.fjage.demo.SomeRsp" Performative.AGREE struct SomeRsp end;

julia> SomeReq().performative
:REQUEST

julia> SomeRsp().performative
:AGREE

julia> SomeRsp(performative=Performative.INFORM).performative
:INFORM
```

Message types defined with `@message` are automatically registered with Fjage, so
that gateways and containers can serialize and deserialize them using the correct
type. A message type defined by other means (e.g. with `Base.@kwdef`) can be
registered explicitly using `registermessage`, provided it has the standard
message fields and can be constructed with no arguments:
```julia
julia> Base.@kwdef mutable struct MyNtf <: Message
         value::Float64 = 0.0
         messageID::String = string(Fjage.uuid4())
         performative::Symbol = Performative.INFORM
         sender::Union{AgentID,Nothing} = nothing
         recipient::Union{AgentID,Nothing} = nothing
         inReplyTo::Union{String,Nothing} = nothing
         sentAt::Int64 = 0
       end;

julia> registermessage("org.arl.fjage.demo.MyNtf", MyNtf)
MyNtf

julia> classname(MyNtf())
"org.arl.fjage.demo.MyNtf"
```

Incoming messages whose class is not registered are deserialized as a
`GenericMessage` that retains the original class name.

Each field of an incoming message is converted to the declared type of the field. A
field that cannot be converted keeps its default value, and a warning is logged. A
list in a field with no declared type, such as a field of a `GenericMessage`, becomes
a vector of the type of its elements if they are all of one type, a `Vector{Float64}`
if they are a mix of integers and floating point numbers, and a `Vector{Any}`
otherwise. A byte array in a field with no declared type becomes a `Vector{UInt8}`.
A field declared as `Vector{Int8}` receives signed bytes.

A vector of `Int8`, `UInt8`, `Int16`, `UInt16`, `Int32`, `UInt32`, `Int64`, `UInt64`,
`Float32` or `Float64` is sent in a packed base64 form. Java reads this form only
into an array of primitives, such as `int[]` or `float[]`. A field that is a list or
an array of objects in the Java class, such as `List<Integer>` or `Double[]`, must be
sent as a plain list instead, or Java drops the whole message. Declare such a field
with an element type that also allows `nothing`, which matches the Java type, since
an element of a Java list may be `null`:
```julia
julia> @message "org.arl.fjage.demo.RouteNtf" struct RouteNtf
         samples::Vector{Float32} = Float32[]             # float[] in Java
         hops::Vector{Union{Int32,Nothing}} = []          # List<Integer> in Java
       end;

julia> ntf = RouteNtf(samples=[0.5, 1.5], hops=[1, 2, 3]);

julia> ntf.hops
3-element Vector{Union{Nothing, Int32}}:
 1
 2
 3
```
Here `samples` is sent in the packed form and `hops` as the plain list `[1,2,3]`. A
`null` in a list received from Java becomes `nothing`.

A `GenericMessage` has no declared field types, so the type of the value decides the
form. To send a plain list, assign a vector with such an element type:
```julia
julia> msg = GenericMessage("org.arl.fjage.demo.RouteNtf");

julia> msg.hops = Union{Int32,Nothing}[1, 2, 3];
```

When strict typing is not required, one can use the dictionary-like
`GenericMessage` message type:
```julia
julia> msg = GenericMessage("org.arl.fjage.demo.DynamicMessage")
DynamicMessage:INFORM

julia> msg.a = 1
1

julia> msg.b = "xyz"
"xyz"

julia> msg
DynamicMessage:INFORM[a:1 b:"xyz"]

julia> classname(msg)
"org.arl.fjage.demo.DynamicMessage"

julia> msg isa GenericMessage
true
```

## Message types

A message with only the standard fields and no data, such as a plain `AGREE` or
`REFUSE` reply, is a `BareMessage`. This is what `Message()` creates.

`receive()` and `request()` accept a message type, so that the type of the result is
known to the caller. The type may be a union of message types:
```julia
rsp = request(gw, GetFileReq(recipient=shell, filename="/tmp/x"), GetFileRsp)
rsp = request(gw, GetFileReq(recipient=shell, filename="/tmp/x"), Union{GetFileRsp,BareMessage})
ntf = receive(gw, MyNtf, 1000)
```
The first call returns a `GetFileRsp`, or `nothing` if none arrives in time. It waits
until its timeout for a response of that type, and does not take responses of other
types. The second call also returns a plain reply, so that a refusal
can be told apart from a timeout.

## API

```@docs
Fjage.Performative
```

```@autodocs
Modules = [Fjage]
Pages   = ["msg.jl"]
```
