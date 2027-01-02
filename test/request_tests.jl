# tests for requests with a block, for agents (no master needed) and for gateways (run
# against the stand-in master container defined in link_tests.jl)

@message "org.arl.fjage.test.RTReq" Performative.REQUEST struct RTReq
  steps::Int = 0
end

@message "org.arl.fjage.test.RTNtf" struct RTNtf
  step::Int = 0
end

# agent that answers a RTReq with one RTNtf for each step, followed by an AGREE
@agent struct RTWorker end

function Fjage.processrequest(a::RTWorker, req::RTReq)
  for step ∈ 1:req.steps
    send(a, RTNtf(recipient=req.sender, inReplyTo=req.messageID, step=step))
  end
  Message(req, Performative.AGREE)
end

# agent that never replies
@agent struct RTQuiet end

Fjage.init(::RTQuiet) = nothing

# agent that records every message reaching its default message handler
@agent struct RTClient
  seen::Vector{Message} = Message[]
end

Fjage.processmessage(a::RTClient, msg) = (push!(a.seen, msg); nothing)

@states RT_IDLE

@fsm struct RTFSM
  initialstate = RT_IDLE
  outcome::Any = nothing
end

Fjage.onevent(a::Agent, b::RTFSM, state, event) = (b.outcome = rtoutcome(() -> receive(event, 100)))

rtoutcome(f) = try f() catch ex; ex end
rtwait(pred; timeout=10.0) = timedwait(() -> pred() === true, timeout; pollint=0.01) === :ok
rtreq(steps=0, to="worker") = RTReq(recipient=AgentID(to), steps=steps)
rtsteps(a) = sort!([msg.step for msg ∈ a.seen if msg isa RTNtf])

function rtcontainer()
  c = Container()
  start(c)
  a = RTClient()
  add(c, "client", a)
  add(c, "worker", RTWorker())
  add(c, "nobody", RTQuiet())
  c, a
end

@testset "request with a block (agent)" begin
  c, a = rtcontainer()
  got = Channel{Any}(10)
  b = request(rsp -> put!(got, rsp), a, rtreq(), 5000)
  @test b isa Behavior
  rsp = take!(got)
  @test rsp isa BareMessage
  @test rsp.performative == Performative.AGREE
  @test rtwait(() -> done(b))
  request(rsp -> put!(got, rsp), a, rtreq())
  @test take!(got) isa BareMessage
  request(rsp -> put!(got, rsp), agent(a, "worker"), RTReq())
  @test take!(got) isa BareMessage
  request(rsp -> put!(got, rsp), agent(a, "worker"), RTReq(), 5000)
  @test take!(got) isa BareMessage
  @test isempty(a.seen)
  locked = Ref(false)
  request(rsp -> (locked[] = islocked(a._lock); put!(got, rsp)), a, rtreq())
  take!(got)
  @test locked[]
  shutdown(c)
end

@testset "typed request (agent), reply of another type first" begin
  c, a = rtcontainer()
  @test request(a, rtreq(2), BareMessage, 5000) isa BareMessage
  @test rtwait(() -> rtsteps(a) == [1, 2])
  empty!(a.seen)
  got = Channel{Any}(10)
  request(rsp -> put!(got, rsp), a, rtreq(2), BareMessage, 5000)
  @test take!(got) isa BareMessage
  @test rtwait(() -> rtsteps(a) == [1, 2])
  empty!(a.seen)
  request(rsp -> put!(got, rsp), agent(a, "worker"), RTReq(steps=2), RTNtf)
  rsp = take!(got)
  @test rsp isa RTNtf
  @test rsp.step == 1
  @test rtwait(() -> length(a.seen) == 2)
  @test rtsteps(a) == [2]
  @test count(msg -> msg isa BareMessage, a.seen) == 1
  empty!(a.seen)
  @test request(a, rtreq(1), Union{RTNtf,BareMessage}, 5000) isa RTNtf
  @test rtwait(() -> length(a.seen) == 1)
  @test only(a.seen) isa BareMessage
  shutdown(c)
end

