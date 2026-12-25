# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./resource_context"

# The proxy dial is a real Redis connection even though it uses a raw socket.
class RedisProxy
  private def pump(client : TCPSocket) : Nil
    SpecResourceContext.guard_redis!
    previous_def
  end

  private def relay(from : TCPSocket, to : TCPSocket) : Nil
    SpecResourceContext.guard_redis!
    previous_def
  end
end
