# tests for the connection contract of gateways and slave containers, run against a
# stand-in master container written in Julia (no Java master needed)

using Test
using Fjage
import Sockets
import Base64

const JSON = Fjage.JSON

@agent struct LTAgent end

@message "org.arl.fjage.test.LTDataNtf" struct LTDataNtf
  floats::Vector{Float64} = Float64[]
  kind::Union{Symbol,Nothing} = :none
  kinds::Vector{Symbol} = Symbol[]
  gain::Float64 = 0.0
  count::Int = 0
  bytes::Union{Vector{UInt8},Nothing} = nothing
  sbytes::Vector{Int8} = Int8[]
  words::Vector{UInt16} = UInt16[]
  ints::Vector{Int32} = Int32[]
  hops::Vector{Union{Int32,Nothing}} = []
  signal::Union{Vector{ComplexF64},Nothing} = nothing
  peer::Union{AgentID,Nothing} = nothing
  extra::Any = nothing
end

inflate(clazz, data) = Fjage._inflate(JSON.parse("""{"clazz": "$clazz", "data": $data}"""))
ltdata(data) = inflate("org.arl.fjage.test.LTDataNtf", data)

function roundtrip(msg)
  clazz, data = Fjage._prepare(msg)
  Fjage._inflate(JSON.parse(JSON.json(Dict("clazz" => clazz, "data" => data))))
end

# start a stand-in master container, and return its server socket and port. The
# `handler(sock, json, n)` is called for each JSON line received on the n-th connection.
function fakemaster(handler)
  server = Sockets.listen(Sockets.IPv4(127, 0, 0, 1), 0)
  port = Int(Sockets.getsockname(server)[2])
  @async begin
    n = 0
    while isopen(server)
      sock = try Sockets.accept(server) catch; break end
      n += 1
      serve(handler, sock, n)
    end
  end
  server, port
end

function serve(handler, sock, n)
  @async try
    while isopen(sock) && !eof(sock)
      line = readline(sock)
      isempty(line) || handler(sock, JSON.parse(line), n)
    end
  catch
  end
end

deny(sock, json) = haskey(json, "id") && haskey(json, "action") && answer(sock, json, Dict("auth" => false))

answer(sock, json, rsp) = println(sock, JSON.json(merge(Dict{String,Any}("id" => json["id"], "inResponseTo" => json["action"]), rsp)))

isquery(json, action) = get(json, "action", nothing) == action && haskey(json, "id")
issend(json) = get(json, "action", nothing) == "send"

# send a message to the agent that sent the message in `json`, in reply to it
function replyto(sock, json, clazz, data)
  req = json["message"]["data"]
  data = merge(Dict{String,Any}("msgID" => "reply-" * req["msgID"], "perf" => "INFORM", "sender" => req["recipient"],
    "recipient" => req["sender"], "inReplyTo" => req["msgID"]), data)
  println(sock, JSON.json(Dict("action" => "send", "relay" => false, "message" => Dict("clazz" => clazz, "data" => data))))
end

unusedport() = (s = Sockets.listen(Sockets.IPv4(127, 0, 0, 1), 0); p = Int(Sockets.getsockname(s)[2]); close(s); p)

outcome(f) = try f() catch ex; ex end

# say hello once on each connection, as a master container does, so that a slave
# container starts its agents
function greet(greeted, sock, json)
  (haskey(json, "alive") && sock ∉ greeted) || return
  push!(greeted, sock)
  println(sock, "{\"alive\": true}")
end

@testset "error types" begin
  for T ∈ (FjageTimeoutError, ParameterUnavailableError, GatewayClosedError, ConnectionFailedError,
      ConnectionLostError, ProtocolError, AuthFailureError)
    @test T <: FjageError
    @test sprint(showerror, T("oops")) == "$(nameof(T)): oops"
  end
  @test FjageError <: Exception
end

@testset "Gateway first connection" begin
  @test_throws ConnectionFailedError Gateway("127.0.0.1", unusedport())
end

@testset "Gateway directory queries" begin
  server, port = fakemaster() do sock, json, n
    isquery(json, "services") && answer(sock, json, Dict("services" => ["a", "b"]))
    isquery(json, "agentForService") && answer(sock, json, Dict())
  end
  gw = Gateway("127.0.0.1", port; directory_timeout=300)
  @test services(gw, 10000) == ["a", "b"]
  @test agentforservice(gw, "nobody", 10000) === nothing
  @test_throws FjageTimeoutError agents(gw, 200)
  @test_throws FjageTimeoutError agents(gw, 0)
  @test_throws FjageTimeoutError canlocateagent(gw, "x", 200)
  @test_throws FjageTimeoutError agentsforservice(gw, "x", 200)
  t = @elapsed @test_throws FjageTimeoutError agents(gw)
  @test 0.25 < t < 2.0
  Fjage.default_directory_timeout(gw, 100)
  t = @elapsed @test_throws FjageTimeoutError agents(gw)
  @test t < 0.25
  close(gw)
  close(server)
end

