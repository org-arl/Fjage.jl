using Test
using Fjage
using Base64
import Sockets

# start fjåge

println("Starting fjåge...")
cp = replace(read(`find lib -name '*.jar'`, String), "\n" => ":")
master = open(`java -cp $cp org.arl.fjage.shell.GroovyBoot etc/initrc.groovy`)
try
  sleep(2)

  # tests

  println("Starting tests...")

  @testset "Fjage" begin

    gw = Gateway("localhost", 5081)

    @testset "Gateway" begin
      @test typeof(gw) <: Gateway
      @test typeof(gw.agentID) <: AgentID
      @test AgentID(gw) isa AgentID
    end

    shell = agentforservice(gw, "org.arl.fjage.shell.Services.SHELL")

    @testset "agentforservice (+)" begin
      @test typeof(shell) <: AgentID
      @test shell.name == "shell"
      @test shell.istopic == false
    end

    @testset "agentforservice (-)" begin
      dummy = agentforservice(gw, "org.arl.dummy.Services.DUMMY")
      @test dummy == nothing
    end

    @testset "agentsforservice (+)" begin
      alist = agentsforservice(gw, "org.arl.fjage.shell.Services.SHELL")
      @test typeof(alist) <: Array
      @test length(alist) == 1
      @test typeof(alist[1]) <: AgentID
      @test alist[1].name == "shell"
      @test alist[1].istopic == false
    end

    @testset "agentsforservice (-)" begin
      alist = agentsforservice(gw, "org.arl.dummy.Services.DUMMY")
      @test typeof(alist) <: Array
      @test length(alist) == 0
    end

    @testset "agentforservice (timeout arg)" begin
      s2 = agentforservice(gw, "org.arl.fjage.shell.Services.SHELL", 3000)
      @test typeof(s2) <: AgentID
      @test s2.name == "shell"
      # short timeout to a bogus service returns nothing without hanging
      @test agentforservice(gw, "org.arl.dummy.Services.DUMMY", 500) === nothing
    end

    @testset "agents" begin
      alist = agents(gw)
      @test typeof(alist) <: Array
      @test !isempty(alist)
      @test any(a -> a.name == "shell", alist)
    end

    @testset "containsagent" begin
      @test containsagent(gw, "shell") == true
      @test containsagent(gw, AgentID("shell")) == true
      @test containsagent(gw, "org.arl.dummy.NoSuchAgent") == false
    end

    @testset "services" begin
      svcs = services(gw)
      @test typeof(svcs) <: Array
      @test !isempty(svcs)
    end

    @testset "gateway- name prefix" begin
      gw2 = Gateway("myclient", "localhost", 5081)
      @test name(gw2) == "gateway-myclient"
      close(gw2)
    end

    @testset "AbstractString names accepted" begin
      # SubString (e.g. from strip/split) must be accepted, not only String
      svc = strip("  org.arl.fjage.shell.Services.SHELL  ")
      @test svc isa SubString{String}
      @test agentforservice(gw, svc).name == "shell"
      @test length(agentsforservice(gw, svc)) == 1
      nm = split("shell,ignored", ",")[1]
      @test nm isa SubString{String}
      @test containsagent(gw, nm) == true
      @test agent(gw, nm).name == "shell"
    end

    abstract type MyAbstractReq <: Message end
    @message "org.arl.fjage.test.MyAbstractReq" struct MyAbstractReq <: MyAbstractReq end
    @message "org.arl.fjage.test.MyReq" Performative.AGREE struct MyReq <: MyAbstractReq end

    @testset "@message" begin
      @test MyAbstractReq <: Message
      @test MyReq <: Message
      @test MyReq <: MyAbstractReq
      @test isa(MyAbstractReq(), MyAbstractReq)
      @test isa(MyReq(), MyAbstractReq)
      @test MyReq().performative == Performative.AGREE
    end

    @testset "send & receive (gw, blocking)" begin
      flush(gw)
      channel = Channel()
      @async put!(channel, receive(gw, 1000))
      yield()
      send(gw, ShellExecReq(recipient=shell, command="1+2"))
      rsp = take!(channel)
      @test typeof(rsp) <: Message
      @test rsp.performative == Performative.AGREE
      # make sure response is removed
      rsp = receive(gw)
      @test isnothing(rsp)
    end

    @testset "send & receive (gw, nonblocking)" begin
      flush(gw)
      send(gw, ShellExecReq(recipient=shell, command="1+2"))
      rsp = nothing
      for _ = 1:10
        rsp = receive(gw)
        if !isnothing(rsp)
          break
        end
        sleep(0.1)
      end
      @test typeof(rsp) <: Message
      @test rsp.performative == Performative.AGREE
      # make sure response is removed
      rsp = receive(gw)
      @test isnothing(rsp)
    end

    @testset "send & receive (aid)" begin
      flush(gw)
      send(shell, ShellExecReq(command="1+2"))
      rsp = receive(gw, 1000)
      @test typeof(rsp) <: Message
      @test rsp.performative == Performative.AGREE
    end

    @testset "request (gw)" begin
      flush(gw)
      rsp = request(gw, ShellExecReq(recipient=shell, command="1+2"))
      @test typeof(rsp) <: Message
      @test rsp.performative == Performative.AGREE
    end

    @testset "request (aid)" begin
      flush(gw)
      rsp = request(shell, ShellExecReq(command="1+2"))
      @test typeof(rsp) <: Message
      @test rsp.performative == Performative.AGREE
    end

    @testset "<< (aid, +)" begin
      flush(gw)
      rsp = shell << ShellExecReq(command="1+2")
      @test typeof(rsp) <: Message
      @test rsp.performative == Performative.AGREE
    end

    dummy = agent(gw, "dummy")

    @testset "agent" begin
      @test typeof(dummy) <: AgentID
    end

    @testset "<< (aid, -)" begin
      rsp = dummy << ShellExecReq(command="1+2")
      @test rsp == nothing
    end

    @testset "flush" begin
      flush(gw)
      send(gw, ShellExecReq(recipient=shell, command="1+2"))
      sleep(1)
      flush(gw)
      rsp = receive(gw, 1000)
      @test rsp == nothing
    end

    ntf = topic(gw, "broadcast")

    @testset "topic" begin
      @test typeof(ntf) <: AgentID
    end

    @testset "subscribe (-)" begin
      flush(gw)
      send(ntf, ShellExecReq(command="1+2"))
      msg = receive(gw, 1000)
      @test msg == nothing
    end

    @testset "subscribe (+)" begin
      flush(gw)
      subscribe(gw, ntf)
      send(ntf, ShellExecReq(command="1+2+3"))
      msg = receive(gw, 1000)
      @test typeof(msg) <: ShellExecReq
    end

    @testset "receive (filt, +, blocking)" begin
      flush(gw)
      channel = Channel()
      @async put!(channel, receive(gw, ShellExecReq, 1000))
      yield()
      send(ntf, ShellExecReq(command="1+2"))
      msg = take!(channel)
      @test typeof(msg) <: ShellExecReq
      # make sure response is removed
      msg = receive(gw, ShellExecReq)
      @test isnothing(msg)
    end

    @testset "receive (filt, +, nonblocking)" begin
      flush(gw)
      send(ntf, ShellExecReq(command="1+2"))
      msg = nothing
      for _ = 1:10
        msg = receive(gw, ShellExecReq)
        if !isnothing(msg)
          break
        end
        sleep(0.1)
      end
      @test typeof(msg) <: ShellExecReq

      # Make sure response is removed
      msg = receive(gw, ShellExecReq)
      @test isnothing(msg)
    end

    @message "org.arl.fjage.shell.UnknownReq" struct UnknownReq end

    @testset "receive (filt, -)" begin
      flush(gw)
      send(ntf, ShellExecReq(command="1+2"))
      msg = receive(gw, UnknownReq, 1000)
      @test msg == nothing
    end

    @testset "unsubscribe" begin
      unsubscribe(gw, ntf)
      flush(gw)
      send(ntf, ShellExecReq(command="1+2"))
      msg = receive(gw, 1000)
      @test msg == nothing
    end

    code = "
      container.add 'a', new org.arl.fjage.Agent() {
        int x = 1
        int y = 2
        String s = 'hello'
        double[] f = [1.0, 2.0]
        void init() {
          add new org.arl.fjage.param.ParameterMessageBehavior()
        }
        int getZ(int ndx) {
          if (ndx == 1) return y
          return 0
        }
        void setZ(int ndx, int v) {
          if (ndx == 1) y = v
        }
        void setF(x) {
          f = x as double[]
        }
      }"
    shell << ShellExecReq(command=code)
    sleep(2)
    a = agent(gw, "a")

    @testset "parameter (get)" begin
      flush(gw)
      @test shell.language == "Groovy"
      @test a.x == 1
      @test a.s == "hello"
      @test a.f == [1.0, 2.0]
      @test a.b == nothing
      @test a[1].z == 2
      @test a[2].z == 0
    end

    @testset "parameter (set)" begin
      flush(gw)
      a.x = 7
      @test a.x == 7
      a.s = "hi"
      @test a.s == "hi"
      a.f = [2.1, 3.4]
      @test a.f == [2.1, 3.4]
      a[1].z = 14
      @test a[1].z == 14
    end

    @testset "parameter (get/set!)" begin
      flush(gw)
      @test get(shell, "language") == "Groovy"
      @test get(a, "x") == 7
      @test get(a, :s) == "hi"
      @test get(a, "z"; index=1) == 14
      @test get(a) isa Dict{String,Any}
      @test_throws ParameterUnavailableError get(a, "b")
      @test_throws FjageTimeoutError get(dummy, "x"; timeout=500)
      @test set!(a, "x", 8) == 8
      @test set!(a, "z", 15; index=1) == 15
      @test get(a, "y") == 15
      @test_throws ParameterUnavailableError set!(a, "b", 1)
      @test_throws ArgumentError set!(a, nothing, 1)
    end

    @testset "receive (message ID filter)" begin
      flush(gw)
      req = ShellExecReq(recipient=shell, command="1+2")
      send(gw, req)
      @test receive(gw, "no-such-id", 500) === nothing
      rsp = receive(gw, req.messageID, 1000)
      @test typeof(rsp) <: Message
      @test rsp.inReplyTo == req.messageID
    end

    @testset "file messages" begin
      flush(gw)
      filename = joinpath(mktempdir(), "fjage-test.txt")
      rsp = shell << PutFileReq(filename=filename, contents=Vector{UInt8}("hello"))
      @test rsp.performative == Performative.AGREE
      rsp = shell << GetFileReq(filename=filename)
      @test rsp isa GetFileRsp
      @test rsp.contents == Vector{UInt8}("hello")
      @test rsp.directory == false
      rsp = shell << GetFileReq(filename=filename, offset=1, length=3)
      @test rsp.contents == Vector{UInt8}("ell")
      @test rsp.offset == 1
      rsp = shell << GetFileReq(filename=dirname(filename))
      @test rsp isa GetFileRsp
      @test rsp.directory == true
      @test DeleteFileReq(filename=filename).performative == Performative.REQUEST
    end

    @testset "slave container" begin
      @agent struct SlaveTestAgent end
      c = SlaveContainer("localhost", 5081)
      sa = SlaveTestAgent()
      add(c, "julia-agent", sa)
      start(c)
      @test agentforservice(sa, "org.arl.fjage.shell.Services.SHELL") == AgentID("shell")
      @test agentforservice(sa, "org.arl.dummy.Services.DUMMY") === nothing
      @test AgentID("shell") ∈ agentsforservice(sa, "org.arl.fjage.shell.Services.SHELL")
      @test agentsforservice(sa, "org.arl.dummy.Services.DUMMY") == AgentID[]
      @test canlocateagent(c, "shell") == true
      @test canlocateagent(c, "org.arl.dummy.NoSuchAgent") == false
      @test "shell" ∈ first.(ps(c))
      @test "julia-agent" ∈ first.(ps(c))
      @test_throws ArgumentError add(c, "shell", SlaveTestAgent())
      @test AgentID("julia-agent") ∈ agents(gw)
      @test containsagent(gw, "julia-agent") == true
      @test canlocateagent(c, name(gw)) == true
      rsp = request(sa, ShellExecReq(recipient=AgentID("shell"), command="1+2"), 5000)
      @test typeof(rsp) <: Message
      @test rsp.performative == Performative.AGREE
      # Java and Julia containers stamp messages on the same time base
      @test abs(rsp.sentAt - currenttimemillis(sa)) < 60000
      shutdown(c)
      @test agentforservice(c, "org.arl.fjage.shell.Services.SHELL", sa) === nothing
      @test ps(c) == []
    end

    @testset "reconnect" begin
      flush(gw)
      close(gw.link.sock)
      # a message sent while the connection is down is queued, and sent after reconnecting
      @test send(gw, ShellExecReq(recipient=shell, command="1+2")) == true
      rsp = receive(gw, 10000)
      @test typeof(rsp) <: Message
      @test rsp.performative == Performative.AGREE
      @test containsagent(gw, "shell") == true
    end

    # issue #21
    @testset "inflate json" begin
      vec_f64 = [1.0, 2.0, 3.4]
      vec_c64 = [1.0 + 2.0im, 3.4 + 2.1im]
      obj = Fjage._inflate(Fjage.JSON.parse("""
        {
          "clazz": "org.arl.unet.ParamChangeNtf",
          "data": {
            "paramValues": {
              "vecF64": {
                "clazz": "[D",
                "data": "$(reinterpret(UInt8, vec_f64) |> base64encode)"
              },
              "vecC64": {
                "clazz": "[D",
                "data": "$(reinterpret(UInt8, vec_c64) |> base64encode)"
              },
              "vecC64__isComplex": true
            },
            "sender": "A",
            "recipient": "B"
          }
        }
      """))
      @test obj.paramValues["vecF64"] == vec_f64
      @test obj.paramValues["vecC64"] == vec_c64
      @test obj.sender == AgentID("A")
      @test obj.recipient == AgentID("B")
    end

    close(gw)

    @testset "closed gateway" begin
      @test close(gw) === nothing
      @test send(gw, ShellExecReq(recipient=shell, command="1+2")) == false
      @test_throws GatewayClosedError receive(gw)
      @test_throws GatewayClosedError request(shell, ShellExecReq(command="1+2"))
      @test_throws GatewayClosedError agentforservice(gw, "org.arl.fjage.shell.Services.SHELL")
    end

  end

