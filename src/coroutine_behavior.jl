export CoroutineBehavior, FjageInterruptException

mutable struct CoroutineBehavior <: Behavior
    agent::Union{Nothing,Agent}
    block::Union{Nothing,Threads.Condition}
    timer::Union{Nothing,Timer}
    done::Bool
    priority::Int

    action::Any
    task::Union{Nothing,Task}
    interrupts::Int
end

"""
    FjageInterruptException()

Thrown by `delay(b, millis)` to end the action of a `CoroutineBehavior` that has
been stopped. It is not an error, and the behavior handles it.

An action that catches exceptions around a call to `delay` must rethrow this
exception, or it carries on running after the behavior is stopped.

# Examples:
```julia
add(a, CoroutineBehavior() do a, b
  try
    delay(b, 500)
    dosomething(a)
  catch ex
    ex isa FjageInterruptException && rethrow()
    @warn "Something went wrong" exception=ex
  end
end)
```
"""
struct FjageInterruptException <: Exception end

"""
    CoroutineBehavior(action)

Create a behavior which allows for explicit interruptions.

The given function `action(a::Agent, b::Behavior)` is called exactly once at the
earliest available opportunity. The behavior may explicitly interrupt itself by
calling `delay(b, millis)`, which immediately blocks the behavior for
`millis` milliseconds. The agent is locked while `action` runs, and unlocked
during each delay.

If the behavior is stopped using `stop(b)`, it ends at the delay in progress, or
at the next call to `delay`. That call throws a `FjageInterruptException`, so the
rest of `action` is skipped, but its `finally` blocks run. An `action` that
catches exceptions around a call to `delay` must rethrow this exception. If
`action` does not call `delay` again, it runs to its end. If the behavior is
stopped before it starts, `action` is never called.

# Examples:
```julia
@agent struct MyAgent end

function Fjage.startup(a::MyAgent)
  add(a, CoroutineBehavior() do a, b
    for ith = ("first", "second", "third")
      println("Pausing for the \$ith time")
      delay(b, 500)
    end
  end)
end
```
"""
function CoroutineBehavior(action)
    return CoroutineBehavior(
        nothing, # agent
        nothing, # block
        nothing, # timer
        false,   # done
        0,       # priority
        action,  # action
        nothing, # task
        0,       # interrupts
    )
end

function action(b::CoroutineBehavior)
    b.task = current_task()
    b.interrupts = 0
    try
        _wait_for_restart(b)
        done(b) || _mutex_call(b.action, b.agent, b)
    catch ex
        ex isa FjageInterruptException || reconnect(container(b.agent), ex) || logerror(b.agent)
    end
    b.done = true
    b.task = nothing
    _remove_behavior!(b.agent, b)
    b.agent = nothing
end

"""
    delay(b::CoroutineBehavior, millis)

Block the behavior for `millis` milliseconds.

Unlike `block()`, this function blocks immediately and only resumes once the
block has expired or the behavior is restarted using `restart(b)`. Unlike
`Base.sleep()`, this function releases the lock on the behavior's agent while
it waits, and takes the lock again before it returns.

If the behavior is stopped using `stop(b)`, this function does not return.
Instead, it ends the behavior's action by throwing a `FjageInterruptException`
that the behavior handles, so that `finally` blocks in the action run. Once the
behavior is stopped, every call to this function throws, including in a `finally`
block. The first call that throws is meant to end the action. If the action calls
this function again after that, an error is logged.

This function may only be called from within the behavior's action. It throws an
`ArgumentError` if called from any other task, or from an event handler of a
`FSMBehavior` that the action called using `trigger!`.
"""
function delay(b::CoroutineBehavior, millis)
    current_task() === b.task || throw(ArgumentError("delay() called outside the action of the CoroutineBehavior"))
    _handling_event() && throw(ArgumentError("delay() called from an event handler of a FSMBehavior"))
    done(b) && _interrupt(b, "delay()")
    a = b.agent
    block(b, millis)
    unlock(a._lock)
    try
        _wait_for_restart(b)
    finally
        lock(a._lock)
    end
    done(b) && _interrupt(b, "delay()")
    nothing
end

function _interrupt(b, caller)
    b.interrupts += 1
    if b.interrupts == 2
        @error "[$(b.agent)] $(caller) called after stop(); rethrow FjageInterruptException, and do not wait during cleanup"
    end
    throw(FjageInterruptException())
end