@testset "Gateway closed state" begin
  server, port = fakemaster((sock, json, n) -> nothing)
  gw = Gateway("127.0.0.1", port)
  ntf = topic(gw, "news")
  @test subscribe(gw, ntf) == true
  waiting_receive = @async outcome(() -> receive(gw, -1))
  waiting_query = @async outcome(() -> agents(gw, -1))
  sleep(0.2)
  close(gw)
  @test fetch(waiting_receive) isa GatewayClosedError
  @test fetch(waiting_query) isa GatewayClosedError
  @test close(gw) === nothing
  @test flush(gw) === nothing
  @test send(gw, ShellExecReq(recipient=AgentID("shell"), command="1+2")) == false
  @test send(agent(gw, "shell"), ShellExecReq(command="1+2")) == false
  @test subscribe(gw, ntf) == false
  @test unsubscribe(gw, ntf) == false
  @test_throws GatewayClosedError receive(gw)
  @test_throws GatewayClosedError receive(gw, 100)
  @test_throws GatewayClosedError request(gw, ShellExecReq(recipient=AgentID("shell"), command="1+2"))
  @test_throws GatewayClosedError agent(gw, "shell") << ShellExecReq(command="1+2")
  @test_throws GatewayClosedError agents(gw)
  @test_throws GatewayClosedError services(gw)
  @test_throws GatewayClosedError canlocateagent(gw, "shell")
  @test_throws GatewayClosedError agentforservice(gw, "svc")
  @test_throws GatewayClosedError agentsforservice(gw, "svc")
  @test_throws GatewayClosedError get(agent(gw, "shell"), "language")
  @test agent(gw, "shell").language === nothing
  close(server)
end

@testset "Gateway connection lost without reconnect" begin
  server, port = fakemaster() do sock, json, n
    isquery(json, "agents") && close(sock)
  end
  gw = Gateway("127.0.0.1", port; reconnect=false)
  waiting_receive = @async outcome(() -> receive(gw, -1))
  sleep(0.2)
  @test outcome(() -> agents(gw, -1)) isa ConnectionLostError
  @test fetch(waiting_receive) isa ConnectionLostError
  @test send(gw, ShellExecReq(recipient=AgentID("shell"), command="1+2")) == false
  @test_throws GatewayClosedError receive(gw)
  close(server)
end

@testset "Gateway reconnection" begin
  received = Channel{String}(100)
  server, port = fakemaster() do sock, json, n
    if n == 1
      isquery(json, "agents") && close(sock)
    else
      isquery(json, "agents") && answer(sock, json, Dict("agentIDs" => ["a"]))
      issend(json) && put!(received, json["message"]["data"]["command"])
      issend(json) && json["message"]["data"]["command"] == "ask" && replyto(sock, json, "org.arl.fjage.Message", Dict())
    end
  end
  gw = Gateway("127.0.0.1", port)
  t = @elapsed alist = agents(gw, 10000)
  @test [a.name for a ∈ alist] == ["a"]
  @test t < 9.0
  close(gw.link.sock)
  @test send(gw, ShellExecReq(recipient=AgentID("shell"), command="one")) == true
  @test send(gw, ShellExecReq(recipient=AgentID("shell"), command="two")) == true
  @test drain(gw, 10000) == true
  @test drain(gw, 0) == true
  rsp = request(gw, ShellExecReq(recipient=AgentID("shell"), command="ask"), 10000)
  @test rsp isa Message
  @test canlocateagent(gw, "a") == true
  @test canlocateagent(gw, AgentID("a")) == true
  @test canlocateagent(gw, "b") == false
  @test (@test_deprecated containsagent(gw, "a")) == true
  @test (@test_deprecated containsagent(gw, AgentID("b"))) == false
  @test [take!(received) for _ ∈ 1:3] == ["one", "two", "ask"]
  # a full queue refuses new messages, and keeps the ones it has
  lock(gw.link.lock) do
    gw.link.state = :reconnecting
    queued = [send(gw, ShellExecReq(recipient=AgentID("shell"), command=string(i))) for i ∈ 1:Fjage.MAX_QUEUE_LEN]
    @test all(queued)
    extra = ShellExecReq(recipient=AgentID("shell"), command="extra")
    @test send(gw, extra) == false
    @test request(gw, extra, -1) === nothing
    @test_throws FjageTimeoutError get(agent(gw, "shell"), "x"; timeout=-1)
    @test_throws FjageTimeoutError set!(agent(gw, "shell"), "x", 1; timeout=-1)
    @test fetch(request(rsp -> rsp, gw, extra, -1; ontimeout=() -> :timedout)) === :timedout
    @test length(gw.link.outbox) == Fjage.MAX_QUEUE_LEN
    @test occursin("\"1\"", first(gw.link.outbox))
    @test drain(gw, 0) == false
    @test drain(gw, 100) == false
    @test length(gw.link.outbox) == Fjage.MAX_QUEUE_LEN
    empty!(gw.link.outbox)
    @test subscribe(gw, topic(gw, "queued")) == true
    @test isempty(gw.link.outbox)
  end
  waiting = @async drain(gw, -1)
  sleep(0.1)
  @test !istaskdone(waiting)
  close(gw)
  @test fetch(waiting) == false
  @test drain(gw) == false
  @test isempty(gw.link.outbox)
  close(server)
