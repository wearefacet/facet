# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "atomic"
require "log"
require "mutex"
require "../lsn"

module Facet
  module Database
    # Tracks how far a read replica has replayed, so a read that carries a
    # minimum LSN can wait for (or bypass) a lagging replica — and owns the
    # per-entry circuit breaker that moves reads off a dead or lagging
    # replica and back onto it.
    #
    # One `ReplicaWatermark` serves one database entry. A single fiber polls
    # the replica on a dedicated single-connection pool (never a request-pool
    # connection) every `poll_interval` while the replica is healthy, backing
    # off to `trip_poll_interval` while it is tripped, recording:
    #
    # - the replay position (`pg_last_wal_replay_lsn()`), an `Atomic(UInt64)`;
    # - the monotonic time of the last successful poll, an `Atomic(Int64)`;
    # - the breaker state (`closed` / `open`), an `Atomic(Bool)`.
    #
    # When the RO URL no longer points at a standby (a failover promoted it),
    # `pg_is_in_recovery()` is false and the watermark becomes "infinitely
    # fresh" — every read is served, since the "replica" is now a primary.
    #
    # ## The breaker
    #
    # The breaker **trips** (reads leave the replica) after `trip_after`
    # failed polls in a row, or when a successful poll measures a lag above
    # `trip_lag_bytes` for at least `trip_lag_sustained`. A single lag sample
    # does not trip it, so a brief replication spike does not move reads. It
    # **recovers** after `recover_after` successful polls in a row, each with
    # a lag at or under `recover_lag_bytes`. The gap between the two ceilings
    # keeps the breaker from flapping: a lag between them neither trips nor
    # recovers. A request that fails to check a connection out of the read
    # pool also trips it at once (`trip`) — no statement ran, so the request
    # safely retries on the primary.
    #
    # On a trip the watermark calls its `on_trip` hook once, so the entry can
    # discard the read pool's idle connections (they point at a dead or
    # demoted host). On recovery it calls `on_recover`.
    #
    # `wait_for` blocks on a per-waiter channel, released by a poll that
    # reaches the waiter's minimum. It never busy-loops. `healthy?` turns
    # false when the breaker is open — the router then sends every read to
    # the primary.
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
      # Breaker state. Closed = reads may go to the replica.
      @open = Atomic(Bool).new(false)
      # Consecutive failed polls (breaker trips at `trip_after`), and
      # consecutive healthy polls (breaker recovers at `recover_after`).
      @consecutive_failures = 0
      @consecutive_healthy = 0
      # Monotonic ms when the current run above the trip lag ceiling started,
      # or nil when the last poll was at or under it.
      @lag_over_since_ms : Int64? = nil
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
      # to measure replication lag (`lag_bytes`). Absent — no lag gauge and no
      # lag trip: the breaker only follows poll failures.
      #
      # `on_trip` / `on_recover` run once per breaker transition — the entry
      # uses `on_trip` to discard the read pool's idle connections.
      def initialize(
        @pool : DB::Database?,
        @poll_interval : Time::Span,
        @stale_after : Time::Span,
        @primary_pool : DB::Database? = nil,
        @trip_poll_interval : Time::Span = 10.seconds,
        @trip_after : Int32 = 2,
        @recover_after : Int32 = 3,
        @trip_lag_bytes : UInt64? = nil,
        @recover_lag_bytes : UInt64? = nil,
        @trip_lag_sustained : Time::Span = 1.second,
        @on_trip : Proc(Nil)? = nil,
        @on_recover : Proc(Nil)? = nil,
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

      # True when the breaker is closed and the last successful poll is
      # newer than `stale_after`. A read goes to the replica only when this
      # is true.
      def healthy? : Bool
        return false if @open.get
        now_ms - @last_ok_ms.get < @stale_after.total_milliseconds.to_i64
      end

      # True while the breaker is tripped.
      def tripped? : Bool
        @open.get
      end

      # Trips the breaker at once — a request that could not check a
      # connection out of the read pool calls this. Idempotent; the poll
      # fiber alone recovers the breaker.
      def trip(reason : String = "checkout") : Nil
        open_breaker(reason)
      end

      # Marks the watermark unhealthy until the next successful poll — used
      # when an RO checkout fails and the entry has no breaker-aware path.
      # Kept for the pre-breaker call shape.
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
      # measures the lag, updates the watermark and the breaker, and
      # releases caught-up waiters. Public so specs can drive it without the
      # fiber. Returns true on success.
      def poll_once : Bool
        in_recovery, replay = fetch_position
        value = if in_recovery
                  replay.try { |text| LSN.parse?(text).try(&.value) } || 0_u64
                else
                  INFINITE
                end
        @lsn.set(value)
        @last_ok_ms.set(now_ms)
        lag = in_recovery ? measure_lag(value) : 0_u64
        record_success(lag)
        release(value)
        true
      rescue ex : Exception
        log_poll_error(ex)
        record_failure(ex)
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
      # watermark stays healthy, only the gauge goes stale. Returns the lag
      # in bytes (`0` when it could not be measured).
      private def measure_lag(replay : UInt64) : UInt64
        return 0_u64 unless primary_configured?
        raw = fetch_primary_lsn
        return 0_u64 unless primary = LSN.parse?(raw)
        lag = primary.value > replay ? primary.value - replay : 0_u64
        @lag_bytes.set(lag)
        lag
      rescue ex : Exception
        Log.debug(exception: ex) { "replica lag sample failed" }
        0_u64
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

      # The breaker counts one successful poll. A lag above the trip ceiling
      # starts or continues a sustained-lag run; only a run that lasts
      # `trip_lag_sustained` trips the breaker. A lag at or under the recover
      # ceiling counts toward recovery; a lag between the ceilings resets the
      # recovery run without tripping.
      private def record_success(lag : UInt64) : Nil
        @consecutive_failures = 0
        if trip_ceiling = trip_lag_ceiling
          if lag > trip_ceiling
            @consecutive_healthy = 0
            trip_on_sustained_lag
            return
          end
          @lag_over_since_ms = nil
        end
        if ceiling = @recover_lag_bytes
          if lag > ceiling
            @consecutive_healthy = 0
            return
          end
        end
        @consecutive_healthy += 1
        return unless @open.get
        close_breaker if @consecutive_healthy >= @recover_after
      end

      # A caller that sets only a recover ceiling keeps the pre-hysteresis
      # behaviour: that ceiling is also the trip ceiling.
      private def trip_lag_ceiling : UInt64?
        @trip_lag_bytes || @recover_lag_bytes
      end

      # Trips the breaker when the lag stayed above the trip ceiling for at
      # least `trip_lag_sustained`. A shorter run leaves the breaker closed.
      private def trip_on_sustained_lag : Nil
        now = now_ms
        since = @lag_over_since_ms
        if since.nil?
          @lag_over_since_ms = now
          since = now
        end
        return if now - since < @trip_lag_sustained.total_milliseconds.to_i64
        open_breaker("lag")
      end

      # The breaker counts one failed poll: it trips after `trip_after` in a
      # row.
      private def record_failure(ex : Exception) : Nil
        @consecutive_healthy = 0
        @lag_over_since_ms = nil
        @consecutive_failures += 1
        open_breaker(ex.class.name) if @consecutive_failures >= @trip_after
      end

      # Trips the breaker once. A lag trip uses its own ceiling check in
      # `record_success`; this guards the failure and checkout paths.
      private def open_breaker(reason : String) : Nil
        _, won = @open.compare_and_set(false, true)
        return unless won
        Log.warn { {event: "replica_breaker_tripped", reason: reason, lag_bytes: @lag_bytes.get} }
        @on_trip.try(&.call)
      rescue ex : Exception
        Log.warn(exception: ex) { "replica breaker on_trip hook failed" }
      end

      # Closes the breaker once, after a recovery run of healthy polls.
      private def close_breaker : Nil
        _, won = @open.compare_and_set(true, false)
        return unless won
        @consecutive_healthy = 0
        @lag_over_since_ms = nil
        Log.info { {event: "replica_breaker_recovered", lag_bytes: @lag_bytes.get} }
        @on_recover.try(&.call)
      rescue ex : Exception
        Log.warn(exception: ex) { "replica breaker on_recover hook failed" }
      end

      private def run : Nil
        loop do
          poll_once
          interval = @open.get ? @trip_poll_interval : @poll_interval
          select
          when @stop_channel.receive
            return
          when timeout(interval)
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