@testset "request timeout (agent)" begin
  c, a = rtcontainer()
  called = Channel{Any}(10)
  nobody() = rtreq(0, "nobody")
  @test_logs (:warn, r"No reply to RTReq") begin
    b = request(rsp -> put!(called, rsp), a, nobody(), 100)
    @test rtwait(() -> done(b))
  end
  @test_logs begin
    b = request(rsp -> put!(called, rsp), a, nobody(), 100; ontimeout=:ignore)
    @test rtwait(() -> done(b))
  end
  @test !isready(called)
  request(rsp -> put!(called, rsp), a, nobody(), 100; ontimeout=:call)
  @test take!(called) === nothing
  request(rsp -> put!(called, rsp), a, nobody(), RTNtf, 100; ontimeout=() -> put!(called, islocked(a._lock)))
  @test take!(called) === true
  request(rsp -> put!(called, rsp), a, rtreq(), RTNtf, 100; ontimeout=:call)
  @test take!(called) === nothing
  @test rtwait(() -> length(a.seen) == 1)
  for ontimeout ∈ (nothing, :bogus, "warn")
    @test_throws ArgumentError request(rsp -> put!(called, rsp), a, nobody(); ontimeout)
  end
  @test_logs (:error,) begin
    b = request(rsp -> error("bad block"), a, rtreq())
    @test rtwait(() -> done(b))
  end
  @test !isready(called)
  shutdown(c)
end

@testset "onerror (agent)" begin
  c, a = rtcontainer()
  errors = Channel{Any}(10)
  @test_logs (:error, r"oops") begin
    b = request(rsp -> error("oops"), a, rtreq())
    @test rtwait(() -> isready(b))
    @test_throws ErrorException fetch(b)
  end
  @test_logs begin
    b = request(rsp -> error("oops"), a, rtreq(); onerror=:ignore)
    @test rtwait(() -> isready(b))
    @test_throws ErrorException fetch(b)
    b = request(rsp -> error("oops"), a, rtreq(); onerror=err -> put!(errors, (err, islocked(a._lock))))
    @test rtwait(() -> isready(b))
    err, locked = take!(errors)
    @test err isa ErrorException
    @test locked
    b = request(rsp -> rsp, a, rtreq(0, "nobody"), 100; ontimeout=() -> error("late"), onerror=err -> put!(errors, err))
    @test rtwait(() -> isready(b))
    @test take!(errors) isa ErrorException
    b = send(b -> error("oops"), a, rtreq(); onerror=:ignore)
    @test rtwait(() -> isready(b))
    @test_throws ErrorException fetch(b)
    b = send(b -> error("oops"), a, rtreq(); onerror=err -> put!(errors, err))
    @test rtwait(() -> isready(b))
    @test take!(errors) isa ErrorException
  end
  @test_logs (:error, r"handler") begin
    b = request(rsp -> error("oops"), a, rtreq(); onerror=err -> error("handler"))
    @test rtwait(() -> isready(b))
    @test_throws ErrorException fetch(b)
  end
  for onerror ∈ (nothing, :bogus, "log")
    @test_throws ArgumentError request(rsp -> rsp, a, rtreq(); onerror)
    @test_throws ArgumentError send(b -> nothing, a, rtreq(); onerror)
  end
  shutdown(c)
end

@testset "request stopped (agent)" begin
  c, a = rtcontainer()
  called = Channel{Any}(10)
  @test_logs begin
    b = request(rsp -> put!(called, rsp), a, rtreq(0, "nobody"), 5000)
    sleep(0.1)
    stop(b)
    @test rtwait(() -> b.agent === nothing)
    b = request(rsp -> put!(called, rsp), a, rtreq(0, "nobody"), 5000; ontimeout=:call)
    stop(b)
    @test rtwait(() -> b.agent === nothing)
  end
  @test !isready(called)
  @test !any(l -> l[1] isa Fjage.Reply, a._listeners)
  shutdown(c)
end

@testset "MessageBehavior stopped while requests wait (agent)" begin
  c, a = rtcontainer()
  called = Channel{Any}(10)
  b = request(rsp -> put!(called, rsp), a, rtreq(0, "nobody"), 5000; ontimeout=:call)
  blocking = @async request(a, rtreq(0, "nobody"), 5000)
  receiving = @async receive(a, RTNtf, 5000)
  mb = MessageBehavior((a, b, msg) -> nothing, RTNtf)
  add(a, mb)
  sleep(0.1)
  stop(mb)
  @test rtwait(() -> mb.agent === nothing)
  sleep(0.1)
  @test !isready(called)
  @test !done(b)
  @test !istaskdone(blocking)
  @test !istaskdone(receiving)
  @test stop(mb) === nothing
  stop(b)
  shutdown(c)