end

@testset "Gateway drain while the master container reads slowly" begin
  server = Sockets.listen(Sockets.IPv4(127, 0, 0, 1), 0)
  port = Int(Sockets.getsockname(server)[2])
  socks = Sockets.TCPSocket[]
  @async while isopen(server)
    push!(socks, try Sockets.accept(server) catch; break end)
  end
  gw = Gateway("127.0.0.1", port)
  @test drain(gw, 10000) == true
  close(gw.link.sock)
  big = repeat("x", 2^20)
  @test all(send(gw, ShellExecReq(recipient=AgentID("shell"), command=big)) for _ ∈ 1:50)
  t = @elapsed @test drain(gw, 500) == false
  @test t < 3.0
  foreach(close, socks)
  close(gw)
  close(server)
end

@testset "Gateway denied requests" begin
  server, port = fakemaster((sock, json, n) -> deny(sock, json))
  gw = Gateway("127.0.0.1", port)
  shell = agent(gw, "shell")
  @test_throws AuthFailureError agents(gw)
  @test_throws AuthFailureError services(gw)
  @test_throws AuthFailureError agentforservice(gw, "svc")
  @test_throws AuthFailureError agentsforservice(gw, "svc")
  @test_throws AuthFailureError canlocateagent(gw, "shell")
  @test send(gw, ShellExecReq(recipient=shell)) == true
  @test_throws AuthFailureError request(gw, ShellExecReq(recipient=shell), 10000)
  @test_throws AuthFailureError request(shell, ShellExecReq(), -1)
  @test_throws AuthFailureError get(shell, "x"; timeout=10000)
  @test_throws AuthFailureError set!(shell, "x", 1; timeout=10000)
  @test shell.x === nothing
  task = request(rsp -> rsp, shell, ShellExecReq(), 10000)
  @test_throws TaskFailedException fetch(task)
  @test first(current_exceptions(task)).exception isa AuthFailureError
  task = send(shell, ShellExecReq()) do c
    outcome(() -> receive(c, 10000)), outcome(() -> receive(c, 10000))
  end
  @test all(ex -> ex isa AuthFailureError, fetch(task))
  close(gw)
  close(server)
end

@testset "Gateway invalid arguments" begin
  commands = Channel{Any}(10)
  server, port = fakemaster() do sock, json, n
    issend(json) && put!(commands, get(json["message"]["data"], "command", nothing))
  end
  gw = Gateway("127.0.0.1", port)
  shell = agent(gw, "shell")
  loose = AgentID("shell")
  @test send(gw, ShellExecReq()) == false
  @test_throws ArgumentError request(gw, ShellExecReq(), 100)
  @test_throws ArgumentError request(rsp -> rsp, gw, ShellExecReq(), 100)
  @test_throws ArgumentError send(c -> nothing, gw, ShellExecReq())
  @test send(loose, ShellExecReq()) == false
  @test_throws ArgumentError request(loose, ShellExecReq())
  @test_throws ArgumentError loose << ShellExecReq()
  @test_throws ArgumentError get(loose, "x")
  @test_throws ArgumentError set!(loose, "x", 1)
  @test loose.x === nothing
  @test_throws ArgumentError set!(shell, "x", nothing)
  @test_throws ArgumentError setproperty!(shell, :x, nothing)
  @test isempty(gw.listeners)
  @test send(shell, ShellExecReq(command="valid")) == true
  @test take!(commands) == "valid"
  close(gw)
  close(server)
end

@testset "Gateway messages" begin
  sent = Channel{Any}(10)
  server, port = fakemaster() do sock, json, n
    issend(json) || return
    put!(sent, json["message"])
    replyto(sock, json, "org.arl.fjage.Message", Dict())
  end
  gw = Gateway("127.0.0.1", port; timeout=300)
  # sentAt is left for the container to fill in
  req = ShellExecReq(recipient=AgentID("shell"), command="1+2")
  @test send(gw, req) == true
  @test !haskey(take!(sent)["data"], "sentAt")
  @test req.sentAt == 0
  @test receive(gw, "no-such-id", 200) === nothing
  rsp = receive(gw, req.messageID, 2000)
  @test rsp isa Message
  @test rsp.inReplyTo == req.messageID
  # a filter that throws fails its own receive, and the gateway keeps receiving
  faulty = @async outcome(() -> receive(gw, msg -> error("bad filter"), 5000))
  @test timedwait(() -> !isempty(gw.listeners), 5.0) === :ok
  req = ShellExecReq(recipient=AgentID("shell"), command="1+2")
  @test send(gw, req) == true
  @test timedwait(() -> istaskdone(faulty), 5.0) === :ok
  @test istaskdone(faulty) && fetch(faulty) isa ErrorException
  @test receive(gw, req.messageID, 2000) isa Message
  @test isempty(gw.listeners)
  req = ShellExecReq(recipient=AgentID("shell"), command="1+2")
  @test send(gw, req) == true
  @test receive(gw, req.messageID, 2000) isa Message
  close(gw)
  close(server)
end

