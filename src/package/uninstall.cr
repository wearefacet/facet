# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"

require "./records"
require "../database"
require "../error"
require "../rbac"
require "../document/delete"
require "../document/update"
require "../domain/drop"

module Facet
  module Package
    # The uninstall service (plan §4.6) — one job, one outer transaction.
    # A package leaves the instance by dropping every domain it installed
    # (`Domain::Drop` per target — the full-scope teardown that refuses
    # while a draft branched from the domain is open), detaching and
    # deleting its role templates through the existing template-delete
    # flow (referencing roles become custom and keep their rights), and
    # disabling its apps (the deployments and call history stay). Data is
    # not exported automatically — the admin exports the domains first;
    # the admin UI's confirm dialog says so before the job enqueues.
    #
    # The `core.InstalledPackage` record stays, marked `uninstalled` —
    # the audit trail of what was installed, when, and by whom. A
    # re-install of the same package name is the recovery path: the
    # install re-attaches the detached roles, reactivates the disabled
    # apps, and re-lands the record on the same doc id through an update
    # (see `Install`).
    module Uninstall
      Log = ::Log.for("facet.package.uninstall")

      record Plan,
        name : String,
        domains : Array(String),
        role_templates : Array(String),
        apps : Array(String)

      record Result,
        domains_dropped : Int32,
        roles_detached : Int32,
        role_templates_deleted : Int32,
        apps_disabled : Int32,
        warnings : Array(String)

      # What the uninstall will remove — the dry-run the CLI prints and
      # the confirm dialog renders from. An open branched draft refuses
      # here, with the same words `Domain::Drop.call` answers at
      # execution time.
      def self.plan(db : DB::Connection, name : String) : Plan | Facet::ServiceError
        installed = find_installed(db, name)
        return installed if installed.is_a?(Facet::ServiceError)

        if err = open_draft_refusal(db, installed)
          return err
        end

        Plan.new(
          name: installed.name,
          domains: installed.domain_map.values.uniq!.sort!,
          role_templates: surface_names(installed, "role_template", "iam.RoleTemplate."),
          apps: surface_names(installed, "app", "app.App."),
        )
      end

      # The enqueue-time mirror of `Domain::Drop`'s draft guard rail:
      # one open branched draft on any target domain refuses. The HTTP
      # route runs it before the job enqueues (PKG-DETERMINISM-01); the
      # job keeps its own check — a draft can open between enqueue and
      # execution.
      def self.open_draft_refusal(db : DB::Connection, installed : Records::Installed) : Facet::ServiceError?
        installed.domain_map.values.uniq!.sort!.each do |target|
          return Domain::Drop.draft_refusal(target) if Domain::Drop.open_branched_draft?(db, target)
        end
        nil
      end

      # Uninstalls the package `name` in one outer transaction.
      def self.call(db : DB::Connection, name : String, actor_id : String = "system") : Result | Facet::ServiceError
        installed = find_installed(db, name)
        return installed if installed.is_a?(Facet::ServiceError)

        actor = RBAC::AuthContext.system(Install::ACTIONER_ID)
        counters = Counters.new
        warnings = [] of String

        begin
          # The uninstall drops domains (`Domain::Drop.call` → `Scratch.dispose!`
          # → inline `DROP INDEX`) inside this transaction, so the whole
          # transaction holds the DDL gate, acquired before it opens — see
          # `Index::Manager.with_ddl_gate_session`. Callers pass a
          # transaction-free connection (the job handler, the CLI).
          Index::Manager.with_ddl_gate_session(db) do
            Database.with_transaction(db, ignore_if_set: true) do |txn|
              # 1-3. Domains, templates, apps. A phase error comes back as
              #    the block's value — `with_transaction` rolls back on it.
              if err = drop_domains(txn, installed, actor_id, counters, warnings)
                next err
              end
              if err = detach_and_delete_templates(txn, installed, actor, actor_id, counters, warnings)
                next err
              end
              if err = disable_apps(txn, installed, actor, actor_id, counters, warnings)
                next err
              end

              # 4. The record — kept, marked `uninstalled`. The surfaces
              #    list stays: the audit of what the package once held.
              marked = Document::Update.call(txn, "core", "InstalledPackage",
                "core.InstalledPackage.#{installed.name}",
                {"status" => "uninstalled"}.to_json, actor,
                actioner_id: actor_id, skip_authorization: true)
              if marked.is_a?(Facet::ServiceError)
                next marked
              end

              Result.new(
                domains_dropped: counters.domains_dropped,
                roles_detached: counters.roles_detached,
                role_templates_deleted: counters.templates_deleted,
                apps_disabled: counters.apps_disabled,
                warnings: warnings,
              )
            end
          end
        rescue ex : Domain::Portable::Import::ImportError
          ex.to_service_error
        end
      end

      # Mutable counters one uninstall fills in — lives only for the
      # duration of one `call`.
      private class Counters
        property domains_dropped : Int32 = 0
        property roles_detached : Int32 = 0
        property templates_deleted : Int32 = 0
        property apps_disabled : Int32 = 0
      end

      # Phase 1 — the domains: the full-scope teardown per target. A
      # domain that was already dropped by hand is a warning, not a
      # refusal; the uninstall finishes the rest.
      private def self.drop_domains(
        txn : DB::Connection,
        installed : Records::Installed,
        actor_id : String,
        counters : Counters,
        warnings : Array(String),
      ) : Facet::ServiceError?
        installed.domain_map.values.uniq!.sort!.each do |target|
          result = Domain::Drop.call(txn, target, actor_id)
          case result
          in Domain::Drop::Result
            counters.domains_dropped += 1
          in Facet::ServiceError
            if result.status == 404
              warnings << "domain '#{target}' was already gone"
            else
              return result
            end
          end
        end
        nil
      end

      # Phase 2 — the role templates: every referencing role detaches
      # first (keeps its materialized rights, records the provenance),
      # then the template deletes. A template that is already gone was
      # deleted by hand; nothing to do.
      private def self.detach_and_delete_templates(
        txn : DB::Connection,
        installed : Records::Installed,
        actor : RBAC::AuthContext,
        actor_id : String,
        counters : Counters,
        warnings : Array(String),
      ) : Facet::ServiceError?
        surface_names(installed, "role_template", "iam.RoleTemplate.").each do |template_name|
          RBAC::RoleComposition.referencing_roles(txn, template_name).each do |role_id|
            detached = Document::Update.call(txn, "iam", "Roles", role_id,
              {"template_refs" => [] of JSON::Any}.to_json, actor,
              actioner_id: actor_id, skip_authorization: true)
            if detached.is_a?(Facet::ServiceError)
              if detached.status == 404
                warnings << "role '#{role_id}' was already gone"
              else
                return detached
              end
            else
              counters.roles_detached += 1
            end
          end

          deleted = Document::Delete.call(txn, "iam", "RoleTemplate",
            "iam.RoleTemplate.#{template_name}", actor, actioner_id: actor_id,
            skip_authorization: true)
          if deleted.is_a?(Facet::ServiceError)
            unless deleted.status == 404
              return deleted
            end
            warnings << "template '#{template_name}' was already gone"
          else
            counters.templates_deleted += 1
          end
        end
        nil
      end

      # Phase 3 — the apps: disabled, not deleted; the deployments and
      # the call log stay for the audit. An app that is already gone was
      # deleted by hand; nothing to do.
      private def self.disable_apps(
        txn : DB::Connection,
        installed : Records::Installed,
        actor : RBAC::AuthContext,
        actor_id : String,
        counters : Counters,
        warnings : Array(String),
      ) : Facet::ServiceError?
        surface_names(installed, "app", "app.App.").each do |slug|
          disabled = Document::Update.call(txn, "app", "App", slug,
            {"status" => "disabled"}.to_json, actor,
            actioner_id: actor_id, skip_authorization: true)
          if disabled.is_a?(Facet::ServiceError)
            unless disabled.status == 404
              return disabled
            end
            warnings << "app '#{slug}' was already gone"
          else
            counters.apps_disabled += 1
          end
        end
        nil
      end

      # ── Private ─────────────────────────────────────────────────────────

      private def self.find_installed(db : DB::Connection, name : String) : Records::Installed | Facet::ServiceError
        installed = Records.find(db, name)
        return Facet::ServiceError.new(404, "Package '#{name}' is not installed") unless installed
        if installed.status == "uninstalled"
          return Facet::ServiceError.new(409, "Package '#{name}' is already uninstalled")
        end
        installed
      end

      # The bare names of one surface kind from the record's surfaces list
      # (`iam.RoleTemplate.crm_sales` → `crm_sales`, `app.App.board` →
      # `board`).
      private def self.surface_names(installed : Records::Installed, kind : String, prefix : String) : Array(String)
        installed.surfaces.compact_map do |surface|
          h = surface.as_h?
          next nil unless h
          next nil unless h["kind"]?.try(&.as_s?) == kind
          id = h["id"]?.try(&.as_s?)
          next nil unless id
          id.lchop(prefix)
        end.uniq!.sort!
      end
    end
  end
end
