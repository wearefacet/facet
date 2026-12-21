# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Fiber-local state for request-scoped data.
#
# Uses `Fiber` properties instead of `Thread` properties so that concurrent
# fibers within the same thread do not interfere. When spawning a new fiber
# with `spawn`, values from the parent fiber are NOT copied — each fiber
# starts fresh with default values.

require "./lsn"

module Facet
  module Database
    # A pinned pooled connection plus the route (database entry + pool role)
    # that produced it. Carried on the fiber pin slots so a reused pin still
    # reports the pool it came from — the `db.transaction` span attribute and
    # the checkout counters label by database and role.
    record Pin, connection : DB::Connection, database : String, role : String
  end
end

class Fiber
  # Per-connection transaction nesting depth for `Database.with_transaction`
  # (0 = no active transaction on that connection). Two pin slots can hold
  # two connections on one fiber, and the explicit `with_transaction(db)`
  # form can receive a raw, unpinned connection (the seeds do), so the depth
  # lives in a map keyed by connection instead of a single integer.
  # Lazily allocated — most fibers never enter a transaction.
  property txn_depths : Hash(DB::Connection, Int32)?

  # Pinned DB connections for the current fiber, one slot per mode.
  #
  # Set by `Database.with_connection` so that every statement executed within
  # a request (or any nested call) lands on the same backend connection. An
  # `rw` request reuses the `db_rw` pin; a `ro` request reuses the `db_rw`
  # pin when present (a read on the write connection sees the outer scope's
  # uncommitted writes), else the `db_ro` pin. On block exit a frame releases
  # only a pin it checked out itself — the other slot stays pinned for the
  # outer frame.
  #
  # This is what makes `BEGIN` / `INSERT` / `SELECT` see each other inside a
  # transaction — without pinning, crystal-db's pool may hand out a different
  # connection for each `db.exec` call, and uncommitted writes become
  # invisible to subsequent reads on a different connection.
  #
  # Background fibers (e.g. the async `Index::Manager.run_batch` batches)
  # start with empty slots and check out their own connections, so they never
  # interfere with the request fiber's pins.
  property db_ro : Facet::Database::Pin?
  property db_rw : Facet::Database::Pin?

  # Request cache for doctype definitions (raw JSON, avoids
  # requiring Doctype::DoctypeDefinition at load time).
  property definition_cache : Hash(String, JSON::Any)?

  # Auth context for the current request.
  property auth_context : Facet::RBAC::AuthContext?

  # Event publish queue (set by Event::Publisher).
  property event_publish_queue : Array(Facet::Event::Publisher::PendingEvent)?

  # Active transaction event scopes for the current fiber, innermost last.
  # Pushed by `Database.enter_transaction` and popped by
  # `Database.leave_transaction` / `rollback_transaction`. An event takes the
  # top scope at enqueue time so a savepoint rollback can discard only the
  # events of the rolled-back frame. Lazily allocated — fibers that never
  # open a transaction keep it nil.
  property event_scope_stack : Array(Facet::Event::Publisher::Scope)?

  # Telemetry suppression depth for the current fiber. Incremented by
  # `Facet::Telemetry.suppress` around a bulk loop (import, export); while it
  # is positive, `Facet::Telemetry.trace` runs the block without opening a
  # span. Zero (the default) traces normally.
  property telemetry_suppress_depth : Int32 = 0

  # One detached `API::Span` reused for every suppressed `Telemetry.trace`
  # call on this fiber, so a bulk loop allocates no span per row. It is never
  # appended to a trace and its attributes are never read.
  property telemetry_null_span : OpenTelemetry::API::Span?

  # ── Write limiter context ─────────────────────────────────────────────

  # The class of writes this fiber performs. Defaults to `Interactive`; a
  # bulk surface (import, batch endpoint, assistant batch, background job)
  # or a system task (migration, compaction, retention, admin repair) sets
  # it before opening its transaction. Read by `Database.with_pinned` when
  # a read-write connection is checked out.
  property write_class : Facet::WriteClass = Facet::WriteClass::Interactive

  # Mutations inserted on the current read-write transaction since the
  # outermost BEGIN. Incremented by `Mutation::Client.insert_mutation`;
  # read and reset by the checkout wrapper; settled at commit.
  property mutation_count : Int32 = 0

  # True when this fiber holds a read-write connection (checked out by an
  # outer frame). Re-entrant checkouts reuse it without paying another fee.
  def current_rw? : Bool
    !@db_rw.nil?
  end

  # ── Read-replica consistency context ──────────────────────────────────

  # Mutations recorded on the current read-write transaction since the
  # outermost BEGIN, counted for the commit-LSN capture. Distinct from
  # `mutation_count`, which is only maintained when the write limiter is
  # enabled. Incremented by `Mutation::Client.insert_mutation`; read and
  # reset at the outermost COMMIT/ROLLBACK.
  property lsn_mutation_count : Int32 = 0

  # The WAL position of the last commit on this fiber, captured after the
  # outermost COMMIT when the routed entry has a read replica. Stamped onto
  # the response (`X-Facet-LSN`) and every flushed event (`lsn`). `nil` when
  # the feature is off, the transaction wrote nothing, or it rolled back.
  property commit_lsn : Facet::LSN?

  # The minimum WAL position a read of this request must observe
  # (`X-Facet-Min-LSN`). A read on a lagging replica waits for it, or falls
  # back to the primary.
  property min_lsn : Facet::LSN?

  # True when the request must read from the primary regardless of replica
  # health — set at server-side consumers (replication, hooks, cron) where a
  # stale read would write wrong data. See `require_primary!`.
  property? primary_required : Bool = false

  # Marks the current fiber's reads as primary-only. Server-side consumers
  # call this at their entry points: a stale read there does not just show
  # old data, it writes the stale value into a document.
  def require_primary! : Nil
    @primary_required = true
  end
end