@testset "Gateway typed messages" begin
  replies = Dict("org.arl.fjage.shell.GetFileReq" => "org.arl.fjage.shell.GetFileRsp",
    "org.arl.fjage.shell.DeleteFileReq" => "org.arl.fjage.test.LTUnknown")
  server, port = fakemaster() do sock, json, n
    issend(json) || return
    clazz = get(replies, json["message"]["clazz"], "org.arl.fjage.Message")
    replyto(sock, json, clazz, Dict("filename" => "f"))
  end
  gw = Gateway("127.0.0.1", port; timeout=2000)
  shell = AgentID("shell")
  rsp = @inferred Union{GetFileRsp,Nothing} request(gw, GetFileReq(recipient=shell), GetFileRsp)
  @test rsp isa GetFileRsp
  @test rsp.filename == "f"
  @test request(gw, GetFileReq(recipient=shell), GetFileRsp, 2000) isa GetFileRsp
  @test request(agent(gw, "shell"), GetFileReq(), GetFileRsp) isa GetFileRsp
  @test request(agent(gw, "shell"), GetFileReq(), GetFileRsp, 2000) isa GetFileRsp
  # a reply of another type is not taken by a typed request, and stays in the queue
  @test request(gw, ShellExecReq(recipient=shell), GetFileRsp, 300) === nothing
  @test receive(gw) isa BareMessage
  @test receive(gw) === nothing
  rsp = @inferred Union{GetFileRsp,BareMessage,Nothing} request(gw, ShellExecReq(recipient=shell), Union{GetFileRsp,BareMessage})
  @test rsp isa BareMessage
  @test (@inferred Union{GetFileRsp,Nothing} receive(gw, GetFileRsp)) === nothing
  send(gw, ShellExecReq(recipient=shell))
  send(gw, GetFileReq(recipient=shell))
  @test receive(gw, GetFileRsp, 2000) isa GetFileRsp
  @test receive(gw, GetFileRsp, 200) === nothing
  @test receive(gw, Union{GetFileRsp,BareMessage}, 2000) isa BareMessage
  send(gw, GetFileReq(recipient=shell))
  @test receive(gw, Union{GetFileRsp,BareMessage}, 2000) isa GetFileRsp
  send(gw, ShellExecReq(recipient=shell))
  send(gw, DeleteFileReq(recipient=shell))
  msg = receive(gw, GenericMessage, 2000)
  @test msg isa GenericMessage
  @test classname(msg) == "org.arl.fjage.test.LTUnknown"
  close(gw)
  close(server)
end

@testset "message decoding by field type" begin
  @test ltdata("""{"floats": [1, 2.5]}""").floats == [1.0, 2.5]
  @test ltdata("""{"floats": [1, 2]}""").floats isa Vector{Float64}
  @test ltdata("""{"floats": []}""").floats isa Vector{Float64}
  @test ltdata("""{"kind": "data"}""").kind === :data
  @test ltdata("""{"kind": null}""").kind === nothing
  @test ltdata("""{"kinds": ["a", "b"]}""").kinds == [:a, :b]
  @test isnan(ltdata("""{"gain": null}""").gain)
  @test ltdata("""{"gain": 3}""").gain === 3.0
  @test ltdata("""{"count": 3.0}""").count === 3
  @test ltdata("""{"peer": "#news"}""").peer == AgentID("news", true)
  msg = ltdata("""{"msgID": "m1", "perf": "REQUEST", "sender": "a", "recipient": "b", "inReplyTo": "m0"}""")
  @test msg.messageID == "m1"
  @test msg.performative === Performative.REQUEST
  @test msg.sender == AgentID("a")
  @test msg.recipient == AgentID("b")
  @test msg.inReplyTo == "m0"
  msg = @test_logs (:warn, r"Error setting field count") ltdata("""{"count": 3.5, "gain": 2.0}""")
  @test msg.count == 0
  @test msg.gain == 2.0
  @test ltdata("""{"unknown": 1, "gain": 2.0}""").gain == 2.0
  @test ltdata("""{"bytes": [1, -56, 2, 200, -128]}""").bytes == UInt8[1, 200, 2, 200, 128]
  @test ltdata("""{"words": [1, -1, 65535]}""").words == UInt16[1, 65535, 65535]
  @test ltdata("""{"sbytes": [1, -56]}""").sbytes == Int8[1, -56]
  msg = @test_logs (:warn, r"Error setting field bytes") ltdata("""{"bytes": [1, -129]}""")
  @test msg.bytes === nothing
  msg = @test_logs (:warn, r"Error setting field bytes") ltdata("""{"bytes": [1, 256]}""")
  @test msg.bytes === nothing
  msg = roundtrip(LTDataNtf(floats=[1.0, NaN, Inf], bytes=UInt8[1, 200], words=UInt16[1, 65535],
    signal=[1.0 + 2.0im, 3.0 + 4.0im], kinds=[:p], peer=AgentID("x")))
  @test isequal(msg.floats, [1.0, NaN, Inf])
  @test msg.bytes == UInt8[1, 200]
  @test msg.words == UInt16[1, 65535]
  @test roundtrip(LTDataNtf(sbytes=Int8[1, -56])).sbytes == Int8[1, -56]
  @test msg.signal == [1.0 + 2.0im, 3.0 + 4.0im]
  @test msg.kinds == [:p]
  @test msg.peer == AgentID("x")
