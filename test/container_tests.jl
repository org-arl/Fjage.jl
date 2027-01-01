# tests for standalone containers, agents and behaviors (no Java master needed)

using Test
using Fjage
import Logging

# wait for a predicate to become true, with a generous timeout for slow CI machines
waitfor(pred; timeout=10.0) = timedwait(() -> pred() === true, timeout; pollint=0.01) === :ok

@message "org.arl.fjage.test.CTMsg" struct CTMsg
  x::Int = 0
end

@message "org.arl.fjage.test.CTReq" Performative.REQUEST struct CTReq end

@agent struct CTAgent end

# agent that never replies
@agent struct CTQuietAgent end

Fjage.init(::CTQuietAgent) = nothing

# agent that replies AGREE to any CTReq it receives
@agent struct CTEchoAgent end

function Fjage.processrequest(a::CTEchoAgent, req::CTReq)
  rsp = CTMsg(x=42)
  rsp.recipient = req.sender
  rsp.inReplyTo = req.messageID
  rsp.performative = Performative.AGREE
  rsp
end

# agent that counts every CTMsg reaching its default message handler
@agent struct CTSinkAgent
  count::Threads.Atomic{Int} = Threads.Atomic{Int}(0)
end

function Fjage.processmessage(a::CTSinkAgent, msg)
  msg isa CTMsg && Threads.atomic_add!(a.count, 1)
  nothing
end

@states CT_S1 CT_S2

@fsm struct CTFSM
  initialstate = CT_S1
  log::Vector{Symbol} = Symbol[]
end

function Fjage.onenter(a::Agent, b::CTFSM, ::typeof(CT_S1))
  push!(b.log, :S1)
  after(b, 0.05) do
    nextstate!(b, CT_S2)
  end
end

function Fjage.onenter(a::Agent, b::CTFSM, ::typeof(CT_S2))
  push!(b.log, :S2)
  after(b, 0.05) do
    stop(b)
  end
end

# agent that adds a behavior and resets it before the agent has started
@agent struct CTInitAgent
  resetok::Bool = false
end

function Fjage.init(a::CTInitAgent)
  b = CyclicBehavior((a, b) -> nothing)
  add(a, b)
  reset(b)
  a.resetok = agent(b) === nothing
end

@agent struct CTFieldAgent
  speed::Float64 = 1500.0
  count::Int = 0
end

Fjage.params(::CTFieldAgent) = ["speed" => :speed, "count" => :count]

# agent whose setter rejects negative values and whose getter fails
@agent struct CTFaultyAgent
  level::Int = 1
end

Fjage.params(::CTFaultyAgent) = ["level" => :level, "broken" => :broken]
Fjage.set(a::CTFaultyAgent, ::Val{:level}, v) = v < 0 ? error("negative level") : (a.level = v)
Fjage.get(a::CTFaultyAgent, ::Val{:broken}) = error("broken getter")

@agent struct CTSetterAgent
  speed::Float64 = 1500.0
  mode::String = ""
end

Fjage.params(::CTSetterAgent) = ["speed" => :speed, "mode" => :mode]
Fjage.set(a::CTSetterAgent, ::Val{:speed}, v::Float64) = v < 1000 ? error("speed too low") : (a.speed = v)
Fjage.set(a::CTSetterAgent, ::Val{:mode}, v::Int) = (a.mode = "mode $v")
Fjage.set(a::CTSetterAgent, ::Val{:mode}, v::String) = (a.mode = v)

function ctparam(from::Agent; kwargs...)
  request(from, ParameterReq(; recipient=AgentID("params"), kwargs...), 5000)
end

function ctsend(from::Agent, to, x)
  msg = CTMsg(x=x)
  msg.recipient = to isa AgentID ? to : AgentID(to)
  send(from, msg)
end

