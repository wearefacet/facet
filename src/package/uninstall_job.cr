# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "log"

require "../database"
require "../error"
require "../rbac"
require "../rbac/write_enforcer"
require "../jobs/handler"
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
    class UninstallJob < Jobs::Handler
      KIND = "package_uninstall"

      def self.default_max_attempts : Int32
        1
      end

      EVENT_COMPLETED = ::Facet::Event::PACKAGE_UNINSTALL_COMPLETED
      EVENT_FAILED    = ::Facet::Event::PACKAGE_UNINSTALL_FAILED

      Log = ::Log.for("facet.package.uninstall_job")

      record ExpectedFailure, message : String, details : Array(Facet::ValidationError)? = nil

      private def expected_result(details : Array(Facet::ValidationError)?) : JSON::Any
        body = {"expected" => JSON::Any.new(true)} of String => JSON::Any
        body["details"] = JSON.parse(details.to_json) if details && !details.empty?
        JSON.parse(body.to_json)
      end

      def execute(job : Jobs::Job) : Jobs::Handler::Result
        payload = Payload.from_json(job.payload.to_json)

        Database.with_db(:read_write) do |db|
          auth_context = rebuild_context(db, payload)
          outcome = apply(db, payload, auth_context)

          case outcome
          in Uninstall::Result
            emit_success(db, payload, job.id, outcome)
            Jobs::Handler::Result.new(
              status: Jobs::Handler::Kind::Succeeded,
              result: result_json(payload, outcome),
            )
          in ExpectedFailure
            emit_failure(db, payload, job.id, outcome)
            Jobs::Handler::Result.new(
              status: Jobs::Handler::Kind::Failed,
              error: outcome.message,
              result: expected_result(outcome.details),
            )
          end
        end
      end

      # ── Payload ──────────────────────────────────────────────────────

      class Payload
        include JSON::Serializable

        getter package_name : String
        getter account_id : String
        getter role_id : String?
        getter app_id : String?
        getter api_key_id : String?
      end

      # ── Execution-time context and gate ─────────────────────────────

      private def rebuild_context(db : DB::Connection, payload : Payload) : RBAC::AuthContext
        ImportExport::CallerContext.rebuild(db, ImportExport::CallerContext::Caller.new(
          account_id: payload.account_id,
          role_id: payload.role_id,
          app_id: payload.app_id,
          api_key_id: payload.api_key_id,
        ))
      end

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
      ) : Uninstall::Result | ExpectedFailure
        if gate_message = denied_message(db, auth_context, payload)
          return ExpectedFailure.new(gate_message)
        end

        result = Uninstall.call(db, payload.package_name, payload.account_id)
        case result
        in Facet::ServiceError
          ExpectedFailure.new(result.message, result.details)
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
        detail = {
          "id"      => JSON::Any.new(job_id),
          "name"    => JSON::Any.new(payload.package_name),
          "domains" => JSON::Any.new(outcome.domains_dropped),
        } of String => JSON::Any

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
        failure : ExpectedFailure,
      ) : Nil
        detail = {
          "id"    => JSON::Any.new(job_id),
          "name"  => JSON::Any.new(payload.package_name),
          "error" => JSON::Any.new(failure.message),
        } of String => JSON::Any
        if details = failure.details
          detail["details"] = JSON.parse(details.to_json) unless details.empty?
        end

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
              "details" => failure.details.try(&.empty?) ? nil : failure.details,
              "status"  => "/Api/core/Package/install/#{job_id}",
            }.to_json),
          },
          notification_doc_type: "InstalledPackage",
          notification_doc_id: "core.InstalledPackage.#{payload.package_name}",
        )
      end
    end
  end
end
