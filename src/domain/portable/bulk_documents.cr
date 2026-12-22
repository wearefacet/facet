# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"

require "../../database"
require "../../doctype/definition_store"
require "../../doctype/doctype_definition"
require "../../error"
require "../../util/script_helpers"
require "../../util/pg_error"
require "../../index/naming"
require "../../mutation/provenance"
require "../../write_limiter"
require "../../replication/sync_pull"
require "../../currency"
require "../../templating"
require "../../document/display_name"
require "../../document/search"
require "../../document/links"
require "./archive"
require "./batch_budget"
require "./bulk_duplicate_tracker"
require "./import"

module Facet
  module Domain
    module Portable
      # Two-phase bulk import of a bundle's documents — the CLI's
      # `--with-documents` import path on a fresh target (and a `--resume`
      # of one). It exists because the plain import holds **one**
      # transaction open across every row: at a million documents that is
      # hours of pinned WAL and locks, and one refused row discards the
      # whole run.
      #
      # ## Phase A — validate, no document writes
      #
      # One transaction applies the definitions (the fresh branch's
      # `apply_fresh_definitions`: domain, doctypes, views, grant tickets,
      # role templates, index sync), then streams every bundled row
      # through the full gate battery: `--into` rewrite, authoring gate,
      # defaults/normalization/`Document::Validation`, secret-leaf shape
      # check, in-bundle duplicate detection per unique field, and the
      # display/search/link computes (a template that cannot render is a
      # row refusal). The first refusal rolls back the definitions with
      # it — a Phase A refusal leaves nothing behind, the same
      # all-or-nothing the plain import gives, at a fraction of the
      # transaction's lifetime.
      #
      # ## Phase B — write in chunks
      #
      # Every row- and byte-bounded chunk commits through its own transaction.
      # A row writes through the same pipeline the plain path uses (gates
      # re-run — they are deterministic — plus `SyncPull` and the local
      # computes), with two deviations that only a fresh domain allows:
      # the per-row existence probe is skipped (nothing can exist yet) and
      # the per-row unique probe is replaced by the partial unique index —
      # a 23505 maps back to the field through the index-name derivation.
      # No events are enqueued (per-document creates enqueue none on the
      # plain path either); no telemetry spans are opened per row.
      #
      # ## Failure and resume
      #
      # A Phase B failure leaves the domain and every chunk committed
      # before it. The CLI prints the last committed row and exits
      # non-zero; `--resume` re-runs Phase A (definitions already stand,
      # so they are not re-applied) and Phase B skips the ids that exist —
      # one `id = ANY(...)` query per chunk, never per row. The end state
      # equals a clean run. `--drop-on-failure` drops the domain instead;
      # its mutation rows stay in the append-only log (see
      # `doc/backend/portable-domains.md` → Atomicity).
      module BulkDocuments
        Log = ::Log.for("facet.domain.portable.bulk_documents")

        # Message for a mapped unique-index violation — the same contract
        # the per-row probe serves, without the value.
        UNIQUE_ROW_MESSAGE = "must be unique — a stored document already holds this value"

        # A Phase B failure. Subclasses `ServiceError` so it flows through
        # every `Result | Facet::ServiceError` union unchanged; the CLI
        # matches it before the base type to print the resume hint. It is
        # an *output value*, never raised — `ServiceError` is not an
        # `Exception`, and the bulk loop threads failures back as returns.
        class Failure < Facet::ServiceError
          # The row last observed committing before the failure — the
          # resume point the operator starts from.
          record LastCommitted,
            qualified : String,
            doc_id : String,
            source_label : String

          getter domain : String
          getter last_committed : LastCommitted?

          def initialize(@domain : String, @last_committed : LastCommitted?, status : Int32, message : String, details : Array(Facet::ValidationError)? = nil)
            super(status, message, details)
          end
        end

        # The in-flight state of one chunked write pass.
        private record PendingRow,
          source_qualified : String,
          target_qualified : String,
          target_id : String,
          content : JSON::Any,
          meta : JSON::Any,
          doc : Archive::DocumentEntry,
          source_label : String

        # What one chunk write did: the rows committed, the last committed
        # row (nil when resume skipped the whole chunk), and the failure
        # that stopped the pass (nil on success). Failures travel as
        # values — `ServiceError` is not an exception.
        private record ChunkOutcome,
          written : Int32,
          last : Failure::LastCommitted?,
          failure : Failure?

        # One row through the gates, ready to insert: the (possibly nil)
        # definition, the content after normalization and the replica
        # pull, and the mutation id (a client ULID — the projection's
        # `state` and the row's `cause_trace`). Built in the chunk's
        # prepare pass.
        private record PreparedRow,
          row : PendingRow,
          defn : Doctype::DoctypeDefinition?,
          content : JSON::Any,
          mutation_id : String

        # Records every reference a render dereferences instead of
        # querying — the first pass of the chunk's two-pass render. The
        # recorded tokens are resolved in one batched query per doctype,
        # and the second pass renders from that map.
        private class RecordingResolver < Templating::ReferenceResolver
          getter tokens = Set({String, String}).new

          def resolve(qualified_target_doctype : String, doc_id : String) : String?
            @tokens << {qualified_target_doctype, doc_id}
            nil
          end
        end

        # Serves pre-resolved labels from the chunk's batched prefetch.
        private class MapResolver < Templating::ReferenceResolver
          def initialize(@map : Hash(String, String))
          end

          def resolve(qualified_target_doctype : String, doc_id : String) : String?
            @map["#{qualified_target_doctype}\x1f#{doc_id}"]?
          end
        end

        # Runs the two-phase import of `bundle`'s documents onto
        # `target_domain`. `existing` states whether the target domain
        # already stands (a resume after a Phase B failure): its
        # definitions are already committed, so Phase A validates the rows
        # against them and skips the definition pass entirely. On a fresh
        # target, Phase A applies the definitions first. `resume` also
        # drives Phase B's per-chunk skip of already-written ids.
        #
        # Raises nothing on a refusal — the failure is returned as a
        # `ServiceError` (or its `Failure` subclass), the same output
        # contract `Import.call` holds.
        def self.call(
          db : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          *,
          resume : Bool = false,
          existing : Bool = false,
          chunk_size : Int32? = nil,
          chunk_bytes : Int64? = nil,
          max_row_bytes : Int64? = nil,
        ) : Import::Result | Facet::ServiceError
          limits = BatchBudget.bulk_limits(chunk_size, chunk_bytes, max_row_bytes)
          if refusal = composition_refusal(bundle, existing)
            return refusal
          end

          stats = Import::Stats.new

          # ── Phase A — definitions + validation, one transaction ──
          if error = phase_a_error(db, bundle, target_domain, stats, resume, existing, limits)
            return error.to_service_error
          end

          # ── Phase B — chunked writes ──
          outcome = write_all_documents(db, bundle, target_domain, resume, limits)
          if failure = outcome.failure
            return stopped(failure, target_domain, outcome.written, outcome.last)
          end

          # Post-commit display_name backfill — the same pass the plain
          # import runs: a reference-token template may have rendered the
          # label fallback because the referenced row landed later.
          if outcome.written > 0
            Import.backfill_display_names(db, bundle.doctypes.map(&.[:doctype]), bundle.source_domain, target_domain)
          end

          Import::Result.new(
            domain: target_domain,
            created: !resume,
            doctypes_created: stats.doctypes_created,
            doctypes_updated: stats.doctypes_updated,
            doctypes_unchanged: stats.doctypes_unchanged,
            document_views_created: stats.document_views_created,
            document_views_updated: stats.document_views_updated,
            document_views_deleted: stats.document_views_deleted,
            collection_views_created: stats.collection_views_created,
            collection_views_updated: stats.collection_views_updated,
            documents_created: outcome.written,
            role_templates_created: stats.role_templates_created,
            role_templates_updated: stats.role_templates_updated,
            role_templates_unchanged: stats.role_templates_unchanged,
            roles_remerged: stats.roles_remerged,
            grant_tickets: stats.grant_tickets,
            domain_document_updated: stats.domain_document_updated?,
          )
        end

        # The fresh-import precondition: the composition graph must close
        # inside the bundle — the same check the plain fresh import runs
        # before it opens a transaction. Returns the refusal, or nil when
        # the graph closes (or the import is a resume against standing
        # definitions, where the target's half of an edge may live there).
        private def self.composition_refusal(
          bundle : Archive::Bundle,
          existing : Bool,
        ) : Facet::ServiceError?
          return nil if existing
          case gate = composition_gate(bundle)
          when Import::ImportError
            gate.to_service_error
          when Array(Doctype::Composition::Problem)
            return nil if gate.empty?
            Facet::ServiceError.new(
              422,
              "Bundle has an inconsistent composition graph: #{gate.first.message}",
            )
          end
        end

        # Applies the definitions (a fresh target) and validates every
        # bundled row, all inside one transaction. Returns the refusal the
        # transaction rolled back with, or nil when every row passed.
        private def self.phase_a_error(
          db : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          stats : Import::Stats,
          resume : Bool,
          existing : Bool,
          limits : BatchBudget::Limits,
        ) : Import::ImportError?
          Database.with_transaction(db, ignore_if_set: true) do |txn|
            tracker = BulkDuplicateTracker.new(txn)
            tracker.open
            begin
              Import.apply_fresh_definitions(txn, bundle, target_domain, stats, nil, false) unless existing
              validate_stream(txn, bundle, target_domain, resume, tracker, limits)
              tracker.close
            rescue ex : Import::ImportError
              tracker.close
              raise ex
            end
          end
          nil
        rescue ex : Import::ImportError
          ex
        rescue ex : BatchBudget::RowTooLarge
          Import::ImportError.new(
            422,
            ex.message.to_s,
            details: [Facet::ValidationError.new(ex.message.to_s, code: "row_too_large")] of Facet::ValidationError,
          )
        end

        private record PhaseBOutcome, written : Int32, last : Failure::LastCommitted?, failure : Failure?

        # Streams every doctype's documents through the chunk writer. Row and
        # byte budgets close each source chunk. Each chunk commits on its own;
        # the first failure stops the pass and
        # the rows committed so far stay. Returns the outcome — the rows
        # written, the last committed row, and the failure (nil on a clean
        # pass).
        private def self.write_all_documents(
          db : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          resume : Bool,
          limits : BatchBudget::Limits,
        ) : PhaseBOutcome
          written = 0
          last_committed : Failure::LastCommitted? = nil
          rewrite_map = {bundle.source_domain => target_domain}

          bundle.documents.each_doctype do |source_qualified|
            target_qualified = Rewrite.leading_segment(source_qualified, rewrite_map)
            chunk = [] of PendingRow
            accumulator = limits.accumulator("bulk document import")

            bundle.documents.each_document(source_qualified) do |doc|
              row = pending_row(bundle, target_domain, source_qualified, target_qualified, doc)
              amount = BatchBudget.document_bytes(row.target_id, row.content, row.meta)
              unless accumulator.add?(amount, row.source_label)
                outcome = write_chunk(db, chunk, resume, limits)
                written += outcome.written
                last_committed = outcome.last if outcome.last
                if failure = outcome.failure
                  return PhaseBOutcome.new(written, last_committed, failure)
                end
                chunk.clear
                accumulator.reset
                accumulator.add!(amount, row.source_label)
              end
              chunk << row
              next unless accumulator.full?

              outcome = write_chunk(db, chunk, resume, limits)
              written += outcome.written
              last_committed = outcome.last if outcome.last
              if failure = outcome.failure
                return PhaseBOutcome.new(written, last_committed, failure)
              end
              chunk.clear
              accumulator.reset
            end

            unless chunk.empty?
              outcome = write_chunk(db, chunk, resume, limits)
              written += outcome.written
              last_committed = outcome.last if outcome.last
              if failure = outcome.failure
                return PhaseBOutcome.new(written, last_committed, failure)
              end
            end
          end

          PhaseBOutcome.new(written, last_committed, nil)
        end

        # ── Phase A ──────────────────────────────────────────────────

        # Streams every bundled row through the gate battery. Writes no
        # document; the first refusal raises and rolls the definitions
        # back with it.
        private def self.validate_stream(
          txn : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          resume : Bool,
          tracker : BulkDuplicateTracker,
          limits : BatchBudget::Limits,
        ) : Nil
          rewrite_map = {bundle.source_domain => target_domain}
          row_budget = limits.accumulator("bulk document import")

          Currency::Registry.ensure_fresh(txn)

          bundle.documents.each_doctype do |source_qualified|
            target_qualified = Rewrite.leading_segment(source_qualified, rewrite_map)
            defn = Doctype::DefinitionStore.fetch(txn, target_qualified)

            bundle.documents.each_document(source_qualified) do |doc|
              begin
                label = source_label(source_qualified, doc)
                content = Rewrite.any_strings(doc.entry.content, rewrite_map)
                meta = Rewrite.any_strings(doc.entry.meta, rewrite_map)
                target_id = Rewrite.leading_segment(doc.id, rewrite_map)
                row_budget.check_row!(
                  BatchBudget.document_bytes(target_id, content, meta), label
                )

                Import.validate_document_authoring!(txn, target_qualified, target_id, content, meta, label)

                if defn
                  normalized = Import.validate_document_schema!(txn, defn, target_qualified, target_id, content, label)
                  Import.validate_secret_shapes!(defn, target_qualified, target_id, normalized, label)
                  check_bundle_duplicates!(tracker, defn, target_qualified, target_id, normalized, label)
                end
              rescue ex : Templating::Error
                raise Import::ImportError.new(
                  422,
                  "Bundle document '#{target_qualified}' from #{label}: template render failed: #{ex.message}",
                )
              end
            end
          end
        end

        # Refuses the second and later occurrence of a value under a
        # `unique: true` field of the same doctype. The detection mirrors
        # the unique index's coverage — top-level fields and object
        # properties (the dotted paths the planner descends into) — so an
        # in-bundle collision refuses in Phase A with the field and the
        # row named, instead of a mid-write 23505.
        private def self.check_bundle_duplicates!(
          tracker : BulkDuplicateTracker,
          defn : Doctype::DoctypeDefinition,
          target_qualified : String,
          target_id : String,
          content : JSON::Any,
          label : String,
        ) : Nil
          unique_paths(defn).each do |path|
            value = content.as_h?.try { |h| dig_path(h, path) }
            next if value.nil? || value.raw.nil?
            scalar = scalar_string(value.raw)
            next if scalar.nil?

            unless tracker.insert(target_qualified, path, scalar)
              raise Import::ImportError.new(
                422,
                "Bundle document '#{target_qualified}##{target_id}' from #{label} violates a unique constraint: " \
                "#{path}: must be unique — the bundle carries this value more than once",
                details: [
                  Facet::ValidationError.new(
                    "must be unique — the bundle carries this value more than once",
                    field: path,
                    code: "unique",
                    params: {"value" => scalar},
                  ),
                ] of Facet::ValidationError,
              )
            end
          end
        end

        # ── Phase B ──────────────────────────────────────────────

        # Writes one chunk in its own transaction. Returns the outcome —
        # the rows committed, the last committed row (nil when resume
        # skipped the whole chunk), and the failure that stopped the pass.
        # Every chunk committed before a failure stays.
        private def self.write_chunk(
          db : DB::Connection,
          chunk : Array(PendingRow),
          resume : Bool,
          limits : BatchBudget::Limits,
        ) : ChunkOutcome
          rows = chunk
          if resume
            existing = existing_ids(db, chunk.first.target_qualified, chunk.map(&.target_id))
            rows = chunk.reject { |row| existing.includes?(row.target_id) }
          end
          return ChunkOutcome.new(0, nil, nil) if rows.empty?

          commit_with_budget_splits(db, rows, chunk, limits)
        end

        # Derived display/search/link values can make the prepared SQL
        # arguments larger than the source rows. Split and retry in order.
        # Every successful half commits in its own transaction and stays
        # inside both budgets. A single over-limit row keeps its named error.
        private def self.commit_with_budget_splits(
          db : DB::Connection,
          rows : Array(PendingRow),
          chunk : Array(PendingRow),
          limits : BatchBudget::Limits,
        ) : ChunkOutcome
          commit_rows(db, rows, chunk, limits)
        rescue ex : BatchBudget::ChunkTooLarge
          raise ex if rows.size <= 1
          midpoint = rows.size // 2
          left_rows = rows[0...midpoint]
          right_rows = rows[midpoint..]
          left = commit_with_budget_splits(db, left_rows, chunk, limits)
          return left if left.failure
          right = commit_with_budget_splits(db, right_rows, chunk, limits)
          ChunkOutcome.new(
            left.written + right.written,
            right.last || left.last,
            right.failure,
          )
        end

        # Commits one prepared chunk — the transaction and its error
        # mapping. `rows` is the (resume-filtered) chunk to write; `chunk`
        # is the unfiltered batch, for the failure messages' domain.
        private def self.commit_rows(
          db : DB::Connection,
          rows : Array(PendingRow),
          chunk : Array(PendingRow),
          limits : BatchBudget::Limits,
        ) : ChunkOutcome
          started = Time.instant
          Database.with_transaction(db, ignore_if_set: true) do |txn|
            # Prepare pass — the gates (deterministic — the same battery
            # Phase A ran), the replica pull, and a recording render that
            # collects the reference tokens without querying.
            tokens = Set({String, String}).new
            prepared = rows.map do |row|
              prepare_row(txn, row, tokens)
            end

            # The chunk's reference labels resolve in one query per
            # target doctype — never one per row.
            resolver = MapResolver.new(prefetch_display_names(txn, tokens))

            insert_prepared_chunk(txn, prepared, resolver, limits)
            prepared.each { |_| count_mutation(txn) }
          end
          elapsed = Time.instant - started
          # One line per committed chunk — the transaction duration is
          # the number a bulk import pins, so it is observable (the
          # bench harness reports its peak).
          Log.debug { "bulk chunk committed rows=#{rows.size} seconds=#{elapsed.total_seconds}" }
          ChunkOutcome.new(rows.size, Failure::LastCommitted.new(rows.last.target_qualified, rows.last.target_id, rows.last.source_label), nil)
        rescue ex : BatchBudget::RowTooLarge
          ChunkOutcome.new(0, nil, Failure.new(
            domain_of(chunk), nil, 422,
            "#{failure_prefix(rows.size)}: #{ex.message}",
          ))
        rescue ex : PQ::PQError
          ChunkOutcome.new(0, nil, attribute_db_error(db, rows, ex, limits))
        rescue ex : Templating::Error
          ChunkOutcome.new(0, nil, Failure.new(
            domain_of(chunk), nil, 422,
            "#{failure_prefix(rows.size)}: template render failed: #{ex.message}",
          ))
        rescue ex : Import::ImportError
          ChunkOutcome.new(0, nil, Failure.new(
            domain_of(chunk), nil, ex.status,
            "#{failure_prefix(rows.size)}: #{ex.error_message}", ex.details,
          ))
        end

        # A set-based chunk cannot name the row a constraint refused — the
        # statement failed as a whole. Replays the chunk one row at a time
        # inside one transaction that always rolls back, a savepoint per
        # row: the first failing row names the failure, its savepoint
        # rolls back, and the probe stops. Nothing the probe writes
        # commits — the committed state stays exactly as the failed
        # chunk's rollback left it. The rare path (a 23505 against a
        # stored row, or a genuine database error), so the per-row cost
        # only pays when a chunk already failed.
        private def self.attribute_db_error(
          db : DB::Connection,
          rows : Array(PendingRow),
          original : PQ::PQError,
          limits : BatchBudget::Limits,
        ) : Failure
          Database.with_transaction(db, ignore_if_set: true) do |txn|
            failure : Failure? = nil
            rows.each do |row|
              begin
                # One savepoint per row: a failed row rolls back to it and
                # the transaction stays usable for the next row.
                Database.with_transaction(txn) do |sp|
                  tokens = Set({String, String}).new
                  prepared = prepare_row(sp, row, tokens)
                  resolver = MapResolver.new(prefetch_display_names(sp, tokens))
                  insert_prepared_chunk(sp, [prepared], resolver, limits)
                end
              rescue ex : PQ::PQError
                failure = map_db_error(db, [row], ex)
                break
              rescue ex : Templating::Error
                failure = Failure.new(
                  domain_of([row]), nil, 422,
                  "#{failure_prefix(1)}: template render failed: #{ex.message}",
                )
                break
              rescue ex : Import::ImportError
                failure = Failure.new(
                  domain_of([row]), nil, ex.status,
                  "#{failure_prefix(1)}: #{ex.error_message}", ex.details,
                )
                break
              rescue ex : BatchBudget::RowTooLarge
                failure = Failure.new(domain_of([row]), nil, 422, ex.message.to_s)
                break
              end
            end
            # The block always returns a Failure — an ErrorResult — so the
            # wrapper rolls the whole transaction back. A nil failure means
            # every row re-ran clean: the original failure was transient
            # (a lock timeout, a serialization race) and surfaces unchanged.
            failure || map_db_error(db, rows, original)
          end
        end

        # Stamps the running resume state onto the chunk's failure: the
        # message names the rows committed so far and the last committed
        # row — the point a `--resume` continues from.
        private def self.stopped(
          failure : Failure,
          target_domain : String,
          written : Int32,
          last_committed : Failure::LastCommitted?,
        ) : Failure
          hint = " stopped after #{written} committed document#{written == 1 ? "" : "s"}"
          if last_committed
            hint += "; last committed row: #{last_committed.source_label} (#{last_committed.qualified}##{last_committed.doc_id})"
          end
          Failure.new(target_domain, last_committed, failure.status, failure.message + "." + hint, failure.details)
        end

        # Runs one row through the gates (deterministic — the same battery
        # Phase A ran) and the replica pull, then records the reference
        # tokens the display and search renders dereference into *tokens*
        # — the recording render queries nothing. Skips the existence
        # probe (a fresh domain holds nothing) and the per-row unique
        # probe (the partial unique index enforces it; a 23505 maps back
        # to the field). The insert happens in `insert_prepared`, after
        # the chunk's tokens resolved in one batched query.
        private def self.prepare_row(
          txn : DB::Connection,
          row : PendingRow,
          tokens : Set({String, String}),
        ) : PreparedRow
          Import.validate_document_authoring!(txn, row.target_qualified, row.target_id, row.doc.entry.content, row.doc.entry.meta, row.source_label)

          defn = Doctype::DefinitionStore.fetch(txn, row.target_qualified)
          content = row.content
          if defn
            content = Import.validate_document_schema!(txn, defn, row.target_qualified, row.target_id, row.content, row.source_label)
            Import.validate_secret_shapes!(defn, row.target_qualified, row.target_id, content, row.source_label)
            content = Replication::SyncPull.call(txn, defn, content)
            recorder = RecordingResolver.new
            display = Document::DisplayName.compute(defn, content, recorder)
            Document::Search.compute(defn, content, recorder, display)
            tokens.concat(recorder.tokens)
          end

          PreparedRow.new(row: row, defn: defn, content: content, mutation_id: Util::ScriptHelpers.ulid)
        end

        # Resolves the chunk's recorded reference tokens against the
        # database in one query per target doctype — the batched form of
        # `DatabaseReferenceResolver`'s per-row lookup, including its
        # opaque-id fallback (the projection id may be the qualified value
        # itself, or the bare id with the `{domain}.{Doctype}.` prefix
        # stripped). Returns the map `MapResolver` serves from.
        private def self.prefetch_display_names(
          txn : DB::Connection,
          tokens : Set({String, String}),
        ) : Hash(String, String)
          map = {} of String => String
          return map if tokens.empty?

          tokens.group_by(&.[0]).each do |qualified, pairs|
            dot = qualified.index('.')
            next unless dot && dot > 0
            domain = qualified[0...dot]
            doctype = qualified[(dot + 1)..]

            candidates = Set(String).new
            lookup = {} of String => Array({String, String})
            pairs.each do |(_, doc_id)|
              [doc_id, opaque_id(doc_id, qualified)].each do |candidate|
                candidates << candidate
                (lookup[candidate] ||= [] of {String, String}) << {qualified, doc_id}
              end
            end

            txn.query(
              "SELECT id, display_name FROM projections " \
              "WHERE domain = $1 AND doc_type = $2 AND id = ANY($3)",
              domain, doctype, candidates.to_a,
            ) do |rs|
              rs.each do
                id = rs.read(String)
                label = rs.read(String?)
                next unless label
                lookup[id]?.try do |hits|
                  hits.each { |(q, d)| map["#{q}\x1f#{d}"] = label }
                end
              end
            end
          end
          map
        end

        # The opaque form of a reference value — the qualified value with
        # its `{domain}.{Doctype}.` prefix stripped, when it carries one.
        private def self.opaque_id(doc_id : String, qualified_doctype : String) : String
          prefix = "#{qualified_doctype}."
          doc_id.starts_with?(prefix) ? doc_id[prefix.size..] : doc_id
        end

        # Writes one prepared chunk as a single set-based statement: the
        # mutation rows build from per-row arrays, and the projection
        # trigger reads this row's own values from the `projection_*`
        # columns (migration 0017) instead of the transaction GUCs — the
        # coupling that forced one statement per row is gone. The final
        # render per row comes from the chunk's resolved label map (no
        # per-row queries). PostgreSQL evaluates `now()` per transaction,
        # so the chunk's rows share one `emitted_at` — the same
        # semantics the per-row path had inside one chunk transaction.
        private def self.insert_prepared_chunk(
          txn : DB::Connection,
          prepared : Array(PreparedRow),
          resolver : Templating::ReferenceResolver,
          limits : BatchBudget::Limits,
        ) : Nil
          ids = Array(String).new(prepared.size)
          doc_ids = Array(String).new(prepared.size)
          arguments = Array(String).new(prepared.size)
          display_names = Array(String).new(prepared.size)
          searches = Array(String).new(prepared.size)
          links_values = Array(String).new(prepared.size)
          accumulator = limits.accumulator("prepared bulk chunk")

          prepared.each do |p|
            row = p.row
            defn = p.defn
            argument = %({"content": #{row.content.to_json}, "meta": #{row.meta.to_json}})
            display_name = ""
            search = ""
            links = "[]"
            if defn
              display_name = Document::DisplayName.compute(defn, p.content, resolver) || ""
              search = Document::Search.compute(defn, p.content, resolver, display_name) || ""
              links = Document::Links.to_guc_value(Document::Links.extract_from_content(p.content, defn))
            end

            amount = p.mutation_id.bytesize.to_i64 + row.target_id.bytesize.to_i64 +
                     argument.bytesize.to_i64 + display_name.bytesize.to_i64 +
                     search.bytesize.to_i64 + links.bytesize.to_i64
            unless accumulator.add?(amount, row.source_label)
              raise BatchBudget::ChunkTooLarge.new(
                "prepared bulk chunk exceeds the #{limits.bytes}-byte budget"
              )
            end

            ids << p.mutation_id
            doc_ids << row.target_id
            arguments << argument
            display_names << display_name
            searches << search
            links_values << links
          end

          domain, _, doc_type = prepared.first.row.target_qualified.partition('.')
          txn.exec(
            <<-SQL,
              INSERT INTO mutations (
                domain, doc_type, id, doc_id, action, actioner_id, arguments,
                channel, cause_kind, cause_trace,
                projection_display_name, projection_search, projection_links
              )
              SELECT $1::varchar, $2::varchar, d.id, d.doc_id, 'create', $3::text, d.arguments::jsonb,
                     'internal', 'request', d.id,
                     NULLIF(d.display_name, ''), NULLIF(d.search, ''), d.links::jsonb
              FROM unnest(
                $4::text[], $5::text[], $6::text[], $7::text[], $8::text[], $9::text[]
              ) AS d(id, doc_id, arguments, display_name, search, links)
            SQL
            domain, doc_type, Import::ACTIONER_ID,
            ids, doc_ids, arguments, display_names, searches, links_values,
          )
        end

        # The write-limiter and commit-LSN counters `Mutation::Client`
        # maintains for every inserted mutation — the bulk path writes
        # its rows directly, so it carries the same bookkeeping on the
        # chunk transaction's scope.
        private def self.count_mutation(txn : DB::Connection) : Nil
          Facet::Event::Publisher.note_mutation(txn, limiter: Facet::WriteLimiter.enabled?)
        end

        # Maps a database failure inside a chunk to the CLI-facing
        # `Failure`. A unique-index violation (23505) maps back to the
        # field through the index-name derivation — the same three-step
        # walk `Document::Import` uses, reduced to the definition step
        # (the bulk import writes only into doctypes this bundle just
        # registered, so the index always has a tracking row).
        private def self.map_db_error(
          db : DB::Connection,
          chunk : Array(PendingRow),
          ex : PQ::PQError,
        ) : Failure
          domain = domain_of(chunk)
          rows = chunk
          if Util::PgError.sqlstate(ex) == "23505"
            row = rows.first
            constraint = Util::PgError.constraint_name(ex)
            field = constraint ? unique_field_for_constraint(db, row, constraint) : nil
            if field
              detail = Facet::ValidationError.new(
                UNIQUE_ROW_MESSAGE,
                field: field,
                code: "unique",
              )
              return Failure.new(
                domain,
                nil,
                422,
                "#{row.source_label}: the row collides with a stored document on '#{field}' " \
                "(#{UNIQUE_ROW_MESSAGE}) — fix the value or run with --resume",
                [detail] of Facet::ValidationError,
              )
            end
          end

          Failure.new(
            domain,
            nil,
            500,
            "#{failure_prefix(rows.size)}: database error: #{ex.message}",
          )
        end

        # Resolves the unique field a constraint name enforces, from the
        # doctype definition the row writes under. The definition comes
        # from the store — a 23505 is rare, and the store's cache serves
        # the lookup. Mirrors
        # `Document::Import#unique_index_field_from_definition`.
        private def self.unique_field_for_constraint(db : DB::Connection, row : PendingRow, constraint : String) : String?
          defn = Doctype::DefinitionStore.fetch(db, row.target_qualified)
          return nil unless defn
          domain, _, doc_type = row.target_qualified.partition('.')
          unique_paths(defn).each do |path|
            return path if Index::Naming.index_name(domain, doc_type, path, "unique_btree") == constraint
          end
          nil
        end

        private def self.domain_of(chunk : Array(PendingRow)) : String
          chunk.first.target_qualified.partition('.')[0]
        end

        private def self.failure_prefix(rows_in_chunk : Int32) : String
          "Bulk document import stopped (the failing chunk of #{rows_in_chunk} rows rolled back)"
        end

        # ── Row preparation ──────────────────────────────────────────

        private def self.pending_row(
          bundle : Archive::Bundle,
          target_domain : String,
          source_qualified : String,
          target_qualified : String,
          doc : Archive::DocumentEntry,
        ) : PendingRow
          rewrite_map = {bundle.source_domain => target_domain}
          target_id = Rewrite.leading_segment(doc.id, rewrite_map)
          PendingRow.new(
            source_qualified: source_qualified,
            target_qualified: target_qualified,
            target_id: target_id,
            content: Rewrite.any_strings(doc.entry.content, rewrite_map),
            meta: Rewrite.any_strings(doc.entry.meta, rewrite_map),
            doc: doc,
            source_label: source_label(source_qualified, doc),
          )
        end

        # The bundle-relative location of one row — the file the row came
        # from when the source knows it (a shard file and its line), the
        # per-file fallback otherwise. Refusal messages name it.
        def self.source_label(source_qualified : String, doc : Archive::DocumentEntry) : String
          base = "documents/#{source_qualified}/#{doc.file || "#{doc.id}.yml"}"
          doc.line ? "#{base}:line #{doc.line}" : base
        end

        # The ids of the chunk that already stand under the qualified
        # doctype — one query per chunk, never per row (the resume skip).
        private def self.existing_ids(db : DB::Connection, target_qualified : String, ids : Array(String)) : Set(String)
          existing = Set(String).new
          return existing if ids.empty?
          domain, _, doc_type = target_qualified.partition('.')
          db.query(
            "SELECT id FROM projections WHERE domain = $1 AND doc_type = $2 AND id = ANY($3) AND deleted_at IS NULL",
            domain, doc_type, ids,
          ) do |rs|
            rs.each { existing << rs.read(String) }
          end
          existing
        end

        # ── Shared helpers ───────────────────────────────────────────

        private def self.composition_gate(bundle : Archive::Bundle) : Array(Doctype::Composition::Problem) | Import::ImportError
          bundled_definitions = bundle.doctypes.map do |entry|
            Import.parse_definition(entry[:entry].content, entry[:doctype], Import::DefinitionSource::Bundle)
          end
          Doctype::Composition.validate(bundled_definitions)
        rescue ex : Import::ImportError
          ex
        end

        # The dotted path of every `unique: true` field — top-level fields,
        # then object sub-fields (the only nesting the planner descends
        # into). Mirrors `Document::Import#collect_unique_paths`.
        private def self.unique_paths(defn : Doctype::DoctypeDefinition) : Array(String)
          paths = [] of String
          collect_unique_paths(defn.fields, nil, paths)
          paths
        end

        private def self.collect_unique_paths(
          fields : Hash(String, Doctype::FieldDefinition),
          prefix : String?,
          paths : Array(String),
        ) : Nil
          fields.each do |name, field|
            path = prefix ? "#{prefix}.#{name}" : name
            paths << path if field.unique
            next unless field.type.try(&.type_name) == "object"
            if props = field.properties
              collect_unique_paths(props, path, paths)
            end
          end
        end

        # Reads the dotted `path` off the content hash — the value the
        # unique index's access expression reads for the same path.
        private def self.dig_path(hash : Hash(String, JSON::Any), path : String) : JSON::Any?
          current : JSON::Any? = JSON::Any.new(hash)
          path.split('.').each do |segment|
            h = current.try(&.as_h?) || return nil
            current = h[segment]?
          end
          current
        end

        # The stored-text form of a scalar — the same conversion the
        # per-row unique probe compares with (`content->>'field'`).
        private def self.scalar_string(raw) : String?
          case raw
          when String  then raw
          when Int64   then raw.to_s
          when Float64 then raw.to_s
          when Bool    then raw.to_s
          else              nil
          end
        end
      end
    end
  end
end