finally
  # stop fjåge
  println("Stopping fjåge...")
  kill(master)
end

include("container_tests.jl")
include("link_tests.jl")

@states COROUTINE_TEST_IDLE

@fsm struct CoroutineTestFSM
  initialstate = COROUTINE_TEST_IDLE
  events::Int = 0
end

Fjage.onevent(a::Agent, b::CoroutineTestFSM, state, event) = (b.events += 1)
Fjage.onevent(a::Agent, b::CoroutineTestFSM, state, event::CoroutineBehavior) = delay(event, 100)

@testset "CoroutineBehavior" begin

  c = Container()
  start(c)

  @agent struct MyAgent end
  a = MyAgent()
  add(c, a)

  @testset "delay" begin
    # test that delay indeed delays for at least as long as promised
    dt = 100
    t = zeros(Int, 10)
    cond = Threads.Condition()
    b = CoroutineBehavior() do a, b
      for i in eachindex(t)
        t[i] = Fjage.nanotime(a) ÷ 1_000_000
        delay(b, dt)
      end
      lock(() -> notify(cond), cond)
    end
    add(a, b)
    lock(() -> wait(cond), cond)

    @test done(b)
    @test all(diff(t) .>= dt)
    @test !(b in a._behaviors)
  end

  @testset "stop" begin
    # test that CoroutineBehaviors can be stopped during delays
    flag = false
    b = CoroutineBehavior() do a, b
      delay(b, 1000)
      flag = true
    end
    add(a,b)
    stop(b)
    sleep(0.1)
    @test !flag
    @test done(b)
    @test !(b in a._behaviors)
  end

  @testset "lock" begin
    # test that CoroutineBehaviors lock the agent while they are running
    dt = 1000
    t0 = Fjage.nanotime(a) ÷ 1_000_000
    t1 = -1
    add(a, CoroutineBehavior((a,b) -> sleep(dt*1e-3)))
    add(a, OneShotBehavior((a,b) -> t1 = Fjage.nanotime(a) ÷ 1_000_000))
    sleep(0.5 + dt*1e-3)
    @test t1 - t0 > dt
  end

  @testset "trigger" begin
    # test that a CoroutineBehavior can trigger an FSM event without blocking forever
    fsm = CoroutineTestFSM()
    add(a, fsm)
    result = Channel{Symbol}(1)
    b = CoroutineBehavior() do a, b
      delay(b, 100)
      trigger!(fsm, :event)
      put!(result, :triggered)
    end
    add(a, b)
    timedwait(() -> isready(result), 5.0)
    @test isready(result)
    @test fsm.events == 1
    timedwait(() -> done(b), 5.0)
    @test done(b)
    stop(fsm)
  end

  @testset "finally" begin
    # test that finally blocks run when a CoroutineBehavior is stopped during a delay
    started = Channel{Nothing}(1)
    cleaned = Channel{Nothing}(1)
    flag = false
    b = CoroutineBehavior() do a, b
      try
        put!(started, nothing)
        delay(b, 10000)
        flag = true
      finally
        put!(cleaned, nothing)
      end
    end
    add(a, b)
    timedwait(() -> isready(started), 5.0)
    stop(b)
    timedwait(() -> isready(cleaned) && !(b in a._behaviors), 5.0)
    @test isready(cleaned)
    @test !flag
    @test done(b)
    @test !(b in a._behaviors)
    locked = trylock(a._lock)
    @test locked
    locked && unlock(a._lock)
  end

  @testset "wrong task" begin
    # test that delay throws when called from outside the behavior's action
    b = CoroutineBehavior((a, b) -> delay(b, 1000))
    @test_throws ArgumentError delay(b, 100)
    add(a, b)
    timedwait(() -> isblocked(b), 5.0)
    @test_throws ArgumentError delay(b, 100)
    @test fetch(@async try delay(b, 100) catch ex; ex end) isa ArgumentError
    stop(b)
  end

  @testset "interrupt" begin
    # test that a stopped CoroutineBehavior is ended by a FjageInterruptException
    started = Channel{Nothing}(1)
    caught = Channel{Any}(1)
    b = CoroutineBehavior() do a, b
      try
        put!(started, nothing)
        delay(b, 10000)
      catch ex
        put!(caught, ex)
        rethrow()
      end
    end
    @test_logs begin
      add(a, b)
      timedwait(() -> isready(started), 5.0)
      stop(b)
      timedwait(() -> isready(caught) && !(b in a._behaviors), 5.0)
    end
    @test isready(caught)
    @test take!(caught) isa FjageInterruptException
    @test done(b)
    @test !(b in a._behaviors)
  end

  @testset "swallowed interrupt" begin
    # test that a CoroutineBehavior that delays after it is stopped is reported once
    started = Channel{Nothing}(1)
    caught = Any[]
    b = CoroutineBehavior() do a, b
      put!(started, nothing)
      for _ in 1:3
        try
          delay(b, 10000)
        catch ex
          push!(caught, ex)
        end
      end
    end
    @test_logs (:error, r"delay\(\) called after stop\(\)") begin
      add(a, b)
      timedwait(() -> isready(started), 5.0)
      stop(b)
      timedwait(() -> !(b in a._behaviors), 5.0)
    end
    @test length(caught) == 3
    @test all(ex -> ex isa FjageInterruptException, caught)
    @test done(b)
    @test !(b in a._behaviors)
    locked = trylock(a._lock)
    @test locked
    locked && unlock(a._lock)
  end

  @testset "event handler" begin
    # test that delay throws when called from an FSM event handler
    fsm = CoroutineTestFSM()
    add(a, fsm)
    result = Channel{Any}(1)
    b = CoroutineBehavior() do a, b
      try
        trigger!(fsm, b)
        put!(result, nothing)
      catch ex
        put!(result, ex)
      end
      delay(b, 100)
      trigger!(fsm, :event)
    end
    add(a, b)
    timedwait(() -> isready(result), 5.0)
    @test isready(result)
    @test take!(result) isa ArgumentError
    timedwait(() -> done(b), 5.0)
    @test done(b)
    @test fsm.events == 1
    stop(fsm)
  end

  @testset "kill" begin
    # test that an error in a finally block is logged when the agent is killed during a delay
    doomed = MyAgent()
    add(c, doomed)
    started = Channel{Nothing}(1)
    b = CoroutineBehavior() do a, b
      try
        put!(started, nothing)
        delay(b, 10000)
      finally
        error("cleanup failed")
      end
    end
    @test_logs (:error, r"cleanup failed") begin
      add(doomed, b)
      timedwait(() -> isready(started), 5.0)
      kill(c, doomed)
      timedwait(() -> b.agent === nothing, 5.0)
    end
    @test done(b)
    @test b.agent === nothing
    @test b.task === nothing
  end