end

@testset "list fields" begin
  encoded(msg) = JSON.parse(JSON.json(Fjage._prepare(msg)[2]))
  data = encoded(LTDataNtf(ints=[1, 2, 3], hops=[1, 2, 3]))
  @test data["ints"]["clazz"] == "[I"
  @test data["hops"] == [1, 2, 3]
  @test encoded(LTDataNtf(hops=[1, nothing, 3]))["hops"] == [1, nothing, 3]
  @test encoded(LTDataNtf())["hops"] == []
  msg = ltdata("""{"hops": [4, null, 6]}""")
  @test msg.hops isa Vector{Union{Int32,Nothing}}
  @test isequal(msg.hops, [4, nothing, 6])
  msg = roundtrip(LTDataNtf(hops=[1, nothing, 3]))
  @test msg.hops isa Vector{Union{Int32,Nothing}}
  @test isequal(msg.hops, [1, nothing, 3])
  msg = GenericMessage("org.arl.fjage.test.LTUnknown")
  msg.ints = Int32[1, 2, 3]
  msg.hops = Union{Int32,Nothing}[1, 2, 3]
  data = encoded(msg)
  @test data["ints"]["clazz"] == "[I"
  @test data["hops"] == [1, 2, 3]
end

@testset "decoding of values with no declared type" begin
  decoded(json) = ltdata("""{"extra": $json}""").extra
  @test decoded("[1, 2, 3]") isa Vector{Int64}
  @test decoded("[1, 2.5]") == [1.0, 2.5]
  @test decoded("[1, 2.5]") isa Vector{Float64}
  @test decoded("[1, 2.0]") isa Vector{Float64}
  @test decoded("""["a", "b"]""") isa Vector{String}
  @test decoded("[true, false]") isa Vector{Bool}
  @test decoded("""[1, "a"]""") isa Vector{Any}
  @test decoded("[1, null]") isa Vector{Any}
  @test decoded("[1, true]") isa Vector{Any}
  @test decoded("[]") isa Vector{Any}
  @test decoded("[[1, 2], [3, 4]]") isa Vector{Vector{Int64}}
  @test decoded("[[1, 2], [3.5]]") == [[1, 2], [3.5]]
  msg = inflate("org.arl.fjage.test.LTUnknown", """{"a": [1, 2.5], "b": [1, "x"], "c": [[1, 2], [3, 4]],
    "perf": "AGREE", "sender": "s", "msgID": "m1"}""")
  @test msg isa GenericMessage
  @test msg.a isa Vector{Float64}
  @test msg.b == Any[1, "x"]
  @test msg.c isa Vector{Vector{Int64}}
  @test msg.performative === Performative.AGREE
  @test msg.sender == AgentID("s")
  @test msg.messageID == "m1"
  data = Base64.base64encode(reinterpret(UInt8, [1.0, 2.0, 3.0, 4.0]))
  msg = inflate("org.arl.fjage.test.LTUnknown", """{"z": {"clazz": "[D", "data": "$data"}, "z__isComplex": true}""")
  @test msg.z == [1.0 + 2.0im, 3.0 + 4.0im]
  @test !haskey(msg, :z__isComplex)
  bytes = """{"clazz": "[B", "data": "$(Base64.base64encode(UInt8[1, 200, 2]))"}"""
  @test decoded(bytes) == UInt8[1, 200, 2]
  @test decoded(bytes) isa Vector{UInt8}
  @test decoded("""{"k": $bytes}""")["k"] isa Vector{UInt8}
  @test inflate("org.arl.fjage.test.LTUnknown", """{"b": $bytes}""").b isa Vector{UInt8}
  @test ltdata("""{"sbytes": $bytes}""").sbytes == Int8[1, -56, 2]
  @test ltdata("""{"bytes": $bytes}""").bytes == UInt8[1, 200, 2]
end

@testset "Gateway default timeouts" begin
  server, port = fakemaster((sock, json, n) -> nothing)
  gw = Gateway("127.0.0.1", port; timeout=300)
  shell = agent(gw, "shell")
  t = @elapsed @test request(gw, ShellExecReq(recipient=shell, command="1+2")) === nothing
  @test 0.25 < t < 0.9
  t = @elapsed @test (shell << ShellExecReq(command="1+2")) === nothing
  @test 0.25 < t < 0.9
  t = @elapsed @test_throws FjageTimeoutError get(shell, "language")
  @test 0.25 < t < 0.9
  Fjage.default_timeout(gw, 100)
  t = @elapsed @test request(shell, ShellExecReq(command="1+2")) === nothing
  @test t < 0.25
  @test request(gw, ShellExecReq(recipient=shell, command="1+2"), 0) === nothing
  close(gw)
  close(server)
end

