# tests for using one gateway from several tasks and threads, run against the stand-in
# master container defined in link_tests.jl

@testset "Gateway used from several threads" begin
  server, port = fakemaster() do sock, json, n
    issend(json) || return
    replyto(sock, json, "org.arl.fjage.Message", Dict())
  end
  gw = Gateway("127.0.0.1", port; timeout=5000)
  shell = AgentID("shell")
  nworkers = 4 * Threads.nthreads()
  nrequests = 200
  matched = Threads.Atomic{Int}(0)
  failed = Threads.Atomic{Int}(0)
  workers = map(1:nworkers) do w
    Threads.@spawn for i ∈ 1:nrequests
      try
        req = ShellExecReq(recipient=shell, command="1+2")
        rsp = isodd(i) ? request(gw, req) : (send(gw, req); receive(gw, req, 5000))
        rsp !== nothing && rsp.inReplyTo == req.messageID && Threads.atomic_add!(matched, 1)
        t = topic(gw, "topic-$w")
        subscribe(gw, t)
        receive(gw, msg -> false)
        unsubscribe(gw, t)
      catch
        Threads.atomic_add!(failed, 1)
      end
    end
  end
  @test timedwait(() -> all(istaskdone, workers), 60.0) === :ok
  @test failed[] == 0
  @test matched[] == nworkers * nrequests
  @test isempty(gw.subscriptions)
  @test receive(gw) === nothing
  close(gw)
  close(server)
end