@testset "StandaloneContainer" begin
  c = Container()
  start(c)
  @test isrunning(c)
  a = CTAgent()
  add(c, "cta", a)
  @test containsagent(c, AgentID("cta"))
  @test canlocateagent(c, AgentID("cta"))
  @test AgentID(a) == AgentID("cta")
  register(a, "org.arl.fjage.test.Services.CT")
  @test agentforservice(a, "org.arl.fjage.test.Services.CT") == AgentID("cta")
  @test AgentID("cta") ∈ agentsforservice(a, "org.arl.fjage.test.Services.CT")
  @test agentforservice(a, "org.arl.fjage.test.Services.DUMMY") === nothing
  @test agentforservice(a, "org.arl.fjage.test.Services.CT", 1000) == AgentID("cta")
  @test AgentID("cta") ∈ agentsforservice(a, "org.arl.fjage.test.Services.CT", 1000)
  @test canlocateagent(c, "cta", 1000)
  @test ps(c) == [("cta", string(CTAgent))]
  @test ps(c, 1000) == ps(c)
  @test_throws ArgumentError add(c, "gateway-cta", CTAgent())
  kill(c, "cta")
  @test !containsagent(c, AgentID("cta"))
  shutdown(c)
  @test !isrunning(c)
end

@testset "clocks" begin
  p = RealTimePlatform()
  @test abs(currenttimemillis(p) - time() * 1000) < 1000
  @test currenttimemillis(p) isa Int64
  @test Fjage.nanotime(p) isa Int64
  t0 = Fjage.nanotime(p)
  sleep(0.1)
  @test 50_000_000 < Fjage.nanotime(p) - t0 < 2_000_000_000
end

@testset "OneShotBehavior" begin
  c = Container()
  start(c)
  a = CTAgent()
  add(c, a)
  trace = Symbol[]
  b = OneShotBehavior((a, b) -> push!(trace, :action))
  b.onstart = (a, b) -> push!(trace, :onstart)
  b.onend = (a, b) -> push!(trace, :onend)
  add(a, b)
  @test waitfor(() -> done(b))
  @test trace == [:onstart, :action, :onend]
  @test !(b in a._behaviors)
  shutdown(c)
end

@testset "CyclicBehavior block/restart/stop" begin
  c = Container()
  start(c)
  a = CTAgent()
  add(c, a)
  n = Threads.Atomic{Int}(0)
  b = CyclicBehavior((a, b) -> Threads.atomic_add!(n, 1))
  add(a, b)
  @test waitfor(() -> n[] > 10)
  block(b)
  @test isblocked(b)
  sleep(0.2)
  n1 = n[]
  sleep(0.2)
  @test n[] == n1
  # a second block must not replace the condition
  cond = b.block
  block(b)
  @test b.block === cond
  restart(b)
  @test waitfor(() -> n[] > n1)
  restart(b)
  @test !isblocked(b)
  block(b, 100)
  @test isblocked(b)
  @test waitfor(() -> !isblocked(b))
  n2 = n[]
  @test waitfor(() -> n[] > n2)
  block(b)
  stop(b)
  @test waitfor(() -> done(b) && !(b in a._behaviors))
  shutdown(c)
end

@testset "WakerBehavior" begin
  c = Container()
  start(c)
  a = CTAgent()
  add(c, a)
  fired = Ref(-1)
  t0 = currenttimemillis(a)
  b = WakerBehavior((a, b) -> (fired[] = currenttimemillis(a) - t0), 500)
  add(a, b)
  sleep(0.1)
  @test fired[] == -1
  @test waitfor(() -> done(b))
  @test fired[] >= 400
  b2 = WakerBehavior((a, b) -> nothing, 60000)
  add(a, b2)
  @test waitfor(() -> isblocked(b2))
  stop(b2)
  @test waitfor(() -> done(b2) && !(b2 in a._behaviors))
  shutdown(c)
end

@testset "TickerBehavior" begin
  c = Container()
  start(c)
  a = CTAgent()
  add(c, a)
  b = TickerBehavior((a, b) -> nothing, 50)
  add(a, b)
  @test waitfor(() -> tickcount(b) ≥ 5)
  stop(b)
  @test waitfor(() -> done(b) && !(b in a._behaviors))
  # ticks keep to a fixed schedule when the action is slow
  ticks = Int64[]
  b = TickerBehavior(100) do a, b
    push!(ticks, Fjage.nanotime(a))
    sleep(0.06)
  end
  t0 = Fjage.nanotime(a)
  add(a, b)
  @test waitfor(() -> length(ticks) ≥ 6)
  stop(b)
  elapsed = (ticks[1:6] .- t0) ./ 1e6
  @test all(abs.(elapsed .- 100 .* (1:6)) .< 60)
  # a late tick is not followed by a burst of ticks
  ticks = Int64[]
  b = TickerBehavior(50) do a, b
    push!(ticks, Fjage.nanotime(a))
    length(ticks) == 1 && sleep(0.3)
  end
  add(a, b)
  @test waitfor(() -> length(ticks) ≥ 4)
  stop(b)
  gaps = diff(ticks[1:4]) ./ 1e6
  @test gaps[1] ≥ 300
  @test sum(gaps[2:3]) > 40
  # after a slow action one tick runs at once, and the ticks return to the schedule
  ticks = Int64[]
  slowdone = Ref{Int64}(0)
  b = TickerBehavior(200) do a, b
    push!(ticks, Fjage.nanotime(a))
    length(ticks) == 1 || return
    sleep(0.5)
    slowdone[] = Fjage.nanotime(a)
  end
  add(a, b)
  @test waitfor(() -> length(ticks) ≥ 4)
  stop(b)
  @test (ticks[2] - slowdone[]) / 1e6 < 50
  @test (ticks[3] - ticks[2]) / 1e6 < 150
  @test (ticks[4] - ticks[3]) / 1e6 > 120
  shutdown(c)