end

@testset "conversation (agent)" begin
  c, a = rtcontainer()
  log = Channel{Any}(20)
  b = send(a, rtreq(3)) do b
    put!(log, receive(b, BareMessage, 5000))
    put!(log, receive(b, msg -> msg isa RTNtf && msg.step == 2, 5000))
    put!(log, receive(b, Union{RTNtf,BareMessage}))
    put!(log, receive(b, BareMessage, 100))
    put!(log, receive(b, msg -> false))
  end
  @test b isa ConversationBehavior
  rsp = take!(log)
  @test rsp isa BareMessage
  @test rsp.performative == Performative.AGREE
  @test take!(log).step == 2
  @test take!(log).step == 1
  @test take!(log) === nothing
  @test take!(log) === nothing
  @test rtwait(() -> done(b) && rtsteps(a) == [3])
  @test length(a.seen) == 1
  empty!(a.seen)
  send(agent(a, "worker"), RTReq(steps=2)) do b
    put!(log, receive(b, 5000))
    put!(log, receive(b, -1))
    put!(log, receive(b, 5000))
  end
  @test take!(log).step == 1
  @test take!(log).step == 2
  @test take!(log) isa BareMessage
  @test isempty(a.seen)
  ran = Ref(false)
  b = send(a, rtreq(0, "nobody")) do b
    put!(log, islocked(a._lock))
    put!(log, receive(b, 500))
    put!(log, ran[])
  end
  add(a, OneShotBehavior((a, b) -> ran[] = true))
  @test take!(log) === true
  @test take!(log) === nothing
  @test take!(log) === true
  @test_logs (:error,) begin
    b = send(b -> error("bad block"), a, rtreq())
    @test rtwait(() -> b.agent === nothing)
  end
  @test rtwait(() -> length(a.seen) == 1)
  shutdown(c)
end

@testset "conversation stopped (agent)" begin
  c, a = rtcontainer()
  log = Channel{Any}(20)
  b = send(a, rtreq(0, "nobody")) do b
    try
      receive(b, -1)
      put!(log, :returned)
    finally
      put!(log, :cleanup)
    end
  end
  sleep(0.1)
  @test !done(b)
  @test_throws ArgumentError receive(b, 100)
  stop(b)
  @test take!(log) === :cleanup
  @test rtwait(() -> b.agent === nothing)
  @test !isready(log)
  b = send(b -> put!(log, :called), a, rtreq(0, "nobody"))
  stop(b)
  @test rtwait(() -> b.agent === nothing)
  @test !isready(log)
  @test_logs (:error, r"receive\(\) called after stop\(\)") begin
    b = send(a, rtreq(0, "nobody")) do b
      try
        receive(b, -1)
      catch
      end
      rtoutcome(() -> receive(b, 100))
      put!(log, rtoutcome(() -> receive(b, 100)))
    end
    sleep(0.1)
    stop(b)
    @test take!(log) isa FjageInterruptException
    @test rtwait(() -> b.agent === nothing)
  end
  fsm = RTFSM()
  add(a, fsm)
  b = send(b -> trigger!(fsm, b), a, rtreq(0, "nobody"))
  @test rtwait(() -> fsm.outcome isa ArgumentError)
  b = send(b -> receive(b, -1), a, rtreq(0, "nobody"))
  sleep(0.1)
  kill(c, a)
  @test rtwait(() -> b.agent === nothing)
  shutdown(c)
end

# stand-in master whose shell agent answers a GetFileReq with a plain message followed by
# a GetFileRsp, does not answer a PutFileReq, and answers anything else with a plain message
function rtmaster()
  fakemaster() do sock, json, n
    issend(json) || return
    clazz = json["message"]["clazz"]
    clazz == "org.arl.fjage.shell.PutFileReq" && return
    replyto(sock, json, "org.arl.fjage.Message", Dict("perf" => "AGREE"))
    clazz == "org.arl.fjage.shell.GetFileReq" && replyto(sock, json, "org.arl.fjage.shell.GetFileRsp", Dict("filename" => "f"))
  end
end

