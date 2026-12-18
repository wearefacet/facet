# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "lua"

# Keeps Crystal closure environments alive for as long as their Lua state.
#
# lua.cr's `Lua::Stack#pushclosure` passes a Crystal `Proc`'s closure
# environment (`proc.closure_data`) to Lua as a light userdata upvalue. Lua
# owns the pointer, but Crystal's GC cannot scan Lua memory: once the
# registering `Proc` leaves the Crystal stack, the environment is collected
# while Lua still calls it. The next script call then reads freed memory.
#
# Roots are keyed by the raw `LibLua::State`, not by a `Lua::Stack` object:
# lua.cr wraps the same state in throwaway `Lua::Stack` objects inside
# callbacks (`function`, `__call`, `__index`, `__newindex`), and a per-Stack
# array would drop closures pushed through those wrappers. Closing the state
# drops its roots.
module Facet::Lua::ClosureRoots
  @@mutex = Mutex.new
  @@roots = Hash(LibLua::State, Array(Void*)).new

  def self.retain(state : LibLua::State, closure_data : Void*) : Nil
    @@mutex.synchronize do
      (@@roots[state] ||= [] of Void*) << closure_data
    end
  end

  def self.clear(state : LibLua::State) : Nil
    @@mutex.synchronize { @@roots.delete(state) }
  end
end

class Lua::Stack
  def pushclosure(proc : Proc)
    Facet::Lua::ClosureRoots.retain(@state, proc.closure_data) if proc.closure?
    super
  end

  def close
    previous_def
  ensure
    Facet::Lua::ClosureRoots.clear(@state)
  end
end