end

@testset "PoissonBehavior" begin
  c = Container()
  start(c)
  a = CTAgent()
  add(c, a)
  b = PoissonBehavior((a, b) -> nothing, 20)
  add(a, b)
  @test waitfor(() -> tickcount(b) ≥ 3)
  stop(b)
  @test waitfor(() -> done(b) && !(b in a._behaviors))
  shutdown(c)
end

@testset "block/restart stress" begin
  c = Container()
  start(c)
  a = CTAgent()
  add(c, a)
  n = Threads.Atomic{Int}(0)
  b = CyclicBehavior((a, b) -> Threads.atomic_add!(n, 1))
  add(a, b)
  # concurrent block and restart must not hang or crash the behavior
  hammers = [@async begin
      for _ in 1:250
        block(b)
        yield()
        restart(b)
        block(b, 1)
        yield()
        restart(b)
      end
    end for _ in 1:4]
  @test waitfor(() -> all(istaskdone, hammers); timeout=60.0)
  @test all(t -> !istaskfailed(t), hammers)
  restart(b)
  n1 = n[]
  @test waitfor(() -> n[] > n1)
  stop(b)
  @test waitfor(() -> done(b))
  shutdown(c)
end

@testset "FSMBehavior" begin
  c = Container()
  start(c)
  a = CTAgent()
  add(c, a)
  b = CTFSM()
  add(a, b)
  @test waitfor(() -> done(b))
  @test b.log == [:S1, :S2]
  @test state(b) == Fjage.FINAL
  @test waitfor(() -> agent(b) === nothing)
  reset(b)
  @test state(b) == Fjage.INIT
  empty!(b.log)
  add(a, b)
  @test waitfor(() -> done(b))
  @test b.log == [:S1, :S2]
  shutdown(c)
end

@testset "agent messaging" begin
  c = Container()
  start(c)
  a1 = CTAgent()
  a2 = CTAgent()
  add(c, "cta1", a1)
  add(c, "cta2", a2)
  # a receive with a non-matching filter times out while a matching one gets the message
  rcv1 = Threads.@spawn receive(a2, CTReq, 1000)
  rcv2 = Threads.@spawn receive(a2, CTMsg, 5000)
  sleep(0.2)
  ctsend(a1, "cta2", 7)
  rsp = fetch(rcv2)
  @test rsp isa CTMsg
  @test rsp.x == 7
  @test rsp.sender == AgentID("cta1")
  @test fetch(rcv1) === nothing
  t = topic("ct-news")
  subscribe(a2, t)
  rcv = Threads.@spawn receive(a2, CTMsg, 5000)
  sleep(0.2)
  ctsend(a1, t, 9)
  rsp = fetch(rcv)
  @test rsp isa CTMsg
  @test rsp.x == 9
  unsubscribe(a2, t)
  rcv = Threads.@spawn receive(a2, CTMsg, 500)
  sleep(0.2)
  ctsend(a1, t, 10)
  @test fetch(rcv) === nothing
  shutdown(c)
end

