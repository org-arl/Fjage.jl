# Errors

Gateways and slave containers report failures with the error types below. All of
them are subtypes of `FjageError`, so a single `catch` clause can handle them:

```julia
try
  shell = agentforservice(gw, "org.arl.fjage.shell.Services.SHELL")
catch ex
  ex isa FjageError || rethrow()
  @warn "Unable to find the shell agent" ex
end
```

A timeout in `receive()` or `request()` is not an error. These functions return
`nothing` when no message arrives in time.

## API

```@autodocs
Modules = [Fjage]
Pages   = ["errors.jl"]
```
