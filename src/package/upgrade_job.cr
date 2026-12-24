# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "log"

require "../database"
require "../error"
require "../rbac"
require "../rbac/write_enforcer"
require "../jobs/handler"
require "../jobs/expected_failure"
require "../import_export/artifacts"
require "../import_export/caller_context"
require "../import_export/job_outcome"
require "./archive"
require "./records"
require "./upgrade"

module Facet
  module Package
    # Background handler for one marketplace-package upgrade — the same
    # shape as the install job (plan §4.4).
    #
    # Kind `package_upgrade`. A job runs once (`max_attempts: 1`): any
    # in-process failure is terminal, the caller fixes the input and
    # submits again. The lease sweep is the crash detector — the row
    # enqueues with the queue's long lease horizon
    # (`jobs.long_lease_ttl_s`).
    #
    # The payload carries coordinates and one artifact id only —
    # `{package_artifact_id, package_name, package_version, allow_partial,
    # account_id, role_id?, app_id?, api_key_id?}` — never package
    # content. The caller's authorization context rebuilds at execution
    # time (`ImportExport::CallerContext`) and the write gate re-runs:
    # update on every existing surface, create only for surfaces the
    # release adds — the same decision the enqueue route holds. The
    # rebuilt context also rides `Upgrade.call` for the template
    # role-authority ceilings.
    #
    # Terminal outcome, in order: the stored package bytes spool to a
    # temp file, `Archive.read` parses the zip, the gate re-runs, and
    # `Upgrade.call` applies the release in one transaction. The
    # completion notification goes to the requesting account and points
    # at the `core.InstalledPackage.{name}` record; the
    # `package_upgrade_completed` / `package_upgrade_failed` event
    # publishes on the `core` stream. An expected failure (unreadable
    # package, denied gate, drift refusal, verify rejection) returns a
    # `Failed` result whose result carries the refusal's structured
    # details — `{expected: true, details: [...]}`; the status route
    # drops the `expected` marker before it answers. A crash-class
    # failure (vanished artifact, database error) raises `Jobs::JobError`.
    class UpgradeJob < Jobs::ExpectedFailureHandler
      KIND = "package_upgrade"

      def self.default_max_attempts : Int32
        1
      end

      EVENT_COMPLETED = ::Facet::Event::PACKAGE_UPGRADE_COMPLETED
      EVENT_FAILED    = ::Facet::Event::PACKAGE_UPGRADE_FAILED

      Log = ::Log.for("facet.package.upgrade_job")

      def execute(job : Jobs::Job) : Jobs::Handler::Result
        payload = Payload.from_json(job.payload.to_json)

        Database.with_db(:read_write) do |db|
          auth_context = payload.rebuild_context(db)

          package_path = ImportExport::Artifacts.spool(
            db, payload.package_artifact_id, prefix: "facet-package-upgrade", label: "Package"
          )
          begin
            outcome = apply_package(db, payload, auth_context, package_path)
          ensure
            File.delete?(package_path)
          end

          case outcome
          in Upgrade::Result
            succeed(result_json(payload, outcome)) { emit_success(db, payload, job.id, outcome) }
          in Jobs::ExpectedFailure
            fail(outcome) { |failure| emit_failure(db, payload, job.id, failure) }
          end
        end
      end

      # ── Payload ──────────────────────────────────────────────────────

      class Payload
        include JSON::Serializable
        include ImportExport::CallerContext::PayloadFields

        getter package_artifact_id : String
        getter package_name : String
        getter package_version : String
        getter? allow_partial : Bool
        getter account_id : String
        getter role_id : String?
        getter app_id : String?
        getter api_key_id : String?
      end

      # ── Execution-time gate ──────────────────────────────────────────

      # The same gate decision the enqueue route holds: existing surfaces
      # need `update`, new surfaces need `create`.
      private def denied_message(
        db : DB::Connection,
        auth_context : RBAC::AuthContext,
        envelope : Archive::Envelope,
      ) : String?
        installed = Records.find(db, envelope.manifest.name)
        return nil unless installed
        Upgrade.authorization_error(db, envelope, installed, auth_context).try(&.message)
      end

      # ── Package application ──────────────────────────────────────────

      private def apply_package(
        db : DB::Connection,
        payload : Payload,
        auth_context : RBAC::AuthContext,
        package_path : String,
      ) : Upgrade::Result | Jobs::ExpectedFailure
        envelope = read_envelope(package_path)
        return envelope if envelope.is_a?(Jobs::ExpectedFailure)

        begin
          if gate_message = denied_message(db, auth_context, envelope)
            return Jobs::ExpectedFailure.new(gate_message)
          end

          result = Upgrade.call(db, envelope, payload.account_id, payload.allow_partial?, caller: auth_context)
          case result
          in Facet::ServiceError
            Jobs::ExpectedFailure.new(result.message, result.details)
          in Upgrade::Result
            result
          end
        ensure
          envelope.close
        end
      end

      private def read_envelope(package_path : String) : Archive::Envelope | Jobs::ExpectedFailure
        begin
          Archive.read(package_path)
        rescue ex : Error
          Jobs::ExpectedFailure.new("Unreadable package: #{ex.message}")
        end
      end

      # ── Outcome assembly ─────────────────────────────────────────────

      private def result_json(payload : Payload, outcome : Upgrade::Result) : JSON::Any
        JSON.parse({
          "name"                     => payload.package_name,
          "version"                  => payload.package_version,
          "doctypes_created"         => outcome.doctypes_created,
          "doctypes_updated"         => outcome.doctypes_updated,
          "doctypes_unchanged"       => outcome.doctypes_unchanged,
          "role_templates_created"   => outcome.role_templates_created,
          "role_templates_updated"   => outcome.role_templates_updated,
          "role_templates_unchanged" => outcome.role_templates_unchanged,
          "apps_updated"             => outcome.apps_updated,
          "deployments_created"      => outcome.deployments_created,
          "seed_documents_created"   => outcome.seed_documents_created,
          "domain_documents_updated" => outcome.domain_documents_updated,
          "skipped_surfaces"         => outcome.skipped_surfaces,
          "surfaces"                 => outcome.surfaces,
          "warnings"                 => outcome.warnings,
          "status"                   => outcome.status,
        }.to_json)
      end

      # ── Event + notification ─────────────────────────────────────────

      private def emit_success(
        db : DB::Connection,
        payload : Payload,
        job_id : String,
        outcome : Upgrade::Result,
      ) : Nil
        detail = detail_hash(payload, job_id)
        detail["status"] = JSON::Any.new(outcome.status)
        detail["skipped_surfaces"] = JSON::Any.new(outcome.skipped_surfaces)

        ImportExport::JobOutcome.emit(
          db,
          domain: "core",
          doc_type: "InstalledPackage",
          account_id: payload.account_id,
          job_id: job_id,
          event_name: EVENT_COMPLETED,
          payload_key: "package_upgrade",
          detail: detail,
          notification: {
            title: "Package upgraded",
            body:  "#{payload.package_name} #{payload.package_version} installed — " \
                  "#{outcome.doctypes_updated} doctypes updated, " \
                  "#{outcome.role_templates_updated} role templates, #{outcome.deployments_created} deployments",
            data: JSON.parse({
              "job_id"  => job_id,
              "package" => payload.package_name,
              "version" => payload.package_version,
              "status"  => "/Api/core/Package/install/#{job_id}",
            }.to_json),
          },
          notification_doc_type: "InstalledPackage",
          notification_doc_id: "core.InstalledPackage.#{payload.package_name}",
        )
      end

      private def emit_failure(
        db : DB::Connection,
        payload : Payload,
        job_id : String,
        failure : Jobs::ExpectedFailure,
      ) : Nil
        detail = failure.merge_into(detail_hash(payload, job_id))

        ImportExport::JobOutcome.emit(
          db,
          domain: "core",
          doc_type: "InstalledPackage",
          account_id: payload.account_id,
          job_id: job_id,
          event_name: EVENT_FAILED,
          payload_key: "package_upgrade",
          detail: detail,
          notification: {
            title: "Package upgrade failed",
            body:  "Nothing was changed — fix the problem and submit the package again: #{failure.message}",
            data:  JSON.parse({
              "job_id"  => job_id,
              "package" => payload.package_name,
              "version" => payload.package_version,
              "error"   => failure.message,
              "details" => failure.details_json,
              "status"  => "/Api/core/Package/install/#{job_id}",
            }.to_json),
          },
          notification_doc_type: "InstalledPackage",
          notification_doc_id: "core.InstalledPackage.#{payload.package_name}",
        )
      end

      private def detail_hash(payload : Payload, job_id : String) : Hash(String, JSON::Any)
        {
          "id"      => JSON::Any.new(job_id),
          "name"    => JSON::Any.new(payload.package_name),
          "version" => JSON::Any.new(payload.package_version),
        } of String => JSON::Any
      end
    end
  end
end
