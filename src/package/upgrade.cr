# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"

require "./constraint"
require "./manifest"
require "./archive"
require "./rewrite"
require "./records"
require "./install"
require "../database"
require "../error"
require "../rbac"
require "../util/projections"
require "../util/script_helpers"
require "../document/create"
require "../document/update"
require "../domain/portable"

module Facet
  module Package
    # The upgrade service (plan §4.4) — one job, one outer transaction,
    # the same shape as the install. The new release's envelope merges
    # onto the installed domains: doctypes through the version gate (in
    # package mode — a multi-gap bump is legal when every intermediate
    # migration exists), the domain document's hooks and context sets
    # reconciled from the bundle, role templates updated in place (the
    # composed roles re-merge), apps re-deployed from `dist/` with
    # refreshed grants, seed rows created when missing.
    #
    # Drift decides what may change. Every surface's fingerprint is
    # recomputed from the live projections before anything writes; a
    # fingerprint that no longer matches the stored one means the surface
    # was customized by hand. Without confirmation the whole upgrade
    # refuses with the drift list. With confirmation (`allow_partial`)
    # the drifted surfaces keep their current state — a drifted doctype
    # definition and its views are substituted out of the merge, a
    # drifted template and app are skipped — and the record lands
    # `partially_upgraded`. Merging a customized surface stays a service.
    # A seed row that a kept definition refuses is skipped with a
    # warning, never a job failure (F12-N3); the plan lists the same
    # rows as `seed_conflicts`.
    #
    # Doctypes the new release drops are never deleted; they surface as
    # warnings on the plan and the result (plan §4.4).
    module Upgrade
      Log = ::Log.for("facet.package.upgrade")

      # One customized surface: the kind and projection id whose stored
      # fingerprint no longer matches the live row. `state` distinguishes
      # a modified row from a deleted one.
      record Drift, kind : String, id : String, state : String

      record Plan,
        installed_version : String,
        target_version : String,
        domains : Array({provided: String, target: String}),
        doctypes : Array(String),
        role_templates : Array(String),
        apps : Array(Install::AppRights),
        seed_documents : Int32,
        drift : Array(Drift),
        template_impact : Array(JSON::Any),
        removed_doctypes : Array(String),
        seed_conflicts : Array(String)

      record Result,
        doctypes_created : Int32,
        doctypes_updated : Int32,
        doctypes_unchanged : Int32,
        role_templates_created : Int32,
        role_templates_updated : Int32,
        role_templates_unchanged : Int32,
        apps_updated : Int32,
        deployments_created : Int32,
        seed_documents_created : Int32,
        domain_documents_updated : Int32,
        skipped_surfaces : Int32,
        surfaces : Int32,
        warnings : Array(String),
        status : String

      # ── Plan ─────────────────────────────────────────────────────────────

      # The pre-flight checks `call` runs, without writing: the record
      # must exist and carry the same package name, the release must be
      # strictly newer and reachable through `migrates_from`, the facet
      # range and cross-reference checks must hold, and the drift and
      # template-impact lists are computed against the live instance.
      # Seed rows whose target doctype is drifted are validated against
      # the kept definition; every refusal lands in `seed_conflicts`
      # (F12-N3) — the same rows the job skips. A template name the
      # release adds while a hand-authored row holds it refuses here —
      # the row was never a package surface, so the drift list cannot
      # name it, and the write-time gate would fail the job.
      def self.plan(db : DB::Connection, envelope : Archive::Envelope) : Plan | Facet::ServiceError
        installed = check_record(db, envelope)
        return installed if installed.is_a?(Facet::ServiceError)

        if err = Install.verify_static(envelope)
          return err
        end

        manifest = envelope.manifest
        map = resolve_map(db, envelope, installed)
        return map if map.is_a?(Facet::ServiceError)

        if err = Install.verify_template_names(db, envelope)
          return err
        end

        drift = compute_drift(db, envelope, map, installed)
        impact = template_impact(db, envelope, map, drift)
        removed = removed_doctypes(db, envelope, map)
        conflicts = seed_conflicts(db, envelope, map, drift)

        Plan.new(
          installed_version: installed.version,
          target_version: manifest.version,
          domains: envelope.domains.sort_by(&.name).map { |entry| {provided: entry.name, target: map[entry.name]} },
          doctypes: envelope.domains.flat_map { |entry| entry.bundle.doctypes.map(&.[:doctype]) }.sort!,
          role_templates: envelope.role_templates.map(&.name).sort!,
          apps: Install.app_rights(envelope),
          seed_documents: envelope.seed.size,
          drift: drift,
          template_impact: impact,
          removed_doctypes: removed,
          seed_conflicts: conflicts,
        )
      end

      # Upgrades the installed package to `envelope`'s release in one
      # outer transaction. A drift refusal lists every customized surface
      # (409); `allow_partial` turns it into a partial upgrade that skips
      # them and lands the record `partially_upgraded`.
      #
      # `caller` is the real caller's context when one drives the upgrade
      # (the HTTP route and the job); it gates the surface permissions and
      # the template role-authority ceilings. `nil` (the CLI, a headless
      # run) skips the caller gates.
      def self.call(db : DB::Connection, envelope : Archive::Envelope, actor_id : String = "system", allow_partial : Bool = false, caller : RBAC::AuthContext? = nil) : Result | Facet::ServiceError
        plan = plan(db, envelope)
        return plan if plan.is_a?(Facet::ServiceError)
        if err = drift_refusal(plan, allow_partial)
          return err
        end

        drift_ids = plan.drift.map { |d| {d.kind, d.id} }.to_set
        map = {} of String => String
        plan.domains.each { |pair| map[pair[:provided]] = pair[:target] }
        manifest = envelope.manifest
        if err = caller_authorization_error(db, envelope, map, drift_ids, caller)
          return err
        end

        identity = Domain::Portable::Import::PackageIdentity.new(manifest.name, manifest.version)
        actor = RBAC::AuthContext.system(Install::ACTIONER_ID)
        counters = Counters.new
        warnings = [] of String

        begin
          Database.with_transaction(db, ignore_if_set: true) do |txn|
            # 1-3. Domains, templates, apps. A phase error comes back as
            #    the block's value — `with_transaction` rolls back on it.
            if err = upgrade_domains(txn, envelope, map, identity, drift_ids, counters)
              next err
            end
            if err = upgrade_templates(txn, envelope, map, manifest, identity, drift_ids, counters)
              next err
            end
            if err = upgrade_apps(txn, envelope, map, manifest, actor, actor_id, drift_ids, counters)
              next err
            end

            # 4. Seed — create-missing only, the install's idempotent rule.
            #    A row whose target doctype is drifted validates against
            #    the kept (live) definition — the merge substituted the
            #    bundled one out — and a refused row is dropped with a
            #    warning instead of failing the job (F12-N3).
            refusals = refused_seed_rows(txn, envelope, map, drift_ids)
            refusals.each do |refusal|
              detail = refusal.errors.first
              field_part = detail.field ? "#{detail.field} " : ""
              source_file = seed_source_file(refusal)
              warnings << "seed row '#{source_file}' skipped: " \
                          "#{field_part}#{detail.message} (the drifted doctype keeps its definition)"
            end
            seeds_created = import_seed_rows(txn, envelope, map, refusals)

            # 5. The record — recomputed surfaces (skipped surfaces read
            #    their drifted fingerprints back), the new version, and
            #    the status that reflects whether anything stayed behind.
            surfaces = Install.surface_entries(txn, envelope, map)
            status = plan.drift.empty? ? "installed" : "partially_upgraded"
            record = {
              "package_version" => JSON::Any.new(manifest.version),
              "upgraded_at"     => JSON::Any.new(Time.utc.to_rfc3339),
              "surfaces"        => JSON.parse(surfaces.to_json),
              "status"          => JSON::Any.new(status),
            }
            record_result = Document::Update.call(txn, "core", "InstalledPackage",
              "core.InstalledPackage.#{manifest.name}", record.to_json, actor,
              actioner_id: actor_id, skip_authorization: true)
            if record_result.is_a?(Facet::ServiceError)
              next record_result
            end

            plan.removed_doctypes.each do |name|
              warnings << "doctype '#{name}' is not part of package #{manifest.name} #{manifest.version} and was left in place"
            end

            Result.new(
              doctypes_created: counters.doctypes_created,
              doctypes_updated: counters.doctypes_updated,
              doctypes_unchanged: counters.doctypes_unchanged,
              role_templates_created: counters.templates_created,
              role_templates_updated: counters.templates_updated,
              role_templates_unchanged: counters.templates_unchanged,
              apps_updated: counters.apps_updated,
              deployments_created: counters.deployments_created,
              seed_documents_created: seeds_created,
              domain_documents_updated: counters.domain_docs_updated,
              skipped_surfaces: plan.drift.size,
              surfaces: surfaces.size,
              warnings: warnings,
              status: status,
            )
          end
        rescue ex : Domain::Portable::Import::ImportError
          ex.to_service_error
        end
      end

      # ── Authorization ────────────────────────────────────────────────────

      # A drift refusal lists every customized surface unless the caller
      # confirmed a partial upgrade. The message enumerates each surface
      # (kind, id, and its `modified` / `deleted` state) so the operator
      # can decide without a separate dry run — the HTTP route and the
      # job answer the same refusal.
      def self.drift_refusal(plan : Plan, allow_partial : Bool) : Facet::ServiceError?
        return nil if plan.drift.empty? || allow_partial
        names = plan.drift.map { |d| "#{d.kind} #{d.id} (#{d.state})" }.join(", ")
        Facet::ServiceError.new(409,
          "Package surfaces were customized since the install: #{names} — " \
          "an upgrade would overwrite them; confirm a partial upgrade with " \
          "allow_partial=true to keep the edits and upgrade the rest")
      end

      # Both caller gates in one place: the per-surface permissions and the
      # template role-authority ceilings. `nil` (the CLI, a headless run)
      # skips both.
      private def self.caller_authorization_error(
        db : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        drift_ids : Set({String, String}),
        caller : RBAC::AuthContext?,
      ) : Facet::ServiceError?
        return nil unless caller
        if installed = Records.find(db, envelope.manifest.name)
          if err = authorization_error(db, envelope, installed, caller)
            return err
          end
        end
        role_authority_error(db, envelope, map, drift_ids, caller)
      end

      # The caller's permission to apply this release: every surface the
      # release updates needs `update`; a surface the release adds needs
      # `create`. Returns the standard 403 refusal naming the first missing
      # key (`action on domain.Doctype`), or `nil` when the caller may write
      # every surface. System and preview contexts pass the enforcers
      # unchanged. A release that ships apps is refused for an app-scoped
      # caller: the packaged app writes run under the system actor and
      # replace operator-only fields (`App::FieldGuard`). The domain
      # surfaces and the seed documents run the same preflight as the
      # portable import, including the role-template authority ceiling.
      def self.authorization_error(
        db : DB::Connection,
        envelope : Archive::Envelope,
        installed : Records::Installed,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        if label = missing_surface_permission(db, envelope, installed, auth_context)
          return Facet::ServiceError.new(403, "Forbidden — missing #{label}")
        end
        if err = domain_surface_authorization_error(db, envelope, installed, auth_context)
          return err
        end
        if auth_context.app_id && !envelope.apps.empty?
          return Facet::ServiceError.new(403,
            "Forbidden — app-scoped callers cannot apply packaged app changes")
        end
        nil
      end

      # Preflights the surfaces each domain bundle writes on its target
      # (doctypes, document views, collection views, bundled role templates,
      # bundled documents) and the envelope's seed documents. Existing rows
      # need update, new rows need create, and removed views need delete.
      private def self.domain_surface_authorization_error(
        db : DB::Connection,
        envelope : Archive::Envelope,
        installed : Records::Installed,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        map = {} of String => String
        envelope.domains.sort_by(&.name).each do |entry|
          target = installed.domain_map[entry.name]? || entry.name
          map[entry.name] = target
          target_exists = Util::Projections.exists?(db, "core", "Domain", target)
          if err = Domain::Portable::Import.authorization_error(
               db, entry.bundle, target, target_exists, auth_context
             )
            return err
          end
        end
        envelope.seed.each_row do |source_qualified, doc|
          documents = {source_qualified => [doc] of Domain::Portable::Archive::DocumentEntry}
          if err = Domain::Portable::Import.documents_authorization_error(db, documents, map, auth_context)
            return err
          end
        end
        nil
      end

      private def self.missing_surface_permission(
        db : DB::Connection,
        envelope : Archive::Envelope,
        installed : Records::Installed,
        auth_context : RBAC::AuthContext,
      ) : String?
        envelope.domains.sort_by(&.name).each do |entry|
          target = installed.domain_map[entry.name]? || entry.name
          if installed.domain_map.has_key?(entry.name)
            unless RBAC::WriteEnforcer.authorize_update(db, "core", "Domain", target, auth_context)
              return "update on core.Domain"
            end
          else
            unless RBAC::WriteEnforcer.authorize_create(db, "core", "Domain", auth_context)
              return "create on core.Domain"
            end
          end
        end

        template_names(envelope).each do |name|
          id = "iam.RoleTemplate.#{name}"
          if Util::Projections.exists?(db, "iam", "RoleTemplate", id)
            unless RBAC::WriteEnforcer.authorize_update(db, "iam", "RoleTemplate", id, auth_context)
              return "update on iam.RoleTemplate"
            end
          else
            unless RBAC::WriteEnforcer.authorize_create(db, "iam", "RoleTemplate", auth_context)
              return "create on iam.RoleTemplate"
            end
          end
        end

        envelope.apps.sort_by(&.slug).each do |app|
          if Util::Projections.exists?(db, "app", "App", app.slug)
            unless RBAC::WriteEnforcer.authorize_update(db, "app", "App", app.slug, auth_context)
              return "update on app.App"
            end
          else
            unless RBAC::WriteEnforcer.authorize_create(db, "app", "App", auth_context)
              return "create on app.App"
            end
          end
        end

        nil
      end

      # Every template the release writes — the envelope's own
      # `role_templates/` plus each domain bundle's section.
      private def self.template_names(envelope : Archive::Envelope) : Array(String)
        names = [] of String
        envelope.role_templates.each { |rt| names << rt.name }
        envelope.domains.each do |entry|
          entry.bundle.role_templates.each { |rt| names << rt.name }
        end
        names.uniq.sort!
      end

      # Enforces the role-authority boundary on every role template the
      # upgrade writes: the template's existing ceiling and the caller's
      # permission/tag containment. Drifted templates skipped by a partial
      # upgrade are not written, so they stay outside the gate.
      private def self.role_authority_error(
        db : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        drift_ids : Set({String, String}),
        caller : RBAC::AuthContext,
      ) : Facet::ServiceError?
        envelope.role_templates.sort_by(&.name).each do |rt|
          id = "iam.RoleTemplate.#{rt.name}"
          next if drift_ids.includes?({"role_template", id})
          bare = Domain::Portable::Import.strip_source(rt.entry.content)
          bare = Domain::Portable::Rewrite.template_content(bare, map)
          if err = template_authority_error(db, rt.name, bare, caller)
            return err
          end
        end

        envelope.domains.sort_by(&.name).each do |entry|
          target = map[entry.name]
          entry.bundle.role_templates.sort_by(&.name).each do |rt|
            id = "iam.RoleTemplate.#{rt.name}"
            next if drift_ids.includes?({"role_template", id})
            bare = Domain::Portable::Import.strip_source(rt.entry.content)
            bare = Domain::Portable::Rewrite.template_content(bare, {entry.name => target})
            if err = template_authority_error(db, rt.name, bare, caller)
              return err
            end
          end
        end
        nil
      end

      private def self.template_authority_error(
        db : DB::Connection,
        name : String,
        resulting : JSON::Any,
        caller : RBAC::AuthContext,
      ) : Facet::ServiceError?
        id = "iam.RoleTemplate.#{name}"
        previous = projection_content(db, "iam", "RoleTemplate", id)
        operation = previous ? "update" : "create"
        RBAC::RoleAuthority.authorize_transition(db, operation, "iam", "RoleTemplate", previous, resulting, caller)
      end

      # Mutable counters one upgrade fills in — lives only for the
      # duration of one `call`.
      private class Counters
        property doctypes_created : Int32 = 0
        property doctypes_updated : Int32 = 0
        property doctypes_unchanged : Int32 = 0
        property templates_created : Int32 = 0
        property templates_updated : Int32 = 0
        property templates_unchanged : Int32 = 0
        property apps_updated : Int32 = 0
        property deployments_created : Int32 = 0
        property domain_docs_updated : Int32 = 0
      end

      # Phase 1 — domains. The merge for every installed target, fresh
      # for a domain the release adds; the drift substitution keeps
      # customized definitions and views out of the merge.
      private def self.upgrade_domains(
        txn : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        identity : Domain::Portable::Import::PackageIdentity,
        drift_ids : Set({String, String}),
        counters : Counters,
      ) : Facet::ServiceError?
        envelope.domains.sort_by(&.name).each do |entry|
          target = map[entry.name]
          result = if Util::Projections.exists?(txn, "core", "Domain", target)
                     bundle = substituted_bundle(txn, entry.bundle, target, drift_ids)
                     Domain::Portable::Import.call(txn, bundle, merge: true, into: target,
                       identity: identity, package_mode: true, actioner_id: Install::ACTIONER_ID)
                   else
                     Domain::Portable::Import.call(txn, entry.bundle, into: target,
                       identity: identity, package_mode: true, actioner_id: Install::ACTIONER_ID)
                   end
          case result
          in Domain::Portable::Import::Result
            counters.doctypes_created += result.doctypes_created
            counters.doctypes_updated += result.doctypes_updated
            counters.doctypes_unchanged += result.doctypes_unchanged
            counters.domain_docs_updated += result.domain_document_updated ? 1 : 0
          in Facet::ServiceError
            return result
          end
        end
        nil
      end

      # Phase 2 — role templates, updated in place; drifted ones skipped
      # (their composed roles keep the customized rights).
      private def self.upgrade_templates(
        txn : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        manifest : Manifest,
        identity : Domain::Portable::Import::PackageIdentity,
        drift_ids : Set({String, String}),
        counters : Counters,
      ) : Nil
        envelope.role_templates.sort_by(&.name).each do |rt|
          surface_id = "iam.RoleTemplate.#{rt.name}"
          next if drift_ids.includes?({"role_template", surface_id})
          bare = Domain::Portable::Import.strip_source(rt.entry.content)
          bare = Domain::Portable::Rewrite.template_content(bare, map)
          outcome = Domain::Portable::Import.apply_stamped_role_template(
            txn, rt.name, bare, rt.entry.meta, identity, manifest.name,
            false, "Package document '#{surface_id}' (#{manifest.name} #{manifest.version})",
            "packages/#{manifest.name}/role_templates/#{rt.name}.yml",
            actioner_id: Install::ACTIONER_ID,
          )
          case outcome.kind
          when .created?   then counters.templates_created += 1
          when .updated?   then counters.templates_updated += 1
          when .unchanged? then counters.templates_unchanged += 1
          end
        end
      end

      # Phase 3 — apps: grants refreshed and one new activated deployment
      # from the release's `dist/`; drifted apps skipped.
      private def self.upgrade_apps(
        txn : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        manifest : Manifest,
        actor : RBAC::AuthContext,
        actor_id : String,
        drift_ids : Set({String, String}),
        counters : Counters,
      ) : Facet::ServiceError?
        envelope.apps.sort_by(&.slug).each do |app|
          next if drift_ids.includes?({"app", "app.App.#{app.slug}"})
          if err = upgrade_app(txn, app, map, manifest, actor, actor_id)
            return err
          end
          counters.apps_updated += 1
          counters.deployments_created += 1
        end
        nil
      end

      # ── Seed drift ──────────────────────────────────────────────────────

      # One seed row a drifted doctype's kept definition refuses, with
      # the errors the schema pass returned. `source_qualified` and
      # `doc` carry the source identity the plan's conflict strings and
      # the job's warnings name; `target` is the doctype the row lands
      # under.
      record SeedRefusal,
        source_qualified : String,
        target : String,
        doc : Domain::Portable::Archive::DocumentEntry,
        errors : Array(Facet::ValidationError)

      # Validates the release's seed rows against the definition each
      # target doctype keeps. Only sections whose target doctype is
      # drifted are checked: a clean target merges the bundled
      # definition before the seed phase, so its rows always land. A
      # drifted doctype whose live row is gone skips — the import
      # writes such rows raw, with no definition to refuse them.
      #
      # The per-row pass mirrors the importer's schema gate
      # (`Import.validate_document_schema!`) without writing: defaults,
      # normalization, then `Document::Validation` with the import's
      # `allow_system_writes` relaxation. The currency-registry
      # hydration stays out — this is a dry read, and a cold registry
      # is not a drift conflict. `plan` turns the refusals into
      # conflict strings, `call` into the skip filter; one helper, so
      # the two cannot disagree.
      private def self.refused_seed_rows(
        db : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        drift_ids : Set({String, String}),
      ) : Array(SeedRefusal)
        refused = [] of SeedRefusal
        envelope.seed.each_doctype do |source_qualified|
          target = Domain::Portable::Rewrite.leading_segment(source_qualified, map)
          next unless drift_ids.includes?({"doctype", target})
          defn = Doctype::DefinitionStore.fetch(db, target)
          next unless defn
          envelope.seed.each_document(source_qualified) do |doc|
            content = Domain::Portable::Rewrite.any_strings(doc.entry.content, map)
            document = Document::ApplyDefaults.call(content, defn)
            document = Document::Normalize.call(document, defn)
            errors = Document::Validation.validate(document, defn, allow_system_writes: true)
            refused << SeedRefusal.new(source_qualified, target, doc, errors) unless errors.empty?
          end
        end
        refused
      end

      # The plan's `seed_conflicts`: one entry per validation error, in
      # the row-refusal shape the import uses ("Bundle document ... :
      # Schema validation failed: ..."), so an operator can match a
      # conflict against the failure the unguarded job produced.
      private def self.seed_conflicts(
        db : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        drift : Array(Drift),
      ) : Array(String)
        drift_ids = drift.map { |d| {d.kind, d.id} }.to_set
        refused_seed_rows(db, envelope, map, drift_ids).flat_map do |refusal|
          refusal.errors.map do |error|
            field_part = error.field ? "#{error.field} " : ""
            "#{seed_source_file(refusal)} targets the drifted doctype " \
            "'#{refusal.target}' — the kept definition refuses it " \
            "(#{field_part}#{error.message})"
          end
        end
      end

      # The section-relative file name the import stamps on a row
      # (`seed/<source-qualified>/<doc id>.yml`) — the form both the
      # conflict strings and the skip warnings carry.
      private def self.seed_source_file(refusal : SeedRefusal) : String
        "seed/#{refusal.source_qualified}/#{refusal.doc.id}.yml"
      end

      # Imports one seed row at a time, minus the rows a drifted definition
      # refused. The existing portable gate still writes and counts each row.
      private def self.import_seed_rows(
        txn : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        refusals : Array(SeedRefusal),
      ) : Int32
        dropped = refusals.map { |r| {r.source_qualified, r.doc.id} }.to_set
        created = 0
        envelope.seed.each_row do |source_qualified, doc|
          next if dropped.includes?({source_qualified, doc.id})
          documents = {source_qualified => [doc] of Domain::Portable::Archive::DocumentEntry}
          created += Domain::Portable::Import.import_documents(txn, documents, map,
            Domain::Portable::Import::ACTIONER_ID, source_section: "seed")
        end
        created
      end

      # ── Verify ─────────────────────────────────────────────────────────

      # The record must exist, carry the same package name, and stand
      # strictly below the release's version within `migrates_from`.
      private def self.check_record(db : DB::Connection, envelope : Archive::Envelope) : Records::Installed | Facet::ServiceError
        manifest = envelope.manifest
        installed = Records.find(db, manifest.name)
        return Facet::ServiceError.new(404,
          "Package '#{manifest.name}' is not installed — install it before upgrading") unless installed

        unless Constraint.satisfied?(">#{installed.version}", manifest.version)
          return Facet::ServiceError.new(422,
            "The archive holds version #{manifest.version}, not a strictly newer release than #{installed.version}")
        end

        if (migrates_from = manifest.migrates_from) && !Constraint.satisfied?(migrates_from, installed.version)
          return Facet::ServiceError.new(422,
            "The installed version #{installed.version} is older than the release's " \
            "migrates_from range (#{migrates_from}) — upgrade step by step")
        end

        installed
      end

      # The upgrade's name map: the installed renames are fixed (an
      # upgrade cannot move a live domain), and a domain the release adds
      # lands under its default name.
      private def self.resolve_map(db : DB::Connection, envelope : Archive::Envelope, installed : Records::Installed) : Hash(String, String) | Facet::ServiceError
        map = {} of String => String
        envelope.manifest.provides_domains.each do |provided|
          map[provided] = installed.domain_map[provided]? || provided
        end

        map.each do |_, target|
          # An added domain must not collide with a live domain — the
          # fresh-branch import refuses anyway; the refusal here names
          # the escape (a renamed install of the whole package).
          next if installed.domain_map.values.includes?(target)
          if Util::Projections.exists?(db, "core", "Domain", target) &&
             !installed.domain_map.has_value?(target)
            return Facet::ServiceError.new(409,
              "Domain '#{target}' already exists — the release adds it, and it cannot install over a live domain")
          end
        end

        map
      end

      # ── Drift ────────────────────────────────────────────────────────────

      # Recomputes every stored surface's fingerprint from the live
      # projections. A missing row counts as customized too — the admin
      # deleted it, and an upgrade would silently re-create it.
      private def self.compute_drift(db : DB::Connection, envelope : Archive::Envelope, map : Hash(String, String), installed : Records::Installed) : Array(Drift)
        drift = [] of Drift
        installed.surfaces.each do |surface|
          h = surface.as_h?
          next unless h
          kind = h["kind"]?.try(&.as_s?) || next
          id = h["id"]?.try(&.as_s?) || next
          stored = h["fingerprint"]?.try(&.as_s?) || next

          current = current_fingerprint(db, kind, id)
          if current.nil?
            drift << Drift.new(kind: kind, id: id, state: "deleted")
          elsif current != stored
            drift << Drift.new(kind: kind, id: id, state: "modified")
          end
        end
        drift
      end

      # The live fingerprint of one surface row, with the same conventions
      # the installer fingerprinted under (doctypes by their
      # struct-canonical form, templates without the `source` stamp, apps
      # by grant set). `nil` when the row is gone.
      private def self.current_fingerprint(db : DB::Connection, kind : String, id : String) : String?
        case kind
        when "doctype"
          content = projection_content(db, "core", "DocType", id)
          content ? Domain::Portable::Import.doctype_fingerprint(content) : nil
        when "document_view"
          content = projection_content(db, "core", "DocumentView", id)
          content ? Domain::Portable::Import.fingerprint(content) : nil
        when "collection_view"
          content = projection_content(db, "core", "CollectionView", id)
          content ? Domain::Portable::Import.fingerprint(content) : nil
        when "role_template"
          content = projection_content(db, "iam", "RoleTemplate", id)
          content ? Domain::Portable::Import.fingerprint(Domain::Portable::Import.strip_source(content)) : nil
        when "app"
          content = projection_content(db, "app", "App", id.lchop("app.App."))
          content ? Domain::Portable::Import.fingerprint(content.as_h?.try(&.["grants"]?) || JSON.parse("[]")) : nil
        else
          nil
        end
      end

      private def self.projection_content(db : DB::Connection, domain : String, doc_type : String, id : String) : JSON::Any?
        db.query_one?("SELECT content FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NULL",
          domain, doc_type, id, as: JSON::Any)
      end

      # The row's content regardless of tombstone state — the deleted-view
      # drift mapping reads it (`view_doctype`).
      private def self.raw_content(db : DB::Connection, domain : String, doc_type : String, id : String) : JSON::Any?
        db.query_one?("SELECT content FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3",
          domain, doc_type, id, as: JSON::Any)
      end

      # ── Template impact preview ─────────────────────────────────────────

      # For every packaged template whose (rewritten) content differs from
      # the live row: the per-role effect a save would produce — lines
      # added and removed, tags, member counts, and whether a role widens.
      # Rendered by the upgrade dialog before the admin confirms.
      private def self.template_impact(db : DB::Connection, envelope : Archive::Envelope, map : Hash(String, String), drift : Array(Drift)) : Array(JSON::Any)
        impact = [] of JSON::Any
        drift_ids = drift.map { |d| {d.kind, d.id} }.to_set
        envelope.role_templates.sort_by(&.name).each do |rt|
          next if drift_ids.includes?({"role_template", "iam.RoleTemplate.#{rt.name}"})
          bare = Domain::Portable::Import.strip_source(rt.entry.content)
          bare = Domain::Portable::Rewrite.template_content(bare, map)

          live = projection_content(db, "iam", "RoleTemplate", "iam.RoleTemplate.#{rt.name}")
          next unless live
          live_bare = Domain::Portable::Import.strip_source(live)
          next if Domain::Portable::Import.content_identical?(live_bare, bare)

          # The bundle content is the full replacement the upgrade writes;
          # a key it omits is absent from the template afterwards. The
          # impact module reads the same resolved content the merge will.
          impact << RBAC::RoleTemplateImpact.call(db, rt.name, bare)
        end
        impact
      end

      # Doctypes the live instance holds under the installed domains that
      # the new release's bundles no longer carry — reported, never
      # deleted (plan §4.4).
      private def self.removed_doctypes(db : DB::Connection, envelope : Archive::Envelope, map : Hash(String, String)) : Array(String)
        bundled = Set(String).new
        envelope.domains.each do |entry|
          target = map[entry.name]
          entry.bundle.doctypes.each do |row|
            name = row[:doctype].lchop("#{entry.bundle.source_domain}.")
            bundled << "#{target}.#{name}"
          end
        end

        removed = [] of String
        map.values.uniq!.sort!.each do |target|
          db.query_all(
            "SELECT id FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND deleted_at IS NULL AND id LIKE $1 || '.%'",
            target, as: String).each do |id|
            removed << id unless bundled.includes?(id)
          end
        end
        removed.sort
      end

      # ── Drift substitution ───────────────────────────────────────────────

      # Rewrites a bundle so the merge leaves customized surfaces alone:
      # a drifted doctype's bundled definition is replaced with the live
      # content (the merge then sees an identical row and skips it), and
      # any doctype holding a drifted view loses its bundled views (the
      # reconciler leaves a doctype's live views untouched when the
      # bundle carries none). The source bundle is never mutated.
      private def self.substituted_bundle(
        txn : DB::Connection,
        source : Domain::Portable::Archive::Bundle,
        target : String,
        drift_ids : Set({String, String}),
      ) : Domain::Portable::Archive::Bundle
        prefix = "#{target}."

        doctypes = source.doctypes.map do |row|
          source_qualified = row[:doctype]
          name = source_qualified.lchop("#{source.source_domain}.")
          target_qualified = "#{prefix}#{name}"
          if drift_ids.includes?({"doctype", target_qualified}) &&
             (live = projection_content(txn, "core", "DocType", target_qualified))
            {doctype: source_qualified, entry: Domain::Portable::Archive::Entry.new(live, row[:entry].meta)}
          else
            row
          end
        end

        # Views: group the drifted view ids by their target doctype, then
        # drop those doctypes' view sections from the bundle.
        drifted_view_doctypes = Set(String).new
        drift_ids.each do |(kind, id)|
          next unless kind == "document_view" || kind == "collection_view"
          doctype_id = view_doctype(kind, id, txn)
          drifted_view_doctypes << doctype_id if doctype_id
        end

        document_views = source.document_views.dup
        collection_views = source.collection_views.dup
        unless drifted_view_doctypes.empty?
          source.document_views.each_key do |source_qualified|
            name = source_qualified.lchop("#{source.source_domain}.")
            if drifted_view_doctypes.includes?("#{prefix}#{name}")
              document_views.delete(source_qualified)
            end
          end
          source.collection_views.each_key do |source_qualified|
            name = source_qualified.lchop("#{source.source_domain}.")
            if drifted_view_doctypes.includes?("#{prefix}#{name}")
              collection_views.delete(source_qualified)
            end
          end
        end

        Domain::Portable::Archive::Bundle.new(
          source.source_domain, source.exported_at, source.facet_version,
          source.domain, doctypes, document_views, collection_views,
          source.documents, source.role_templates,
        )
      end

      # The target doctype a drifted view row belongs to: document views
      # carry it in `content.parent_doctype`, collection views in
      # `meta.parent_id`. Reads tombstones too — a deleted view's drift
      # state must still map to its doctype, or the bundle would
      # re-create the row the admin removed (tombstones keep content).
      private def self.view_doctype(kind : String, id : String, txn : DB::Connection) : String?
        case kind
        when "document_view"
          raw_content(txn, "core", "DocumentView", id).try do |content|
            content.as_h?.try(&.["parent_doctype"]?.try(&.as_s?))
          end
        when "collection_view"
          row = txn.query_one?("SELECT content, meta FROM projections WHERE domain = 'core' AND doc_type = 'CollectionView' AND id = $1",
            id, as: {content: JSON::Any, meta: JSON::Any})
          row.try { |r| r[:meta].as_h?.try(&.["parent_id"]?.try(&.as_s?)) }
        else
          nil
        end
      end

      # ── Apps ────────────────────────────────────────────────────────────

      # Re-deploys one packaged app: the author's grant set (rewritten)
      # patches the live row, and the release's `dist/` lands as the next
      # activated deployment — the same two-step the install runs.
      private def self.upgrade_app(
        txn : DB::Connection,
        app : Archive::App,
        map : Hash(String, String),
        manifest : Manifest,
        actor : RBAC::AuthContext,
        actor_id : String,
      ) : Facet::ServiceError?
        author = app.content.as_h? || {} of String => JSON::Any
        patch = {} of String => JSON::Any
        if grants = author["grants"]?
          patch["grants"] = Rewrite.app_grants(grants, map)
        end
        unless patch.empty?
          updated = Document::Update.call(txn, "app", "App", app.slug, patch.to_json,
            actor, actioner_id: actor_id, skip_authorization: true)
          return updated if updated.is_a?(Facet::ServiceError)
        end

        Install.create_deployment(txn, app, manifest, actor, actor_id)
      end
    end
  end
end