@testset "request with a block (gateway)" begin
  server, port = rtmaster()
  gw = Gateway("127.0.0.1", port; timeout=5000)
  shell = AgentID("shell")
  t = request(rsp -> rsp.performative, gw, ShellExecReq(recipient=shell))
  @test t isa Task
  @test fetch(t) == Performative.AGREE
  @test fetch(request(rsp -> rsp, gw, ShellExecReq(recipient=shell), 5000)) isa BareMessage
  @test fetch(request(rsp -> rsp, agent(gw, "shell"), ShellExecReq())) isa BareMessage
  @test fetch(request(rsp -> rsp, agent(gw, "shell"), ShellExecReq(), 5000)) isa BareMessage
  tasks = [request(rsp -> rsp.inReplyTo, gw, req) for req ∈ [ShellExecReq(recipient=shell) for _ ∈ 1:20]]
  @test allunique(fetch.(tasks))
  @test receive(gw) === nothing
  t = request(rsp -> error("bad block"), gw, ShellExecReq(recipient=shell))
  @test rtoutcome(() -> fetch(t)) isa TaskFailedException
  close(gw)
  close(server)
end

@testset "typed request (gateway), reply of another type first" begin
  server, port = rtmaster()
  gw = Gateway("127.0.0.1", port; timeout=5000)
  shell = AgentID("shell")
  rsp = @inferred Union{GetFileRsp,Nothing} request(gw, GetFileReq(recipient=shell), GetFileRsp)
  @test rsp isa GetFileRsp
  @test receive(gw, 5000) isa BareMessage
  @test request(agent(gw, "shell"), GetFileReq(), GetFileRsp, 5000) isa GetFileRsp
  @test receive(gw, 5000) isa BareMessage
  @test fetch(request(rsp -> rsp, gw, GetFileReq(recipient=shell), GetFileRsp)) isa GetFileRsp
  @test receive(gw, 5000) isa BareMessage
  @test fetch(request(rsp -> rsp, agent(gw, "shell"), GetFileReq(), GetFileRsp, 5000)) isa GetFileRsp
  @test receive(gw, 5000) isa BareMessage
  @test fetch(request(rsp -> rsp, gw, ShellExecReq(recipient=shell), GetFileRsp, 300; ontimeout=:call)) === nothing
  @test receive(gw) isa BareMessage
  @test receive(gw) === nothing
  close(gw)
  close(server)
end

@testset "request timeout (gateway)" begin
  server, port = rtmaster()
  gw = Gateway("127.0.0.1", port; timeout=100)
  shell = agent(gw, "shell")
  @test_logs (:warn, r"No reply to PutFileReq") begin
    @test fetch(request(rsp -> :called, shell, PutFileReq())) === nothing
  end
  @test_logs begin
    @test fetch(request(rsp -> :called, shell, PutFileReq(), 100; ontimeout=:ignore)) === nothing
  end
  @test fetch(request(rsp -> (rsp, :called), shell, PutFileReq(); ontimeout=:call)) == (nothing, :called)
  @test fetch(request(rsp -> :called, shell, PutFileReq(), GetFileRsp; ontimeout=() -> :timedout)) === :timedout
  for ontimeout ∈ (nothing, :bogus, "warn")
    @test_throws ArgumentError request(rsp -> :called, shell, PutFileReq(); ontimeout)
  end
  @test isempty(gw.listeners)
  close(gw)
  close(server)
end

@testset "conversation (gateway)" begin
  server, port = rtmaster()
  gw = Gateway("127.0.0.1", port; timeout=5000)
  shell = AgentID("shell")
  t = send(gw, GetFileReq(recipient=shell)) do c
    c isa Conversation || error("not a conversation")
    rsp = @inferred Union{GetFileRsp,Nothing} receive(c, GetFileRsp, 5000)
    agree = receive(c, msg -> msg.performative == Performative.AGREE, 5000)
    rsp, agree, receive(c), receive(c, 100), receive(c, GetFileRsp, 100)
  end
  @test t isa Task
  rsp, agree, rest... = fetch(t)
  @test rsp isa GetFileRsp
  @test agree isa BareMessage
  @test all(isnothing, rest)
  @test receive(gw) === nothing
  t = send(c -> receive(c, 5000), agent(gw, "shell"), GetFileReq())
  @test fetch(t) isa BareMessage
  @test receive(gw, GetFileRsp, 5000) isa GetFileRsp
  @test isempty(gw.listeners)
  t = send(c -> error("bad block"), gw, ShellExecReq(recipient=shell))
  @test rtoutcome(() -> fetch(t)) isa TaskFailedException
  @test receive(gw, 5000) isa BareMessage
  t = send(gw, ShellExecReq(recipient=shell)) do c
    receive(c, -1)
    request(gw, ShellExecReq(recipient=shell))
  end
  @test fetch(t) isa BareMessage
  close(gw)
  close(server)
