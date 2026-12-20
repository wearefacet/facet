# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "log"

require "../database"
require "../error"
require "../rbac"
require "../rbac/write_enforcer"
require "../artifact/store"
require "../artifact/uploader"
require "../jobs/handler"
require "../import_export/caller_context"
require "../import_export/job_outcome"
require "./archive"
require "./install"

module Facet
  module Package
    # Background handler for one marketplace-package install.
    #
    # Kind `package_install`. A job runs once (`max_attempts: 1`): any
    # in-process failure is terminal, the caller fixes the input and
    # submits again. The lease sweep is the crash detector — the row
    # enqueues with the queue's long lease horizon
    # (`jobs.long_lease_ttl_s`).
    #
    # The payload carries coordinates and one artifact id only —
    # `{package_artifact_id, package_name, package_version, into, roles,
    # account_id, role_id?, app_id?, api_key_id?}` — never package
    # content. The caller's authorization context rebuilds at execution
    # time (`ImportExport::CallerContext`) and the write gate re-runs:
    # create on `core.Domain` and `iam.RoleTemplate` always, plus create
    # on `iam.Roles` when the payload ticks suggested roles (the install
    # writes them as system), plus create on `app.App` when the manifest
    # ships apps — the same decision the enqueue route holds.
    #
    # Terminal outcome, in order: the stored package bytes spool to a
    # temp file, `Archive.read` parses the zip, the gate re-runs, and
    # `Install.call` applies the whole package in one transaction. The
    # completion notification goes to the requesting account and points
    # at the `core.InstalledPackage.{name}` record; the
    # `package_install_completed` / `package_install_failed` event
    # publishes on the `core` stream. An expected failure (unreadable
    # package, denied gate, verify rejection) returns a `Failed` result
    # whose `result` carries the refusal's structured details —
    # `{expected: true, details: [...]}`; the status route drops the
    # `expected` marker before it answers and surfaces `details`. A
    # crash-class failure (vanished artifact, database error) raises
    # `Jobs::JobError` or propagates.
    class InstallJob < Jobs::Handler
      KIND = "package_install"

      # A job runs once — no automatic retry, per the package design.
      def self.default_max_attempts : Int32
        1
      end

      # The completion events are opt-in for webhooks: a binding fires
      # only when its `events` list names the event. A match-all
      # webhook never receives them.
      EVENT_COMPLETED = ::Facet::Event::PACKAGE_INSTALL_COMPLETED
      EVENT_FAILED    = ::Facet::Event::PACKAGE_INSTALL_FAILED

      Log = ::Log.for("facet.package.install_job")

      # One expected failure: a deterministic user-facing rejection.
      # The transaction rolled back — nothing was installed. `details`
      # carries the structured `ValidationError`s when the refusal has
      # them (a schema or authoring gate names each offending field);
      # the status route surfaces them next to the message.
      record ExpectedFailure, message : String, details : Array(Facet::ValidationError)? = nil

      # The expected-failure result: the `expected` marker the status
      # route maps away, plus the structured `details` for the status
      # route. The marker is internal — the status route drops it.
      private def expected_result(details : Array(Facet::ValidationError)?) : JSON::Any
        body = {"expected" => JSON::Any.new(true)} of String => JSON::Any
        body["details"] = JSON.parse(details.to_json) if details && !details.empty?
        JSON.parse(body.to_json)
      end

      # Executes one claimed install row. Expected failures return a
      # `Failed` result. An unexpected exception propagates and the
      # worker turns it into a `Failed` result (the handler contract).
      def execute(job : Jobs::Job) : Jobs::Handler::Result
        payload = Payload.from_json(job.payload.to_json)

        Database.with_db(:read_write) do |db|
          auth_context = rebuild_context(db, payload)

          package_path = spool_package(db, payload)
          begin
            outcome = apply_package(db, payload, auth_context, package_path)
          ensure
            File.delete?(package_path)
          end

          case outcome
          in Install::Result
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

      # The enqueue payload. The package artifact is an ownerless row the
      # enqueue route staged. `into` maps provided domain names to the
      # targets they install under; `roles` lists the suggested roles the
      # caller ticked. The identity fields let a refusal name the package
      # even when the stored bytes never parsed.
      class Payload
        include JSON::Serializable

        getter package_artifact_id : String
        getter package_name : String
        getter package_version : String
        getter into : Hash(String, String)
        getter roles : Array(String)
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

      # The write gate re-runs at execution time — the same decision the
      # enqueue route holds: create on `core.Domain` (an install always
      # creates its domains fresh) and `iam.RoleTemplate`, plus create on
      # `iam.Roles` when the payload ticks suggested roles (the install
      # writes them as system; the suggested roles' level ceiling re-runs
      # inside `Install.call` with the rebuilt caller context), plus
      # create on `app.App` when the manifest ships apps.
      private def denied_message(
        db : DB::Connection,
        payload : Payload,
        auth_context : RBAC::AuthContext,
        envelope : Archive::Envelope,
      ) : String?
        unless RBAC::WriteEnforcer.authorize_create(db, "core", "Domain", auth_context)
          return "Not authorized to install a package (missing create on core.Domain)"
        end
        unless RBAC::WriteEnforcer.authorize_create(db, "iam", "RoleTemplate", auth_context)
          return "Not authorized to install a package (missing create on iam.RoleTemplate)"
        end
        if !payload.roles.empty? && !RBAC::WriteEnforcer.authorize_create(db, "iam", "Roles", auth_context)
          return "Not authorized to install a package (missing create on iam.Roles)"
        end
        if !envelope.manifest.provides_apps.empty? &&
           !RBAC::WriteEnforcer.authorize_create(db, "app", "App", auth_context)
          return "Not authorized to install a package (missing create on app.App)"
        end
        nil
      end

      # ── Package application ──────────────────────────────────────────

      # One expected-failure assembly step: read the package, gate, then
      # install. Every rejection here is deterministic — the caller can
      # fix the input and submit again.
      private def apply_package(
        db : DB::Connection,
        payload : Payload,
        auth_context : RBAC::AuthContext,
        package_path : String,
      ) : Install::Result | ExpectedFailure
        envelope = read_envelope(package_path)
        return envelope if envelope.is_a?(ExpectedFailure)

        begin
          if gate_message = denied_message(db, payload, auth_context, envelope)
            return ExpectedFailure.new(gate_message)
          end

          result = Install.call(db, envelope, into: payload.into, roles: payload.roles,
            actor_id: payload.account_id, caller: auth_context)
          case result
          in Facet::ServiceError
            ExpectedFailure.new(result.message, result.details)
          in Install::Result
            result
          end
        ensure
          envelope.close
        end
      end

      private def read_envelope(package_path : String) : Archive::Envelope | ExpectedFailure
        begin
          Archive.read(package_path)
        rescue ex : Error
          ExpectedFailure.new("Unreadable package: #{ex.message}")
        end
      end

      # ── Artifact reads ───────────────────────────────────────────────

      # Spools the stored package bytes to a fresh temp file. A missing
      # or pruned artifact is a crash-class defect (the grace window
      # outlives the job's queue wait by far).
      private def spool_package(db : DB::Connection, payload : Payload) : String
        artifact = Artifact::Store.find_artifact(db, payload.package_artifact_id)
        raise Jobs::JobError.new("Package artifact #{payload.package_artifact_id} is gone") if artifact.nil? || artifact.deleted_at

        path = File.tempname("facet-package-install")
        io = Artifact::Uploader.open(artifact.path)
        begin
          File.open(path, "wb") do |f|
            IO.copy(io, f)
          end
        ensure
          io.close
        end
        path
      end

      # ── Outcome assembly ─────────────────────────────────────────────

      # The job result the status route surfaces on success: the install
      # counters and the domain pairs the package landed under.
      private def result_json(payload : Payload, outcome : Install::Result) : JSON::Any
        JSON.parse({
          "name"                     => payload.package_name,
          "version"                  => payload.package_version,
          "domains"                  => outcome.domains,
          "role_templates_created"   => outcome.role_templates_created,
          "role_templates_updated"   => outcome.role_templates_updated,
          "role_templates_unchanged" => outcome.role_templates_unchanged,
          "roles_created"            => outcome.roles_created,
          "apps_created"             => outcome.apps_created,
          "deployments_created"      => outcome.deployments_created,
          "seed_documents_created"   => outcome.seed_documents_created,
          "surfaces"                 => outcome.surfaces,
        }.to_json)
      end

      # ── Event + notification ─────────────────────────────────────────

      # The event publishes on the `core` stream keyed to the job id; the
      # notification points at the package's `core.InstalledPackage`
      # record. On a failed install the record may not exist — the row
      # keeps the dangling pointer (no document existence check on
      # insert), the click simply does not resolve.
      private def emit_success(
        db : DB::Connection,
        payload : Payload,
        job_id : String,
        outcome : Install::Result,
      ) : Nil
        detail = detail_hash(payload, job_id)
        detail["domains"] = JSON.parse(outcome.domains.to_json)
        detail["roles_created"] = JSON::Any.new(outcome.roles_created)
        detail["apps_created"] = JSON::Any.new(outcome.apps_created)

        ImportExport::JobOutcome.emit(
          db,
          domain: "core",
          doc_type: "InstalledPackage",
          account_id: payload.account_id,
          job_id: job_id,
          event_name: EVENT_COMPLETED,
          payload_key: "package_install",
          detail: detail,
          notification: {
            title: "Package installed",
            body:  "#{payload.package_name} #{payload.package_version} installed — " \
                  "#{outcome.role_templates_created + outcome.role_templates_updated} role templates, " \
                  "#{outcome.apps_created} apps, #{outcome.seed_documents_created} seed rows",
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
        failure : ExpectedFailure,
      ) : Nil
        detail = detail_hash(payload, job_id)
        detail["error"] = JSON::Any.new(failure.message)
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
          payload_key: "package_install",
          detail: detail,
          notification: {
            title: "Package install failed",
            body:  "Nothing was installed — fix the problem and submit the package again: #{failure.message}",
            data:  JSON.parse({
              "job_id"  => job_id,
              "package" => payload.package_name,
              "version" => payload.package_version,
              "error"   => failure.message,
              "details" => failure.details.try(&.empty?) ? nil : failure.details,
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
