# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "atomic"
require "log"
require "mutex"
require "../lsn"

module Facet
  module Database
    # Tracks how far a read replica has replayed, so a read that carries a
    # minimum LSN can wait for (or bypass) a lagging replica.
    #
    # One `ReplicaWatermark` serves one database entry. A single fiber polls
    # the replica on a dedicated single-connection pool (never a request-pool
    # connection) every `poll_interval`, recording:
    #
    # - the replay position (`pg_last_wal_replay_lsn()`), an `Atomic(UInt64)`;
    # - the monotonic time of the last successful poll, an `Atomic(Int64)`.
    #
    # When the RO URL no longer points at a standby (a failover promoted it),
    # `pg_is_in_recovery()` is false and the watermark becomes "infinitely
    # fresh" — every read is served, since the "replica" is now a primary.
    #
    # `wait_for` blocks on a per-waiter channel, released by a poll that
    # reaches the waiter's minimum. It never busy-loops. `healthy?` turns
    # false after `stale_after` without a successful poll — the router then
    # sends every read to the primary.
    #
    # See `doc/backend/read-replica.md`.
    class ReplicaWatermark
      Log = ::Log.for("facet.db.replica")

      # The replay position of a promoted (non-recovering) node: always
      # caught up.
      INFINITE = UInt64::MAX

      # One blocked reader waiting for the replica to reach `min`.
      private record Waiter, min : UInt64, ch : Channel(Nil)

      @lsn = Atomic(UInt64).new(0_u64)
      # Primary minus replica replay position, in bytes, at the last poll
      # (`0` until measured). Feeds `facet_db_replica_lag_bytes`.
      @lag_bytes = Atomic(UInt64).new(0_u64)
      # `Int64::MIN/2` marks "never polled": `healthy?` is false until the
      # first successful poll, without risking an overflow in the subtraction.
      @last_ok_ms = Atomic(Int64).new(Int64::MIN // 2)
      @waiters = [] of Waiter
      @mutex = Mutex.new
      @stop_channel = Channel(Nil).new(1)
      @started = false
      @last_error_log = Time.instant
      # Fixed reference for the monotonic millisecond clock stored in
      # `@last_ok_ms` (an `Atomic` needs an integer).
      @clock_origin = Time.instant

      # `pool` must be a dedicated single-connection pool on the replica URL,
      # not the request read pool: the poller must never take a connection a
      # request is waiting for. A spec subclass that overrides
      # `fetch_position` may pass `nil`.
      #
      # `primary_pool`, when given, is a dedicated single-connection pool on
      # the primary. Each poll reads the primary's current WAL position from it
      # to measure replication lag (`lag_bytes`). Absent — no lag gauge, and no
      # extra query.
      def initialize(
        @pool : DB::Database?,
        @poll_interval : Time::Span,
        @stale_after : Time::Span,
        @primary_pool : DB::Database? = nil,
      )
      end

      # Starts the poll fiber. Idempotent.
      def start : Nil
        return if @started
        @started = true
        spawn(name: "replica-watermark") { run }
      end

      # Stops the poll fiber and closes the dedicated pools. Idempotent.
      def stop : Nil
        return unless @started
        @started = false
        @stop_channel.send(nil)
        @pool.try(&.close)
        @primary_pool.try(&.close)
      rescue
      end

      # True when the last successful poll is newer than `stale_after`.
      def healthy? : Bool
        now_ms - @last_ok_ms.get < @stale_after.total_milliseconds.to_i64
      end

      # Marks the watermark unhealthy until the next successful poll — used
      # when an RO checkout fails, so reads stop trying the replica at once
      # instead of waiting out `stale_after`.
      def mark_unhealthy : Nil
        @last_ok_ms.set(Int64::MIN // 2)
      end

      # The last replay position recorded (0 when never polled, INFINITE
      # when the RO URL points at a primary).
      def replay_lsn : UInt64
        @lsn.get
      end

      # Primary minus replica replay position, in bytes, at the last poll.
      # `0` until the first measurement (or when no primary pool is set, or
      # the replica is a promoted primary). Feeds `facet_db_replica_lag_bytes`.
      def lag_bytes : UInt64
        @lag_bytes.get
      end

      # True when the replica has replayed at least `min`.
      def caught_up?(min : LSN) : Bool
        @lsn.get >= min.value
      end

      # Blocks until the replica reaches `min` or `timeout` elapses.
      # Returns true when caught up (now or after a wait), false on timeout.
      # The caller routes to the primary on false.
      def wait_for(min : LSN, timeout : Time::Span) : Bool
        return true if caught_up?(min)

        waiter = Waiter.new(min.value, Channel(Nil).new(1))
        @mutex.synchronize { @waiters << waiter }
        # A poll may have landed between the first check and the register.
        return true if caught_up?(min)

        select
        when waiter.ch.receive
          true
        when timeout(timeout)
          false
        end
      ensure
        if w = waiter
          @mutex.synchronize { @waiters.delete(w) }
        end
      end

      # Runs one poll turn: reads the recovery state and replay position,
      # updates the watermark, and releases caught-up waiters. Public so
      # specs can drive it without the fiber. Returns true on success.
      def poll_once : Bool
        in_recovery, replay = fetch_position
        value = if in_recovery
                  replay.try { |text| LSN.parse?(text).try(&.value) } || 0_u64
                else
                  INFINITE
                end
        @lsn.set(value)
        @last_ok_ms.set(now_ms)
        measure_lag(value) if in_recovery
        release(value)
        true
      rescue ex : Exception
        log_poll_error(ex)
        false
      end

      # Reads `(in_recovery, replay_lsn)` from the replica. Overridable so a
      # spec can drive the poll without a real standby.
      protected def fetch_position : {Bool, String?}
        pool = @pool || raise "ReplicaWatermark: no pool and fetch_position not overridden"
        pool.query_one(
          "SELECT pg_is_in_recovery(), pg_last_wal_replay_lsn()::text",
          as: {Bool, String?},
        )
      end

      # Reads the primary's current WAL position and stores the lag against
      # the replica's `replay` value. A lag read failure is non-fatal: the
      # watermark stays healthy, only the gauge goes stale.
      private def measure_lag(replay : UInt64) : Nil
        return unless primary_configured?
        raw = fetch_primary_lsn
        return unless primary = LSN.parse?(raw)
        lag = primary.value > replay ? primary.value - replay : 0_u64
        @lag_bytes.set(lag)
      rescue ex : Exception
        Log.debug(exception: ex) { "replica lag sample failed" }
      end

      # True when a primary position can be sampled. Overridable so a spec can
      # drive the lag without a real primary pool.
      protected def primary_configured? : Bool
        !@primary_pool.nil?
      end

      # The primary's current WAL position. Overridable so a spec can drive
      # the lag without a real primary.
      protected def fetch_primary_lsn : String?
        pool = @primary_pool || raise "ReplicaWatermark: no primary pool"
        pool.query_one("SELECT pg_current_wal_lsn()::text", as: String)
      end

      private def run : Nil
        loop do
          poll_once
          select
          when @stop_channel.receive
            return
          when timeout(@poll_interval)
          end
        end
      end

      # Releases every waiter whose minimum the new position reaches. A
      # buffered channel means a release never blocks the poller.
      private def release(value : UInt64) : Nil
        @mutex.synchronize do
          @waiters.reject! do |w|
            next false if w.min > value
            w.ch.send(nil)
            true
          end
        end
      end

      private def now_ms : Int64
        (Time.instant - @clock_origin).total_milliseconds.to_i64
      end

      # At most one WARN every ten seconds — a replica down for an hour must
      # not flood the log.
      private def log_poll_error(ex : Exception) : Nil
        now = Time.instant
        return if now - @last_error_log < 10.seconds
        @last_error_log = now
        Log.warn(exception: ex) { "replica watermark poll failed" }
      end
    end
  end
end