@testset "request & reply" begin
  c = Container()
  start(c)
  a1 = CTAgent()
  echo = CTEchoAgent()
  add(c, "cta1", a1)
  add(c, "ctecho", echo)
  req = CTReq()
  req.recipient = AgentID("ctecho")
  rsp = request(a1, req, 5000)
  @test rsp isa CTMsg
  @test rsp.performative == Performative.AGREE
  @test rsp.x == 42
  req = CTReq()
  req.recipient = AgentID("cta1")
  rsp = request(echo, req, 5000)
  @test rsp !== nothing
  @test rsp.performative == Performative.NOT_UNDERSTOOD
  @test abs(rsp.sentAt - time() * 1000) < 5000
  req = CTReq()
  req.recipient = AgentID("ctecho")
  @test request(a1, req, 0) === nothing
  req = CTReq()
  req.recipient = AgentID("ctecho")
  send(a1, req)
  rsp = receive(a1, req.messageID, 5000)
  @test rsp isa CTMsg
  @test rsp.inReplyTo == req.messageID
  shutdown(c)
end

@testset "default timeouts" begin
  c = Container(; timeout=300)
  start(c)
  a = CTAgent()
  add(c, "cta", a)
  add(c, "quiet", CTQuietAgent())
  req = CTReq()
  req.recipient = AgentID("quiet")
  t = @elapsed @test request(a, req) === nothing
  @test 0.25 < t < 0.9
  t = @elapsed @test (agent(a, "quiet") << CTReq()) === nothing
  @test 0.25 < t < 0.9
  t = @elapsed @test_throws FjageTimeoutError get(agent(a, "quiet"), "x")
  @test 0.25 < t < 0.9
  Fjage.default_timeout(c, 100)
  t = @elapsed @test request(a, CTReq(recipient=AgentID("quiet"))) === nothing
  @test t < 0.25
  shutdown(c)
end

@agent struct CTParamAgent
  x::Int = 1
  y::Int = 2
end

Fjage.params(a::CTParamAgent) = ["ct.Params.x" => :x, "ct.Params.y" => :y, "ct.Params.broken" => :broken]
Fjage.isreadonly(a::CTParamAgent, ::Val{:y}) = true

@agent struct CTNamedParamAgent
  copyto::Int = 1
  mtu::Int = 32
end

Fjage.params(a::CTNamedParamAgent) = ["copyTo" => :copyto, "phy.MTU" => :mtu]

@testset "agent parameters" begin
  c = Container()
  start(c)
  a = CTAgent()
  add(c, "cta", a)
  add(c, "ctparam", CTParamAgent())
  p = agent(a, "ctparam")
  @test get(p, "x") == 1
  @test get(p, "ct.Params.x") == 1
  @test set!(p, "x", 5) == 5
  @test get(p, "x") == 5
  @test get(p, "y") == 2
  @test get(p)["ct.Params.x"] == 5
  @test p.x == 5
  @test_throws ParameterUnavailableError get(p, "nosuch")
  @test_throws ParameterUnavailableError get(p, "broken")
  @test_throws ParameterUnavailableError set!(p, "nosuch", 1)
  @test p.nosuch === nothing
  @test_throws ArgumentError set!(p, nothing, 1)
  # a parameter is matched by its name or the last part of its name, not by its symbol
  named = CTNamedParamAgent()
  add(c, "ctnamed", named)
  q = agent(a, "ctnamed")
  @test get(q, "copyTo") == 1
  @test set!(q, "copyTo", 6) == 6
  @test_throws ParameterUnavailableError get(q, "copyto")
  @test_throws ParameterUnavailableError set!(q, "copyto", 7)
  @test named.copyto == 6
  @test get(q, "MTU") == 32
  @test get(q, "phy.MTU") == 32
  @test_throws ParameterUnavailableError get(q, "mtu")
  @test set!(q, "MTU", 64) == 64
  @test named.mtu == 64
  shutdown(c)
end

@testset "message flood (issue #36)" begin
  c = Container()
  start(c)
  a1 = CTAgent()
  sink = CTSinkAgent()
  add(c, "cta1", a1)
  add(c, "ctsink", sink)
  # concurrently flood the sink with messages while a competing high-priority
  # receive() loop registers and deregisters a listener; every message must be
  # consumed exactly once — by receive() or by the default handler — with none
  # lost or deadlocked (issue #36: put! into an abandoned listener channel)
  N = 100
  recvd = Threads.Atomic{Int}(0)
  stopflag = Ref(false)
  receiver = Threads.@spawn begin
    while !stopflag[] && recvd[] + sink.count[] < N
      m = receive(sink, CTMsg, 100)
      m === nothing || Threads.atomic_add!(recvd, 1)
    end
  end
  sender = Threads.@spawn begin
    for i in 1:N
      ctsend(a1, "ctsink", i)
      i % 5 == 0 && sleep(0.001)
    end
  end
  ok = waitfor(() -> recvd[] + sink.count[] == N; timeout=60.0)
  stopflag[] = true
  @test ok
  @test waitfor(() -> istaskdone(sender) && istaskdone(receiver); timeout=30.0)
  @test recvd[] + sink.count[] == N
  shutdown(c)
