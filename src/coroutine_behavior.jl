export CoroutineBehavior

mutable struct CoroutineBehavior <: Behavior
    agent::Union{Nothing,Agent}
    block::Union{Nothing,Threads.Condition}
    timer::Union{Nothing,Timer}
    done::Bool
    priority::Int

    action::Any
    task::Union{Nothing,Task}
end

struct StoppedDuringDelay <: Exception end

"""
    CoroutineBehavior(action)

Create a behavior which allows for explicit interruptions.

The given function `action(a::Agent, b::Behavior)` is called exactly once at the
earliest available opportunity. The behavior may explicitly interrupt itself by
calling `delay(b, millis)`, which immediately blocks the behavior for
`millis` milliseconds. The agent is locked while `action` runs, and unlocked
during each delay.

If the behavior is stopped using `stop(b)`, the delay in progress (or the next
call to `delay`) ends the action: the rest of `action` is skipped, but its
`finally` blocks run.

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
    )
end

function action(b::CoroutineBehavior)
    b.task = current_task()
    try
        _wait_for_restart(b)
        done(b) || _mutex_call(b.action, b.agent, b)
    catch ex
        ex isa StoppedDuringDelay || logerror(b.agent)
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
Instead, it ends the behavior's action by throwing an exception that the
behavior handles, so that `finally` blocks in the action run.

This function may only be called from within the behavior's action, and throws
an `ArgumentError` if called from any other task.
"""
function delay(b::CoroutineBehavior, millis)
    current_task() === b.task || throw(ArgumentError("delay() called outside the action of the CoroutineBehavior"))
    a = b.agent
    block(b, millis)
    unlock(a._lock)
    try
        _wait_for_restart(b)
    finally
        lock(a._lock)
    end
    done(b) && throw(StoppedDuringDelay())
    nothing
end
