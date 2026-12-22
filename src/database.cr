# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "pg"
require "opentelemetry"
require "./fiber_state"
require "./lsn"
require "./database/cluster_config"
require "./database/wire_guard"
require "./database/replica_watermark"
require "./metrics"
require "./error"
require "./write_limiter"
require "./event/publisher"

module Facet
  # Centralised database connection management.
  #
  # Provides the connection pools (`init` / `close`) and three access
  # patterns: `with_connection` for a pinned pooled connection,
  # `with_db` as its read-path alias, and `with_transaction` for atomic
  # operations on top of a pinned connection.
  #
  # ## Modes and the route table
  #
  # Every entry point names its mode explicitly: `with_db(:read_only)` for
  # read-shaped paths, `with_db(:read_write)` (the default) for writes.
  # A `Mode` is an enum — no symbol overloads, a typo fails to compile.
  #
  # `init` builds the route table from the optional `database.cluster`
  # config: one entry per physical database, each holding the resources
  # (domain ids, `$tags`, or `*`) it serves. Resolution is a function of
  # the resource alone: the resource picks the entry, the mode picks the
  # pool inside it — the `replica:` pool when defined, else an enforced
  # pool at the primary URL (`SET default_transaction_read_only = on`).
  # An absent `cluster:` section gives one unnamed database from
  # `DATABASE_URL`, no separate ro pool, no enforcement — the back-compat
  # shape. Entries that share a URL keep separate pools.
  #
  # When a `replica:` URL differs from the entry URL and its circuit breaker
  # trips, reads move to a lazily-opened read-only fallback pool at the
  # primary URL — the degraded one-instance mode. See
  # `doc/backend/read-replica.md` → Circuit breaker.
  #
  # ## Fiber-local connection pinning
  #
  # `with_connection` checks out a connection from the resolved pool and
  # pins it to the current fiber — one slot per mode (`Fiber#db_ro` /
  # `Fiber#db_rw`). The reuse contract:
  #
  # | State on the fiber | Requested | Result |
  # | --- | --- | --- |
  # | no pins | `ro` | check out from the resolved route pool, pin ro |
  # | no pins | `rw` | check out from the resolved route pool, pin rw |
  # | `ro` pinned | `ro` | reuse the ro pin |
  # | `ro` pinned | `rw` | check out from the rw route pool, pin rw |
  # | `rw` pinned | `ro` | reuse the rw pin — no checkout |
  # | `rw` pinned | `rw` | reuse the rw pin |
  #
  # On block exit a frame releases only a pin it checked out itself; the
  # other slot stays pinned for the outer frame. The resource label is
  # consulted only at checkout — a reused pin ignores the inner resource
  # label, so a request never hops hosts mid-scope.
  #
  # This is what makes transactions actually atomic: `BEGIN`, the `INSERT`,
  # and the `SELECT` that follows all run on the same backend connection,
  # so the read sees the uncommitted write.
  #
  # Background fibers (e.g. the DDL fibers spawned by `Index::Manager.sync`)
  # start with empty slots and check out their own connections, so they
  # never interfere with the request fiber's pins.
  #
  # ## Transaction nesting
  #
  # `with_transaction` uses PG savepoints when called inside an existing
  # transaction block on the same connection (per-connection depth in
  # `Fiber#txn_depths` — two pins can hold two connections on one fiber,
  # and the explicit `with_transaction(db)` form can receive a raw,
  # unpinned connection). Nested calls roll back to the savepoint rather
  # than aborting the outer transaction.
  #
  # ## Session hooks
  #
  # Session settings go through connection hooks, never through URL
  # `options` (crystal-pg 0.30 silently drops that parameter). Hook order
  # on every pool: UTC pin → statement timeout → per-pool extras
  # (read-only enforcement on ro pools) → the shared list registered via
  # `setup_connection`.
  #
  # ## Singleton lifecycle
  #
  # Call `Database.init` once at startup to open the pools; call
  # `Database.close` on shutdown to close every pool.
  module Database
    # Raised when PostgreSQL answers the outermost `COMMIT` with `ROLLBACK`:
    # the transaction is already aborted, so the block's value describes
    # writes that did not land.
    class TransactionNotCommitted < ::Exception
    end

    enum Mode
      ReadOnly
      ReadWrite
    end

    # ── Route table and pools ────────────────────────────────────────────

    # One pool of the route table: the pooled connections plus the
    # per-pool hooks (UTC pin, statement timeout, read-only enforcement).
    # `setup_connection` re-composes these with the shared hook list on
    # every registration.
    #
    # `is_read_pool` marks the pool of a true replica. When the breaker trips,
    # `drain` closes the pool's idle connections: they point at a dead or
    # demoted host. The pool stays in place (sizing and hooks untouched) and
    # opens its connections on demand, so a request that still picks the read
    # pool before the next routing decision reconnects instead of reading a
    # dead host through a stale idle connection. The pool is drained at most
    # once per trip.
    private class PoolSlot
      getter pool : DB::Database
      getter database : String
      getter role : String
      getter hooks : Array(Proc(DB::Connection, Nil))
      getter? is_read_pool : Bool

      def initialize(
        @pool : DB::Database,
        @database : String,
        @role : String,
        @hooks : Array(Proc(DB::Connection, Nil)),
        @is_read_pool : Bool = false,
      )
      end

      # Closes every idle connection the pool holds. A connection checked out
      # by a request is not touched; it fails on its own when the host is
      # gone. Idempotent by effect — a second drain finds nothing idle.
      def drain : Nil
        @pool.pool.each_resource(&.close)
      end
    end

    # One configured database entry: the pools that serve it and the
    # resources it holds. `read_only` is the ro pool (the `replica:` pool
    # when defined, else an enforced pool at the primary URL); `nil` only
    # in the back-compat single-pool shape, where ro requests share the
    # primary pool. `watermark` is set only when the `replica:` URL differs
    # from the entry URL — a true replica. A same-URL `replica:` (the test
    # tripwire) keeps `watermark` nil, so routing and LSN capture stay inert.
    #
    # `ro_fallback` is the degraded-mode pool: the primary URL with read-only
    # enforcement, opened lazily (the record cannot be mutated, so the entry
    # is rebuilt once) when the breaker trips. A read that asked for the
    # replica never writes because it landed on the primary.
    private record Entry,
      name : String,
      primary : PoolSlot,
      read_only : PoolSlot?,
      resources : Array(String),
      watermark : ReplicaWatermark? = nil,
      ro_fallback : PoolSlot? = nil,
      primary_url : String? = nil,
      fallback_hooks : Array(Proc(DB::Connection, Nil))? = nil

    @@entries : Array(Entry) = [] of Entry
    @@pool_slots : Array(PoolSlot) = [] of PoolSlot

    # Guards `ensure_read_fallback`: two fibers can observe a nil
    # `ro_fallback` at the same time and both open a pool, leaking the first.
    @@fallback_mutex = Mutex.new

    # Per-connection hooks, run in registration order on every pooled
    # connection of every pool — existing and future. crystal-db's
    # `DB::Database#setup_connection` holds a single proc, so registering
    # through it directly would silently drop earlier hooks. Keeping the
    # list here lets independently registered hooks (the statement timeout
    # from `init`, session tuning from callers) compose instead of
    # overwrite each other. Cleared by `init` so a re-initialized set of
    # pools starts with only the hooks its caller installs.
    @@connection_hooks = [] of Proc(DB::Connection, Nil)

    # Statement timeout (ms) installed by the last `init` call. `nil` means
    # no timeout was requested — the PG default stays in force.
    @@statement_timeout_ms : Int32? = nil

    # Read-replica tuning, installed by the last `init` call. Defaults match
    # the documented defaults (see `Facet::Config::DatabaseConfig`); the
    # server boot passes the config values.
    @@replica_poll_interval : Time::Span = 5.milliseconds
    @@replica_max_wait : Time::Span = 100.milliseconds
    @@replica_stale_after : Time::Span = 2.seconds
    @@replica_trip_poll_interval : Time::Span = 10.seconds
    @@replica_trip_after : Int32 = 2
    @@replica_recover_after : Int32 = 3
    @@replica_trip_lag_bytes : UInt64 = 30_720_000_u64
    @@replica_recover_lag_bytes : UInt64 = 10_240_000_u64
    @@replica_trip_lag_sustained : Time::Span = 1.second
    # Session `tcp_user_timeout` (ms) on true-replica read connections, so a
    # connection already open to a dead node fails fast instead of hanging.
    @@replica_tcp_user_timeout_ms : Int32 = 2000
    # The degraded-mode fallback pool stays small — it serves only the reads
    # that used to go to the replica, and only while the replica is down.
    @@replica_fallback_max_pool : Int32 = 2
    # A short checkout timeout on the fallback pool: a saturated one overflows
    # the read to the primary (see `recover_checkout`) instead of waiting out
    # the driver's 5s default first.
    @@replica_fallback_checkout_timeout_s : Float64 = 0.5

    # Sets the read-replica tuning spans. Called by `init` from the config
    # before the pools open. The trailing arguments default to the code
    # defaults, so the pre-breaker call shape keeps working.
    def self.configure_replica(
      poll_interval : Time::Span,
      max_wait : Time::Span,
      stale_after : Time::Span,
      trip_poll_interval : Time::Span = @@replica_trip_poll_interval,
      trip_after : Int32 = @@replica_trip_after,
      recover_after : Int32 = @@replica_recover_after,
      trip_lag_bytes : UInt64 = @@replica_trip_lag_bytes,
      recover_lag_bytes : UInt64 = @@replica_recover_lag_bytes,
      trip_lag_sustained : Time::Span = @@replica_trip_lag_sustained,
    ) : Nil
      @@replica_poll_interval = poll_interval
      @@replica_max_wait = max_wait
      @@replica_stale_after = stale_after
      @@replica_trip_poll_interval = trip_poll_interval
      @@replica_trip_after = trip_after
      @@replica_recover_after = recover_after
      @@replica_trip_lag_bytes = trip_lag_bytes
      @@replica_recover_lag_bytes = recover_lag_bytes
      @@replica_trip_lag_sustained = trip_lag_sustained
    end

    # Returns the statement timeout (ms) carried by the pools, or `nil`
    # when `init` ran without one.
    def self.statement_timeout_ms : Int32?
      @@statement_timeout_ms
    end

    # Opens the connection pools from the given cluster config, or — when
    # `cluster` is nil — the back-compat single pool from `DATABASE_URL`.
    # Closes any existing pools first. Safe to call multiple times (e.g.
    # after a test worker provisions a new database).
    #
    # Every pool pins the PostgreSQL session `TimeZone` to UTC through a
    # connection hook (`SET TimeZone = 'UTC'`) — session settings never
    # travel through the URL `options` parameter, which crystal-pg drops
    # silently. The codebase stores UTC in every tz-naive `timestamp`
    # column; without an explicit session TimeZone this would rely on the
    # server/role default, which is fragile.
    #
    # When `statement_timeout_ms` is given, every pooled connection of
    # every pool runs `SET statement_timeout = N`. CLI entry points call
    # `init` without a timeout so long migration DDL and reproject workers
    # cannot be cancelled.
    def self.init(cluster : ClusterConfig? = nil, statement_timeout_ms : Int32? = nil) : Nil
      if cluster
        init_cluster(cluster, statement_timeout_ms)
      else
        init(url_from_env, statement_timeout_ms)
      end
    end

    # Opens the pools from a parsed `DatabaseConfig` — the server-boot
    # entry point. Applies the read-replica tuning spans before opening the
    # pools so each entry's watermark is built with the configured cadence.
    def self.init(config : Facet::Config::DatabaseConfig, statement_timeout_ms : Int32? = nil) : Nil
      configure_replica(
        config.replica_poll_interval_ms.milliseconds,
        config.replica_max_wait_ms.milliseconds,
        config.replica_stale_after_ms.milliseconds,
        config.replica_trip_poll_interval_ms.milliseconds,
        config.replica_trip_after,
        config.replica_recover_after,
        config.replica_trip_lag_bytes.to_u64,
        config.replica_recover_lag_bytes.to_u64,
        config.replica_trip_lag_sustained_ms.milliseconds,
      )
      init(config.cluster, statement_timeout_ms.nil? ? config.statement_timeout_ms : statement_timeout_ms)
    end

    # Yields every replica watermark with its database entry name. The
    # metrics route reads them at scrape time to emit the replica gauges
    # (`facet_db_replica_healthy`, `facet_db_replica_lag_bytes`). Empty when
    # no entry has a distinct replica.
    def self.each_replica_watermark(& : (String, ReplicaWatermark) -> Nil) : Nil
      @@entries.each do |entry|
        entry.watermark.try { |wm| yield entry.name, wm }
      end
    end

    # Opens the back-compat single pool at *url* (no separate ro pool, no
    # read-only enforcement). CLI entry points and the absent-`cluster:`
    # path.
    def self.init(url : String, statement_timeout_ms : Int32? = nil) : Nil
      close
      @@statement_timeout_ms = statement_timeout_ms
      @@connection_hooks.clear

      hooks = base_hooks(statement_timeout_ms)
      slot = PoolSlot.new(DB.open(url), "main", "rw", hooks)
      @@pool_slots = [slot]
      @@entries = [Entry.new("main", slot, nil, ["*"])]
      sync_connection_hooks
    end

    # Builds the route table and the pool map from the cluster config: one
    # primary pool per entry, one ro pool per entry (the `replica:` pool
    # when defined, else an enforced pool at the primary URL). Entries that
    # share a URL keep separate pools.
    #
    # A true replica also gets the breaker callbacks (`on_trip` drains the read
    # pool's idle connections; `on_recover` is the log-and-close side) and the
    # inputs the degraded-mode fallback needs to open lazily.
    private def self.init_cluster(cluster : ClusterConfig, statement_timeout_ms : Int32?) : Nil
      close
      @@statement_timeout_ms = statement_timeout_ms
      @@connection_hooks.clear

      slots = [] of PoolSlot
      entries = [] of Entry
      enforcement = Proc(DB::Connection, Nil).new do |conn|
        conn.exec("SET default_transaction_read_only = on")
      end

      cluster.databases.each do |db|
        hooks = base_hooks(statement_timeout_ms)
        primary = PoolSlot.new(
          open_pool(db.url, db.initial_pool_size, db.max_pool_size, db.checkout_timeout_s),
          db.name, "rw", hooks,
        )
        slots << primary

        ro_hooks = hooks + [enforcement]
        replica = db.replica

        ro_slot = if replica && replica.url != db.url
                    # A true replica gets the session bound that fails a
                    # dead-node connection fast, and is marked so a trip can
                    # drain its idle connections.
                    ro_hooks = read_pool_hooks(hooks, enforcement)
                    PoolSlot.new(
                      open_pool(replica.url, replica.initial_pool_size,
                        replica.max_pool_size, replica.checkout_timeout_s),
                      db.name, "ro", ro_hooks, is_read_pool: true)
                  elsif replica
                    PoolSlot.new(
                      open_pool(replica.url, replica.initial_pool_size, replica.max_pool_size, replica.checkout_timeout_s),
                      db.name, "ro", ro_hooks,
                    )
                  else
                    PoolSlot.new(
                      open_pool(db.url, db.initial_pool_size, db.max_pool_size, db.checkout_timeout_s),
                      db.name, "ro", ro_hooks,
                    )
                  end
        slots << ro_slot

        # A true replica (its URL differs from the entry's) gets a watermark:
        # a dedicated single-connection pool polled by one fiber. A same-URL
        # `replica:` is the read-only tripwire, not a replica to lag behind.
        # The poll pool opens lazily (`initial_pool_size: 0`) so a replica
        # that is already down at boot does not refuse `init` — the poll
        # fails instead and trips the breaker.
        watermark = if replica && replica.url != db.url
                      replica_poll = open_pool(replica.url, 0, 1, nil)
                      primary_poll = open_pool(db.url, 0, 1, nil)
                      # The poll pools are not in `@@pool_slots`, so
                      # `sync_connection_hooks` never reaches them. Install the
                      # TCP user timeout directly: a replica that silently drops
                      # traffic would otherwise hang `poll_once` for minutes and
                      # the breaker would never trip. Both poll pools open lazily
                      # (`initial_pool_size: 0`), so the first connection — the
                      # one the poller keeps — gets the hook too.
                      replica_poll.setup_connection(&tcp_user_timeout_hook)
                      primary_poll.setup_connection(&tcp_user_timeout_hook)
                      ReplicaWatermark.new(
                        replica_poll,
                        @@replica_poll_interval,
                        @@replica_stale_after,
                        primary_poll,
                        @@replica_trip_poll_interval,
                        @@replica_trip_after,
                        @@replica_recover_after,
                        @@replica_trip_lag_bytes,
                        @@replica_recover_lag_bytes,
                        @@replica_trip_lag_sustained,
                        Proc(Nil).new { drain_read_pool(db.name) },
                        Proc(Nil).new { },
                      )
                    end

        entries << Entry.new(
          db.name, primary, ro_slot, db.resources, watermark,
          primary_url: db.url,
          fallback_hooks: ro_hooks,
        )
      end

      @@pool_slots = slots
      @@entries = entries
      sync_connection_hooks
      @@entries.each(&.watermark.try(&.start))
    end

    # Discards the idle connections of an entry's read pool — they point at a
    # dead or demoted host. The read pool stays in place and opens its
    # connections on demand (see `PoolSlot#drain`).
    private def self.drain_read_pool(name : String) : Nil
      entry = @@entries.find { |e| e.name == name }
      return unless slot = entry.try(&.read_only)
      return unless slot.is_read_pool?
      slot.drain
    end

    # Opens (once) the degraded-mode read pool of an entry: the primary URL
    # with read-only enforcement, kept small. Called on the request path when
    # the breaker has tripped, so a deployment that never loses its replica
    # holds no connection to the primary for reads.
    private def self.ensure_read_fallback(entry : Entry) : PoolSlot?
      return entry.ro_fallback if entry.ro_fallback
      url = entry.primary_url
      hooks = entry.fallback_hooks
      return nil unless url && hooks

      @@fallback_mutex.synchronize do
        # Another fiber may have installed the fallback while this one waited
        # on the lock. Re-read the live entry and reuse it instead of opening
        # a second pool that would overwrite (and leak) the first.
        current = @@entries.find { |e| e.name == entry.name } || entry
        return current.ro_fallback if current.ro_fallback

        slot = PoolSlot.new(
          open_pool(url, 1, @@replica_fallback_max_pool, @@replica_fallback_checkout_timeout_s),
          entry.name, "ro", hooks,
        )
        entries = @@entries
        if index = entries.index { |e| e.name == entry.name }
          entries[index] = Entry.new(
            entry.name, entry.primary, entry.read_only, entry.resources, entry.watermark,
            slot, entry.primary_url, entry.fallback_hooks,
          )
          @@entries = entries
        end
        @@pool_slots << slot
        sync_connection_hooks
        slot
      end
    end

    # Hooks shared by every pool: the UTC pin first, then the statement
    # timeout when configured.
    private def self.base_hooks(statement_timeout_ms : Int32?) : Array(Proc(DB::Connection, Nil))
      hooks = [
        Proc(DB::Connection, Nil).new do |conn|
          conn.exec("SET TimeZone = 'UTC'")
        end,
      ] of Proc(DB::Connection, Nil)
      if timeout = statement_timeout_ms
        hooks << Proc(DB::Connection, Nil).new do |conn|
          conn.exec("SET statement_timeout = #{timeout}")
        end
      end
      hooks
    end

    # A connection hook that bounds the kernel's TCP user timeout on the
    # replica's socket, so a connection already open to a dead node fails
    # fast instead of hanging until the OS retransmission timeout (minutes).
    # Best effort: a driver or OS without the hook leaves it unset.
    private def self.tcp_user_timeout_hook : Proc(DB::Connection, Nil)
      Proc(DB::Connection, Nil).new do |conn|
        next unless conn.is_a?(PG::Connection)
        wire = conn.wire_connection.soc
        apply_tcp_user_timeout(wire) if wire.is_a?(TCPSocket)
      rescue ex : Exception
        Log.debug(exception: ex) { "replica tcp_user_timeout not applied" }
      end
    end

    # The kernel's `TCP_USER_TIMEOUT` option (Linux), in milliseconds. Crystal
    # does not bind it, so the constant is declared here.
    TCP_USER_TIMEOUT = 18

    # Sets `TCP_USER_TIMEOUT` on a TCP socket. A Unix socket or a non-Linux
    # build has no such option and is left alone. The socket API is
    # `protected`, so the raw option is set through the fd.
    private def self.apply_tcp_user_timeout(soc : TCPSocket) : Nil
      value = @@replica_tcp_user_timeout_ms
      LibC.setsockopt(soc.fd, LibC::IPPROTO_TCP, TCP_USER_TIMEOUT,
        pointerof(value).as(Void*), sizeof(Int32))
    rescue ex : Exception
      Log.debug(exception: ex) { "replica tcp_user_timeout not applied" }
    end

    # The hooks of a true-replica read pool: the shared base hooks, the
    # read-only enforcement, and the TCP user timeout bound.
    private def self.read_pool_hooks(
      base : Array(Proc(DB::Connection, Nil)),
      enforcement : Proc(DB::Connection, Nil),
    ) : Array(Proc(DB::Connection, Nil))
      base + [enforcement, tcp_user_timeout_hook]
    end

    # Opens a pool at *url*, appending crystal-db's pool-sizing query
    # parameters when configured (crystal-db reads them from the URL).
    private def self.open_pool(
      url : String,
      initial_pool_size : Int32?,
      max_pool_size : Int32?,
      checkout_timeout_s : Float64?,
    ) : DB::Database
      if initial_pool_size.nil? && max_pool_size.nil? && checkout_timeout_s.nil?
        return DB.open(url)
      end
      uri = URI.parse(url)
      params = URI::Params.parse(uri.query || "")
      params["initial_pool_size"] = initial_pool_size.to_s if initial_pool_size
      params["max_pool_size"] = max_pool_size.to_s if max_pool_size
      params["checkout_timeout"] = checkout_timeout_s.to_s if checkout_timeout_s
      uri.query = params.to_s
      DB.open(uri.to_s)
    end

    # Registers a block to run on every pooled connection of every pool —
    # both the existing ones (iterated immediately) and any future
    # lazily-created ones. Hooks compose: each registration is kept and
    # run in order on every connection, after the per-pool hooks
    # `init` installed. Thin wrapper around `DB::Database#setup_connection`
    # so callers don't need direct access to the pools.
    def self.setup_connection(&proc : DB::Connection -> Nil) : Nil
      @@connection_hooks << proc
      sync_connection_hooks
    end

    # Re-registers the combined hook list on every pool. Each pool stores
    # a single proc, so one combined proc runs the pool's own hooks and
    # then the shared list, in order.
    private def self.sync_connection_hooks : Nil
      @@pool_slots.each do |slot|
        slot.pool.setup_connection do |conn|
          slot.hooks.each(&.call(conn))
          @@connection_hooks.each(&.call(conn))
        end
      end
    end

    # Closes every pool. Safe to call when not initialized. Stops the
    # replica watermark fibers and their dedicated pools first, so no poll
    # outlives the pools it reads from.
    def self.close : Nil
      entries = @@entries
      slots = @@pool_slots
      @@pool_slots = [] of PoolSlot
      @@entries = [] of Entry
      entries.each(&.watermark.try(&.stop))
      slots.each(&.pool.close)
    end

    # Yields every pool with its route labels (database entry name and
    # pool role: "rw" or "ro"). Healthcheck and diagnostics probe pools
    # through this.
    def self.each_pool(& : (String, String, DB::Database) -> Nil) : Nil
      @@pool_slots.each do |slot|
        yield slot.database, slot.role, slot.pool
      end
    end

    # Returns the database URL from the environment.
    def self.url_from_env : String
      ENV.fetch("DATABASE_URL") { abort("DATABASE_URL is required") }
    end

    # ── Route resolution ─────────────────────────────────────────────────

    # Resolves the resource to its database entry: the entry that lists it,
    # else the entry carrying `*` (validation guarantees exactly one).
    # The mode never changes the database — it selects the pool inside the
    # resolved entry.
    private def self.resolve(resource : String) : Entry
      raise "Database not initialized — call Database.init first" if @@entries.empty?
      @@entries.find(&.resources.includes?(resource)) ||
        @@entries.find(&.resources.includes?("*")) ||
        raise "No database entry routes resource '#{resource}'"
    end

    # Groups the given resources by their routed database entry, one array
    # per distinct entry, in the order the entries first appear while
    # walking the input. A single-pool configuration (one entry carrying
    # `*`) yields one group holding every resource.
    #
    # There is no cross-database SQL, so a caller that must read several
    # resources at once (the app-wide search fan-out) runs one statement
    # per group and merges the results itself. The first resource of each
    # group is a valid `with_db` resource label for the whole group.
    def self.group_by_database(resources : Array(String)) : Array(Array(String))
      groups = [] of Array(String)
      group_of_entry = {} of String => Int32
      seen = Set(String).new

      resources.each do |resource|
        next unless seen.add?(resource)
        entry = resolve(resource)
        index = group_of_entry[entry.name]?
        unless index
          index = groups.size
          group_of_entry[entry.name] = index
          groups << [] of String
        end
        groups[index] << resource
      end

      groups
    end

    # ── Access patterns ─────────────────────────────────────────────────

    # Yields a single pooled connection pinned to the current fiber.
    #
    # If the fiber already holds a pin that satisfies the request (see the
    # reuse table in the module doc), it is reused as-is — no checkout. The
    # resource label is consulted only at checkout: a reused pin ignores
    # the inner resource. Otherwise a fresh connection is checked out from
    # the resolved route pool, pinned to the fiber, and released back to
    # the pool when the block ends.
    #
    # Use this for read paths that don't need a transaction but still
    # benefit from connection stability (e.g. multiple reads in a row
    # seeing a consistent snapshot).
    def self.with_connection(mode : Mode = Mode::ReadWrite, resource : String = "*", & : DB::Connection -> T) : T forall T
      with_pinned(mode, resource) { |conn, _pin| yield conn }
    end

    # Convenience alias for read paths. Yields a pinned connection.
    def self.with_db(mode : Mode = Mode::ReadWrite, resource : String = "*", & : DB::Connection -> T) : T forall T
      with_connection(mode, resource) { |db| yield db }
    end

    # Yields a connection for one resolved database entry. An existing fiber
    # pin is reused only when its entry name matches and its mode can satisfy
    # the request: rw satisfies ro, while ro satisfies only ro. The outer frame
    # keeps ownership of a reused pin. Every other case uses an independent
    # connection, so a different entry never contends for the outer pin's pool.
    def self.with_resource_connection(mode : Mode = Mode::ReadWrite, resource : String = "*", & : DB::Connection -> T) : T forall T
      entry = resolve(resource)
      fiber = Fiber.current
      if pin = fiber.db_rw
        return yield pin.connection if pin.database == entry.name
      end
      if mode.read_only?
        if pin = fiber.db_ro
          return yield pin.connection if pin.database == entry.name
        end
      end
      with_independent_connection(mode, resource) { |conn| yield conn }
    end

    # Yields a connection that is independent of the fiber's pins — a fresh
    # checkout from the resolved pool, released on success and closed on
    # exception. Use it for work that must commit outside the caller's transaction (an audit
    # event written while a request transaction is open). The fiber's pins
    # are untouched, so the caller's transaction keeps its own connection.
    #
    # The write limiter is not consulted in either mode. Read-only checkouts
    # use normal replica recovery. Read-write checkouts remain direct primary
    # side writes, and their checkout errors go to the caller.
    def self.with_independent_connection(mode : Mode = Mode::ReadWrite, resource : String = "*", & : DB::Connection -> T) : T forall T
      entry = resolve(resource)
      fiber = Fiber.current
      slot = select_slot(fiber, mode, entry)
      begin
        conn = slot.pool.checkout
      rescue ex
        raise ex unless mode.read_only?
        conn, _slot, _semaphore = recover_checkout(fiber, mode, entry, slot, ex, nil)
      end
      conn.auto_release = false
      # An exception may leave unread result frames on the wire. Discard the
      # connection instead of returning it to the pool, matching with_pinned.
      failed = false
      begin
        yield conn
      rescue ex
        failed = true
        raise ex
      ensure
        Fiber.current.txn_depths.try(&.delete(conn))
        if failed
          conn.close
        else
          conn.release
        end
      end
    end

    # Begins a transaction on a pinned connection, yields the connection
    # inside the transaction, and commits on success. Rolls back and
    # re-raises on exception.
    #
    # A block that returns an error value — any value whose type includes
    # `Facet::ErrorResult` — has produced nothing worth keeping. The
    # wrapper rolls the transaction back and returns the error unchanged
    # to the caller. Savepoint rollback discards only its own event scope.
    # Top-level rollback also clears unscoped events, as before. Events scoped
    # to other connections survive both paths.
    #
    # The connection is pinned via `with_connection`, so every statement
    # inside the block runs on the same backend — including any nested
    # `with_transaction` or `with_db` calls.
    #
    # Supports nesting via PG savepoints: a nested `with_transaction`
    # creates a savepoint instead of a new top-level transaction.
    # Rolling back an inner savepoint does not abort the outer txn.
    def self.with_transaction(mode : Mode = Mode::ReadWrite, resource : String = "*", & : DB::Connection -> T) : T forall T
      with_pinned(mode, resource) do |db, pin|
        Facet::Telemetry.trace("db.transaction") do |span|
          span["db.pool"] = "#{pin.database}/#{pin.role}"
          enter_transaction(db)
          begin
            value = yield db
            if value.is_a?(Facet::ErrorResult)
              rollback_transaction(db)
              value
            else
              leave_transaction(db)
              value
            end
          rescue e
            rollback_after_error(db, e)
          end
        end
      end
    end

    # Variation of `with_transaction` that reuses an existing pinned
    # connection. The caller must already hold a connection (typically
    # from an outer `with_connection` or `with_transaction`), or passes a
    # raw connection it owns (the seeds). Nesting is handled via
    # savepoints.
    #
    # When `ignore_if_set: true` is passed and the given connection is
    # already inside a transaction, this method yields without opening a
    # new savepoint — useful for service methods that must be atomic when
    # called standalone but should join the caller's transaction when one
    # is already active. When no transaction is active, the wrapper always
    # opens one regardless of `ignore_if_set` — the flag is an opt-out for
    # outer-transaction callers, not a way to skip transactionality
    # entirely.
    #
    # `isolation` appends an isolation clause to the outermost BEGIN
    # (e.g. `"ISOLATION LEVEL REPEATABLE READ, READ ONLY"`). It is honoured
    # only when this call opens the transaction (depth 0); a nested entry
    # creates a savepoint on the caller's transaction and cannot change its
    # isolation.
    #
    # Like the mode overload, a block that returns an error value (any
    # value whose type includes `Facet::ErrorResult`) rolls the transaction
    # back and comes back to the caller unchanged. Savepoint rollback discards
    # only its own event scope. Top-level rollback also clears unscoped events.
    def self.with_transaction(db : DB::Connection, *, ignore_if_set : Bool = false, isolation : String? = nil, & : DB::Connection -> T) : T forall T
      if ignore_if_set && txn_depth(db) > 0
        yield db
      else
        Facet::Telemetry.trace("db.transaction") do |span|
          if pin = pin_for(db)
            span["db.pool"] = "#{pin.database}/#{pin.role}"
          else
            span["db.pool"] = "external"
          end
          enter_transaction(db, isolation)
          begin
            value = yield db
            if value.is_a?(Facet::ErrorResult)
              rollback_transaction(db)
              value
            else
              leave_transaction(db)
              value
            end
          rescue e
            rollback_after_error(db, e)
          end
        end
      end
    end

    # Chooses the pool for a fresh checkout. A read on an entry with a live
    # replica is routed by `route_read` (the min-LSN / watermark rules); every
    # other case keeps the historical selection.
    #
    # When the breaker has tripped, a read goes to the degraded-mode fallback
    # pool (the primary URL, read-only) instead of the dead replica. The
    # fallback is opened lazily on first use, so a healthy deployment never
    # holds a read connection to the primary.
    private def self.select_slot(fiber : Fiber, mode : Mode, entry : Entry) : PoolSlot
      return entry.primary unless mode.read_only?
      ro = entry.read_only
      return entry.primary unless ro
      return ro unless entry.watermark

      target, reason = route_read(fiber, entry)
      record_read_route(target, reason)
      return ro if target == :ro

      if reason == :unhealthy || reason == :lag
        fallback = ensure_read_fallback(entry)
        return fallback if fallback
      end
      entry.primary
    end

    # Core pin logic. Resolves the route, reuses a satisfying pin, or
    # checks out a new one; yields the connection and its pin (the pin
    # labels the `db.transaction` span); releases on exit only what this
    # frame checked out.
    private def self.with_pinned(mode : Mode, resource : String, & : (DB::Connection, Pin) -> T) : T forall T
      fiber = Fiber.current
      if pin = fiber.db_rw
        return yield pin.connection, pin
      end
      if mode.read_only? && (pin = fiber.db_ro)
        return yield pin.connection, pin
      end

      entry = resolve(resource)
      slot = select_slot(fiber, mode, entry)

      # The write limiter applies only to a fresh read-write checkout. RO
      # checkouts, and any checkout that reuses a pin (handled above), pay
      # no fee and take no semaphore slot. All waiting happens here, before
      # a connection is checked out — no sleep or wait ever holds a
      # connection, a semaphore slot or an open transaction.
      #
      # Keyed on the request mode, not the pool role: `select_slot` returns the
      # primary (role "rw") for reads that hit `:timeout` or
      # `:primary_required`, and such a read must not be charged write budget.
      semaphore = mode.read_write? ? acquire_write_slot(fiber) : nil

      Metrics.inc("facet_db_checkout_total", {"database" => slot.database, "role" => slot.role})
      begin
        conn = slot.pool.checkout
      rescue ex
        conn, slot, semaphore = recover_checkout(fiber, mode, entry, slot, ex, semaphore)
      end
      conn.auto_release = false
      pin = Pin.new(conn, slot.database, slot.role)
      set_pin(fiber, mode, pin)
      # A fresh read-write transaction starts its mutation count at zero; the
      # settle at COMMIT charges what the transaction actually wrote. The
      # commit token and the LSN mutation counter reset too, so a reused
      # fiber never carries a prior request's token.
      if mode.read_write?
        fiber.mutation_count = 0
        fiber.lsn_mutation_count = 0
        fiber.commit_lsn = nil
      end
      # A block that raises may have abandoned a result set mid-read (a
      # statement cancelled by `statement_timeout`, an exception inside a
      # `db.query` block). Such a connection still has frames pending on the
      # wire, so returning it to the pool makes the next user read them as its
      # own result — the driver then reports a column type mismatch on a
      # column it never selected. Discard it instead: the pool drops it and
      # opens a clean one on demand.
      #
      # `failed` is set only on a real exception, never after the `yield`. A
      # `return` (or `break`) inside the block leaves `with_pinned` directly,
      # so anything assigned after the `yield` is skipped — keying the discard
      # on that assignment closed a perfectly healthy connection on every
      # early-return miss path (auth rejections, not-found branches), paying a
      # fresh connect plus the session `SET`s each time.
      failed = false
      begin
        yield conn, pin
      rescue ex
        failed = true
        raise ex
      ensure
        clear_pin(fiber, mode, conn)
        Fiber.current.txn_depths.try(&.delete(conn))
        if failed
          # `close` runs the driver's `do_close`, which discards the
          # connection from the pool and drops its prepared-statement cache.
          conn.close
        else
          conn.release
        end
        semaphore.try(&.signal)
      end
    end

    # Recovers from a failed checkout. A failed ro checkout (replica down,
    # failover in progress) must not fail the request: no statement ran yet, so
    # trip the breaker at once and retry this request on the primary — the next
    # read picks the fallback pool until the breaker recovers.
    #
    # A `DB::PoolTimeout` is not a dead replica but a healthy pool at its
    # concurrency limit. On the replica pool it re-raises without tripping or
    # rerouting. On the fallback pool (the breaker is already open) it overflows
    # this read to the primary without tripping — the fallback pool is small, so
    # a busy one must not fail reads. Every other failure trips the breaker and
    # reroutes. Returns the retried connection, its slot, and the semaphore to
    # release on exit.
    private def self.recover_checkout(
      fiber : Fiber,
      mode : Mode,
      entry : Entry,
      slot : PoolSlot,
      ex : Exception,
      semaphore : CountingSemaphore?,
    ) : {DB::Connection, PoolSlot, CountingSemaphore?}
      unless slot.role == "ro" && (wm = entry.watermark)
        semaphore.try(&.signal)
        raise ex
      end
      if ex.is_a?(DB::PoolTimeout)
        # A busy healthy replica is not a dead one: don't trip, don't reroute.
        if slot.is_read_pool?
          semaphore.try(&.signal)
          raise ex
        end
        # A busy fallback pool (the breaker is already open): overflow this
        # read to the primary without tripping.
      else
        wm.trip("checkout")
      end
      record_read_route(:rw, :ro_error)
      primary = entry.primary
      Metrics.inc("facet_db_checkout_total", {"database" => primary.database, "role" => primary.role})
      # The retry is still a read when `mode.read_only?`, so it takes no
      # write-limiter slot either.
      retry_semaphore = mode.read_write? ? acquire_write_slot(fiber) : nil
      begin
        conn = primary.pool.checkout
      rescue e
        # Both hosts unreachable: release the permit before propagating, or the
        # `ensure` further down is never reached and it leaks.
        retry_semaphore.try(&.signal)
        raise e
      end
      {conn, primary, retry_semaphore}
    end

    # Acquires the write limiter slot for a fresh read-write checkout and
    # returns the semaphore to release on exit (or `nil` when nothing was
    # taken). System class and the disabled limiter bypass everything.
    #
    # The order: entry fee (GCRA) first, then the concurrency semaphore. An
    # interactive request that cannot reserve within `max_wait` raises
    # `WriteThrottled`; a bulk request sleeps without an upper bound. No
    # wait ever holds a connection.
    private def self.acquire_write_slot(fiber : Fiber) : CountingSemaphore?
      write_class = fiber.write_class
      # The System class bypasses everything: it is never throttled and never
      # counted against the concurrency cap.
      return nil if write_class.system?
      bucket = Facet::WriteLimiter.bucket_for(write_class)
      semaphore = Facet::WriteLimiter.concurrency
      return nil if bucket.nil? && semaphore.nil?

      if bucket
        max_wait = Facet::WriteLimiter.config.try(&.max_wait_s) || 0.0
        deadline = write_class.interactive? ? max_wait : nil
        waited = 0.0
        loop do
          wait = bucket.reserve(1.0)
          break if wait <= 0.0
          if deadline && waited + wait > deadline
            Metrics.inc("facet_write_throttled_total", {"class" => write_class.label})
            raise Facet::WriteThrottled.new(wait)
          end
          # The hard rule: never sleep while holding a connection. A fresh
          # checkout has not checked one out yet, so this must be false.
          raise "write limiter: refusing to sleep while a connection is held" if fiber.current_rw?
          Metrics.histogram_observe("facet_write_throttle_wait_seconds", wait, {"class" => write_class.label})
          sleep wait.seconds
          waited += wait
        end
      end

      if semaphore
        semaphore.wait
        Metrics.set("facet_write_inflight", semaphore.available)
      end
      semaphore
    end

    # ── Read routing (replica vs primary) ───────────────────────────────

    # Decides where one read on `entry` goes, per the routing rules in
    # `doc/backend/read-replica.md`. Returns the target and a reason label
    # (the reason feeds `facet_db_read_route_total`).
    #
    # 1. no watermark (feature off / same-URL tripwire)   → rw, no_replica
    # 2. the fiber already holds a read-write connection   → rw, in_tx
    # 3. the request requires the primary                   → rw, primary_required
    # 4. the replica breaker is tripped, or the poll went
    #    stale                                              → rw, unhealthy
    # 5. no min LSN on the request                          → ro, no_min_lsn
    # 6. caught up now, or within `max_wait`                → ro, caught_up
    #    (timed out)                                        → rw, timeout
    #
    # `select_slot` sends the `unhealthy` case to the read-only fallback pool
    # (the primary URL) instead of the dead replica.
    private def self.route_read(fiber : Fiber, entry : Entry) : {Symbol, Symbol}
      route_read(fiber, entry.watermark)
    end

    # The routing decision given the fiber state and a watermark (or nil).
    # Public so specs can drive every rule with a fake watermark.
    def self.route_read(fiber : Fiber, wm : ReplicaWatermark?) : {Symbol, Symbol}
      return {:rw, :no_replica} unless wm
      return {:rw, :in_tx} if fiber.db_rw
      return {:rw, :primary_required} if fiber.primary_required?
      return {:rw, :unhealthy} unless wm.healthy?

      min = fiber.min_lsn
      return {:ro, :no_min_lsn} unless min

      started = Time.instant
      caught_up = wm.wait_for(min, @@replica_max_wait)
      waited = (Time.instant - started).total_seconds
      Metrics.histogram_observe("facet_db_replica_wait_seconds", waited)
      caught_up ? {:ro, :caught_up} : {:rw, :timeout}
    end

    # Records one routing decision and refreshes the replica gauges. Cheap;
    # skipped entirely when the feature is off (no watermark anywhere), so a
    # replica-free deployment emits no read-route series.
    private def self.record_read_route(target : Symbol, reason : Symbol) : Nil
      Metrics.inc("facet_db_read_route_total", {"target" => target.to_s, "reason" => reason.to_s})
    end

    # The routing decision for one read of `resource` on the current fiber,
    # without checking out a connection. Spec and diagnostics support; the
    # request path calls `route_read` from `with_pinned`.
    def self.read_route(resource : String = "*") : {Symbol, Symbol}
      entry = resolve(resource)
      route_read(Fiber.current, entry)
    end

    private def self.set_pin(fiber : Fiber, mode : Mode, pin : Pin) : Nil
      if mode.read_only?
        fiber.db_ro = pin
      else
        fiber.db_rw = pin
      end
    end

    # A frame releases only a pin it checked out itself: the slot is
    # cleared only when it still holds the connection this frame checked
    # out. A reused pin (checked out by an outer frame) is never released
    # here.
    private def self.clear_pin(fiber : Fiber, mode : Mode, conn : DB::Connection) : Nil
      if mode.read_only?
        fiber.db_ro = nil if fiber.db_ro.try(&.connection.same?(conn))
      else
        fiber.db_rw = nil if fiber.db_rw.try(&.connection.same?(conn))
      end
    end

    # The pin holding *conn* on this fiber, when it is a pinned pooled
    # connection. Raw connections (e.g. the seeds') have no pin.
    private def self.pin_for(conn : DB::Connection) : Pin?
      fiber = Fiber.current
      fiber.db_rw.try { |p| return p if p.connection.same?(conn) }
      fiber.db_ro.try { |p| return p if p.connection.same?(conn) }
      nil
    end

    # ── Private transaction helpers ─────────────────────────────────────

    # Fiber-local, per-connection depth counter for transaction nesting.
    private def self.txn_depth(db : DB::Connection) : Int32
      Fiber.current.txn_depths.try(&.[db]?) || 0
    end

    private def self.set_txn_depth(db : DB::Connection, depth : Int32) : Nil
      depths = Fiber.current.txn_depths
      if depths
        depths[db] = depth
      else
        Fiber.current.txn_depths = {db => depth} of DB::Connection => Int32
      end
    end

    # True when `db` already has an open transaction on this fiber. The
    # depth counter is maintained by `with_transaction`; a raw `BEGIN` on the
    # connection is invisible to it.
    def self.transaction_open?(db : DB::Connection) : Bool
      txn_depth(db) > 0
    end

    # Registers a callback that runs after the outermost commit on `db`.
    # A savepoint rollback discards the callback. Runs immediately when no
    # transaction is active on `db`.
    def self.after_commit(db : DB::Connection, &block : -> Nil) : Nil
      Event::Publisher.add_after_commit(db, &block)
    end

    # Registers a callback that runs when the outermost transaction on `db`
    # ends, after COMMIT or after ROLLBACK. Runs immediately when no
    # transaction is active on `db`.
    def self.after_transaction(db : DB::Connection, &block : -> Nil) : Nil
      Event::Publisher.add_after_finish(db, &block)
    end

    # Enters a transaction: either BEGIN (optionally with an isolation
    # clause — see `with_transaction`) or SAVEPOINT. Pushes the matching
    # event scope frame after the SQL succeeds, so a failed BEGIN leaves no
    # scope behind.
    private def self.enter_transaction(db : DB::Connection, isolation : String? = nil) : Nil
      depth = txn_depth(db)
      if depth == 0
        db.exec(isolation ? "BEGIN #{isolation}" : "BEGIN")
      else
        db.exec("SAVEPOINT facet_txn_#{depth}")
      end
      set_txn_depth(db, depth + 1)
      Event::Publisher.push_scope(db)
    end

    # Leaves a transaction: either COMMIT or RELEASE SAVEPOINT. After the
    # outermost COMMIT, settles the write limiter with the mutations this
    # transaction wrote (`mutation_count - 1` extra tokens; the entry fee
    # covered the first). Savepoint frames merge their counters and callbacks
    # into the parent frame; they never settle.
    #
    # The outermost COMMIT of a transaction that recorded at least one
    # mutation on an entry with a read replica also captures the commit WAL
    # position (`pg_current_wal_lsn()`) — the read-after-write token. It runs
    # after COMMIT returns, on the same primary connection, and only when
    # the feature is active for this entry. The position is stored on the
    # committed scope and on the fiber for the response header.
    private def self.leave_transaction(db : DB::Connection) : Nil
      depth = txn_depth(db)
      if depth <= 0
        raise "Transaction depth underflow — mismatched BEGIN/COMMIT"
      end
      committed = true
      if depth == 1
        db.exec("COMMIT")
        committed = commit_succeeded?(db)
      else
        db.exec("RELEASE SAVEPOINT facet_txn_#{depth - 1}")
      end
      set_txn_depth(db, depth - 1)
      scope = Event::Publisher.pop_scope(db)
      if depth == 1
        unless committed
          discard_failed_commit_scope(scope)
          raise TransactionNotCommitted.new("PostgreSQL answered COMMIT with ROLLBACK; the transaction did not commit")
        end
        scope.try(&.mark_committed!)
        settle_write_limiter(scope)
        capture_commit_lsn(db, scope)
        run_commit_callbacks(scope)
      elsif scope && (parent = scope.parent)
        scope.merge_into(parent)
      end
    end

    # True when the outermost COMMIT actually committed. PostgreSQL answers
    # `COMMIT` with a `ROLLBACK` command tag when the transaction is already
    # aborted — for example a caller caught a statement error and returned
    # normally. Treat that as a rollback: the writes did not land, so the
    # scope must not be marked committed and its events must be discarded.
    private def self.commit_succeeded?(db : DB::Connection) : Bool
      return true unless db.is_a?(PG::Connection)
      db.last_command != "ROLLBACK"
    end

    # Runs the end-of-transaction cleanup for a COMMIT that PostgreSQL
    # answered with ROLLBACK: discards the scope's events, runs only the
    # finish callbacks, and leaves the previous fiber commit token intact.
    private def self.discard_failed_commit_scope(scope : Event::Publisher::Scope?) : Nil
      Fiber.current.lsn_mutation_count = 0
      return unless scope
      Event::Publisher.discard_scope(scope, include_unscoped: true)
      previous = Fiber.current.commit_lsn
      Event::Publisher.run_after_finish(scope)
      Fiber.current.commit_lsn = previous
    end

    # Runs end-of-transaction callbacks after a commit. The fiber response
    # token stays the business commit's token, even when a callback writes a
    # bookkeeping mutation.
    private def self.run_commit_callbacks(scope : Event::Publisher::Scope?) : Nil
      return unless scope
      previous = Fiber.current.commit_lsn
      Event::Publisher.run_after_commit(scope)
      Event::Publisher.run_after_finish(scope)
      Fiber.current.commit_lsn = previous
    end

    # Captures the WAL position of a just-committed transaction onto its
    # scope and the fiber. No-op when the entry has no read replica or the
    # transaction wrote nothing. The position is cluster-wide, so reading it
    # on the same primary connection right after COMMIT is exact and
    # PgBouncer-safe.
    private def self.capture_commit_lsn(db : DB::Connection, scope : Event::Publisher::Scope?) : Nil
      fiber = Fiber.current
      return if fiber.nil?

      written = (scope ? scope.lsn_mutation_count : 0) + fiber.lsn_mutation_count
      fiber.lsn_mutation_count = 0
      return if written <= 0

      entry = entry_for_connection(db)
      return unless entry.try(&.watermark)

      raw = db.query_one("SELECT pg_current_wal_lsn()::text", as: String)
      lsn = LSN.parse?(raw)
      scope.commit_lsn = lsn if scope
      fiber.commit_lsn = lsn
    rescue ex
      # A failed LSN read must never fail a committed write — the data is
      # already durable. The client simply gets no token and reads on the
      # primary by default.
      Log.warn(exception: ex) { "failed to capture commit LSN" }
      scope.commit_lsn = nil if scope
      if fiber = Fiber.current
        fiber.commit_lsn = nil
      end
    end

    # The route entry whose primary pool holds *conn*, by matching the
    # fiber pin's database label. `nil` for a raw, unpinned connection.
    private def self.entry_for_connection(db : DB::Connection) : Entry?
      pin = pin_for(db)
      return nil unless pin
      @@entries.find { |e| e.name == pin.database }
    end

    # Charges the write limiter for a committed transaction: the entry fee
    # already covered one mutation, so the rest are charged now, without
    # blocking. A rolled-back transaction charges nothing extra (see
    # `rollback_transaction`). No-op when the limiter is disabled.
    private def self.settle_write_limiter(scope : Event::Publisher::Scope?) : Nil
      return unless Facet::WriteLimiter.enabled?
      fiber = Fiber.current
      written = (scope ? scope.mutation_count : 0) + fiber.mutation_count
      fiber.mutation_count = 0
      return if written <= 1
      write_class = fiber.write_class
      Metrics.inc("facet_write_mutations_total", {"class" => write_class.label}, by: written)
      if bucket = Facet::WriteLimiter.bucket_for(write_class)
        bucket.charge((written - 1).to_f)
      end
    end

    # Rolls back a transaction: either ROLLBACK or ROLLBACK TO SAVEPOINT.
    # The frame stays registered until the SQL succeeds. Event cleanup uses
    # the popped scope. Top-level rollback also clears unscoped events. A
    # rollback on one connection never erases another connection's committed
    # event position or response token.
    private def self.rollback_transaction(db : DB::Connection) : Nil
      depth = txn_depth(db)
      if depth <= 0
        raise "Transaction depth underflow during rollback"
      end
      if depth == 1
        db.exec("ROLLBACK")
      else
        db.exec("ROLLBACK TO SAVEPOINT facet_txn_#{depth - 1}")
      end
      set_txn_depth(db, depth - 1)
      Fiber.current.lsn_mutation_count = 0 if depth == 1
      if rolled = Event::Publisher.pop_scope(db)
        Event::Publisher.discard_scope(rolled, include_unscoped: depth == 1)
        if depth == 1
          previous = Fiber.current.commit_lsn
          Event::Publisher.run_after_finish(rolled)
          Fiber.current.commit_lsn = previous
        end
      end
    end

    # Rolls back after an exception without replacing that exception. If the
    # cleanup SQL also fails, unwind one local frame and discard its events.
    private def self.rollback_after_error(db : DB::Connection, original : Exception) : NoReturn
      depth = txn_depth(db)
      if depth > 0
        begin
          rollback_transaction(db)
        rescue ex
          set_txn_depth(db, depth - 1)
          if rolled = Event::Publisher.pop_scope(db)
            Event::Publisher.discard_scope(rolled, include_unscoped: depth == 1)
            if depth == 1
              previous = Fiber.current.commit_lsn
              Event::Publisher.run_after_finish(rolled)
              Fiber.current.commit_lsn = previous
            end
          end
          Fiber.current.lsn_mutation_count = 0 if depth == 1
          Log.warn(exception: ex) { "Transaction cleanup failed after an error" }
        end
      end
      raise original
    end
  end
end