end

@testset "MessageBehavior stop mid-stream (issue #36)" begin
  c = Container()
  start(c)
  a1 = CTAgent()
  a2 = CTAgent()
  add(c, "cta1", a1)
  add(c, "cta2", a2)
  seen = Threads.Atomic{Int}(0)
  b = MessageBehavior() do a, b, msg
    Threads.atomic_add!(seen, 1)
    sleep(0.02)   # keep the listener channel busy
  end
  add(a2, b)
  sleep(0.1)
  flood = Threads.@spawn begin
    for i in 1:100
      ctsend(a1, "cta2", i)
      sleep(0.005)
    end
  end
  @test waitfor(() -> seen[] ≥ 5)
  # stopping the behavior while its channel is full used to deadlock the agent's
  # message delivery (put! into a full channel under the _processmsg lock)
  stop(b)
  @test waitfor(() -> !(b in a2._behaviors); timeout=30.0)
  req = CTReq()
  req.recipient = AgentID("cta2")
  rsp = request(a1, req, 5000)
  @test rsp !== nothing
  @test rsp.performative == Performative.NOT_UNDERSTOOD
  wait(flood)
  shutdown(c)
end

@testset "filtered MessageBehavior" begin
  c = Container()
  start(c)
  a1 = CTAgent()
  a2 = CTAgent()
  add(c, "cta1", a1)
  add(c, "cta2", a2)
  reqs = Threads.Atomic{Int}(0)
  b = MessageBehavior(CTReq) do a, b, msg
    Threads.atomic_add!(reqs, 1)
  end
  add(a2, b)
  sleep(0.1)
  ctsend(a1, "cta2", 1)      # does not match the filter
  req = CTReq()
  req.recipient = AgentID("cta2")
  send(a1, req)
  @test waitfor(() -> reqs[] == 1)
  sleep(0.2)
  @test reqs[] == 1
  stop(b)
  @test waitfor(() -> !(b in a2._behaviors))
  shutdown(c)
end

@testset "logerror" begin
  @test_logs (:warn, r"boom") Fjage.logerror(() -> error("boom"); level=Logging.Warn)
  @test_logs (:error, r"^\[src\] .*boom"s) Fjage.logerror(() -> error("boom"), "src")
end

@testset "reset" begin
  c = Container()
  a = CTAgent()
  early = CTInitAgent()
  add(c, a)
  add(c, early)
  start(c)
  @test early.resetok
  b = CyclicBehavior((a, b) -> block(b))
  add(a, b)
  @test waitfor(() -> isblocked(b))
  @test_throws ArgumentError reset(b)
  stop(b)
  @test waitfor(() -> agent(b) === nothing)
  reset(b)
  @test !done(b)
  add(a, b)
  @test waitfor(() -> isblocked(b))
  fsm = CTFSM()
  add(a, fsm)
  @test_throws ArgumentError reset(fsm)
  @test waitfor(() -> agent(fsm) === nothing)
  reset(fsm)
  shutdown(c)
end

@testset "parameters" begin
  c = Container()
  start(c)
  a = CTFieldAgent()
  client = CTAgent()
  add(c, "params", a)
  add(c, "client", client)
  rsp = ctparam(client; requests=[Dict{String,Any}("param" => "speed", "value" => 340.0), Dict{String,Any}("param" => "count")])
  @test rsp.param == "speed"
  @test rsp.value === 340.0
  @test rsp.values == Dict("count" => 0)
  @test a.speed === 340.0
  rsp = ctparam(client)
  @test rsp.param == "title"
  @test rsp.values["speed"] === 340.0
  @test rsp.values["count"] === 0
  rsp = ctparam(client; param="speed", value=330)
  @test rsp.value === 330.0
  @test a.speed === 330.0
  rsp = ctparam(client; param="count", value="many")
  @test rsp.value === 0
  shutdown(c)
end