@testset "AgentID parameters" begin
  requests = Channel{Any}(10)
  server, port = fakemaster() do sock, json, n
    issend(json) || return
    req = json["message"]["data"]
    put!(requests, req)
    rcpt = req["recipient"]
    param = get(req, "param", nothing)
    if rcpt == "odd"
      replyto(sock, json, "org.arl.fjage.Message", Dict("perf" => "NOT_UNDERSTOOD"))
    elseif rcpt == "silent"
      nothing
    elseif param === nothing
      replyto(sock, json, "org.arl.fjage.param.ParameterRsp", Dict("param" => "my.Params.x", "value" => 1,
        "values" => Dict("my.Params.y" => 2)))
    elseif param == "x"
      replyto(sock, json, "org.arl.fjage.param.ParameterRsp", Dict("param" => "my.Params.x",
        "value" => get(req, "value", 1), "index" => get(req, "index", -1)))
    elseif param == "my.Params.y"
      replyto(sock, json, "org.arl.fjage.param.ParameterRsp", Dict("param" => "z", "values" => Dict("y" => 2)))
    elseif param == "empty"
      replyto(sock, json, "org.arl.fjage.param.ParameterRsp", Dict("param" => "my.Params.empty"))
    elseif param == "clamped"
      replyto(sock, json, "org.arl.fjage.param.ParameterRsp", Dict("param" => "clamped", "value" => 10))
    else
      replyto(sock, json, "org.arl.fjage.param.ParameterRsp", Dict())
    end
  end
  gw = Gateway("127.0.0.1", port)
  a = agent(gw, "a")
  @test get(a, "x") == 1
  @test get(a, :x) == 1
  @test get(a, "my.Params.y") == 2
  @test get(a, "empty") === nothing
  @test get(a) == Dict("my.Params.x" => 1, "my.Params.y" => 2)
  @test get(a, nothing) == get(a)
  @test_throws ParameterUnavailableError get(a, "missing")
  @test_throws ProtocolError get(agent(gw, "odd"), "x")
  @test_throws FjageTimeoutError get(agent(gw, "silent"), "x"; timeout=200)
  @test_throws ArgumentError get(AgentID("a"), "x")
  while isready(requests) take!(requests) end
  @test get(a, "x"; index=3) == 1
  @test take!(requests)["index"] == 3
  @test set!(a, "x", 7) == 7
  @test set!(a, "clamped", 27) == 10
  @test_throws ParameterUnavailableError set!(a, "missing", 1)
  @test_throws ProtocolError set!(agent(gw, "odd"), "x", 1)
  @test_throws FjageTimeoutError set!(agent(gw, "silent"), "x", 1; timeout=200)
  while isready(requests) take!(requests) end
  @test_throws ArgumentError set!(a, nothing, 1)
  @test !isready(requests)
  @test set!(a, "x", 5; index=2) == 5
  req = take!(requests)
  @test req["index"] == 2
  @test req["value"] == 5
  @test a.x == 1
  @test a[3].x == 1
  @test a.missing === nothing
  @test agent(gw, "odd").x === nothing
  @test_logs setproperty!(a, :x, 7)
  @test_logs (:warn, r"a.clamped set to 10") setproperty!(a, :clamped, 27)
  @test_logs (:warn, r"Unable to set a.missing") setproperty!(a, :missing, 1)
  @test_logs (:warn, r"Unable to set odd.x") setproperty!(agent(gw, "odd"), :x, 1)
  @test_throws ErrorException setproperty!(a, :name, "b")
  @test sprint(show, MIME"text/plain"(), agent(gw, "odd")) isa String
  close(gw)
  @test sprint(show, MIME"text/plain"(), a) == "a"
  @test sprint(show, a[1]) == "a[1]"
  close(server)
end

@testset "AgentID typed parameters" begin
  values = Dict("x" => 1, "adjusted" => 11999.5, "mode" => "fast", "taps" => [1, 2.5], "raw" => [1, -56])
  server, port = fakemaster() do sock, json, n
    issend(json) || return
    req = json["message"]["data"]
    param = req["param"]
    rsp = Dict{String,Any}("param" => param)
    haskey(values, param) && (rsp["value"] = param == "x" ? get(req, "value", 1) : values[param])
    replyto(sock, json, "org.arl.fjage.param.ParameterRsp", param == "missing" ? Dict() : rsp)
  end
  gw = Gateway("127.0.0.1", port)
  a = agent(gw, "a")
  @test (@inferred get(a, "x", Int)) === 1
  @test (@inferred get(a, :x, Float64)) === 1.0
  @test get(a, "x", Int; index=3) === 1
  @test get(a, "mode", Symbol) === :fast
  @test get(a, "mode", String) == "fast"
  @test get(a, "taps", Vector{Float64}) == [1.0, 2.5]
  @test get(a, "raw", Vector{UInt8}) == UInt8[1, 200]
  @test get(a, "adjusted", Float64) === 11999.5
  @test (@inferred Union{Int,Nothing} get(a, "empty", Union{Int,Nothing})) === nothing
  @test get(a, "x", Union{Int,Nothing}) === 1
  @test_throws ProtocolError get(a, "empty", Int)
  @test_throws ProtocolError get(a, "empty", Float64)
  @test_throws ProtocolError get(a, "adjusted", Int)
  @test_throws ProtocolError get(a, "mode", Int)
  @test_throws ParameterUnavailableError get(a, "missing", Int)
  @test (@inferred set!(a, "x", 7, Int)) === 7
  @test set!(a, "x", 7, Float64) === 7.0
  @test set!(a, "adjusted", 12000, Float64) === 11999.5
  @test set!(a, "adjusted", 12000) === 11999.5
  @test_throws ProtocolError set!(a, "adjusted", 12000, Int)
  err = outcome(() -> set!(a, "adjusted", 12000, Int))
  @test occursin("was set to 11999.5", err.msg)
  @test occursin("InexactError", err.msg)
  @test !occursin('\n', outcome(() -> get(a, "mode", Int)).msg)
  close(gw)
  close(server)
