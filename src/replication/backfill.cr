# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "log"
require "pg"
require "../database"
require "../doctype/doctype_definition"
require "../doctype/definition_store"
require "../document/update"
require "../grants"
require "../mutation/client"
require "../util/qualified_ref"
require "./binding"
require "./manager"
require "./resolver"

module Facet
  module Replication
    # Re-pulls every replica field of every live document of one consumer
    # doctype from its current source values.
    #
    # Replication is event-driven and at-most-once: a source mutation whose
    # event is lost leaves the consumer replicas stale until the source is
    # touched again. This pass is the repair. It is the only path that copies
    # a value outside a consumer create, a `via` change, or a source event.
    #
    # ## What it copies
    #
    # Every field of the consumer definition that declares `replicate`. A
    # field is skipped (counted, never written) when its binding does not
    # resolve — the same fail-closed rules the registry applies at build
    # time: the `via` field must exist and target a doctype, the source field
    # must be declared, must not be a secret, and a cross-domain edge must be
    # covered by an active grant.
    #
    # ## How it writes
    #
    # One partial-patch `Document::Update.call` per row, carrying only the
    # fields whose value differs, with a `replication` cause and
    # `reentrant: true` — the same contract `Handler#apply_to_consumer` uses,
    # so the audit trail and the one-hop guarantee are identical. A row whose
    # replicas are already in sync writes nothing (the update pipeline's
    # empty-diff path persists no mutation).
    #
    # ## Concurrency
    #
    # A single producer streams `(id, content)` pairs via a keyset cursor on
    # `id`; workers pull them and run each row in its own short transaction.
    # One bad row never rolls back the others. There is no `state` snapshot to
    # compare against — the pass is convergent, so a concurrent write to the
    # same row simply makes this pass read a newer content and write the same
    # (or no) value.
    module Backfill
      Log = ::Log.for("facet.replication.backfill")

      Actioner = "system:replication_backfill"

      DEFAULT_BATCH_SIZE = 100
      DEFAULT_WORKERS    =   2

      # One streamed row: its id and the content the cursor read. The
      # content supplies the `via` values used to resolve each source.
      record Job, id : String, content : JSON::Any

      # A replicate field that resolved to a copyable binding.
      record FieldPull, binding : Binding, replica_field : String

      # Streaming counters. Atomics so the producer and workers share them
      # without a mutex; `failed_ids` is written only from `add_failed!`,
      # which the workers serialise through `@lock`.
      class Stats
        property processed : Atomic(Int32) = Atomic(Int32).new(0)
        property changed : Atomic(Int32) = Atomic(Int32).new(0)
        property unchanged : Atomic(Int32) = Atomic(Int32).new(0)
        property skipped_no_via : Atomic(Int32) = Atomic(Int32).new(0)
        property failed : Atomic(Int32) = Atomic(Int32).new(0)
        property failed_ids : Array(String) = [] of String

        @lock = Mutex.new

        def add_processed! : Nil
          processed.add(1)
        end

        def add_changed! : Nil
          changed.add(1)
        end

        def add_unchanged! : Nil
          unchanged.add(1)
        end

        def add_skipped_no_via! : Nil
          skipped_no_via.add(1)
        end

        def add_failed!(id : String) : Nil
          failed.add(1)
          @lock.synchronize { failed_ids << id }
        end
      end

      record Result,
        stats : Stats,
        total : Int32,
        fields : Int32

      # Re-pulls every replica of every live document of
      # `consumer_domain.consumer_doctype`.
      #
      # Returns a `Result`, or a `ServiceError` when the doctype cannot be
      # resolved (`404`) or declares no replicate field (`422`).
      def self.call(
        db : DB::Connection,
        consumer_domain : String,
        consumer_doctype : String,
        *,
        batch_size : Int32 = DEFAULT_BATCH_SIZE,
        workers : Int32 = DEFAULT_WORKERS,
        &progress : Result -> Nil
      ) : Result | Facet::ServiceError
        qualified = "#{consumer_domain}.#{consumer_doctype}"

        defn = Doctype::DefinitionStore.fetch(db, qualified)
        return Facet::ServiceError.new(404, "Doctype #{qualified} not found") unless defn

        pulls = resolve_pulls(db, defn, consumer_domain, consumer_doctype)
        return Facet::ServiceError.new(422, "Doctype #{qualified} has no active replicated field — nothing to backfill") if pulls.empty?

        total = count_live(db, consumer_domain, consumer_doctype)
        stats = Stats.new
        channel = Channel(Job).new(batch_size)

        # The producer checks out its own pooled connection: fiber pin slots
        # are fiber-local, and one PG connection must not be used by two
        # fibers.
        producer_done = Channel(Nil).new
        spawn(name: "replication-backfill-producer") do
          begin
            Database.with_db(:read_only) do |producer_db|
              produce(producer_db, consumer_domain, consumer_doctype, batch_size, channel)
            end
          ensure
            channel.close
            producer_done.close
          end
        end

        worker_done = (1..workers).map do
          done = Channel(Nil).new
          spawn(name: "replication-backfill-worker") do
            begin
              consume(pulls, channel, stats)
            ensure
              done.close
            end
          end
          done
        end

        producer_done.receive?
        worker_done.each(&.receive?)

        result = Result.new(stats, total, pulls.size)
        progress.try(&.call(result))
        result
      end

      # ── Binding resolution ───────────────────────────────────────────────

      # Collects the copyable replicate fields of `defn`. The gate lives in
      # `Resolver` — the same one `Registry#build_binding` uses, so a field a
      # repair pass copies is exactly a field the runtime would have bound.
      private def self.resolve_pulls(
        db : DB::Connection,
        defn : Doctype::DoctypeDefinition,
        consumer_domain : String,
        consumer_doctype : String,
      ) : Array(FieldPull)
        pulls = [] of FieldPull

        defn.fields.each do |field_name, field_def|
          rep = field_def.replicate
          next if rep.nil?

          case outcome = Resolver.resolve(db, defn, field_name, field_def, rep)
          when Binding
            pulls << FieldPull.new(outcome, field_name)
          when Resolver::Rejection
            Log.debug do
              "Backfill: '#{consumer_domain}.#{consumer_doctype}.#{field_name}' skipped (#{outcome})"
            end
          end
        end

        pulls
      end

      # ── Producer ─────────────────────────────────────────────────────────

      private def self.count_live(db : DB::Connection, domain : String, doc_type : String) : Int32
        db.query_one(<<-SQL, domain, doc_type, as: Int64).to_i32
          SELECT count(*) FROM projections
          WHERE domain = $1 AND doc_type = $2 AND deleted_at IS NULL
        SQL
      end

      # Streams `(id, content)` from `projections` via a keyset cursor on
      # `id` (a ULID — naturally monotonic). Tombstoned rows are excluded: a
      # deleted consumer has no replica surface to repair.
      private def self.produce(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        batch_size : Int32,
        channel : Channel(Job),
      ) : Nil
        cursor = ""

        loop do
          rows = db.query_all(<<-SQL, domain, doc_type, cursor, batch_size, as: {String, JSON::Any})
            SELECT id, content
            FROM projections
            WHERE domain = $1 AND doc_type = $2
              AND deleted_at IS NULL
              AND id > $3
            ORDER BY id ASC
            LIMIT $4
          SQL

          break if rows.empty?

          rows.each do |(id, content)|
            channel.send(Job.new(id: id, content: content))
          end

          cursor = rows.last[0]
          break if rows.size < batch_size
        end
      end

      # ── Consumer ─────────────────────────────────────────────────────────

      private def self.consume(pulls : Array(FieldPull), channel : Channel(Job), stats : Stats) : Nil
        while job = channel.receive?
          begin
            process_one(pulls, job, stats)
          rescue ex
            Log.error(exception: ex) do
              "Backfill worker failed on #{job.id}: #{ex.class}: #{ex.message || "(no message)"}"
            end
            stats.add_failed!(job.id)
          end
        end
      end

      # Repairs one consumer row: resolves every source value, keeps the
      # fields whose stored value differs, and persists them as one
      # partial-patch update. The source read and the write share one pinned
      # read-write connection.
      private def self.process_one(pulls : Array(FieldPull), job : Job, stats : Stats) : Nil
        content = job.content.as_h? || {} of String => JSON::Any

        Database.with_db(:read_write) do |db|
          patch = {} of String => JSON::Any

          pulls.each do |pull|
            via_value = content[pull.binding.ref_field]?.try(&.as_s?)
            if via_value.nil? || via_value.empty?
              stats.add_skipped_no_via!
              next
            end

            new_value = fetch_source_value(db, pull.binding, via_value)
            next if new_value.nil? # source missing / deleted — leave the replica as-is

            next if content[pull.replica_field]? == new_value

            patch[pull.replica_field] = new_value
          end

          stats.add_processed!

          if patch.empty?
            stats.add_unchanged!
            return
          end

          apply_patch(db, pulls.first.binding, job.id, patch, stats)
        end
      end

      # Writes the differing fields through the same update contract the
      # async handler uses. A `ServiceError` is a suppression (empty diff,
      # stale lock) — logged, not counted as a failure.
      private def self.apply_patch(
        db : DB::Connection,
        binding : Binding,
        consumer_id : String,
        patch : Hash(String, JSON::Any),
        stats : Stats,
      ) : Nil
        body = JSON::Any.new(patch).to_json
        cause = Mutation::Cause.root(
          Mutation::CauseKind::Replication,
          name: "#{binding.consumer_domain}.#{binding.consumer_doctype}",
          event: "backfill",
        )

        result = Document::Update.call(
          db,
          binding.consumer_domain,
          binding.consumer_doctype,
          consumer_id,
          body,
          RBAC::AuthContext.system,
          cause: cause,
          provenance: Mutation::Provenance.internal,
          reentrant: true,
        )

        case result
        when Document::Update::Result
          stats.add_changed!
        when Facet::ServiceError
          Log.debug { "Backfill update skipped for #{consumer_id}: #{result.message}" }
          stats.add_unchanged!
        end
      end

      # Reads one source field from its current projection. The `via` value
      # is stored fully qualified (`{domain}.{Doctype}.{id}`); the projection
      # id column holds only the opaque part, so the prefix is stripped.
      # Returns `nil` when the source is missing, deleted, or the field is
      # absent — the caller then leaves the replica untouched.
      private def self.fetch_source_value(db : DB::Connection, binding : Binding, via_value : String) : JSON::Any?
        split = Util::QualifiedRef.split_doctype?(binding.source_doctype)
        return nil unless split
        source_domain, source_doctype = split

        opaque_id = strip_qualified_prefix(via_value, binding.source_doctype)

        content = begin
          Mutation::Client.fetch_content(db, source_domain, source_doctype, opaque_id)
        rescue DB::NoResultsError | PG::Error
          nil
        end
        return nil if content.nil?

        content.as_h?.try(&.[binding.source_field]?)
      end

      private def self.strip_qualified_prefix(value : String, qualified : String) : String
        prefix = "#{qualified}."
        return value[prefix.size..] if value.starts_with?(prefix)
        value
      end
    end
  end
end