@testset "parameter exceptions" begin
  logger = Test.TestLogger(min_level=Logging.Warn)
  Logging.with_logger(logger) do
    c = Container()
    start(c)
    a = CTFaultyAgent()
    client = CTAgent()
    add(c, "params", a)
    add(c, "client", client)
    rsp = ctparam(client; param="level", value=3)
    @test rsp.value === 3
    @test isempty(logger.logs)
    rsp = ctparam(client; param="level", value=-1)
    @test rsp.value === 3
    @test a.level === 3
    @test length(logger.logs) == 1
    @test logger.logs[1].level == Logging.Warn
    @test occursin("negative level", logger.logs[1].message)
    empty!(logger.logs)
    rsp = ctparam(client; param="broken")
    @test rsp !== nothing
    @test length(logger.logs) == 1
    @test occursin("broken getter", logger.logs[1].message)
    shutdown(c)
  end
end

@testset "typed setters" begin
  logger = Test.TestLogger(min_level=Logging.Warn)
  Logging.with_logger(logger) do
    c = Container()
    start(c)
    a = CTSetterAgent()
    client = CTAgent()
    add(c, "params", a)
    add(c, "client", client)
    rsp = ctparam(client; param="speed", value=1600)
    @test rsp.value === 1600.0
    @test isempty(logger.logs)
    for value ∈ (330.0, 330)
      rsp = ctparam(client; param="speed", value)
      @test rsp.value === 1600.0
      @test a.speed === 1600.0
      @test length(logger.logs) == 1
      @test occursin("speed too low", logger.logs[1].message)
      empty!(logger.logs)
    end
    @test ctparam(client; param="mode", value=2).value == "mode 2"
    @test ctparam(client; param="mode", value=3.0).value == "mode 3"
    @test ctparam(client; param="mode", value="fast").value == "fast"
    @test ctparam(client; param="mode", value=3.5).value == "fast"
    @test isempty(logger.logs)
    shutdown(c)
  end
end

@testset "BareMessage" begin
  @test Message() isa BareMessage
  @test Message(CTReq(), Performative.AGREE) isa BareMessage
  @test classname(BareMessage) == "org.arl.fjage.Message"
end

@testset "typed request (agent)" begin
  c = Container()
  start(c)
  a = CTAgent()
  add(c, "cta", a)
  add(c, "echo", CTEchoAgent())
  add(c, "plain", CTAgent())
  req = CTReq(recipient=AgentID("echo"))
  rsp = @inferred Union{CTMsg,Nothing} request(a, req, CTMsg, 5000)
  @test rsp isa CTMsg
  @test rsp.x == 42
  @test request(a, CTReq(recipient=AgentID("echo")), CTMsg) isa CTMsg
  @test request(a, CTReq(recipient=AgentID("plain")), CTMsg, 300) === nothing
  rsp = @inferred Union{CTMsg,BareMessage,Nothing} request(a, CTReq(recipient=AgentID("plain")), Union{CTMsg,BareMessage}, 5000)
  @test rsp isa BareMessage
  @test rsp.performative == Performative.NOT_UNDERSTOOD
  @test request(a, CTReq(recipient=AgentID("echo")), Union{CTMsg,BareMessage}, 5000) isa CTMsg
  @test request(a, CTReq(recipient=AgentID("nobody")), CTMsg, 200) === nothing
  shutdown(c)
end

@testset "typed receive (agent)" begin
  c = Container()
  start(c)
  a1 = CTAgent()
  a2 = CTAgent()
  add(c, "cta1", a1)
  add(c, "cta2", a2)
  @test (@inferred Union{CTMsg,Nothing} receive(a2, CTMsg)) === nothing
  @test (@inferred Union{CTMsg,Nothing} receive(a2, CTMsg, 100)) === nothing
  rx = @async receive(a2, CTMsg, 5000)
  sleep(0.1)
  send(a1, CTReq(recipient=AgentID("cta2"), performative=Performative.INFORM))
  ctsend(a1, "cta2", 7)
  msg = fetch(rx)
  @test msg isa CTMsg
  @test msg.x == 7
  rx = @async receive(a2, Union{CTMsg,CTReq}, 5000)
  sleep(0.1)
  ctsend(a1, "cta2", 8)
  @test fetch(rx) isa CTMsg
  rx = @async receive(a2, Union{CTMsg,CTReq}, 5000)
  sleep(0.1)
  send(a1, CTReq(recipient=AgentID("cta2"), performative=Performative.INFORM))
  @test fetch(rx) isa CTReq
  rx = @async receive(a2, GenericMessage, 5000)
  sleep(0.1)
  ctsend(a1, "cta2", 9)
  send(a1, GenericMessage("org.arl.fjage.test.CTUnknown"; recipient=AgentID("cta2")))
  msg = fetch(rx)
  @test msg isa GenericMessage
  @test classname(msg) == "org.arl.fjage.test.CTUnknown"
  shutdown(c)