end

@testset "SlaveContainer first connection" begin
  c = SlaveContainer("127.0.0.1", unusedport())
  @test_throws ConnectionFailedError start(c)
  @test !isrunning(c)
end

@testset "SlaveContainer queries" begin
  greeted = Set{Sockets.TCPSocket}()
  silent = Ref(false)
  server, port = fakemaster() do sock, json, n
    greet(greeted, sock, json)
    isquery(json, "agentForService") && json["service"] == "svc" && answer(sock, json, Dict("agentID" => "remote"))
    isquery(json, "agentForService") && json["service"] == "none" && answer(sock, json, Dict())
    isquery(json, "agentsForService") && json["service"] == "svc" && answer(sock, json, Dict("agentIDs" => ["remote"]))
    isquery(json, "agentsForService") && json["service"] == "none" && answer(sock, json, Dict())
    isquery(json, "agents") && !silent[] && answer(sock, json, Dict("agentIDs" => ["remote", "local"]))
  end
  c = SlaveContainer("127.0.0.1", port)
  a = LTAgent()
  # before start, queries are answered locally
  add(c, "local", a)
  @test agentforservice(a, "svc") === nothing
  @test agentsforservice(a, "svc") == AgentID[]
  @test ps(c) == [("local", string(LTAgent))]
  @test canlocateagent(c, "remote") == false
  start(c)
  @test agentforservice(a, "svc") == AgentID("remote")
  @test agentforservice(a, "none") === nothing
  @test agentsforservice(a, "svc") == [AgentID("remote")]
  @test agentsforservice(a, "none") == AgentID[]
  @test canlocateagent(c, "remote") == true
  @test canlocateagent(c, AgentID("remote")) == true
  @test canlocateagent(c, "local") == true
  @test canlocateagent(c, "nobody") == false
  @test ps(c) == [("remote", ""), ("local", "")]
  @test_throws ArgumentError add(c, "remote", LTAgent())
  Fjage.default_directory_timeout(c, 300)
  silent[] = true
  @test_throws FjageTimeoutError agentforservice(a, "silent", 200)
  @test_throws FjageTimeoutError agentsforservice(a, "silent", 200)
  @test_throws FjageTimeoutError canlocateagent(c, "silent", 200)
  t = @elapsed @test_throws FjageTimeoutError agentforservice(a, "silent")
  @test 0.25 < t < 2.0
  @test_throws FjageTimeoutError add(c, "silent", LTAgent())
  @test !containsagent(c, "silent")
  Fjage.default_directory_timeout(c, 100)
  t = @elapsed @test_throws FjageTimeoutError agentsforservice(a, "silent")
  @test t < 0.25
  # queries waiting at shutdown end quietly
  waiting = [
    Threads.@spawn(outcome(() -> agentforservice(a, "silent", -1))),
    Threads.@spawn(outcome(() -> agentsforservice(a, "silent", -1))),
    Threads.@spawn(outcome(() -> canlocateagent(c, "silent", -1)))
  ]
  sleep(0.2)
  shutdown(c)
  @test fetch(waiting[1]) === nothing
  @test fetch(waiting[2]) == AgentID[]
  @test fetch(waiting[3]) == false
  @test ps(c) == []
  close(server)
end

@testset "SlaveContainer reconnection" begin
  received = Channel{String}(100)
  greeted = Set{Sockets.TCPSocket}()
  server, port = fakemaster() do sock, json, n
    greet(greeted, sock, json)
    if n == 1
      isquery(json, "agentForService") && close(sock)
    else
      isquery(json, "agentForService") && answer(sock, json, Dict("agentID" => "remote"))
      issend(json) && put!(received, json["message"]["data"]["command"])
    end
  end
  c = SlaveContainer("127.0.0.1", port)
  a = LTAgent()
  add(c, "local", a)
  start(c)
  @test agentforservice(a, "svc", 10000) == AgentID("remote")
  close(c.link.sock)
  @test send(a, ShellExecReq(recipient=AgentID("remote"), command="one")) == true
  @test send(a, ShellExecReq(recipient=AgentID("remote"), command="two")) == true
  @test timedwait(() -> isready(received), 10.0) === :ok
  @test [take!(received) for _ ∈ 1:2] == ["one", "two"]
  # a request that cannot be queued ends at once
  lock(c.link.lock) do
    c.link.state = :reconnecting
    append!(c.link.outbox, fill("{}", Fjage.MAX_QUEUE_LEN))
    extra = ShellExecReq(recipient=AgentID("remote"), command="extra")
    @test send(a, extra) == false
    @test request(a, extra, -1) === nothing
    b = request(rsp -> rsp, a, extra, -1; ontimeout=() -> :timedout)
    @test timedwait(() -> isready(b), 10.0) === :ok
    @test fetch(b) === :timedout
    b = send(b -> receive(b, 100), a, extra)
    @test timedwait(() -> isready(b), 10.0) === :ok
    @test fetch(b) === nothing
    # a message that reaches a local subscriber is sent, even if the master cannot get it
    news = topic("news")
    subscribe(a, news)
    @test send(a, ShellExecReq(recipient=news)) == true
    @test send(a, ShellExecReq(recipient=topic("unheard"))) == false
    unsubscribe(a, news)
    empty!(c.link.outbox)
    c.link.state = :connected
  end
  shutdown(c)
  @test send(a, ShellExecReq(recipient=AgentID("remote"), command="three")) == false
  close(server)
