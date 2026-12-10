export Services, ShellExecReq, GetFileReq, GetFileRsp, PutFileReq, DeleteFileReq

"List of fjåge services."
module Services
  const SHELL = "org.arl.fjage.shell.Services.SHELL"
end

"Shell command execution request message."
@message "org.arl.fjage.shell.ShellExecReq" struct ShellExecReq
  command::Union{String,Nothing} = nothing
  ans::Bool = false
end

"Request to read a file or directory, or a part of a file."
@message "org.arl.fjage.shell.GetFileReq" struct GetFileReq
  filename::Union{String,Nothing} = nothing
  offset::Int64 = 0
  length::Int64 = 0
end

"Response to a `GetFileReq`, with the contents of the file or directory."
@message "org.arl.fjage.shell.GetFileRsp" struct GetFileRsp
  filename::Union{String,Nothing} = nothing
  offset::Int64 = 0
  contents::Union{Vector{UInt8},Nothing} = nothing
  directory::Bool = false
end

"Request to write contents to a file, or a part of a file."
@message "org.arl.fjage.shell.PutFileReq" struct PutFileReq
  filename::Union{String,Nothing} = nothing
  contents::Union{Vector{UInt8},Nothing} = nothing
  offset::Int64 = 0
end

"Request to delete a file."
@message "org.arl.fjage.shell.DeleteFileReq" struct DeleteFileReq
  filename::Union{String,Nothing} = nothing
end
