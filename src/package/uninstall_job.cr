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
require "../import_export/caller_context"
require "../import_export/job_outcome"
require "./records"
require "./uninstall"

module Facet
  module Package
    # Background handler for one marketplace-package uninstall — the same
    # shape as the install and upgrade jobs (plan §4.6).
    #
    # Kind `package_uninstall`. A job runs once (`max_attempts: 1`). The
    # payload carries coordinates only — `{package_name, account_id,
    # role_id?, app_id?, api_key_id?}`. The caller's authorization context
    # rebuilds at execution time and the gate re-runs: **delete** on
    # `core.Domain` (the uninstall drops domains) and **delete** on
    # `iam.RoleTemplate`, plus **update** on `app.App` when the record
    # lists apps.
    #
    # Terminal outcome: `Uninstall.call` drops the domains, recomposes each
    # referencing role from its remaining template refs (a role detaches
    # only when the package held its last ref), deletes the templates,
    # disables the apps, and marks the record. The
    # completion notification goes to the requesting account and points
    # at the `core.InstalledPackage.{name}` record; the
    # `package_uninstall_completed` / `package_uninstall_failed` event
    # publishes on the `core` stream. An expected failure (denied gate,
    # dependents refusal, open draft on a domain) returns a `Failed`
    # result carrying the refusal's structured details. There is no
    # artifact to lose — the record's own surfaces list drives the
    # teardown.
    class UninstallJob < Jobs::ExpectedFailureHandler
      KIND = "package_uninstall"

      def self.default_max_attempts : Int32
        1
      end

      EVENT_COMPLETED = ::Facet::Event::PACKAGE_UNINSTALL_COMPLETED
      EVENT_FAILED    = ::Facet::Event::PACKAGE_UNINSTALL_FAILED

      Log = ::Log.for("facet.package.uninstall_job")

      def execute(job : Jobs::Job) : Jobs::Handler::Result
        payload = Payload.from_json(job.payload.to_json)

        Database.with_db(:read_write) do |db|
          auth_context = payload.rebuild_context(db)
          outcome = apply(db, payload, auth_context)

          case outcome
          in Uninstall::Result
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

        getter package_name : String
        getter account_id : String
        getter role_id : String?
        getter app_id : String?
        getter api_key_id : String?
      end

      # ── Execution-time gate ──────────────────────────────────────────

      # An uninstall drops domains and deletes templates — the strongest
      # of the package gates. The app gate runs only when the record
      # lists apps (the surface check needs no archive).
      private def denied_message(
        db : DB::Connection,
        auth_context : RBAC::AuthContext,
        payload : Payload,
      ) : String?
        if RBAC::WriteEnforcer.action_denied?("delete", "core", "Domain", auth_context)
          return "Not authorized to uninstall a package (missing delete on core.Domain)"
        end
        if RBAC::WriteEnforcer.action_denied?("delete", "iam", "RoleTemplate", auth_context)
          return "Not authorized to uninstall a package (missing delete on iam.RoleTemplate)"
        end

        installed = Records.find(db, payload.package_name)
        if installed && !installed.domain_map.empty?
          has_apps = installed.surfaces.any? do |surface|
            surface.as_h?.try(&.["kind"]?.try(&.as_s?)) == "app"
          end
          if has_apps && RBAC::WriteEnforcer.action_denied?("update", "app", "App", auth_context)
            return "Not authorized to uninstall a package (missing update on app.App)"
          end
        end
        nil
      end

      # ── Application ──────────────────────────────────────────────────

      private def apply(
        db : DB::Connection,
        payload : Payload,
        auth_context : RBAC::AuthContext,
      ) : Uninstall::Result | Jobs::ExpectedFailure
        if gate_message = denied_message(db, auth_context, payload)
          return Jobs::ExpectedFailure.new(gate_message)
        end

        result = Uninstall.call(db, payload.package_name, payload.account_id)
        case result
        in Facet::ServiceError
          Jobs::ExpectedFailure.new(result.message, result.details)
        in Uninstall::Result
          result
        end
      end

      # ── Outcome assembly ─────────────────────────────────────────────

      private def result_json(payload : Payload, outcome : Uninstall::Result) : JSON::Any
        JSON.parse({
          "name"                   => payload.package_name,
          "domains_dropped"        => outcome.domains_dropped,
          "roles_detached"         => outcome.roles_detached,
          "role_templates_deleted" => outcome.role_templates_deleted,
          "apps_disabled"          => outcome.apps_disabled,
          "warnings"               => outcome.warnings,
        }.to_json)
      end

      # ── Event + notification ─────────────────────────────────────────

      private def emit_success(
        db : DB::Connection,
        payload : Payload,
        job_id : String,
        outcome : Uninstall::Result,
      ) : Nil
        detail = detail_hash(payload, job_id)
        detail["domains"] = JSON::Any.new(outcome.domains_dropped)

        ImportExport::JobOutcome.emit(
          db,
          domain: "core",
          doc_type: "InstalledPackage",
          account_id: payload.account_id,
          job_id: job_id,
          event_name: EVENT_COMPLETED,
          payload_key: "package_uninstall",
          detail: detail,
          notification: {
            title: "Package uninstalled",
            body:  "#{payload.package_name} removed — #{outcome.domains_dropped} domain(s) dropped, " \
                  "#{outcome.role_templates_deleted} role template(s) deleted, #{outcome.apps_disabled} app(s) disabled",
            data: JSON.parse({
              "job_id"  => job_id,
              "package" => payload.package_name,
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
          payload_key: "package_uninstall",
          detail: detail,
          notification: {
            title: "Package uninstall failed",
            body:  "Nothing was changed — fix the problem and try again: #{failure.message}",
            data:  JSON.parse({
              "job_id"  => job_id,
              "package" => payload.package_name,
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
          "id"   => JSON::Any.new(job_id),
          "name" => JSON::Any.new(payload.package_name),
        } of String => JSON::Any
      end
    end
  end
end
