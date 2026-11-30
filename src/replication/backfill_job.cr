# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "log"
require "../database"
require "../jobs/handler"
require "./backfill"

module Facet
  module Replication
    # Background handler for one replication backfill run.
    #
    # Kind `replication_backfill`. A job runs once (`max_attempts: 1`) with
    # the queue's long lease horizon (`jobs.long_lease_ttl_s`) — the same
    # policy as `Doctype::ReprojectJob`. The pass is idempotent, so a re-run
    # after a dead worker only writes the rows that are still stale.
    #
    # The payload carries coordinates and the requester's identity for the
    # jobs-table display: `{domain, doc_type, account_id, role_id?}`. The
    # enqueue route runs the authorization gate; execution acts as the
    # system and does not re-run gates.
    class BackfillJob < Jobs::Handler
      KIND = "replication_backfill"

      # A job runs once — no automatic retry, per the maintenance design.
      def self.default_max_attempts : Int32
        1
      end

      # One backfill at a time. A run holds a worker slot for its whole
      # scan; a second concurrent scan would double the read load for no
      # gain (both passes converge on the same values). The cap rides the
      # enqueue and applies from the worker's next start — the same rule
      # `Document::ImportJob.max_concurrent` follows.
      def self.max_concurrent : Int32?
        1
      end

      Log = ::Log.for("facet.replication.backfill_job")

      # Executes one claimed backfill row. A `ServiceError` from the service
      # (unknown doctype, no active replicated field) is an expected failure;
      # an unexpected exception propagates and the worker turns it into a
      # `Failed` result (the handler contract).
      def execute(job : Jobs::Job) : Jobs::Handler::Result
        payload = Payload.from_json(job.payload.to_json)

        Database.with_db(:read_write) do |db|
          result = Backfill.call(db, payload.domain, payload.doc_type) { |_r| }

          case result
          in Facet::ServiceError
            Jobs::Handler::Result.new(
              status: Jobs::Handler::Kind::Failed,
              error: result.message,
            )
          in Backfill::Result
            stats = result.stats
            Jobs::Handler::Result.new(
              status: Jobs::Handler::Kind::Succeeded,
              result: JSON.parse({
                "total"          => result.total,
                "fields"         => result.fields,
                "processed"      => stats.processed.get,
                "changed"        => stats.changed.get,
                "unchanged"      => stats.unchanged.get,
                "skipped_no_via" => stats.skipped_no_via.get,
                "failed"         => stats.failed.get,
                "failed_ids"     => stats.failed_ids.first(20),
              }.to_json),
            )
          end
        end
      end

      # The enqueue payload: coordinates and identity references only.
      class Payload
        include JSON::Serializable

        getter domain : String
        getter doc_type : String
        getter account_id : String
        getter role_id : String?
      end
    end
  end
end
