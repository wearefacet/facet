# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "digest/sha256"
require "pg"
require "json"
require "opentelemetry"
require "../doctype"
require "../database"
require "../util/pg_error"

module Facet
  module Index
    # Manages PostgreSQL partial indexes on the `projections` table based on
    # doctype field definitions.
    #
    # ## Lifecycle
    #
    # 1. `sync` is called after a doctype is created or updated.
    # 2. `Index::Planner` computes the desired set of indexes from the field
    #    definitions; `sync` diffs against the `doctype_indexes` table and
    #    inserts/removes rows.
    # 3. Actual DDL (`CREATE INDEX CONCURRENTLY` / `DROP INDEX CONCURRENTLY`)
    #    runs in a background fiber so the HTTP response is not blocked.
    #    Every DDL unit runs under the DDL gate (`with_ddl_gate`), which
    #    serialises managed index DDL across fibers and processes. Two
    #    concurrent CONCURRENTLY statements on one table deadlock against
    #    each other, so they must not overlap. Inline DDL that runs inside
    #    a caller's transaction (the domain-disposal paths) holds the same
    #    gate across the whole transaction via `with_ddl_gate_session`,
    #    acquired before the transaction opens.
    #
    # Failed index creations leave the row in `error` status with the error
    # message stored — the doctype mutation is never rolled back. PG deadlock
    # (SQLSTATE 40P01) is retried with backoff while the DDL unit holds the
    # gate; anything else fails the row immediately.
    class Manager
      Log = ::Log.for("facet.index")

      # Session-level advisory-lock key for the DDL gate (see
      # `with_ddl_gate`). Derived from a fixed string so every process
      # (running server, index:retry CLI) computes the same key. PG
      # advisory keys are signed bigint; 15 hex digits (2^60) fit with
      # room to spare and stay positive.
      DDL_LOCK_KEY = Digest::SHA256.hexdigest("facet:index:ddl:gate")[0, 15].to_i64(16)

      # Attempts per DDL statement in the runtime path before the tracking
      # row settles into `error` status. The `index:retry` CLI passes a
      # larger budget explicitly.
      MAX_DDL_ATTEMPTS = 3

      # Attempts per DDL statement in the retry paths (the `index:retry`
      # CLI and the HTTP retry endpoint). A retry runs against a row that
      # already failed once, so it gets a wider budget than the runtime.
      RETRY_MAX_ATTEMPTS = 5

      # A `pending` row younger than this belongs to a live DDL fiber and
      # must not be claimed by a retry. The `index:retry` CLI applies the
      # same rule — `RetryCLI::PENDING_STALE_MINUTES` aliases this constant.
      PENDING_STALE_MINUTES = 10

      # One `doctype_indexes` tracking row claimed by a domain disposal. The
      # physical drops run after the disposal transaction commits.
      record DisposalRow,
        id : String,
        domain : String,
        doc_type : String,
        field_name : String,
        index_type : String,
        index_name : String

      # Raised when a deferred disposal cannot read the committed doctype
      # definition. The index is kept and the tracking row stays pending for a
      # later retry.
      class DefinitionUnreadable < ::Exception
      end

      # Whether the committed doctype definition still requires one managed
      # index. `Unreadable` fails closed: callers keep the index and row.
      enum StoredIndexNeed
        Needed
        NotNeeded
        Missing
        Unreadable
      end

      # One claim on a `doctype_indexes` row. A background job carries it and
      # verifies it under the DDL gate before it runs index DDL or updates
      # the row. A domain teardown or a newer sync changes the row and makes
      # the claim invalid, so an older job cannot overwrite the new state.
      record TrackingClaim, id : String, updated_at : Time do
        def valid?(db : DB::Connection) : Bool
          !db.query_one?(
            "SELECT 1 FROM doctype_indexes WHERE id = $1 AND updated_at = $2 " \
            "AND status = 'pending' AND NOT disposal_pending",
            id, updated_at, as: Int32).nil?
        end
      end

      # Backoff bounds for the DDL gate poll loop (see `with_ddl_gate`).
      # The first retry waits `GATE_POLL_MIN`; each failed attempt doubles
      # the wait up to `GATE_POLL_MAX` (2^5 × 25 ms). The poll never
      # blocks in the database, so these bounds only trade CPU for
      # latency while the gate is busy.
      GATE_POLL_MIN = 25.milliseconds
      GATE_POLL_MAX = 800.milliseconds

      # How often a still-busy gate logs a warning, so a wedged holder is
      # visible in the log instead of silently stalling the queue.
      GATE_WARN_EVERY = 30.seconds

      # Refused `pg_try_advisory_lock` attempts since boot — the waiter-side
      # view of a busy gate. A moving counter proves a waiter polled and was
      # turned away (B-46 diagnostics: while polling, no ungranted advisory
      # lock may exist anywhere). Reads are cheap; nothing resets it.
      @@gate_refusals = Atomic(Int32).new(0)

      def self.gate_refusals : Int32
        @@gate_refusals.get
      end

      # Counts managed index DDL attempts in this process. The spec suite uses
      # it to skip the per-example catalog probe when no managed DDL ran since
      # the previous cleanup.
      @@managed_ddl_ops = Atomic(Int32).new(0)

      def self.managed_ddl_ops : Int32
        @@managed_ddl_ops.get
      end

      # Out-standing background DDL fibers (CREATE INDEX CONCURRENTLY /
      # DROP INDEX CONCURRENTLY). Each async `run_batch` call increments
      # this counter; the spawned fiber decrements it in `ensure` when it
      # has finished processing its batch. `Migrate.db_reset` (and tests
      # that need to assert against index state) uses
      # `wait_for_pending_fibers` to drain the queue before closing the
      # singleton pool — otherwise in-flight DDL would hit
      # `DB::ConnectionLost` mid-statement.
      @@pending_fibers = 0
      @@fibers_mutex = Mutex.new

      # When `true`, `sync` runs `CREATE INDEX` / `DROP INDEX` (no
      # `CONCURRENTLY`) inline on a fresh singleton-pool connection
      # instead of spawning a background fiber. The non-concurrent form
      # is significantly faster (single table scan, no waiting for
      # in-flight transactions, no two-phase commit), does not take the
      # SHARE lock that contends with the per-test `TRUNCATE`, and is
      # allowed inside a transaction block.
      #
      # This is the mode the spec suite opts into (see
      # `spec/spec_helper.cr`'s `Spec.before_suite`). It mirrors the
      # pattern used by `Event::Publisher.manager = InProcessManager.new`:
      # swap the production non-blocking infrastructure for an inline
      # equivalent so tests are not penalised for semantics they do not
      # need. The production path (`false`, the default) keeps
      # `CONCURRENTLY` + background fibers so HTTP responses are not
      # blocked by DDL.
      #
      # `Index::Manager.synchronous?` is read by `sync` to choose
      # between the two paths. It MUST be set before any `sync` call
      # (e.g. before `setup_template_database` in `before_suite`); changing
      # it after some `sync` calls have already returned mid-flight fibers
      # is unsupported.
      @@synchronous = false

      # ── Public API ──────────────────────────────────────────────────────

      # Returns the number of background DDL fibers still running. Mainly
      # useful for CLI entry points (`db_reset`) and tests that need to wait
      # for index creation to settle before asserting on `doctype_indexes`
      # state or closing the singleton pool.
      def self.pending_fibers : Int32
        @@fibers_mutex.synchronize { @@pending_fibers }
      end

      # Blocks the calling fiber until every background DDL fiber spawned by
      # `sync` has finished (success or failure), or `timeout` elapses —
      # whichever comes first. Returns `true` if the queue drained, `false`
      # on timeout.
      #
      # This is a cooperative wait — `Fiber.yield` lets the event loop run
      # the spawned fibers and progress their `db.exec` calls. It must be
      # called from the main fiber (or any fiber that is not itself one of
      # the DDL fibers, or it would self-deadlock).
      def self.wait_for_pending_fibers(timeout : Time::Span = 30.seconds) : Bool
        deadline = Time.utc + timeout
        loop do
          return true if pending_fibers.zero?
          return false if Time.utc >= deadline
          Fiber.yield
          sleep 10.milliseconds
        end
      end

      # Set or clear the synchronous mode. See `@@synchronous`.
      def self.synchronous=(value : Bool)
        @@synchronous = value
      end

      # Returns whether `sync` runs DDL inline (true) or in background fibers
      # via `CONCURRENTLY` (false).
      def self.synchronous? : Bool
        @@synchronous
      end

      # Runs `&block` while holding the DDL gate when `concurrent` (the
      # production path); runs the block inline when not — the synchronous
      # test mode involves no `CONCURRENTLY` and no cross-fiber DDL.
      #
      # The gate is a session-level PostgreSQL advisory lock taken on the
      # connection that runs the DDL (each background DDL fiber checks out
      # its own connection, so one session equals one unit of DDL work).
      # It serialises each DDL unit — statement, status update, failure
      # cleanup — across every fiber in this process and across processes
      # (the running server and a concurrent `index:retry` CLI wait for
      # each other). Two `CREATE`/`DROP INDEX CONCURRENTLY` statements on
      # the same table deadlock against each other: their wait-for-lock
      # and wait-for-snapshot phases interlock, and PostgreSQL aborts one
      # with 40P01. Managed DDL must therefore never overlap; ordinary
      # DML on `projections` never conflicts with the gate, so nothing
      # else is blocked — DDL turns from parallel to sequential, which is
      # the point.
      #
      # The lock is acquired by **polling** `pg_try_advisory_lock`, never
      # by blocking on `pg_advisory_lock`. A session blocked on the plain
      # advisory lock sits inside an open (implicit) transaction, and the
      # gate-holder's `CREATE INDEX CONCURRENTLY` snapshot-wait collects
      # concurrent transactions — including that waiter's — and waits for
      # its virtual xid, while the waiter waits for the gate: a deadlock
      # cycle PostgreSQL resolves by killing the queued fiber (observed
      # as B-46: publish returned 200 while the row stayed `pending`
      # forever). A `pg_try_advisory_lock` poll grants or returns false
      # immediately, so a waiter never holds a waiting transaction and
      # cannot be a counterparty in any such cycle. Serialisation is
      # unaffected: only the granted holder runs its DDL unit.
      def self.with_ddl_gate(db : DB::Connection, *, concurrent : Bool = true, & : -> T) : T forall T
        return yield unless concurrent
        with_ddl_gate_session(db) { yield }
      end

      # Polls `pg_try_advisory_lock` until the gate is granted. The try
      # form never waits inside PostgreSQL: a failed attempt returns
      # false immediately and the implicit transaction of the statement
      # completes at once, so the polling session never holds a waiting
      # transaction — the property that makes the gate deadlock-free
      # (see `with_ddl_gate`). Backoff doubles per failed attempt up to
      # `GATE_POLL_MAX`; a gate busy longer than `GATE_WARN_EVERY` logs a
      # warning so a wedged holder is visible. Runs forever otherwise —
      # a dead holder releases its session locks automatically.
      private def self.acquire_ddl_gate(db : DB::Connection) : Nil
        started = Time.instant
        next_warn = started + GATE_WARN_EVERY
        attempt = 0

        loop do
          granted = db.query_one(
            "SELECT pg_try_advisory_lock($1)",
            DDL_LOCK_KEY,
            as: Bool,
          )
          return if granted

          attempt += 1
          @@gate_refusals.add(1)
          now = Time.instant
          if now >= next_warn
            Log.warn do
              "Index DDL gate busy for #{(now - started).total_seconds.round(1)}s " \
              "(#{attempt} polls) — still waiting"
            end
            next_warn += GATE_WARN_EVERY
          end
          backoff = GATE_POLL_MIN * (2 ** Math.min(attempt - 1, 5))
          backoff = GATE_POLL_MAX if backoff > GATE_POLL_MAX
          sleep backoff
        end
      end

      # Unlocks the DDL gate once. Best-effort: a dead connection releases
      # its session locks by itself and the pool discards it, so the failure
      # is logged, never raised — it must not mask the protected work's
      # result (the same contract `with_ddl_gate` held before the split).
      private def self.release_ddl_gate(db : DB::Connection) : Nil
        begin
          db.exec("SELECT pg_advisory_unlock($1)", DDL_LOCK_KEY)
        rescue e : DB::Error
          Log.warn(exception: e) do
            "Index DDL gate unlock failed: #{e.class}: #{e.message}"
          end
        end
      end

      # Holds the DDL gate (the session-level advisory lock, see
      # `with_ddl_gate`) for the duration of the block — the caller-scoped
      # counterpart of the per-DDL-unit `with_ddl_gate`.
      #
      # ## Who needs this
      #
      # Code that runs managed DDL **inline inside its own transaction** —
      # `Domain::Scratch.dispose_definitions!` drops indexes with plain
      # `DROP INDEX` (AccessExclusive on the shared `projections` table)
      # inside the caller's transaction — must hold the gate across that
      # whole transaction. A background `CREATE INDEX CONCURRENTLY` fiber
      # holds ShareUpdateExclusive on the same table while it builds, and
      # its final phase waits for every transaction whose snapshot predates
      # the build: once the caller's transaction is open, an inline DROP
      # waiting for the CIC's lock while the CIC waits for the caller's
      # transaction is a deadlock cycle (40P01) PostgreSQL resolves by
      # killing the DROP. The dev domain watcher lived exactly this storm:
      # every teardown unit deadlocked three times, the cycle rolled back,
      # and the next save repeated it.
      #
      # ## The gate must come before the transaction
      #
      # Acquire the gate **before** opening the transaction. While the gate
      # is held, no background DDL fiber can start (its units poll-wait
      # app-side and never wait inside PostgreSQL), and in-flight fibers
      # finish before the gate is granted — their units hold the gate until
      # completion. An acquisition attempted mid-transaction would instead
      # poll the gate while the CIC holder waits for this transaction's
      # snapshot: an application-level cycle PostgreSQL cannot detect.
      # Callers that already hold the gate on the same connection (a nested
      # transaction opener under an outer wrapper) re-acquire it cheaply —
      # session-level advisory locks stack, and each acquisition is matched
      # by one unlock here.
      def self.with_ddl_gate_session(db : DB::Connection, & : -> T) : T forall T
        acquire_ddl_gate(db)
        begin
          yield
        ensure
          release_ddl_gate(db)
        end
      end

      # Computes the desired indexes for a doctype definition, diffs against
      # the current state in the `doctype_indexes` table, and spawns fibers
      # to execute the actual DDL.
      #
      # This method is safe to call multiple times — it's idempotent:
      # duplicate `DesiredIndex` entries are prevented by the UNIQUE constraint.
      #
      # DDL execution depends on `synchronous?`:
      # * `false` (default — production): the batch runs `CREATE INDEX
      #   CONCURRENTLY` / `DROP INDEX CONCURRENTLY` in a background fiber
      #   (`run_batch` with `async: true`) so the HTTP response is not
      #   blocked.
      # * `true` (test mode): the batch runs plain `CREATE INDEX` /
      #   `DROP INDEX` on a fresh singleton-pool connection on the caller's
      #   stack (`async: false`). See `@@synchronous`.
      def self.sync(db : DB::Connection, definition : Doctype::DoctypeDefinition) : Nil
        Facet::Telemetry.trace "index.sync" do |span|
          span["domain"] = definition.domain
          span["doc_type"] = definition.doctype
          desired = Planner.compute_desired(definition)
          current = fetch_current(db, definition.domain, definition.doctype)

          to_remove = current - desired
          to_add = desired - current

          span["to_add"] = to_add.size.to_s
          span["to_remove"] = to_remove.size.to_s
          span["synchronous"] = synchronous?.to_s

          unless to_remove.empty?
            # The removal becomes visible on another connection only after the
            # caller commits. Defer the drop until then, and let the drop
            # re-check the committed definition under the DDL gate.
            concurrent = !synchronous?
            Database.after_commit(db) do
              run_batch(BatchKind::Remove, definition.domain, definition.doctype, to_remove,
                concurrent: concurrent, async: concurrent, remaining: desired)
            end
          end

          unless to_add.empty?
            claims = insert_pending(db, to_add)
            unless claims.empty?
              # The claim rows become visible to the worker on another
              # connection only after the caller commits. Defer the build
              # until then so claim verification cannot skip it.
              concurrent = !synchronous?
              Database.after_commit(db) do
                run_batch(BatchKind::Create, definition.domain, definition.doctype, claims.keys.to_set,
                  concurrent: concurrent, async: concurrent, claims: claims)
              end
            end
          end
        end
      end

      # ── Domain disposal ────────────────────────────────────────────────

      # Marks every tracking row of `domain` as dropped and returns the
      # claimed rows. Used by `Domain::Scratch.dispose_definitions!` inside
      # its transaction, so a re-created definition can revive the tracking
      # row while the physical drops wait for the commit. The managed indexes
      # live on the shared `projections` table (partial indexes scoped by
      # `domain = '<d>'`), so deleting the tracking rows alone leaves the
      # real indexes behind. Nothing would ever drop them again — every
      # write and query plan would keep paying for a domain that no longer
      # exists.
      #
      # The caller's transaction opener holds the DDL gate across the whole
      # cycle (`Index::Manager.with_ddl_gate_session`, acquired before the
      # transaction opens): the plain `DROP INDEX` takes AccessExclusive on
      # the shared `projections` table, and a background `CREATE INDEX
      # CONCURRENTLY` fiber mid-build holds ShareUpdateExclusive while waiting
      # for transactions whose snapshot predates its build — the overlap is a
      # 40P01 cycle PostgreSQL resolves by killing the DROP. The dev domain
      # watcher, the publish and drop routes, and `Package::Uninstall.call`
      # hold it.
      def self.claim_domain_disposal(db : DB::Connection, domain : String) : Array(DisposalRow)
        rows = db.query_all(
          "SELECT id, domain, doc_type, field_name, index_type, index_name FROM doctype_indexes WHERE domain = $1",
          domain,
          as: {String, String, String, String, String, String},
        ).map do |row|
          DisposalRow.new(row[0], row[1], row[2], row[3], row[4], row[5])
        end
        return rows if rows.empty?

        db.exec(
          "UPDATE doctype_indexes SET status = 'dropped', error_message = NULL, " \
          "disposal_pending = true, updated_at = now() WHERE domain = $1",
          domain,
        )
        rows
      end

      # Runs the physical drops for rows claimed by `claim_domain_disposal`.
      # Runs after the caller's transaction commits, so no document row lock
      # is held while `DROP INDEX` waits for `projections`. A row whose key
      # was re-created by a later sync is left alone: the new definition owns
      # that physical index and clears `disposal_pending`. A failed drop keeps
      # a tracking row with `disposal_pending` so `index:retry` finishes it.
      # A failed DDL unit does not abort the caller: each runs in its own
      # savepoint when a transaction is open (`25P02` protection).
      def self.dispose_claimed_indexes(
        db : DB::Connection,
        rows : Array(DisposalRow),
        *,
        concurrent : Bool = true,
      ) : Nil
        return if rows.empty?

        rows.each do |row|
          dispose_pending_row(db, row, concurrent: concurrent)
        end
      end

      # Drops one tracked index whose definition was disposed. Returns `nil`
      # on success (including when a new definition revived the row — it owns
      # the index now), or the failure exception after recording it. The drop
      # keeps the configured statement timeout: it runs on the publish or
      # drop request after commit, not in an offline CLI process.
      def self.dispose_pending_row(
        db : DB::Connection,
        row : DisposalRow,
        *,
        concurrent : Bool = true,
      ) : Exception?
        drop_sql = Naming.drop_index_sql(row.domain, row.doc_type, row.field_name, row.index_type, concurrent: concurrent)
        begin
          with_disposal_savepoint(db, concurrent: concurrent) do
            with_ddl_gate(db, concurrent: concurrent) do
              # Re-check ownership inside the gate. A revived definition can
              # create its index only under the same gate, so holding it
              # through the drop, statistics cleanup, and row removal keeps
              # the tracking row and the physical index in step.
              current = db.query_one?(
                "SELECT id, disposal_pending FROM doctype_indexes " \
                "WHERE domain = $1 AND doc_type = $2 AND field_name = $3 AND index_type = $4",
                row.domain, row.doc_type, row.field_name, row.index_type,
                as: {String, Bool},
              )
              if current
                current_id, pending = current
                # A different row (re-created by sync) or a revived row owns
                # this index. Keep it and keep the tracking row.
                next false unless current_id == row.id && pending
              end

              need, _desired = stored_index_need(db, row.domain, row.doc_type, row.field_name, row.index_type)
              case need
              when StoredIndexNeed::Needed
                Log.info do
                  "Skipping index disposal for #{row.domain}.#{row.doc_type}.#{row.field_name} " \
                  "(#{row.index_type}): current definition requires it"
                end
                next false
              when StoredIndexNeed::Unreadable
                raise DefinitionUnreadable.new(
                  "doctype definition unreadable for #{row.domain}.#{row.doc_type}"
                )
              end

              exec_ddl_with_deadlock_retry(db, drop_sql, lift_timeout: false)
              drop_disposal_statistics(db, row)
              db.exec("DELETE FROM doctype_indexes WHERE id = $1 AND disposal_pending = true", row.id) if current
              true
            end
          end
          nil
        rescue ex
          Log.warn(exception: ex) do
            "Domain index disposal failed for #{row.domain}.#{row.doc_type}.#{row.field_name} " \
            "(#{row.index_type}): #{ex.class}: #{ex.message || "(no message)"}"
          end
          persist_disposal_failure(db, row, ex)
          ex
        end
      end

      # Drops the field statistics object once no other tracking row that
      # shares the object still needs it. Runs under the disposal DDL gate.
      # A failure runs through the caller's disposal failure path, so the
      # pending row keeps the cleanup retryable.
      private def self.drop_disposal_statistics(db : DB::Connection, row : DisposalRow) : Nil
        return unless Naming.statistics_index_type?(row.index_type)
        sibling = db.query_one?(
          "SELECT 1 FROM doctype_indexes " \
          "WHERE domain = $1 AND doc_type = $2 AND field_name = $3 " \
          "AND id <> $4 AND index_type = ANY($5) " \
          "AND (status <> 'dropped' OR disposal_pending) LIMIT 1",
          row.domain, row.doc_type, row.field_name, row.id,
          Naming::STATISTICS_INDEX_TYPES,
          as: Int32,
        )
        return if sibling

        exec_ddl_with_deadlock_retry(
          db,
          Naming.drop_statistics_sql(row.domain, row.doc_type, row.field_name),
          lift_timeout: false,
        )
      end

      # Records a failed deferred drop. The tracking row stays in the table
      # in `error` status with `disposal_pending`, so `index:retry` still
      # finds the index to clean up. A row that a re-created definition
      # already revived (`pending` or `active`, flag cleared) keeps its
      # state: that definition owns the physical index.
      private def self.persist_disposal_failure(db : DB::Connection, row : DisposalRow, ex : Exception) : Nil
        error_message = "#{ex.class}: #{ex.message || "(no message)"}"
        db.exec(
          "INSERT INTO doctype_indexes (domain, doc_type, field_name, index_type, index_name, status, error_message, disposal_pending) " \
          "VALUES ($1, $2, $3, $4, $5, 'error', $6, true) " \
          "ON CONFLICT (domain, doc_type, field_name, index_type) " \
          "DO UPDATE SET status = 'error', error_message = EXCLUDED.error_message, " \
          "disposal_pending = true, updated_at = now() " \
          "WHERE doctype_indexes.status IN ('dropped', 'error') AND doctype_indexes.disposal_pending",
          row.domain, row.doc_type, row.field_name, row.index_type, row.index_name, error_message,
        )
      rescue err
        Log.error(exception: err) do
          "Failed to keep index disposal tracking row for #{row.domain}.#{row.doc_type}.#{row.field_name}: " \
          "#{err.class}: #{err.message || "(no message)"}"
        end
      end

      # Wraps one non-concurrent DDL unit in a savepoint when `db` is
      # already inside a transaction, so a failed statement does not abort
      # the caller's transaction and poison every later statement on the
      # connection (PostgreSQL `25P02`, "current transaction is aborted").
      # The failure path can then still record (`record_drop_failure`) or
      # the disposal loop can continue with the next unit.
      #
      # A savepoint is a transaction, and an aborted transaction is only
      # recoverable *inside* one: when no transaction is open, a `BEGIN` /
      # `ROLLBACK` pair would start a fresh top-level transaction, run the
      # statement in it, and leave the connection in the same failed state
      # the wrapper exists to prevent. Outside a transaction the statement
      # is its own unit and a failure leaves the connection usable — so it
      # is yielded unchanged.
      private def self.with_disposal_savepoint(db : DB::Connection, *, concurrent : Bool, & : -> T) : T forall T
        return yield if concurrent
        return yield unless Database.transaction_open?(db)
        Database.with_transaction(db) { yield }
      end

      # The attempt-level counterpart of `with_disposal_savepoint`: a deadlock
      # aborts the transaction it happens in, and a savepoint is the only
      # boundary that rolls that abort back while keeping the caller's
      # transaction alive. Outside a transaction the statement is its own
      # unit (the implicit transaction PG rolls back by itself), so it is
      # yielded unchanged.
      private def self.with_attempt_savepoint(db : DB::Connection, & : -> T) : T forall T
        return yield unless Database.transaction_open?(db)
        Database.with_transaction(db) { yield }
      end

      # ── Single-index rebuild / removal (shared with RetryCLI) ───────

      # Rebuilds one managed index under the DDL gate: best-effort removal
      # of any half-built leftover, `CREATE INDEX CONCURRENTLY` with
      # deadlock retry, and the field's statistics object (an earlier
      # failed attempt may have died before reaching it). Raises on
      # failure — the caller owns the `doctype_indexes` status transitions
      # around it. Shared by the `index:retry` CLI and the HTTP retry
      # endpoint.
      #
      # The leftover removal runs inside the gate: a failed attempt's
      # `CREATE INDEX CONCURRENTLY` commits its phase-one catalog row, and
      # a removal that silently failed outside the gate would let the
      # CREATE's `IF NOT EXISTS` match the INVALID leftover by name and
      # mark it `active`.
      def self.rebuild_index(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        field_name : String,
        index_type : String,
        *,
        max_attempts : Int = RETRY_MAX_ATTEMPTS,
      ) : Nil
        sql = Naming.create_index_sql(domain, doc_type, field_name, index_type)
        drop_sql = Naming.drop_index_sql(domain, doc_type, field_name, index_type)

        with_ddl_gate(db) do
          begin
            db.exec(drop_sql)
          rescue
            # Best-effort cleanup — the CREATE's own failure path re-runs
            # the drop between deadlock attempts.
          end
          exec_ddl_with_deadlock_retry(db, sql, drop_sql, max_attempts: max_attempts)
          if stats_sql = Naming.create_statistics_sql(domain, doc_type, field_name, index_type)
            exec_ddl_with_deadlock_retry(db, stats_sql, max_attempts: max_attempts)
          end
        end
      end

      # Removes one managed index under the DDL gate: `DROP INDEX` with
      # deadlock retry, plus the field's statistics object when no sibling
      # index of the same field still needs it (*desired* carries the
      # doctype's remaining desired set). Raises on failure — the caller
      # owns the status transitions and decides whether a failure blocks
      # it.
      def self.remove_index(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        field_name : String,
        index_type : String,
        desired : Set(DesiredIndex) = Set(DesiredIndex).new,
        *,
        max_attempts : Int = RETRY_MAX_ATTEMPTS,
      ) : Nil
        with_ddl_gate(db) do
          exec_ddl_with_deadlock_retry(
            db,
            Naming.drop_index_sql(domain, doc_type, field_name, index_type),
            max_attempts: max_attempts,
          )
          still_needed = desired.any? do |other|
            other.field_name == field_name &&
              !Naming.create_statistics_sql(other.domain, other.doc_type, other.field_name, other.index_type).nil?
          end
          unless still_needed || Naming.create_statistics_sql(domain, doc_type, field_name, index_type).nil?
            exec_ddl_with_deadlock_retry(
              db,
              Naming.drop_statistics_sql(domain, doc_type, field_name),
              max_attempts: max_attempts,
            )
          end
        end
      end

      # ── HTTP retry endpoint ──────────────────────────────────────

      # Outcome of `enqueue_retry`.
      enum RetryOutcome
        # The row was claimed (`pending`) and a background fiber runs the
        # DDL.
        Enqueued
        # No `doctype_indexes` row carries the id.
        NotFound
        # The row is not retryable — an `active` or `dropped` row, or a
        # `pending` row fresh enough to belong to a live DDL fiber.
        NotRetryable
        # The doctype behind the row does not exist or its definition does
        # not parse — the row was left untouched.
        DoctypeUnreadable
      end

      # Result of `enqueue_retry`. `status` carries the row's current
      # status for `NotRetryable` (a diagnostic for the 409 message) and
      # `pending` for `Enqueued`.
      record RetryRequest, outcome : RetryOutcome, status : String? = nil

      # Requests an asynchronous rebuild of one `doctype_indexes` row — the
      # HTTP counterpart of `index:retry` for a single row (the platform
      # indexes page). The synchronous part reads the row, refuses
      # non-retryable statuses, re-checks the index against the current
      # doctype definition (a field that left the definition schedules a
      # removal; an unreadable definition refuses), and claims the row with
      # one conditional UPDATE — `error` rows, and `pending` rows stale
      # beyond `PENDING_STALE_MINUTES` (a fresh `pending` row belongs to a
      # live DDL fiber). The claim is the concurrency guard: racing
      # requests serialise on the row lock, the loser re-evaluates the
      # predicate against the winner's committed `updated_at`, and exactly
      # one claim wins. The DDL then runs in a tracked background fiber
      # (drained by `wait_for_pending_fibers` at shutdown) on a fresh
      # pooled connection, under the DDL gate — the HTTP response never
      # blocks on it.
      def self.enqueue_retry(db : DB::Connection, row_id : String) : RetryRequest
        row = fetch_tracking_row(db, row_id)
        return RetryRequest.new(RetryOutcome::NotFound) unless row

        _id, domain, doc_type, _field_name, _index_type, _index_name, status, retryable = row

        # Cheap status gate before the definition fetch: an `active` or
        # `dropped` row, and a `pending` row fresh enough to belong to a
        # live DDL fiber, are refused without touching the doctype. Rows
        # owned by a domain disposal are left to `index:retry`. The claim
        # re-checks the full predicate atomically.
        unless retryable
          return RetryRequest.new(RetryOutcome::NotRetryable, status)
        end

        defn = begin
          Doctype::DefinitionStore.fetch(db, "#{domain}.#{doc_type}")
        rescue
          nil
        end
        return RetryRequest.new(RetryOutcome::DoctypeUnreadable) if defn.nil?

        claim = claim_retry(db, row_id)
        unless claim
          current = db.query_one("SELECT status FROM doctype_indexes WHERE id = $1", row_id, as: String)
          return RetryRequest.new(RetryOutcome::NotRetryable, current)
        end

        track_fiber { run_retry(row[0..5], claim) }

        RetryRequest.new(RetryOutcome::Enqueued, "pending")
      end

      # Reads one tracking row for the retry flow. `retryable` mirrors the
      # claim's predicate (`error`, or `pending` stale beyond
      # `PENDING_STALE_MINUTES`) so the refusal answers before the
      # definition fetch — a mid-flight row must be refused regardless of
      # the doctype's state. Computed in SQL, so the server clock that
      # decides staleness is the same one the claim uses.
      private def self.fetch_tracking_row(db : DB::Connection, row_id : String)
        db.query_one?(<<-SQL, row_id,
          SELECT id, domain, doc_type, field_name, index_type, index_name, status,
                 (NOT disposal_pending
                  AND (status = 'error'
                       OR (status = 'pending' AND updated_at < now() - make_interval(mins => #{PENDING_STALE_MINUTES})))) AS retryable
          FROM doctype_indexes WHERE id = $1
        SQL


          as: {String, String, String, String, String, String, String, Bool},
        )
      end

      # Claims one row for a background rebuild or removal: the conditional
      # UPDATE is the retry guard. `active` / `dropped` rows, fresh `pending`
      # rows, and rows owned by a domain disposal fail the predicate; two
      # racing claims serialise on the row lock and the loser re-evaluates
      # against the winner's committed `updated_at`. The returned claim binds
      # the background job to this exact row state.
      def self.claim_retry(db : DB::Connection, row_id : String) : TrackingClaim?
        row = db.query_one?(<<-SQL, row_id, as: {String, Time})
          UPDATE doctype_indexes
          SET status = 'pending', error_message = NULL, disposal_pending = false, updated_at = now()
          WHERE id = $1
            AND NOT disposal_pending
            AND (
              status = 'error'
              OR (status = 'pending' AND updated_at < now() - make_interval(mins => #{PENDING_STALE_MINUTES}))
            )
          RETURNING id, updated_at
        SQL
        row ? TrackingClaim.new(row[0], row[1]) : nil
      end

      # Claims one tracking row for the CLI after it re-checked the
      # definition under the DDL gate. The row must still carry the
      # `updated_at` and disposal flag the CLI read. A pending disposal can
      # be taken over only when the definition came back and still wants
      # the index (the `disposal_pending = true` branch).
      def self.claim_verified_row(
        db : DB::Connection,
        row_id : String,
        expected_updated_at : Time,
        *,
        disposal_pending : Bool,
      ) : TrackingClaim?
        row = db.query_one?(<<-SQL, row_id, expected_updated_at, disposal_pending, as: {String, Time})
          UPDATE doctype_indexes
          SET status = 'pending', error_message = NULL, disposal_pending = false, updated_at = now()
          WHERE id = $1
            AND updated_at = $2
            AND disposal_pending = $3
            AND (
              ($3 AND status IN ('dropped', 'error'))
              OR (NOT $3 AND (
                status = 'error'
                OR (status = 'pending' AND updated_at < now() - make_interval(mins => #{PENDING_STALE_MINUTES}))
              ))
            )
          RETURNING id, updated_at
        SQL
        row ? TrackingClaim.new(row[0], row[1]) : nil
      end

      # The background body of one claimed retry. The uncached definition is
      # re-read under the DDL gate and decides rebuild or removal, so a schema
      # edit that changed the answer while the job waited is respected.
      private def self.run_retry(
        row : {String, String, String, String, String, String},
        claim : TrackingClaim,
      ) : Nil
        _id, domain, doc_type, field_name, index_type, index_name = row
        Database.with_db(:read_write) do |ddb|
          with_ddl_gate(ddb) do
            unless claim.valid?(ddb)
              Log.info do
                "Skipping enqueued index retry for #{domain}.#{doc_type}.#{field_name}: claim changed"
              end
              next
            end

            lookup = Doctype::DefinitionStore.lookup_uncached(ddb, "#{domain}.#{doc_type}")
            if lookup.unreadable?
              error_message = "doctype definition unreadable for #{domain}.#{doc_type}: #{lookup.error || "unknown error"}"
              Log.error { "Enqueued index retry skipped for #{domain}.#{doc_type}.#{field_name}: #{error_message}" }
              mark_retry_read_failure(ddb, claim, error_message)
              next
            end
            desired = if defn = lookup.definition
                        Planner.compute_desired(defn)
                      else
                        Set(DesiredIndex).new
                      end
            if retry_index_desired?(desired, domain, doc_type, field_name, index_type)
              rebuild_retry_index(ddb, domain, doc_type, field_name, index_type, index_name, claim)
            else
              remove_retry_index(ddb, row, desired, claim)
            end
          end
        end
      end

      # Marks a claimed retry as failed when the stored definition cannot be
      # read. The row stays retryable (`error`, not `dropped` or `active`) and
      # no index DDL runs.
      private def self.mark_retry_read_failure(
        db : DB::Connection,
        claim : TrackingClaim,
        error_message : String,
      ) : Nil
        db.exec(
          "UPDATE doctype_indexes SET status = 'error', error_message = $1, updated_at = now() " \
          "WHERE id = $2 AND updated_at = $3 AND status = 'pending' AND NOT disposal_pending",
          error_message, claim.id, claim.updated_at,
        )
      end

      # Checks the committed doctype definition for one managed index under
      # the caller's DDL gate. A parse or read error fails closed as
      # `Unreadable`; a missing definition confirms the index is no longer
      # needed.
      private def self.stored_index_need(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        field_name : String,
        index_type : String,
      ) : {StoredIndexNeed, Set(DesiredIndex)}
        lookup = Doctype::DefinitionStore.lookup_uncached(db, "#{domain}.#{doc_type}")
        return {StoredIndexNeed::Unreadable, Set(DesiredIndex).new} if lookup.unreadable?
        return {StoredIndexNeed::Missing, Set(DesiredIndex).new} if lookup.missing?

        if defn = lookup.definition
          desired = Planner.compute_desired(defn)
          wanted = desired.any? do |idx|
            idx.field_name == field_name && idx.index_type == index_type
          end
          {wanted ? StoredIndexNeed::Needed : StoredIndexNeed::NotNeeded, desired}
        else
          {StoredIndexNeed::Unreadable, Set(DesiredIndex).new}
        end
      end

      private def self.retry_index_desired?(
        desired : Set(DesiredIndex),
        domain : String,
        doc_type : String,
        field_name : String,
        index_type : String,
      ) : Bool
        desired.any? do |idx|
          idx.domain == domain && idx.doc_type == doc_type &&
            idx.field_name == field_name && idx.index_type == index_type
        end
      end

      # Runs one claimed rebuild: the DDL on a fresh pooled connection, then
      # the status settles to `active` or back to `error` with the message
      # stored. A connection-level failure leaves the row `pending` — the
      # stale-pending rule of a later retry run recovers it.
      private def self.rebuild_retry_index(
        ddb : DB::Connection,
        domain : String,
        doc_type : String,
        field_name : String,
        index_type : String,
        index_name : String,
        claim : TrackingClaim,
      ) : Nil
        begin
          rebuild_index(ddb, domain, doc_type, field_name, index_type)
          ddb.exec(
            "UPDATE doctype_indexes SET status = 'active', disposal_pending = false, updated_at = now() " \
            "WHERE id = $1 AND updated_at = $2 AND status = 'pending' AND NOT disposal_pending",
            claim.id, claim.updated_at,
          )
        rescue ex
          error_message = "#{ex.class}: #{ex.message || "(no message)"}"
          Log.error(exception: ex) do
            "Enqueued index retry failed for #{domain}.#{doc_type}.#{field_name} " \
            "(#{index_type}, index_name=#{index_name}): #{error_message}"
          end
          ddb.exec(
            "UPDATE doctype_indexes SET status = 'error', error_message = $1, disposal_pending = false, " \
            "updated_at = now() WHERE id = $2 AND updated_at = $3 AND status = 'pending' AND NOT disposal_pending",
            error_message, claim.id, claim.updated_at,
          )
        end
      end

      # Runs one claimed removal: the drop is best-effort — a leftover index
      # is a performance problem, never a correctness one — and the row
      # always settles to `dropped` so future syncs stay unblocked.
      private def self.remove_retry_index(
        ddb : DB::Connection,
        row : {String, String, String, String, String, String},
        desired : Set(DesiredIndex),
        claim : TrackingClaim,
      ) : Nil
        _id, domain, doc_type, field_name, index_type, _index_name = row
        begin
          remove_index(ddb, domain, doc_type, field_name, index_type, desired)
        rescue ex
          Log.warn(exception: ex) do
            "Enqueued index retry DROP failed for #{domain}.#{doc_type}.#{field_name}: " \
            "#{ex.class}: #{ex.message || "(no message)"}"
          end
        end

        ddb.exec(
          "UPDATE doctype_indexes SET status = 'dropped', disposal_pending = false, updated_at = now() " \
          "WHERE id = $1 AND updated_at = $2 AND status = 'pending' AND NOT disposal_pending",
          claim.id, claim.updated_at,
        )
      end

      # ── Current state queries ──────────────────────────────────────────

      # Fetches all non-dropped index records for a given domain/doctype.
      private def self.fetch_current(
        db : DB::Connection,
        domain : String,
        doc_type : String,
      ) : Set(DesiredIndex)
        result = Set(DesiredIndex).new

        rows = db.query_all(
          <<-SQL,
            SELECT field_name, index_type
            FROM doctype_indexes
            WHERE domain = $1 AND doc_type = $2 AND status IN ('pending', 'active', 'error')
              AND NOT disposal_pending
          SQL
          domain, doc_type,
          as: {String, String}
        )

        rows.each do |field_name, index_type|
          result << DesiredIndex.new(domain, doc_type, field_name, index_type)
        end

        result
      end

      # Inserts pending rows for new desired indexes. A row left `dropped`
      # by a domain disposal or index removal, or still marked
      # `disposal_pending`, is revived to `pending` when the definition comes
      # back: the key owns one physical index, and the new definition must be
      # able to track it. Any other status wins — another sync already owns
      # the row.
      private def self.insert_pending(
        db : DB::Connection,
        to_add : Set(DesiredIndex),
      ) : Hash(DesiredIndex, TrackingClaim)
        claims = Hash(DesiredIndex, TrackingClaim).new
        to_add.each do |idx|
          index_name = Naming.index_name(idx.domain, idx.doc_type, idx.field_name, idx.index_type)
          row = db.query_one?(
            <<-SQL,
              INSERT INTO doctype_indexes (domain, doc_type, field_name, index_type, index_name, status)
              VALUES ($1, $2, $3, $4, $5, 'pending')
              ON CONFLICT (domain, doc_type, field_name, index_type) DO UPDATE
              SET index_name = EXCLUDED.index_name, status = 'pending',
                  error_message = NULL, disposal_pending = false, updated_at = now()
              WHERE doctype_indexes.status = 'dropped' OR doctype_indexes.disposal_pending
              RETURNING id, updated_at
            SQL
            idx.domain, idx.doc_type, idx.field_name, idx.index_type, index_name,
            as: {String, Time},
          )
          claims[idx] = TrackingClaim.new(row[0], row[1]) if row
        end
        claims
      end

      # ── DDL execution (background fibers) ──────────────────────────────
      # ── DDL execution (batch executors) ──────────────────────

      # Selects create vs. drop for `run_batch`.
      enum BatchKind
        Create
        Remove
      end

      # Runs the per-index DDL batch for one doctype — the shared body of
      # the spawn/inline, create/remove executor quartet.
      #
      # `concurrent` selects the `CONCURRENTLY` DDL form; `async` wraps the
      # batch in `track_fiber`, so a background fiber owns the whole
      # per-doctype loop and the HTTP response is not blocked by DDL. The
      # inline form (`async: false`) runs on the caller's stack — the spec
      # suite's synchronous mode opts into it to avoid both the SHARE-lock
      # contention against `TRUNCATE` and the background-fiber lifecycle
      # overhead.
      #
      # Each index runs under the DDL gate (see `with_ddl_gate`): managed
      # index DDL on `projections` is serialised, because two `CREATE INDEX
      # CONCURRENTLY` statements on one table deadlock against each other —
      # not only against the per-test `TRUNCATE` of the spec suite. When a
      # draft or publish copies a whole domain, one fiber per doctype used
      # to race; only the gate ordering makes the multi-doctype template
      # creation safe. Deadlock from an outside party is retried with
      # backoff inside `exec_ddl_with_deadlock_retry` before the row
      # settles into `error` status, where the `facet index:retry` command
      # picks it up.
      private def self.run_batch(
        kind : BatchKind,
        domain : String,
        doc_type : String,
        indexes : Set(DesiredIndex),
        *,
        concurrent : Bool,
        async : Bool,
        remaining : Set(DesiredIndex) = Set(DesiredIndex).new,
        claims : Hash(DesiredIndex, TrackingClaim)? = nil,
      ) : Nil
        if async
          track_fiber { run_batch_once(kind, domain, doc_type, indexes, concurrent, async, remaining, claims) }
        else
          run_batch_once(kind, domain, doc_type, indexes, concurrent, async, remaining, claims)
        end
      end

      # The batch body: one pooled connection, one per-index loop, and a
      # logging rescue. The rescue covers the cases where the fiber could
      # not even acquire a connection, or the per-index loop raised
      # before / between iterations (pool closed, "Database not
      # initialized", a poisoned connection). None of the pending rows for
      # this doctype will have been touched — they remain in `pending`
      # status for a later `index:retry` run. The inline variant has the
      # same semantics: the doctype create itself (the HTTP /
      # `with_transaction` that preceded this call) is NOT rolled back —
      # failures surface as an `error` row that `index:retry` re-attempts.
      private def self.run_batch_once(
        kind : BatchKind,
        domain : String,
        doc_type : String,
        indexes : Set(DesiredIndex),
        concurrent : Bool,
        async : Bool,
        remaining : Set(DesiredIndex) = Set(DesiredIndex).new,
        claims : Hash(DesiredIndex, TrackingClaim)? = nil,
      ) : Nil
        begin
          Database.with_db(:read_write) do |db|
            indexes.each do |idx|
              case kind
              in BatchKind::Create
                claim = claims.try(&.[idx]?)
                next unless claim
                create_one_index(db, idx, claim, concurrent: concurrent)
              in BatchKind::Remove
                drop_one_index(db, idx, concurrent: concurrent, remaining: remaining)
              end
            end
          end
        rescue ex
          mode = async ? "fiber" : "inline"
          verb = kind.create? ? "creation" : "removal"
          Log.error(exception: ex) do
            "Index #{verb} #{mode} failed for #{domain}.#{doc_type} " \
            "before completing (#{indexes.size} pending): #{ex.class}: #{ex.message || "(no message)"}"
          end
        end
      end

      # Runs one `CREATE INDEX` (concurrent or not, per the `concurrent`
      # flag) against `db`, then updates `doctype_indexes` to `active` or
      # `error` accordingly. Best-effort `DROP INDEX` cleanup runs on
      # failure so PG does not keep an INVALID index around.
      #
      # Shared by the async create batch (`concurrent: true`) and the
      # inline create batch (`concurrent: false`) through `run_batch`.
      private def self.create_one_index(
        db : DB::Connection,
        idx : DesiredIndex,
        claim : TrackingClaim,
        *,
        concurrent : Bool,
      ) : Nil
        index_name = Naming.index_name(idx.domain, idx.doc_type, idx.field_name, idx.index_type)
        sql = Naming.create_index_sql(idx.domain, idx.doc_type, idx.field_name, idx.index_type, concurrent: concurrent)
        drop_sql = Naming.drop_index_sql(idx.domain, idx.doc_type, idx.field_name, idx.index_type, concurrent: concurrent)

        begin
          with_ddl_gate(db, concurrent: concurrent) do
            # A domain teardown or a newer sync can change the tracking row
            # while this job waits for the gate. Verify the claim before any
            # index statement so the build never creates an untracked index
            # or overwrites the new row state.
            unless claim.valid?(db)
              Log.info do
                "Skipping index creation for #{idx.domain}.#{idx.doc_type}.#{idx.field_name}: claim changed"
              end
              next
            end

            begin
              if physical_index_invalid?(db, index_name)
                exec_ddl_with_deadlock_retry(db, drop_sql)
              end
              exec_ddl_with_deadlock_retry(db, sql, drop_sql)
              create_field_statistics(db, idx)
              db.exec(
                "UPDATE doctype_indexes SET status = 'active', updated_at = now() " \
                "WHERE id = $1 AND updated_at = $2 AND status = 'pending' AND NOT disposal_pending",
                claim.id, claim.updated_at,
              )
            rescue ex
              # Best-effort cleanup of any partial / invalid index that
              # PostgreSQL may have left behind from the failed CREATE.
              # Bare `rescue` is intentional: we must not mask the
              # original CREATE failure with a DROP failure.
              begin
                exec_ddl_with_deadlock_retry(db, drop_sql)
              rescue e
                Log.warn(exception: e) do
                  "Best-effort DROP INDEX cleanup failed for #{idx.domain}.#{idx.doc_type}.#{idx.field_name} (#{idx.index_type}): #{e.class}: #{e.message}"
                end
              end

              record_create_failure(db, idx, index_name, sql, ex, claim)
            end
          end
        rescue ex
          # The gate acquisition itself failed (a dead connection is the
          # realistic case). The row must not stay `pending` behind a
          # successful caller — mark it failed like any other create
          # error. When the connection is dead the marking UPDATE raises
          # too; the batch rescue logs it and `index:retry` recovers the
          # stale row later.
          record_create_failure(db, idx, index_name, sql, ex, claim, stage: "gate acquisition")
        end
      end

      # True when an index with this name exists but is invalid (for example
      # a leftover from a failed `DROP INDEX CONCURRENTLY`). `CREATE INDEX IF
      # NOT EXISTS` skips such an index, so the create path must rebuild it
      # before marking the tracking row active.
      private def self.physical_index_invalid?(db : DB::Connection, index_name : String) : Bool
        db.query_one?(
          "SELECT NOT i.indisvalid FROM pg_index i WHERE i.indexrelid = to_regclass($1)",
          index_name,
          as: Bool,
        ) == true
      end

      # Persists a failed create attempt: logs a class-qualified message
      # and marks the tracking row `error`. `stage` distinguishes the DDL
      # statement itself from the DDL-gate acquisition around it. Raises
      # through when the connection is dead — the batch rescue logs that,
      # and `index:retry` recovers the row from `pending` later.
      private def self.record_create_failure(
        db : DB::Connection,
        idx : DesiredIndex,
        index_name : String,
        sql : String,
        ex : Exception,
        claim : TrackingClaim,
        *,
        stage : String = "ddl",
      ) : Nil
        error_message = "#{ex.class}: #{ex.message || "(no message)"}"

        Log.error(exception: ex) do
          "Index creation failed for #{idx.domain}.#{idx.doc_type}.#{idx.field_name} " \
          "(#{idx.index_type}, index_name=#{index_name}, stage=#{stage}): #{error_message} | SQL: #{sql}"
        end

        db.exec(
          "UPDATE doctype_indexes SET status = 'error', error_message = $1, updated_at = now() " \
          "WHERE id = $2 AND updated_at = $3 AND status = 'pending' AND NOT disposal_pending",
          error_message, claim.id, claim.updated_at,
        )
      end

      # Creates the field's extended statistics object, if the index type
      # has one (see `Naming.create_statistics_sql`). Best effort: the
      # index is the contract, and the statistics object only steers the
      # planner towards it, so a failure logs and leaves the index active.
      #
      # The object is created under the same DDL gate and with the same
      # concurrency as the index. `CREATE STATISTICS` has no
      # `CONCURRENTLY` form, so it takes the same `SHARE UPDATE EXCLUSIVE`
      # lock a plain `CREATE INDEX` does — writes keep flowing. A newly
      # created object has no collected data until the next `ANALYZE` on
      # `projections` (autovacuum reaches the table, or an operator runs
      # `ANALYZE projections` after a bulk load).
      private def self.create_field_statistics(
        db : DB::Connection,
        idx : DesiredIndex,
      ) : Nil
        sql = Naming.create_statistics_sql(idx.domain, idx.doc_type, idx.field_name, idx.index_type)
        return if sql.nil?

        exec_ddl_with_deadlock_retry(db, sql)
      rescue ex
        Log.warn(exception: ex) do
          "Statistics creation failed for #{idx.domain}.#{idx.doc_type}.#{idx.field_name} " \
          "(#{idx.index_type}): #{ex.class}: #{ex.message || "(no message)"}"
        end
      end

      # Drops the field's statistics object. The object is shared by every
      # btree variant of a field, so it goes only when no remaining
      # desired index for that field needs it. Best effort, like the
      # create path.
      private def self.drop_field_statistics(
        db : DB::Connection,
        idx : DesiredIndex,
        remaining : Set(DesiredIndex),
      ) : Nil
        still_needed = remaining.any? do |other|
          other.field_name == idx.field_name &&
            !Naming.create_statistics_sql(other.domain, other.doc_type, other.field_name, other.index_type).nil?
        end
        return if still_needed
        return if Naming.create_statistics_sql(idx.domain, idx.doc_type, idx.field_name, idx.index_type).nil?

        exec_ddl_with_deadlock_retry(db, Naming.drop_statistics_sql(idx.domain, idx.doc_type, idx.field_name))
      rescue ex
        Log.warn(exception: ex) do
          "Statistics removal failed for #{idx.domain}.#{idx.doc_type}.#{idx.field_name} " \
          "(#{idx.index_type}): #{ex.class}: #{ex.message || "(no message)"}"
        end
      end

      # Runs one DDL statement with a bounded retry on PG deadlock
      # (SQLSTATE 40P01). `CREATE INDEX CONCURRENTLY` cannot run inside a
      # transaction block (it manages its own internal transactions), so
      # we simply re-issue the statement after an exponential backoff.
      #
      # When *drop_sql* is given, it runs between attempts: a failed
      # CREATE CONCURRENTLY already committed its phase-one catalog row,
      # so a half-built index with the target name exists, and the next
      # `CREATE INDEX CONCURRENTLY IF NOT EXISTS` would match that
      # leftover by name and silently keep an INVALID index while the
      # tracking row turns `active`.
      #
      # A deadlock aborts the transaction it happens in. When the caller is
      # already inside a transaction (the inline path — `concurrent:
      # false`), an immediate retry on the same connection would answer
      # `25P02` ("current transaction is aborted") instead of retrying the
      # DDL, and the caller's transaction would be poisoned. Each attempt
      # therefore runs in its own savepoint when a transaction is open, so
      # the abort is rolled back before the next attempt (see
      # `with_attempt_savepoint`).
      #
      # The caller serialises against sibling DDL — the runtime path and
      # the `index:retry` CLI wrap this in `with_ddl_gate`. Used by
      # `create_one_index` / `drop_one_index` and by `index:retry`, which
      # passes a larger attempt budget.
      def self.exec_ddl_with_deadlock_retry(
        db : DB::Connection,
        sql : String,
        drop_sql : String? = nil,
        max_attempts : Int = MAX_DDL_ATTEMPTS,
        *,
        lift_timeout : Bool = true,
      ) : Nil
        @@managed_ddl_ops.add(1)
        # Inside a caller's transaction the caller's statement budget
        # governs: lifting it there would turn a contended inline DROP
        # (e.g. a draft-domain disposal racing a live CIC) into an
        # unbounded block inside someone else's transaction. Deferred
        # domain-disposal drops opt out with `lift_timeout: false` too:
        # they run on the request connection after commit. Only
        # transaction-free managed DDL — the background CIC, the retry
        # fibers and the CLI — lifts the budget.
        previous_timeout : String? = nil
        if lift_timeout && !Database.transaction_open?(db)
          previous_timeout = lift_statement_timeout(db)
        end
        begin
          attempts = 0
          loop do
            deadlock : PQ::PQError? = nil
            begin
              with_attempt_savepoint(db) { db.exec(sql) }
            rescue ex : PQ::PQError
              # SQLSTATE lives in the field tagged `:code`. 40P01 = deadlock_detected.
              raise ex unless deadlock_detected?(ex)
              deadlock = ex
            end
            return unless failure = deadlock

            attempts += 1
            db.exec(drop_sql) if drop_sql
            raise failure if attempts >= max_attempts
            sleep 25.milliseconds * (2 ** (attempts - 1))
          end
        ensure
          restore_statement_timeout(db, previous_timeout) if previous_timeout
        end
      end

      # True when the PG error is a detected deadlock (SQLSTATE 40P01).
      private def self.deadlock_detected?(ex : PQ::PQError) : Bool
        Util::PgError.sqlstate(ex) == "40P01"
      end

      # Lifts the session `statement_timeout` for one managed DDL unit and
      # returns the previous setting. The server process installs an
      # interactive budget on every pooled connection
      # (`database.statement_timeout_ms`, applied by the `Database.init`
      # setup hook) to bound runaway request work — but a `CREATE INDEX
      # CONCURRENTLY` can legitimately wait for long concurrent
      # transactions in its snapshot-wait phase, and the budget kills it
      # with 57014 ("canceling statement due to statement timeout")
      # mid-build. The CLI entry points keep no timeout for the same
      # reason (see `doc/backend/workflow.md` → Database quirks). The
      # caller skips the lift inside an open transaction — there the
      # caller's budget governs, because an unbounded block inside
      # someone else's transaction is unacceptable. The `ensure` in
      # `exec_ddl_with_deadlock_retry` restores the captured value on
      # every path, so the pooled connection keeps protecting request
      # work after the unit.
      private def self.lift_statement_timeout(db : DB::Connection) : String
        previous = db.query_one("SELECT current_setting('statement_timeout')", as: String)
        db.exec("SELECT set_config('statement_timeout', '0', false)")
        previous
      end

      # Restores the session `statement_timeout` captured by
      # `lift_statement_timeout`. Best-effort: a dead connection cannot be
      # repaired here — the next use of the pooled connection fails the
      # same way it would have, and any freshly created pool connection
      # re-applies the configured budget in the `Database.init` setup hook.
      private def self.restore_statement_timeout(db : DB::Connection, previous : String) : Nil
        db.exec("SELECT set_config('statement_timeout', $1, false)", previous)
      rescue ex
        Log.warn(exception: ex) do
          "Failed to restore statement_timeout after managed DDL: #{ex.class}: #{ex.message || "(no message)"}"
        end
      end

      # Runs one `DROP INDEX` (concurrent or not, per the `concurrent` flag)
      # against `db`, then updates `doctype_indexes` to `dropped`. On
      # failure the row is still marked `dropped` (a leftover PG index may
      # need manual cleanup) with an `error_message` for visibility. The
      # field's statistics object goes with the last btree variant of the
      # field (see `drop_field_statistics`).
      #
      # Shared by the async remove batch (`concurrent: true`) and the
      # inline remove batch (`concurrent: false`) through `run_batch`.
      private def self.drop_one_index(
        db : DB::Connection,
        idx : DesiredIndex,
        *,
        concurrent : Bool,
        remaining : Set(DesiredIndex) = Set(DesiredIndex).new,
      ) : Nil
        index_name = Naming.index_name(idx.domain, idx.doc_type, idx.field_name, idx.index_type)
        sql = Naming.drop_index_sql(idx.domain, idx.doc_type, idx.field_name, idx.index_type, concurrent: concurrent)

        begin
          with_ddl_gate(db, concurrent: concurrent) do
            need, stored_desired = stored_index_need(db, idx.domain, idx.doc_type, idx.field_name, idx.index_type)
            case need
            when StoredIndexNeed::Needed
              Log.info do
                "Skipping index removal for #{idx.domain}.#{idx.doc_type}.#{idx.field_name} " \
                "(#{idx.index_type}): current definition requires it"
              end
              next
            when StoredIndexNeed::Unreadable
              Log.warn do
                "Skipping index removal for #{idx.domain}.#{idx.doc_type}.#{idx.field_name} " \
                "(#{idx.index_type}): current definition is unreadable"
              end
              next
            end
            remaining_for_stats = need == StoredIndexNeed::NotNeeded ? stored_desired : remaining
            begin
              # A failed unit inside an ambient transaction (inline mode,
              # `concurrent: false`) would abort that transaction, and the
              # `record_drop_failure` write below would then fail with `25P02`.
              # The savepoint scopes the unit so the failure path still
              # records. See `with_disposal_savepoint`.
              with_disposal_savepoint(db, concurrent: concurrent) do
                exec_ddl_with_deadlock_retry(db, sql)
                drop_field_statistics(db, idx, remaining_for_stats)
                db.exec(
                  "UPDATE doctype_indexes SET status = 'dropped', updated_at = now() WHERE index_name = $1",
                  index_name
                )
              end
            rescue ex
              record_drop_failure(db, idx, index_name, sql, ex)
            end
          end
        rescue ex
          # Gate acquisition failed — same contract as a failed DROP: the
          # row is still marked `dropped` so future syncs are not blocked,
          # with the message stored for the operator.
          record_drop_failure(db, idx, index_name, sql, ex, stage: "gate acquisition")
        end
      end

      # Persists a failed removal attempt. The row is always marked
      # `dropped` (a leftover PG index may need manual cleanup) so future
      # syncs are not blocked; the class-qualified message is stored for
      # the operator. Raises through when the connection is dead.
      private def self.record_drop_failure(
        db : DB::Connection,
        idx : DesiredIndex,
        index_name : String,
        sql : String,
        ex : Exception,
        *,
        stage : String = "ddl",
      ) : Nil
        error_message = "#{ex.class}: #{ex.message || "(no message)"}"

        Log.error(exception: ex) do
          "Index removal failed for #{idx.domain}.#{idx.doc_type}.#{idx.field_name} " \
          "(#{idx.index_type}, index_name=#{index_name}, stage=#{stage}): #{error_message} | SQL: #{sql}"
        end

        db.exec(
          "UPDATE doctype_indexes SET status = 'dropped', error_message = $1, updated_at = now() WHERE index_name = $2",
          error_message,
          index_name
        )
      end

      # Wraps `spawn` so the global pending-fiber counter is decremented
      # when the spawned fiber finishes (success or failure). Increments
      # *before* `spawn` is called so a `wait_for_pending_fibers` call
      # issued immediately after an async `run_batch` sees the fiber as
      # pending even before the scheduler has run it.
      private def self.track_fiber(&block : -> Nil) : Nil
        @@fibers_mutex.synchronize { @@pending_fibers += 1 }
        spawn do
          begin
            block.call
          ensure
            @@fibers_mutex.synchronize { @@pending_fibers -= 1 }
          end
        end
      end
    end
  end
end