end

@testset "receive and request on the same gateway" begin
  server, port = rtmaster()
  gw = Gateway("127.0.0.1", port; timeout=5000)
  shell = AgentID("shell")
  waiting = @async receive(gw, 500)
  @test timedwait(() -> !isempty(gw.listeners), 5.0) === :ok
  req = ShellExecReq(recipient=shell)
  rsp = request(gw, req)
  @test rsp isa BareMessage
  @test rsp.inReplyTo == req.messageID
  @test fetch(waiting) === nothing
  waiting = @async receive(gw, 5000)
  @test timedwait(() -> !isempty(gw.listeners), 5.0) === :ok
  blocks = [request(rsp -> rsp, gw, GetFileReq(recipient=shell), GetFileRsp) for _ ∈ 1:5]
  @test all(t -> fetch(t) isa GetFileRsp, blocks)
  @test fetch(waiting) isa BareMessage
  close(gw)
  close(server)
end

@testset "gateway closed while a block waits" begin
  server, port = rtmaster()
  gw = Gateway("127.0.0.1", port; timeout=5000)
  shell = AgentID("shell")
  single = request(rsp -> :called, gw, PutFileReq(recipient=shell); ontimeout=:call)
  several = send(c -> receive(c, -1), gw, PutFileReq(recipient=shell))
  sleep(0.2)
  close(gw)
  for t ∈ (single, several)
    ex = rtoutcome(() -> fetch(t))
    @test ex isa TaskFailedException
    @test ex.task.exception isa GatewayClosedError
  end
  @test_throws GatewayClosedError request(rsp -> :called, gw, ShellExecReq(recipient=shell))
  @test_throws GatewayClosedError send(c -> :called, gw, ShellExecReq(recipient=shell))
  close(server)
end

@testset "unread replies keep their order (agent)" begin
  c, a = rtcontainer()
  b = send(b -> sleep(0.3), a, rtreq(4))
  @test rtwait(() -> length(a.seen) == 5)
  @test [msg isa RTNtf ? msg.step : 0 for msg ∈ a.seen] == [1, 2, 3, 4, 0]
  empty!(a.seen)
  got = Channel{Any}(1)
  b = send(a, rtreq(4)) do b
    sleep(0.3)
    put!(got, receive(b, msg -> msg isa RTNtf && msg.step == 3))
  end
  @test take!(got).step == 3
  @test rtwait(() -> length(a.seen) == 4)
  @test [msg isa RTNtf ? msg.step : 0 for msg ∈ a.seen] == [1, 2, 4, 0]
  empty!(a.seen)
  @test request(a, rtreq(3), 5000).step == 1
  @test rtwait(() -> length(a.seen) == 3)
  @test [msg isa RTNtf ? msg.step : 0 for msg ∈ a.seen] == [2, 3, 0]
  shutdown(c)
end

@testset "limit on unread replies (agent)" begin
  c, a = rtcontainer()
  steps = Fjage.MAX_QUEUE_LEN + 44
  got = Channel{Any}(1)
  send(a, rtreq(steps)) do b
    sleep(1.0)
    oldest = receive(b, RTNtf)
    kept = 1
    while receive(b) !== nothing
      kept += 1
    end
    put!(got, (oldest.step, kept))
  end
  @test take!(got) == (steps + 2 - Fjage.MAX_QUEUE_LEN, Fjage.MAX_QUEUE_LEN)
  shutdown(c)
end

