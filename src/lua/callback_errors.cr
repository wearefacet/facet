# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "lua"

# Turns a Crystal exception raised inside a Lua callback into a Lua error.
#
# lua.cr's `LuaCallable.__call` trampoline invokes the Crystal `Proc` directly.
# An exception thrown there unwinds through Lua's C frames and leaves the Lua
# state inconsistent. Catch it here, push the message, and raise it through
# `lua_error` so `lua_pcall` sees a normal error and the state stays usable.
module LuaCallable
  def self.__call(state : LibLua::State) : Int32
    previous_def
  rescue ex : Exception
    LibLua.pushstring(state, ex.message || ex.class.name)
    LibLua.error(state)
    0
  end
end
