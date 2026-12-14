# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "pg"
require "redis"
require "../database"
require "../mutation/client"
require "../doctype/definition_store"
require "../doctype/doctype_definition"
require "../document/projection_gucs"
require "../document/snapshot_persist"
require "../document/migrate"
require "./reproject_cancel"
require "../error"
require "opentelemetry"

module Facet
  module Doctype
    # Re-projects the derived columns (`search`, `links`, `display_name`)
    # for every live document of a doctype.
    #
    # ## Why this exists
    #
    # The `projections.search` / `links` / `display_name` columns are derived
    # from the doctype's `search:`, `links:`, and `display_name:` definitions
    # (computed by `Document::ProjectionGucs.compute`). When an operator
    # changes one of these definitions on a doctype that already has live
    # documents, the existing rows keep the *old* derived state until the
    # next mutation lands on each of them. This service back-fills the
    # derived columns for every live document in one streaming pass.
    #
    # ## How it works — projection maintenance, not a mutation
    #
    # A re-projection is content-preserving: content, meta, and version stay
    # byte-identical, so nothing enters the `mutations` history and no event
    # is published. Each document is one guarded `UPDATE` of exactly the
    # three derived columns:
    #
    # ```sql
    # UPDATE projections
    # SET search = ..., links = ..., display_name = ...
    # WHERE domain = ... AND doc_type = ... AND id = ...
    #   AND state = <state read in this transaction>
    #   AND deleted_at IS NULL
    # ```
    #
    # The values come from the same `ProjectionGucs.compute` pipeline the
    # normal write path stages on the GUCs — one computation source, two
    # appliers. The `state` guard is the whole concurrency story: if a real
    # mutation (or a competing run) landed since the row was read, the
    # guard matches nothing and the job is superseded — that mutation
    # already re-projected the row with the current definition. The
    # `trg_sync_document_links` trigger fires on `UPDATE OF links` and
    # keeps the `document_links` table in sync (its self-healing path).
    #
    # Because the document did not change, `state`, `updated_at`, and
    # `last_updated_by` keep describing the last real mutation — ETags stay
    # valid, actor columns stay truthful, and the audit log carries no
    # per-document noise.
    #
    # ## Run-level bookkeeping
    #
    # Two guards keep a run from writing values derived from an outdated
    # definition:
    #
    # - **Definition drift** — the run pins the definition row's `state`
    #   (fetched with the definition in one read, never from the cache) and
    #   re-checks it once per keyset page. A publish mid-run stops the run.
    #   A queued job carries the state it was enqueued with; a mismatch at
    #   start aborts it before any write.
    # - **Cancel signal** — a newer run's enqueue marks the doctype's Redis
    #   cancel key (see `ReprojectCancel`); an older run stops at its next
    #   page check. Best-effort and fail-open.
    #
    # After a completed (non-aborted, non-empty) run, the service writes
    # **one** snapshot mutation on the `core.DocType` definition row — the
    # per-run ETag rotation (`touch_definition`), never one per document.
    #
    # ## Concurrency model
    #
    # A single producer fiber streams `(id, state)` pairs from `projections`
    # via a keyset cursor on `id` (ULID — monotonic, primary key). Each pair
    # is pushed onto a bounded channel. A pool of worker fibers pulls jobs,
    # and for each one:
    #
    #   1. Opens a per-row transaction.
    #   2. Reads the row (no lock — the guarded `UPDATE` is the lock).
    #   3. Skips tombstoned rows and rows whose `state` changed since
    #      enqueue.
    #   4. Skips rows marked with `meta.migration_error` (mirrors
    #      `Document::Migrate.migration_blocked?`).
    #   5. Computes the derived values from the row's content and runs the
    #      guarded `UPDATE`. Zero rows affected → superseded.
    #
    # Because each job is its own short transaction, one bad row never rolls
    # back the others. Concurrent writers to *other* rows are never blocked;
    # a concurrent writer to the *same* row wins the state guard and this
    # job is skipped.
    module Reproject
      # The per-run ETag touch acts as the system; the actioner also names
      # the run in the one audit row the definition document carries.
      Actioner = "system:reproject"
      Cause    = Mutation::Cause.root(Mutation::CauseKind::Migration, name: "reprojected")

      # Default tuning. Exposed as constants so the CLI and specs can reason
      # about them without hard-coding duplicates.
      DEFAULT_BATCH_SIZE  = 100
      DEFAULT_WORKERS     =   5
      DEFAULT_CHANNEL_CAP =  25

      # A unit of work pulled from the channel by a worker.
      #
      # `state` is the optimistic-lock token: the `projections.state` ULID
      # captured at enqueue time. The worker re-checks it under `FOR UPDATE`
      # and skips the job if it changed (a concurrent mutation already
      # re-projected the row).
      record Job,
        domain : String,
        doc_type : String,
        id : String,
        state : String

      # Streaming results counters. Atomics so the producer and workers can
      # update them without a mutex. `failed_ids` is written only from
      # `add_failed!`, which the workers serialise through `@lock` — the
      # readers (`ReprojectCLI`, `ReprojectJob`) run after the workers join.
      class Stats
        property processed : Atomic(Int32) = Atomic(Int32).new(0)
        property superseded : Atomic(Int32) = Atomic(Int32).new(0)
        property skipped : Atomic(Int32) = Atomic(Int32).new(0)
        property failed : Atomic(Int32) = Atomic(Int32).new(0)
        property failed_ids : Array(String) = [] of String

        @lock = Mutex.new

        def add_processed! : Nil
          processed.add(1)
        end

        def add_superseded! : Nil
          superseded.add(1)
        end

        def add_skipped! : Nil
          skipped.add(1)
        end

        def add_failed!(id : String) : Nil
          failed.add(1)
          @lock.synchronize { failed_ids << id }
        end

        # Rows the run actually attempted (any terminal counter). A run
        # that attempted nothing does not touch the definition row.
        def attempted : Int32
          processed.get + superseded.get + skipped.get + failed.get
        end
      end

      record Result,
        stats : Stats,
        total : Int32,
        # True when the run stopped before finishing its stream: a newer
        # run owns the cancel key, or the definition changed mid-run. An
        # aborted run wrote no definition touch.
        aborted : Bool = false

      # Answer of `Reproject.count`: the number of live documents a full run
      # would stream through.
      record Count, total : Int32

      # Resolves *qualified_doctype* and counts its live documents without
      # writing anything. `ReprojectCLI --dry-run` uses it to answer "does
      # this run work, and how big is it?" before the operator accepts a
      # full-corpus derived-column rewrite.
      #
      # Returns `Count` on success or `ServiceError` with the same answers
      # `call` gives before it writes: 400 for a malformed qualified name,
      # 404 for an unknown doctype.
      def self.count(db : DB::Connection, qualified_doctype : String, *, limit : Int32? = nil) : Count | Facet::ServiceError
        dot = qualified_doctype.index('.')
        return Facet::ServiceError.new(400, "Invalid qualified doctype '#{qualified_doctype}' (expected 'domain.Doctype')") unless dot && dot > 0
        domain = qualified_doctype[0...dot]
        doc_type = qualified_doctype[(dot + 1)..]

        defn = Doctype::DefinitionStore.fetch(db, qualified_doctype)
        return Facet::ServiceError.new(404, "Doctype #{qualified_doctype} not found") unless defn

        total = count_live(db, domain, doc_type)
        total = limit if limit && limit < total
        Count.new(total)
      end

      # Re-projects every live document of *qualified_doctype*.
      #
      # Streams rows via a keyset cursor (no full-table load), pushes
      # `(id, state)` jobs onto a bounded channel, and runs *workers*
      # consumer fibers in parallel. Each job runs in its own short
      # transaction.
      #
      # *run_id* enables the Redis cancel checks (the job path passes the
      # enqueue-time run id; the CLI passes nil — the CLI is a deliberate
      # operator action and never preempts a live job). nil disables the
      # checks entirely, so environments without Redis are unaffected.
      # *expected_definition_state* pins the definition the run may write
      # from: a mismatch at start (the definition changed while the job
      # sat in the queue) aborts the run before any write. nil adopts the
      # current state — the CLI path.
      #
      # Returns `Result` on success or `ServiceError` if the doctype cannot
      # be resolved or `qualified_doctype` is malformed.
      #
      # The caller must have already called `Database.init` with a pool sized
      # for at least `workers + 1` connections (see `ReprojectCLI`).
      def self.call(
        db : DB::Connection,
        qualified_doctype : String,
        *,
        batch_size : Int32 = DEFAULT_BATCH_SIZE,
        workers : Int32 = DEFAULT_WORKERS,
        channel_cap : Int32 = DEFAULT_CHANNEL_CAP,
        limit : Int32? = nil,
        run_id : String? = nil,
        expected_definition_state : String? = nil,
        &progress : Result -> Nil
      ) : Result | Facet::ServiceError
        Facet::Telemetry.trace "doctype.reproject" do |span|
          span["qualified_doctype"] = qualified_doctype
          span["workers"] = workers.to_s
          span["batch_size"] = batch_size.to_s

          dot = qualified_doctype.index('.')
          return Facet::ServiceError.new(400, "Invalid qualified doctype '#{qualified_doctype}' (expected 'domain.Doctype')") unless dot && dot > 0
          domain = qualified_doctype[0...dot]
          doc_type = qualified_doctype[(dot + 1)..]

          # Fetch the definition and the definition row's state in one read,
          # bypassing the definition cache. Without a definition we cannot
          # know which field paths to compute — fail loudly rather than
          # clearing every row's derived columns. The state is the drift
          # anchor: the run may only write values derived from the
          # definition this exact row read produced.
          fetched = DefinitionStore.fetch_with_state(db, qualified_doctype)
          return Facet::ServiceError.new(404, "Doctype #{qualified_doctype} not found") unless fetched
          defn, start_state = fetched

          total = count_live(db, domain, doc_type)
          span["total"] = total.to_s
          stats = Stats.new

          # A queued job can be stale before it starts: the definition
          # changed between enqueue and run. Nothing to write — the run
          # that published the newer definition (or a fresh reproject)
          # converges the corpus.
          if expected_definition_state && expected_definition_state != start_state
            Log.warn do
              "Reproject #{qualified_doctype} aborted at start: the definition changed after enqueue " \
              "(enqueued with #{expected_definition_state}, current #{start_state})"
            end
            span["aborted"] = "true"
            result = Result.new(stats, total, aborted: true)
            progress.try(&.call(result))
            return result
          end

          channel = Channel(Job).new(channel_cap)

          # The producer signals a guard trip (cancel key, definition drift)
          # through this one-slot channel — a value the main fiber reads
          # after the join. (`Atomic(Bool)` is a struct: passing one to the
          # producer would flag a copy.)
          aborted = Channel(Bool).new(1)

          # One Redis connection for the run's per-page cancel checks.
          # nil (no run_id, or Redis unreachable) disables the checks.
          cancel_client = run_id ? ReprojectCancel.open : nil

          # Producer fiber: streams (id, state) from the keyset cursor onto
          # the channel. Closes the channel when the cursor is exhausted or
          # a guard (cancel key, definition drift) trips, so workers exit
          # cleanly.
          #
          # The producer checks out its own pooled connection (it cannot
          # share the caller's — the fiber pin slots are fiber-local,
          # and using one PG connection from two fibers is unsafe).
          producer_done = Channel(Nil).new
          spawn(name: "reproject-producer") do
            begin
              Database.with_db(:read_write) do |producer_db|
                produce(producer_db, qualified_doctype, domain, doc_type, batch_size, limit, channel,
                  start_state, run_id, cancel_client, aborted)
              end
            ensure
              cancel_client.try(&.close)
              channel.close
              aborted.close
              producer_done.close
            end
          end

          # Worker fibers: each pulls jobs until the channel closes. A
          # per-worker done-channel lets the main fiber wait for completion —
          # Crystal's `Fiber` does not expose `wait` directly.
          worker_done = (1..workers).map do
            done = Channel(Nil).new
            spawn(name: "reproject-worker") do
              begin
                consume(defn, channel, stats)
              ensure
                done.close
              end
            end
            done
          end

          # Wait for the producer to drain the cursor, then for every worker
          # to finish its remaining jobs. `receive?` returns nil when a channel
          # is closed (without raising the way `receive` does).
          producer_done.receive?
          worker_done.each(&.receive?)

          was_aborted = aborted.receive? || false
          span["aborted"] = "true" if was_aborted

          # One snapshot mutation on the definition row — the per-run ETag
          # rotation (single-document and collection validators fold the
          # definition row in), plus the run's one audit-level record on the
          # definition document. Never one row per document. Skipped for an
          # aborted run (the newer definition already rotates the caches)
          # and for a run that attempted nothing.
          unless was_aborted || stats.attempted.zero?
            touch_definition(qualified_doctype)
          end

          result = Result.new(stats, total, aborted: was_aborted)
          progress.try(&.call(result))
          result
        end
      end

      # ── Producer ────────────────────────────────────────────────────────

      # Streams `(id, state)` pairs from `projections` via a keyset cursor on
      # `id` (the primary key, a ULID — naturally monotonic). Each pair is
      # pushed onto *channel*; `channel.send` blocks when bounded, giving
      # the workers natural backpressure.
      #
      # Only live (non-tombstoned) rows are emitted. Tombstones carry no
      # `search` corpus (cleared on delete by `projection_from_delete`), so
      # there is nothing to re-project.
      #
      # Two guards run once per page, before the page query:
      #
      # - **Cancel** — when *run_id* is set, a cancel key owned by a
      #   different run id stops the stream (a newer run was enqueued).
      #   Best-effort: a nil *cancel_client* (no run_id, or Redis down at
      #   open) never cancels.
      # - **Definition drift** — the definition row's `state` must still
      #   equal *start_state*. A publish mid-run stops the stream; a nil
      #   state (definition deleted) stops it too.
      #
      # On either guard the *aborted* flag is set and the stream ends —
      # the channel closes and the workers drain what is already queued.
      # The `stats` block parameter is accepted for symmetry with the
      # worker side but unused here — the producer does not modify
      # counters.
      private def self.produce(
        db : DB::Connection,
        qualified_doctype : String,
        domain : String,
        doc_type : String,
        batch_size : Int32,
        limit : Int32?,
        channel : Channel(Job),
        start_state : String,
        run_id : String?,
        cancel_client : ::Redis::Client?,
        aborted : Channel(Bool),
      ) : Nil
        cursor = ""
        emitted = 0

        loop do
          if run_id && ReprojectCancel.cancelled?(cancel_client, qualified_doctype, run_id)
            Log.warn { "Reproject #{qualified_doctype} aborted: a newer run owns the cancel key" }
            aborted.send(true)
            return
          end

          if DefinitionStore.fetch_state(db, qualified_doctype) != start_state
            Log.warn { "Reproject #{qualified_doctype} aborted: the doctype definition changed mid-run" }
            aborted.send(true)
            return
          end

          rows = db.query_all(<<-SQL, domain, doc_type, cursor, batch_size, as: {String, String})
            SELECT id, state
            FROM projections
            WHERE domain = $1 AND doc_type = $2
              AND deleted_at IS NULL
              AND id > $3
            ORDER BY id ASC
            LIMIT $4
          SQL

          break if rows.empty?

          rows.each do |(id, state)|
            channel.send(Job.new(domain: domain, doc_type: doc_type, id: id, state: state))
            emitted += 1
            return if limit && emitted >= limit
          end

          cursor = rows.last[0]

          # Short-circuit when the last page was partial — avoids one extra
          # round-trip that would return zero rows.
          break if rows.size < batch_size
        end
      end

      # ── Consumer ────────────────────────────────────────────────────────

      # Pulls jobs from *channel* until it closes, running each in its own
      # short transaction. A per-job rescue keeps one failure from aborting
      # the run.
      private def self.consume(
        defn : DoctypeDefinition,
        channel : Channel(Job),
        stats : Stats,
      ) : Nil
        while job = channel.receive?
          begin
            process_one(job, defn, stats)
          rescue ex
            # One row failed (DB error, bad UTF-8, etc.). Log and move on —
            # the run completes with the remaining rows intact. A second
            # run will retry just this one (its state is unchanged).
            Log.error(exception: ex) do
              "Reproject worker failed on #{job.domain}.#{job.doc_type}.#{job.id}: #{ex.class}: #{ex.message || "(no message)"}"
            end
            stats.add_failed!(job.id)
          end
        end
      end

      # Processes a single job: read the row, verify it, compute the
      # derived values from the row's own content, and run the guarded
      # derived-column UPDATE. No mutation row, no lock — the `state`
      # guard is the concurrency control.
      private def self.process_one(job : Job, defn : DoctypeDefinition, stats : Stats) : Nil
        Database.with_transaction(:read_write) do |txn|
          # 1. Read the row. No `FOR UPDATE`: the guarded UPDATE below is
          #    the concurrency control. If a mutation commits between this
          #    read and the UPDATE, the state guard matches nothing and the
          #    job is superseded — that mutation re-projected the row from
          #    its own (current) content.
          row = txn.query_one?(<<-SQL, job.domain, job.doc_type, job.id, as: {JSON::Any, JSON::Any, Int32, Time, String, Time?})
            SELECT content, meta, version, created_at, state, deleted_at
            FROM projections
            WHERE domain = $1 AND doc_type = $2 AND id = $3
          SQL

          # Row vanished between enqueue and run (hard delete of the
          # projection row). Nothing to do.
          unless row
            stats.add_superseded!
            next
          end

          content, meta, version, created_at, current_state, deleted_at = row

          # 2. Skip tombstones. `projection_from_delete` clears the search
          #    corpus on delete; re-projecting would resurrect derived
          #    state on a row that must stay clear.
          if deleted_at
            stats.add_superseded!
            next
          end

          # 3. Optimistic-lock check. If `state` changed between enqueue and
          #    this read, a concurrent mutation landed — and that mutation
          #    already re-computed the derived columns from its own
          #    (current) content. Our work is redundant; skip.
          if current_state != job.state
            stats.add_superseded!
            next
          end

          # 4. Respect the `migration_error` marker. Mirror
          #    `Document::Migrate.migration_blocked?`: a row marked with a
          #    prior migration failure is left alone so the operator can
          #    investigate without an automated tool mutating it further.
          #    Content-preserving re-projection is arguably safe here, but
          #    the marker's contract is "do not auto-touch."
          if Document::Migrate.migration_blocked?(Mutation::Client::Projection.new(
               domain: job.domain, doc_type: job.doc_type, id: job.id,
               content: content, version: version, links: JSON::Any.new([] of JSON::Any),
               meta: meta, state: current_state, display_name: nil,
               deleted_at: nil, updated_at: Time.utc, created_at: created_at
             ))
            stats.add_skipped!
            next
          end

          # 5. Compute the derived values from the row's own content — the
          #    same pipeline the write path stages on the GUCs — and write
          #    exactly the three derived columns. Nothing else changes:
          #    content, meta, version, state, updated_at, and
          #    last_updated_by keep describing the last real mutation. The
          #    state guard makes the write atomic against concurrent
          #    mutations; `trg_sync_document_links` fires on `UPDATE OF
          #    links` and rebuilds the links table.
          computed = Document::ProjectionGucs.compute(txn, defn, content)

          updated = txn.exec(
            <<-SQL,
              UPDATE projections
              SET search = $4, links = $5::jsonb, display_name = $6
              WHERE domain = $1 AND doc_type = $2 AND id = $3
                AND state = $7
                AND deleted_at IS NULL
            SQL
            job.domain, job.doc_type, job.id,
            computed.search, Document::Links.to_guc_value(computed.links), computed.display_name,
            current_state,
          )

          if updated.rows_affected.zero?
            stats.add_superseded!
          else
            stats.add_processed!
          end
        end
      end

      # The per-run ETag rotation: one content-preserving `snapshot`
      # mutation on the `core.DocType` definition row — never one per
      # document. The bump travels to every client through the ETag
      # validators, which fold the definition row's `state` (single
      # document) and `updated_at` (collections) in. It is also the run's
      # one audit-level record on the definition document. Failure is
      # logged, not raised: the corpus is already converged, and the next
      # real mutation on the doctype rotates the caches anyway.
      private def self.touch_definition(qualified_doctype : String) : Nil
        Database.with_transaction(:read_write) do |txn|
          raw = DefinitionStore.fetch_raw(txn, qualified_doctype)
          next unless raw
          content, meta = raw
          Document.persist_snapshot_mutation(
            txn, "core", "DocType", qualified_doctype,
            content: content, meta: meta,
            actioner_id: Actioner,
            cause: Cause,
            definition: DefinitionStore.fetch(txn, "core.DocType"),
            version: 1,
          )
        end
      rescue ex : Exception
        Log.error(exception: ex) do
          "Reproject #{qualified_doctype}: the definition ETag touch failed — " \
          "clients keep their cached derived columns until the next doctype mutation"
        end
      end

      # ── Helpers ─────────────────────────────────────────────────────────

      # Counts live (non-tombstoned) projection rows for *domain*.*doc_type*.
      # Used only for progress reporting; the producer never relies on it for
      # paging (it uses a keyset cursor on `id`).
      private def self.count_live(db : DB::Connection, domain : String, doc_type : String) : Int32
        db.query_one(
          "SELECT count(*) FROM projections WHERE domain = $1 AND doc_type = $2 AND deleted_at IS NULL",
          domain, doc_type,
          as: Int64
        ).to_i32
      end

      Log = ::Log.for("facet.doctype.reproject")
    end
  end
end