end

@testset "SlaveContainer denied requests" begin
  greeted = Set{Sockets.TCPSocket}()
  server, port = fakemaster() do sock, json, n
    greet(greeted, sock, json)
    deny(sock, json)
  end
  c = SlaveContainer("127.0.0.1", port)
  a = LTAgent()
  add(c, "local", a)
  start(c)
  remote = AgentID("remote")
  @test_throws AuthFailureError agentforservice(a, "svc")
  @test_throws AuthFailureError agentsforservice(a, "svc")
  @test_throws AuthFailureError canlocateagent(c, "remote")
  @test_throws AuthFailureError ps(c)
  @test_throws AuthFailureError add(c, "late", LTAgent())
  @test !containsagent(c, "late")
  @test send(a, ShellExecReq(recipient=remote)) == true
  @test send(a, ShellExecReq()) == false
  @test send(c, ShellExecReq()) == false
  @test request(a, ShellExecReq(), -1) === nothing
  @test_throws AuthFailureError request(a, ShellExecReq(recipient=remote), 10000)
  @test_logs (:error, r"AuthFailureError") begin
    b = request(rsp -> rsp, a, ShellExecReq(recipient=remote), 10000)
    @test timedwait(() -> isready(b), 10.0) === :ok
    @test_throws AuthFailureError fetch(b)
  end
  errors = Channel{Any}(10)
  @test_logs begin
    b = request(rsp -> rsp, a, ShellExecReq(recipient=remote), 10000; onerror=:ignore)
    @test timedwait(() -> isready(b), 10.0) === :ok
    @test_throws AuthFailureError fetch(b)
    b = request(rsp -> rsp, a, ShellExecReq(recipient=remote), 10000; onerror=err -> put!(errors, err))
    @test timedwait(() -> isready(b), 10.0) === :ok
    @test_throws AuthFailureError fetch(b)
    @test take!(errors) isa AuthFailureError
    b = send(a, ShellExecReq(recipient=remote)) do b
      outcome(() -> receive(b, 10000)), outcome(() -> receive(b, 10000))
    end
    @test timedwait(() -> isready(b), 10.0) === :ok
    @test all(ex -> ex isa AuthFailureError, fetch(b))
    b = send(b -> receive(b, 10000), AgentID("remote", a), ShellExecReq(); onerror=err -> put!(errors, err))
    @test timedwait(() -> isready(b), 10.0) === :ok
    @test take!(errors) isa AuthFailureError
  end
  shutdown(c)
  close(server)
end

@agent struct LTBusyAgent end

function Fjage.init(a::LTBusyAgent)
  send(a, ShellExecReq(recipient=AgentID("remote"), command="early"))
  foreach(i -> subscribe(a, topic(a, "busy$i")), 1:Fjage.MAX_QUEUE_LEN+44)
end

@testset "SlaveContainer subscriptions before the handshake" begin
  received = Channel{String}(10)
  watches = Channel{Vector{String}}(1000)
  greeted = Set{Sockets.TCPSocket}()
  server, port = fakemaster() do sock, json, n
    greet(greeted, sock, json)
    get(json, "action", nothing) == "wantsMessagesFor" && put!(watches, json["agentIDs"])
    issend(json) && put!(received, json["message"]["data"]["command"])
  end
  c = SlaveContainer("127.0.0.1", port)
  a = LTBusyAgent()
  add(c, "busy", a)
  @test_logs min_level=Base.CoreLogging.Warn start(c)
  @test timedwait(() -> isready(received), 10.0) === :ok
  @test isready(received) && take!(received) == "early"
  @test "#busy300" ∈ take!(watches)
  sleep(0.5)
  @test !isready(watches)
  shutdown(c)
  close(server)
end

@testset "SlaveContainer connection lost without reconnect" begin
  greeted = Set{Sockets.TCPSocket}()
  server, port = fakemaster() do sock, json, n
    greet(greeted, sock, json)
    isquery(json, "agentForService") && close(sock)
  end
  c = SlaveContainer("127.0.0.1", port; reconnect=false)
  a = LTAgent()
  add(c, "local", a)
  start(c)
  @test agentforservice(a, "svc", -1) === nothing
  @test timedwait(() -> !isrunning(c), 5.0) === :ok
  close(server)
end
