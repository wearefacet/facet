# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Util
    # A bounded hash with absolute TTL expiry and LRU eviction.
    #
    # The caller owns synchronization. In particular, a caller may hold its
    # mutex across a load and the matching `put`, which keeps duplicate loads
    # out of the cache. Reads touch the LRU stamp but never extend the TTL.
    class BoundedCache(K, V)
      private class Entry(V)
        getter value : V
        getter built_at : Time::Instant
        getter weight : Int64
        property last_used : UInt64

        def initialize(
          @value : V,
          @built_at : Time::Instant,
          @weight : Int64,
          @last_used : UInt64,
        )
        end
      end

      getter total_weight : Int64 = 0_i64

      @entries : Hash(K, Entry(V))
      @max_entries : Int32
      @max_weight : Int64?
      @ttl : Proc(Time::Span)?
      @clock : Proc(Time::Instant)
      @sequence : UInt64 = 0_u64

      def initialize(
        max_entries : Int32,
        max_weight : Int64? = nil,
        ttl : Proc(Time::Span)? = nil,
        clock : Proc(Time::Instant) = -> { Time.instant },
      )
        raise ArgumentError.new("max_entries must be positive") unless max_entries > 0
        if max_weight && max_weight <= 0
          raise ArgumentError.new("max_weight must be positive")
        end

        @entries = {} of K => Entry(V)
        @max_entries = max_entries
        @max_weight = max_weight
        @ttl = ttl
        @clock = clock
      end

      def size : Int32
        @entries.size
      end

      # Returns a fresh value and marks it as most recently used. An expired
      # value is removed before the caller loads a replacement.
      def get(key : K) : V?
        entry = @entries[key]?
        return nil unless entry

        if expired?(entry, @clock.call)
          delete(key)
          return nil
        end

        entry.last_used = next_sequence
        entry.value
      end

      # Stores a value and evicts the least recently used entries until both
      # bounds hold. A value over the weight bound is not retained.
      def put(key : K, value : V, weight : Int64 = 1_i64) : Bool
        raise ArgumentError.new("weight cannot be negative") if weight < 0

        delete(key)
        if max_weight = @max_weight
          return false if weight > max_weight
        end

        @entries[key] = Entry(V).new(value, @clock.call, weight, next_sequence)
        @total_weight += weight
        evict_to_capacity
        true
      end

      def delete(key : K) : Nil
        if entry = @entries.delete(key)
          @total_weight -= entry.weight
        end
        nil
      end

      def clear : Nil
        @entries.clear
        @total_weight = 0_i64
        @sequence = 0_u64
        nil
      end

      # Removes every expired entry without reading its key first.
      def sweep_expired : Int32
        ttl = @ttl
        return 0 unless ttl

        span = ttl.call
        return 0 if span <= Time::Span.zero

        now = @clock.call
        expired_keys = @entries.compact_map do |key, entry|
          key if now - entry.built_at > span
        end
        expired_keys.each { |key| delete(key) }
        expired_keys.size
      end

      private def expired?(entry : Entry(V), now : Time::Instant) : Bool
        ttl = @ttl
        return false unless ttl

        span = ttl.call
        return false if span <= Time::Span.zero

        now - entry.built_at > span
      end

      private def evict_to_capacity : Nil
        while capacity_exceeded?
          oldest = @entries.min_by { |_, entry| entry.last_used }
          delete(oldest[0])
        end
        nil
      end

      private def capacity_exceeded? : Bool
        return true if @entries.size > @max_entries
        if max_weight = @max_weight
          return true if @total_weight > max_weight
        end
        false
      end

      private def next_sequence : UInt64
        @sequence += 1
        @sequence
      end
    end
  end
end