end

Base.@kwdef mutable struct RegisteredNtf <: Message
  value::Float64 = 0.0
  messageID::String = string(Fjage.uuid4())
  performative::Symbol = Performative.INFORM
  sender::Union{AgentID,Nothing} = nothing
  recipient::Union{AgentID,Nothing} = nothing
  inReplyTo::Union{String,Nothing} = nothing
  sentAt::Int64 = 0
end

Base.@kwdef mutable struct RegisteredNtf2 <: Message
  messageID::String = string(Fjage.uuid4())
  performative::Symbol = Performative.INFORM
  sender::Union{AgentID,Nothing} = nothing
  recipient::Union{AgentID,Nothing} = nothing
  inReplyTo::Union{String,Nothing} = nothing
  sentAt::Int64 = 0
end

@testset "registermessage" begin

  @test_throws ArgumentError registermessage("org.arl.fjage.test.AbstractNtf", Message)

  T = registermessage("org.arl.fjage.test.RegisteredNtf", RegisteredNtf)
  @test T === RegisteredNtf
  @test classname(RegisteredNtf) == "org.arl.fjage.test.RegisteredNtf"
  @test classname(RegisteredNtf()) == "org.arl.fjage.test.RegisteredNtf"
  @test Fjage._messageclass_lookup("org.arl.fjage.test.RegisteredNtf") === RegisteredNtf

  # serialization uses the registered class name
  clazz, data = Fjage._prepare(RegisteredNtf(value=2.5))
  @test clazz == "org.arl.fjage.test.RegisteredNtf"
  @test data[:value] == 2.5

  # deserialization creates an instance of the registered type
  msg = Fjage._inflate(Fjage.JSON.parse("""
    {
      "clazz": "org.arl.fjage.test.RegisteredNtf",
      "data": { "value": 3.5, "msgID": "abc", "perf": "INFORM", "sender": "A", "recipient": "B" }
    }"""))
  @test msg isa RegisteredNtf
  @test msg.value == 3.5
  @test msg.messageID == "abc"
  @test msg.sender == AgentID("A")

  # unregistered classes fall back to a GenericMessage retaining the class name
  msg = Fjage._inflate(Fjage.JSON.parse("""
    {
      "clazz": "org.arl.fjage.test.UnregisteredNtf",
      "data": { "value": 3.5, "msgID": "abc", "perf": "INFORM" }
    }"""))
  @test msg isa GenericMessage
  @test classname(msg) == "org.arl.fjage.test.UnregisteredNtf"
  @test msg.value == 3.5

  # registermessages() rebuilds the registry, including explicitly registered types
  delete!(Fjage._messageclasses, "org.arl.fjage.test.RegisteredNtf")
  Fjage.registermessages()
  @test Fjage._messageclass_lookup("org.arl.fjage.test.RegisteredNtf") === RegisteredNtf

  # re-registering under the same name with a different type warns and replaces
  @test_logs (:warn, r"already registered") registermessage("org.arl.fjage.test.RegisteredNtf", RegisteredNtf2)
  @test Fjage._messageclass_lookup("org.arl.fjage.test.RegisteredNtf") === RegisteredNtf2
  @test_logs (:warn, r"already registered") registermessage("org.arl.fjage.test.RegisteredNtf", RegisteredNtf)

