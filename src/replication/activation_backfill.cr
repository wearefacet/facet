# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "log"
require "../config"
require "../database"
require "../doctype/definition_store"
require "../jobs/manager"
require "../jobs/queries"
require "../util/script_helpers"
require "./backfill_job"

module Facet
  module Replication
    # Enqueues the mirror-row backfill when a grant becomes active.
    #
    # Replication is event-driven and at-most-once: a consumer document
    # created while the grant was inactive keeps a null replica, and the
    # first source event only fills it later. Activating the grant is the
    # moment the consumer becomes entitled to the data, so it is also the
    # moment the mirrors should appear. This module finds the consumer
    # doctypes that replicate from the producer and enqueues one
    # `replication_backfill` job per doctype.
    #
    # ## Why the route needs a scan
    #
    # `Grants::Registry` answers "is this (consumer, producer, doctype, tags)
    # covered?" — the runtime gate. It cannot answer "which consumer doctypes
    # replicate from this producer", because the edges live in the
    # `core.DocType` definitions and `Replication::Registry` is keyed the
    # other way (source doctype → bindings). So this module reads the
    # consumer domain's definitions and keeps every doctype with a
    # `replicate` field whose `via` reference targets the producer.
    #
    # The scan uses `DefinitionStore.fetch_uncached`: the caller runs on a
    # request or job fiber, and a definition created or updated on another
    # fiber is invisible through the request-scoped cache. The uncached read
    # sees the committed rows.
    #
    # ## Idempotence
    #
    # The backfill is convergent, so a re-run costs one scan and writes only
    # the rows still stale. A doctype that already carries a `pending` or
    # `running` `replication_backfill` row is skipped — the same advisory
    # dedupe `Doctype::MaintenanceRoutes` applies.
    module ActivationBackfill
      Log = ::Log.for("facet.replication.activation_backfill")

      # Enqueues one backfill job per consumer doctype of *consumer* that
      # replicates from *producer*. Runs inside the caller's transaction
      # when the enqueue is part of a grant write — a rolled-back write
      # leaves no job row.
      #
      # Returns the enqueued job ids. A disabled flag
      # (`jobs.auto_backfill_on_grant`) or an unknown consumer domain
      # enqueues nothing.
      def self.enqueue(
        db : DB::Connection,
        producer : String,
        consumer : String,
        account_id : String,
        role_id : String? = nil,
      ) : Array(String)
        return [] of String unless Config.instance.jobs.auto_backfill_on_grant

        doctypes = consumer_doctypes_replicating_from(db, producer, consumer)
        return [] of String if doctypes.empty?

        lease_ttl_s = Config.instance.jobs.long_lease_ttl_s

        doctypes.compact_map do |doc_type|
          next if job_enqueued?(db, consumer, doc_type)

          id = Util::ScriptHelpers.ulid
          Jobs::Queries.insert(
            db, id, BackfillJob::KIND, build_payload(consumer, doc_type, account_id, role_id),
            max_attempts: BackfillJob.default_max_attempts,
            backoff: [] of Int32,
            lease_ttl_s: lease_ttl_s,
          )
          Log.info { "Activation backfill queued for #{consumer}.#{doc_type} (producer #{producer})" }
          id
        end
      end

      # ── Internals ───────────────────────────────────────────────────────

      # The consumer doctypes with at least one `replicate` field whose
      # `via` reference targets *producer*. A consumer domain is read through
      # its `core.DocType` rows (draft domains excluded); `fetch_uncached`
      # sees committed definitions regardless of the request cache.
      private def self.consumer_doctypes_replicating_from(
        db : DB::Connection,
        producer : String,
        consumer : String,
      ) : Array(String)
        qualified_prefix = "#{producer}."

        db.query_all(
          <<-SQL,
            SELECT id FROM projections
            WHERE domain = 'core' AND doc_type = 'DocType' AND deleted_at IS NULL
              AND content->>'domain' = $1
            ORDER BY id ASC
          SQL
          consumer, as: String).select do |doctype_id|
          defn = Doctype::DefinitionStore.fetch_uncached(db, doctype_id)
          defn ? replicates_from?(defn, qualified_prefix) : false
        end.compact_map { |doctype_id| doctype_id.split('.', 2)[1]? }
      end

      # True when at least one `replicate` field of *defn* resolves its `via`
      # reference to a doctype in *qualified_prefix* (the producer).
      private def self.replicates_from?(defn : Doctype::DoctypeDefinition, qualified_prefix : String) : Bool
        defn.fields.each_value do |field_def|
          rep = field_def.replicate
          next if rep.nil?

          via_field = defn.fields[rep.via]?
          next if via_field.nil?

          source_doctype = via_field.qualified_doctype
          return true if source_doctype.try(&.starts_with?(qualified_prefix))
        end

        false
      end

      # The enqueue payload: coordinates and identity references only, the
      # same shape `Doctype::MaintenanceRoutes` builds.
      private def self.build_payload(
        consumer : String,
        doc_type : String,
        account_id : String,
        role_id : String?,
      ) : JSON::Any
        payload = {
          "domain"     => JSON::Any.new(consumer),
          "doc_type"   => JSON::Any.new(doc_type),
          "account_id" => JSON::Any.new(account_id),
        } of String => JSON::Any

        if role = role_id
          payload["role_id"] = JSON::Any.new(role)
        end

        JSON.parse(payload.to_json)
      end

      # True when a `pending` or `running` `replication_backfill` row
      # already exists for the doctype.
      private def self.job_enqueued?(db : DB::Connection, domain : String, doc_type : String) : Bool
        db.query_one?(
          <<-SQL,
            SELECT 1 FROM background_jobs
            WHERE kind = $1
              AND payload->>'domain' = $2
              AND payload->>'doc_type' = $3
              AND status IN ('pending', 'running')
            LIMIT 1
          SQL
          BackfillJob::KIND, domain, doc_type, as: Int32) ? true : false
      end
    end
  end
end
