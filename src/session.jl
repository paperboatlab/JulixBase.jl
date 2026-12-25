# `clear()` and `clc()` are Julix's: a statement of its own at the top level, which Julix does itself (the session
# starts afresh, the REPL empties). Here they do nothing, so a script that says them runs in plain Julia too.

"""
    clear()

In Julix, `clear()` on a line of its own starts the session afresh: no variables. The figures stay. Julix does that
itself; called any other way, and in Julia without Julix, it does nothing.
"""
clear() = nothing

"""
    clc()

In Julix, `clc()` on a line of its own empties the REPL. Julix does that itself; called any other way, and in Julia
without Julix, it does nothing.
"""
clc() = nothing
