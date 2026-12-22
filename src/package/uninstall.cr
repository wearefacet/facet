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
    # The preflight refuses while a draft branched from a target domain is
    # open, and refuses while another installed package holds rights on a
    # domain this package provides. A package leaves the instance by
    # dropping every domain it installed (`Domain::Drop` per target — the
    # full-scope teardown), running the remove resolution for its role
    # templates and deleting them (`doc/backend/rbac.md` → Deletion — a
    # role that keeps refs outside the package is recomposed from them; a
    # role with no ref left becomes custom with no rights), and disabling
    # its apps (the deployments and call history stay). Data is not
    # exported automatically — the admin exports the domains first; the
    # admin UI's confirm dialog says so before the job enqueues.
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

        if err = dependents_refusal(db, installed)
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

      # The preflight dependents check: another installed package that
      # requires a domain this package provides refuses the teardown with
      # a `409` naming the package(s) and the domain(s). The record keeps
      # no manifest `requires` list, so the check reads the dependency the
      # persisted data does carry — the rights the other package's role
      # templates and apps hold on the dropped domains. The archive
      # validation allows a grant target only on a provided or a required
      # domain, so rights there mean a requirement there.
      def self.dependents_refusal(db : DB::Connection, installed : Records::Installed) : Facet::ServiceError?
        targets = installed.domain_map.values.uniq!.sort!
        return nil if targets.empty?

        blocked = [] of String
        details = [] of ValidationError
        Records.installed_index(db).each do |name, entry|
          next if name == installed.name
          next if entry[:status] == "uninstalled"
          other = Records.find(db, name)
          next unless other
          held = held_domains(db, other, targets)
          next if held.empty?
          line = "package '#{name}' requires domain(s) #{held.join(", ")}"
          blocked << line
          details << ValidationError.new(line, code: "package_dependents")
        end
        return nil if blocked.empty?

        Facet::ServiceError.new(409,
          "Package '#{installed.name}' cannot be uninstalled: #{blocked.join("; ")}",
          details: details)
      end

      # Uninstalls the package `name` in one outer transaction.
      def self.call(db : DB::Connection, name : String, actor_id : String = "system") : Result | Facet::ServiceError
        installed = find_installed(db, name)
        return installed if installed.is_a?(Facet::ServiceError)

        if err = dependents_refusal(db, installed)
          return err
        end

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
            if already_gone?(result)
              warnings << "domain '#{target}' was already gone"
            else
              return result
            end
          end
        end
        nil
      end

      # Phase 2 — the role templates: every referencing role first goes
      # through the remove resolution (`doc/backend/rbac.md` → Deletion),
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
        template_names = surface_names(installed, "role_template", "iam.RoleTemplate.")
        if err = rebase_referencing_roles(txn, template_names, actor, actor_id, counters, warnings)
          return err
        end

        template_names.each do |template_name|
          deleted = Document::Delete.call(txn, "iam", "RoleTemplate",
            "iam.RoleTemplate.#{template_name}", actor, actioner_id: actor_id,
            skip_authorization: true)
          if deleted.is_a?(Facet::ServiceError)
            unless already_gone?(deleted)
              return deleted
            end
            warnings << "template '#{template_name}' was already gone"
          else
            counters.templates_deleted += 1
          end
        end
        nil
      end

      # The remove resolution for one teardown: one rewrite per
      # referencing role, before any template deletes. A role that keeps
      # refs outside the package sends them as its `template_refs` write;
      # the compose path re-derives its rights from the remaining
      # templates, and the package's rights go. A role whose every ref is
      # a package template sends the empty merge as an explicit rights
      # write — custom, no rights, provenance in `derived_from`. The
      # counter covers both resolutions: the role the teardown rewrote.
      private def self.rebase_referencing_roles(
        txn : DB::Connection,
        template_names : Array(String),
        actor : RBAC::AuthContext,
        actor_id : String,
        counters : Counters,
        warnings : Array(String),
      ) : Facet::ServiceError?
        role_ids = [] of String
        template_names.each do |template_name|
          RBAC::RoleComposition.referencing_roles(txn, template_name).each do |role_id|
            role_ids << role_id unless role_ids.includes?(role_id)
          end
        end

        role_ids.sort!.each do |role_id|
          refs = RBAC::RoleComposition.role_template_refs(txn, role_id)
          remaining = refs.reject { |ref| template_names.includes?(ref) }
          patch = remaining.empty? ? empty_merge_patch : {"template_refs" => remaining}.to_json
          updated = Document::Update.call(txn, "iam", "Roles", role_id, patch, actor,
            actioner_id: actor_id, skip_authorization: true)
          if updated.is_a?(Facet::ServiceError)
            if already_gone?(updated)
              warnings << "role '#{role_id}' was already gone"
            else
              return updated
            end
          else
            counters.roles_detached += 1
          end
        end
        nil
      end

      # The empty merge as an explicit rights write — the half of the
      # remove resolution that detaches: the composition clears
      # `template_refs`, lands no rights, and records where they came
      # from. The tags read at the fail-closed default.
      private def self.empty_merge_patch : String
        {
          "permissions"  => [] of JSON::Any,
          "visible_tags" => RBAC::VisibleTags.default.to_h,
        }.to_json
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
            unless already_gone?(disabled)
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

      # Missing rows and visible tombstones both leave no live write target.
      private def self.already_gone?(error : Facet::ServiceError) : Bool
        error.status == 404 || error.status == 410
      end

      # The dropped domains that one other installed package holds rights
      # on — through its live role templates' permission lines and its
      # apps' grant targets.
      private def self.held_domains(
        db : DB::Connection,
        other : Records::Installed,
        targets : Array(String),
      ) : Array(String)
        held = [] of String
        keep = ->(domain : String) do
          held << domain if targets.includes?(domain) && !held.includes?(domain)
        end

        surface_names(other, "role_template", "iam.RoleTemplate.").each do |template_name|
          content = RBAC::RoleComposition.load_template(db, template_name)
          next unless content
          lines = content.as_h?.try(&.["permissions"]?.try(&.as_a?)) || next
          lines.each do |raw|
            permission = parse_permission(raw)
            next unless permission
            keep.call(permission.domain)
          end
        end

        surface_names(other, "app", "app.App.").each do |slug|
          content = app_content(db, slug)
          next unless content
          grants = content.as_h?.try(&.["grants"]?.try(&.as_a?)) || next
          grants.each do |grant|
            target = grant.as_h?.try(&.["target"]?.try(&.as_s?)) || next
            segment, dot, _rest = target.partition('.')
            next if dot.empty? # bare form — the grant parse refuses it with its own error
            keep.call(segment)
          end
        end

        held.sort!
      end

      # One permission line, or `nil` when the line is malformed. The
      # merge skips malformed lines the same way — one bad line never
      # aborts the check.
      private def self.parse_permission(raw : JSON::Any) : RBAC::Permission?
        RBAC::Permission.from_json(raw)
      rescue ArgumentError
        nil
      end

      # The live `app.App` content for one slug, or `nil` when the row is
      # gone (deleted by hand).
      private def self.app_content(db : DB::Connection, slug : String) : JSON::Any?
        db.query_one?("SELECT content FROM projections WHERE domain = 'app' AND doc_type = 'App' " \
                      "AND id = $1 AND deleted_at IS NULL",
          slug, as: JSON::Any)
      end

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
