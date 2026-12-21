# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "mpsc"

# Adds optional bounded production to the pinned MPSC channel. Channels with no
# capacity keep the dependency's original `send` path through `previous_def`.
# The original queue and receiver handshake are shared, so `receive`,
# `receive?`, and `close` need no replacement.
class MPSC::Channel(T)
  getter capacity : Int32?

  def initialize(@capacity : Int32? = nil)
    if capacity = @capacity
      raise ArgumentError.new("Capacity must be positive") if capacity <= 0
    end
  end

  def send(value : T) : Nil
    return previous_def unless @capacity

    raise FullError.new("Channel is full") unless try_send(value)
    nil
  end

  # Adds a value without waiting for capacity. Returns false when full.
  def try_send(value : T) : Bool
    capacity = @capacity
    unless capacity
      send(value)
      return true
    end

    @queue_mutex.synchronize do
      must_be_open!
      return false if @queue.size >= capacity

      @queue << value
      @has_sent = true
      if @waiting
        @waiting = false
        @receive_mutex.unlock
      end
      true
    end
  end

  def size : Int32
    @queue_mutex.synchronize { @queue.size }
  end

  class FullError < Error
  end
end