end

@testset "function filter defined after the agent starts" begin
  c = Container()
  start(c)
  a1 = CTAgent()
  a2 = CTAgent()
  add(c, "cta1", a1)
  add(c, "cta2", a2)
  sleep(0.1)
  rx = @async receive(a2, msg -> msg isa CTMsg && msg.x == 7, 5000)
  sleep(0.1)
  ctsend(a1, "cta2", 7)
  msg = fetch(rx)
  @test msg isa CTMsg
  @test msg.x == 7
  shutdown(c)
end

@testset "filter that throws" begin
  logger = Test.TestLogger()
  Fjage.Logging.with_logger(logger) do
    c = Container()
    start(c)
    a1 = CTAgent()
    a2 = CTAgent()
    add(c, "cta1", a1)
    add(c, "cta2", a2)
    sleep(0.1)
    broken = @async receive(a2, msg -> error("broken filter"), 1000)
    sleep(0.1)
    rx = @async receive(a2, CTMsg, 5000; priority=-50)
    sleep(0.1)
    ctsend(a1, "cta2", 7)
    msg = fetch(rx)
    @test msg isa CTMsg
    @test msg.x == 7
    @test fetch(broken) === nothing
    shutdown(c)
  end
  @test any(log -> log.level == Fjage.Logging.Warn && occursin(r"Message filter failed.*broken filter", log.message), logger.logs)
end

@testset "message IDs" begin
  ids = [CTMsg().messageID for _ ∈ 1:1000]
  @test allunique(ids)
  @test all(id -> occursin(r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$", id), ids)
  @test clone(CTMsg()).messageID ∉ ids
  @test GenericMessage("org.arl.fjage.test.CTUnknown").messageID ∉ ids
  Fjage.Random.seed!(1)
  id1 = CTMsg().messageID
  Fjage.Random.seed!(1)
  @test CTMsg().messageID != id1
  ids = fetch.([Threads.@spawn [CTMsg().messageID for _ ∈ 1:1000] for _ ∈ 1:4])
  @test allunique(reduce(vcat, ids))
end

@testset "MessageBehavior message type" begin
  act = (a, b, msg) -> nothing
  @test MessageBehavior(act) isa MessageBehavior{Message}
  @test MessageBehavior(act, CTMsg) isa MessageBehavior{CTMsg}
  @test MessageBehavior(act, Union{CTMsg,CTReq}) isa MessageBehavior{Union{CTMsg,CTReq}}
  @test MessageBehavior(act, msg -> true) isa MessageBehavior{Message}
  @test MessageBehavior(act, CTMsg, msg -> true) isa MessageBehavior{CTMsg}
  @test ParameterMessageBehavior() isa MessageBehavior{ParameterReq}
  c = Container()
  start(c)
  a1 = CTAgent()
  a2 = CTAgent()
  add(c, "cta1", a1)
  add(c, "cta2", a2)
  small = Int[]
  large = Int[]
  either = Threads.Atomic{Int}(0)
  add(a2, MessageBehavior((a, b, msg) -> push!(small, msg.x), CTMsg, msg -> msg.x < 10))
  add(a2, MessageBehavior((a, b, msg) -> push!(large, msg.x), CTMsg, msg -> msg.x ≥ 10))
  add(a2, MessageBehavior((a, b, msg) -> Threads.atomic_add!(either, 1), Union{CTReq,BareMessage}))
  sleep(0.1)
  foreach(x -> ctsend(a1, "cta2", x), (1, 20, 2, 30))
  @test waitfor(() -> length(small) == 2 && length(large) == 2)
  @test small == [1, 2]
  @test large == [20, 30]
  @test either[] == 0
  send(a1, CTReq(recipient=AgentID("cta2")))
  send(a1, BareMessage(recipient=AgentID("cta2")))
  @test waitfor(() -> either[] == 2)
  shutdown(c)
end
