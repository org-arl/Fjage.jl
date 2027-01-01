export FjageError, FjageTimeoutError, ParameterUnavailableError, GatewayClosedError
export ConnectionFailedError, ConnectionLostError, ProtocolError, AuthFailureError

"Base type of all errors reported by Fjage."
abstract type FjageError <: Exception end

"A parameter or directory operation got no response within its timeout."
struct FjageTimeoutError <: FjageError
  msg::String
end

"The agent's response does not contain the requested parameter."
struct ParameterUnavailableError <: FjageError
  msg::String
end

"An operation was called on a closed gateway, or was waiting when the gateway closed."
struct GatewayClosedError <: FjageError
  msg::String
end

"The first connection attempt to the master container failed."
struct ConnectionFailedError <: FjageError
  msg::String
end

"An established connection failed, and the operation cannot complete."
struct ConnectionLostError <: FjageError
  msg::String
end

"A response arrived, but was not of the expected type."
struct ProtocolError <: FjageError
  msg::String
end

"The master container denied a request, parameter or directory operation."
struct AuthFailureError <: FjageError
  msg::String
end

Base.showerror(io::IO, ex::FjageError) = print(io, nameof(typeof(ex)), ": ", ex.msg)