end

@testset "clone(::Message)" begin

  original = GenericMessage()
  original.data = [1,2,3]
  cloned = clone(original)

  @test classname(cloned) == classname(original)
  @test typeof(cloned) == typeof(original)
  @test cloned.messageID != original.messageID
  @test cloned.data == original.data
  @test cloned.data !== original.data

end

@testset "add(::Agent, ::Behavior) from multiple threads" begin

  @agent struct ThreadedAddAgent end
  c = Container()
  a = ThreadedAddAgent()
  add(c, "a", a)
  start(c)
  sleep(0.5)
  before = Set(Fjage._behaviors_snapshot(a))
  n = 5000
  count = Threads.Atomic{Int}(0)
  @sync for _ in 1:4*Threads.nthreads()
    Threads.@spawn for _ in 1:n
      add(a, OneShotBehavior((a, b) -> Threads.atomic_add!(count, 1)))
    end
  end
  sleep(2)
  @test count[] == 4 * Threads.nthreads() * n
  @test Set(Fjage._behaviors_snapshot(a)) == before
  shutdown(c)

end

@testset "Gateway stops when the server closes the connection" begin
  server = Sockets.listen(Sockets.IPv4(127, 0, 0, 1), 0)
  port = Int(Sockets.getsockname(server)[2])
  @async begin
    sock = Sockets.accept(server)
    last = Ref(time())
    @async while isopen(sock) && !eof(sock)
      readline(sock)  # read everything, so that closing ends the connection cleanly
      last[] = time()
    end
    while time() - last[] < 1.0   # close once the gateway has gone idle
      sleep(0.1)
    end
    close(sock)
  end
  # on its own thread, so a gateway that spins instead of stopping fails the test rather than hanging it
  gw = fetch(Threads.@spawn Gateway("127.0.0.1", port; reconnect=false))
  @test timedwait(() -> !isopen(gw.link.sock), 5.0) === :ok
  @test_throws GatewayClosedError receive(gw)
  close(server)
end

@testset "Gateway reconnects after the server closes the connection" begin
  server = Sockets.listen(Sockets.IPv4(127, 0, 0, 1), 0)
  port = Int(Sockets.getsockname(server)[2])
  accepted = Threads.Atomic{Int}(0)
  @async while isopen(server)
    sock = try Sockets.accept(server) catch; break end
    Threads.atomic_add!(accepted, 1)
    @async while isopen(sock) && !eof(sock)
      readline(sock)
    end
    if accepted[] == 1
      sleep(1.0)
      close(sock)
    end
  end
  gw = fetch(Threads.@spawn Gateway("127.0.0.1", port))
  @test timedwait(() -> accepted[] >= 2, 10.0) === :ok
  close(gw)
  close(server)
end
