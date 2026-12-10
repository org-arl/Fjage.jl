using Fjage

include("uv_readcb.jl")

function (@main)(args::Vector{String})::Cint
  gw = Gateway{Tuple{GetFileRsp,BareMessage,ParameterRsp}}(isempty(args) ? "localhost" : args[1], 5081)
  shell = agentforservice(gw, Services.SHELL)
  if shell === nothing
    println(Core.stdout, "no shell agent")
    close(gw)
    return 1
  end
  req = ShellExecReq(recipient=shell, command="ps")
  rsp = request(gw, req, Union{GetFileRsp,BareMessage}, 1000)
  if rsp isa BareMessage
    println(Core.stdout, "shell reply: ", String(rsp.performative))
  elseif rsp isa GetFileRsp
    println(Core.stdout, "file response")
  else
    println(Core.stdout, "no response")
  end
  listing = request(gw, GetFileReq(recipient=shell, filename="."), Union{GetFileRsp,BareMessage}, 1000)
  if listing isa GetFileRsp
    bytes = listing.contents
    println(Core.stdout, "listing: directory=", listing.directory, " bytes=", bytes === nothing ? 0 : length(bytes))
  elseif listing isa BareMessage
    println(Core.stdout, "listing reply: ", String(listing.performative))
  else
    println(Core.stdout, "no listing")
  end
  param = request(gw, ParameterReq(recipient=shell, param="language"), ParameterRsp, 1000)
  if param === nothing
    println(Core.stdout, "no parameter response")
  else
    value = param.value
    println(Core.stdout, "language: ", value isa String ? value : "not a string")
  end
  ntf = receive(gw, GetFileRsp, 100)
  ntf === nothing || println(Core.stdout, ntf.offset)
  close(gw)
  0
end