@testset "request priority over later listeners (agent)" begin
  c, a = rtcontainer()
  worker = c.agents["worker"]
  taken = Channel{Any}(10)
  got = Channel{Any}(10)
  reply(req) = send(worker, BareMessage(recipient=AgentID("client"), inReplyTo=req.messageID))
  starters = (
    req -> send(b -> put!(got, receive(b, 5000)), a, req),
    req -> request(rsp -> put!(got, rsp), a, req, 5000),
    req -> @async(put!(got, request(a, req, 5000))),
    req -> @async(put!(got, request(a, req, BareMessage, 5000)))
  )
  listening(pred) = lock(() -> any(l -> pred(l[1]), a._listeners), a._processmsg)
  for start ∈ starters
    req = rtreq(0, "nobody")
    start(req)
    @test rtwait(() -> listening(filt -> filt isa Fjage.Reply))
    later = add(a, MessageBehavior((a, b, msg) -> put!(taken, msg), BareMessage))
    @test rtwait(() -> listening(filt -> filt === BareMessage))
    reply(req)
    rsp = take!(got)
    @test rsp isa BareMessage
    @test rsp.inReplyTo == req.messageID
    stop(later)
    @test rtwait(() -> !listening(filt -> filt === BareMessage || filt isa Fjage.Reply))
  end
  @test !isready(taken)
  shutdown(c)
end

@testset "isready and fetch (agent)" begin
  c, a = rtcontainer()
  nobody() = rtreq(0, "nobody")
  b = request(rsp -> rsp.performative, a, nobody(), 300; ontimeout=:ignore)
  @test !isready(b)
  @test_throws ArgumentError fetch(b)
  @test rtwait(() -> isready(b))
  @test fetch(b) === nothing
  b = request(rsp -> rsp.performative, a, rtreq())
  @test rtwait(() -> isready(b))
  @test fetch(b) == Performative.AGREE
  @test b.agent === nothing
  b = request(rsp -> (rsp, :called), a, nobody(), 100; ontimeout=:call)
  @test rtwait(() -> isready(b))
  @test fetch(b) == (nothing, :called)
  b = request(rsp -> :called, a, nobody(), 100; ontimeout=() -> :timedout)
  @test rtwait(() -> isready(b))
  @test fetch(b) === :timedout
  b = request(rsp -> :called, a, nobody(), 5000)
  stop(b)
  @test rtwait(() -> isready(b))
  @test fetch(b) === nothing
  @test_logs (:error,) begin
    b = request(rsp -> error("bad block"), a, rtreq())
    @test rtwait(() -> isready(b))
  end
  @test_throws ErrorException fetch(b)
  @test_throws ErrorException fetch(b)
  b = send(a, rtreq(2)) do b
    sum(receive(b, RTNtf, 5000).step for _ ∈ 1:2)
  end
  @test !isready(b)
  @test rtwait(() -> isready(b))
  @test fetch(b) == 3
  b = send(b -> receive(b, -1), a, nobody())
  sleep(0.1)
  @test !isready(b)
  stop(b)
  @test rtwait(() -> isready(b))
  @test fetch(b) === nothing
  @test_logs (:error,) begin
    b = send(b -> error("bad block"), a, rtreq())
    @test rtwait(() -> isready(b))
  end
  @test_throws ErrorException fetch(b)
  shutdown(c)
end

@testset "many requests waiting on one gateway" begin
  server, port = rtmaster()
  gw = Gateway("127.0.0.1", port)
  reqs = [PutFileReq(recipient=AgentID("shell")) for _ ∈ 1:200]
  tasks = [request(rsp -> rsp.inReplyTo, gw, req, 60000) for req ∈ reqs]
  @test timedwait(() -> length(gw.listeners) == length(reqs), 5.0) === :ok
  elapsed = @elapsed begin
    foreach(req -> Fjage._deliver(gw, BareMessage(inReplyTo=req.messageID), false), reqs)
    replies = fetch.(tasks)
  end
  @test replies == [req.messageID for req ∈ reqs]
  @test elapsed < 5.0
  @test isempty(gw.listeners)
  close(gw)
  close(server)
end

@testset "filter that throws a value that is not an exception (gateway)" begin
  server, port = rtmaster()
  gw = Gateway("127.0.0.1", port)
  faulty = @async rtoutcome(() -> receive(gw, msg -> throw(:oops), 5000))
  @test timedwait(() -> !isempty(gw.listeners), 5.0) === :ok
  Fjage._deliver(gw, BareMessage(), false)
  @test fetch(faulty) === :oops
  @test receive(gw) isa BareMessage
  close(gw)
  close(server)
end

@testset "no ambiguous request, send or receive methods" begin
  ambiguous = filter(pair -> pair[1].name ∈ (:request, :send, :receive), Test.detect_ambiguities(Fjage))
  @test isempty(ambiguous)
end
