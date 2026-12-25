# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"

require "./constraint"
require "./manifest"
require "./archive"
require "./rewrite"
require "./records"
require "../database"
require "../error"
require "../rbac"
require "../iam/roles"
require "../util/projections"
require "../util/script_helpers"
require "../document/create"
require "../document/update"
require "../artifact/uploader"
require "../domain/editors"
require "../domain/portable"

module Facet
  module Package
    # The install service — one job, one outer transaction (plan §4.2).
    # A fresh install lands every provided domain under its default name
    # or the admin's `--into` rename, then the envelope's own sections:
    # role templates (stamped with the package lineage), the suggested
    # roles the admin ticked, the hosted apps (registered `active` with
    # one activated deployment from `dist/`), the seed reference data,
    # and finally the `core.InstalledPackage` record with one surfaces
    # fingerprint per installed surface.
    #
    # Every rejection happens before any write (the verify phase) or
    # inside the one transaction, so a failed install leaves the instance
    # untouched. A phase answers a refusal with a `Facet::ServiceError`
    # and the transaction block returns it — `with_transaction` rolls
    # back on any returned `ErrorResult`. The seed pass and the role
    # template gate raise `ImportError` instead; `call` rescues it, and
    # the raise has already unwound the block. The background
    # `CREATE INDEX CONCURRENTLY` caveat the publish flow accepts applies
    # here too — index DDL is not rolled back by a transaction.
    #
    # A package whose record already stands (`installed` or
    # `partially_upgraded`) refuses at the verify phase — the record id
    # is the package name, so a second live install could never land its
    # record. An `uninstalled` record is the reinstall's starting point:
    # the install re-attaches the roles the uninstall detached,
    # reactivates the apps it disabled, and re-lands the record (F12-N2).
    # The installing caller becomes each package domain's first editor
    # (F12-N8), and a real caller cannot tick a suggested role above
    # their own level (F12-N7).
    #
    # P1 scope (plan §5): CLI-driven fresh installs only. Signature
    # verification, the registry, the HTTP surface, and the upgrade /
    # uninstall services land in the phases that follow.
    module Install
      Log = ::Log.for("facet.package.install")

      # Actioner id stamped on every mutation the installer writes — the
      # domain-bundle and role-template writes ride the portable import
      # with this stamp (`Import.call`'s `actioner_id`), the role and app
      # documents and the InstalledPackage record carry it from the
      # system context — distinguishable from `system:import` and
      # `system:publish` in the audit log. The seed pass keeps
      # `Import`'s `system:import`.
      ACTIONER_ID = "system:package"

      # The `app.App` fields a package's `app.yml` may carry — everything
      # an author can describe before an instance exists. The instance
      # fields (`client_id`, `host`, `status`, `active_deployment`,
      # service wiring, ownership) are the installer's or the operator's.
      APP_CONTENT_FIELDS = %w[
        name description client_type redirect_uris allowed_origins
        grants assistant_enabled assistant_prompt no_launcher no_asset
      ]

      record Plan,
        domains : Array({provided: String, target: String}),
        doctypes : Array(String),
        role_templates : Array(String),
        roles : Array(String),
        apps : Array(AppRights),
        seed_documents : Int32

      record Result,
        domains : Array({provided: String, target: String, created: Bool}),
        role_templates_created : Int32,
        role_templates_updated : Int32,
        role_templates_unchanged : Int32,
        roles_created : Int32,
        apps_created : Int32,
        deployments_created : Int32,
        seed_documents_created : Int32,
        surfaces : Int32

      # Mutable counters the install phases fill in — lives only for the
      # duration of one `call`. `roles_created` and `apps_created` count
      # the surfaces the install lands, however they landed: created
      # fresh, or re-attached / reactivated by a reinstall.
      private class Counters
        property templates_created : Int32 = 0
        property templates_updated : Int32 = 0
        property templates_unchanged : Int32 = 0
        property roles_created : Int32 = 0
        property apps_created : Int32 = 0
        property deployments_created : Int32 = 0
        property seeds_created : Int32 = 0
      end

      # ── Verify and plan ─────────────────────────────────────────────────

      # The pre-flight checks `call` runs, without writing: the archive's
      # cross-reference validation, the `facet` range against this build,
      # the package's own record (an already-installed package refuses),
      # the `requires.domains` presence, the target-name resolution with
      # collision refusal, every template name's lineage, the
      # ticked-roles check, and — when a real caller drives the plan —
      # the suggested roles' level ceiling.
      def self.plan(db : DB::Connection, envelope : Archive::Envelope, into : Hash(String, String) = {} of String => String, roles : Array(String) = [] of String, caller : RBAC::AuthContext? = nil) : Plan | Facet::ServiceError
        verify_static(envelope).try { |err| return err }
        verify_record(db, envelope).try { |err| return err }
        verify_targets(db, envelope, into).try { |err| return err }
        verify_template_names(db, envelope).try { |err| return err }
        verify_roles(envelope, roles).try { |err| return err }
        verify_role_levels(envelope, roles, caller).try { |err| return err }
        verify_anonymous_writes(envelope, roles, caller).try { |err| return err }

        map = resolve_map(envelope, into)
        Plan.new(
          domains: envelope.domains.sort_by(&.name).map { |entry| {provided: entry.name, target: map[entry.name]} },
          doctypes: envelope.domains.flat_map { |entry| entry.bundle.doctypes.map(&.[:doctype]) }.sort!,
          role_templates: envelope.role_templates.map(&.name).sort!,
          roles: roles.sort,
          apps: app_rights(envelope),
          seed_documents: envelope.seed.size,
        )
      end

      # Installs `envelope` in one outer transaction. Returns `Result` on
      # success or a `Facet::ServiceError` describing the refusal. `caller`
      # is the real caller's context when one drives the install (the
      # HTTP enqueue route's plan pass, the job's rebuilt context) — it
      # gates the suggested roles' level ceiling; `nil` (the CLI, a
      # headless run) skips that gate.
      def self.call(db : DB::Connection, envelope : Archive::Envelope, into : Hash(String, String) = {} of String => String, roles : Array(String) = [] of String, actor_id : String = "system", caller : RBAC::AuthContext? = nil) : Result | Facet::ServiceError
        verify_static(envelope).try { |err| return err }
        verify_record(db, envelope).try { |err| return err }
        verify_targets(db, envelope, into).try { |err| return err }
        verify_template_names(db, envelope).try { |err| return err }
        verify_roles(envelope, roles).try { |err| return err }
        verify_role_levels(envelope, roles, caller).try { |err| return err }
        verify_anonymous_writes(envelope, roles, caller).try { |err| return err }

        map = resolve_map(envelope, into)
        manifest = envelope.manifest
        identity = Domain::Portable::Import::PackageIdentity.new(manifest.name, manifest.version)
        actor = RBAC::AuthContext.system(ACTIONER_ID)
        counters = Counters.new
        domains_result = [] of {provided: String, target: String, created: Bool}

        begin
          Database.with_transaction(db, ignore_if_set: true) do |txn|
            # The reinstall context: the package's own `uninstalled`
            # record authorizes adopting the state a prior uninstall
            # kept — the detached suggested roles, the disabled apps, the
            # record itself. Any other prior state is impossible here
            # (`verify_record` refused it).
            prior = Records.find(txn, manifest.name)
            reinstall = !prior.nil? && prior.status == "uninstalled"

            if err = install_domains(txn, envelope, map, identity, actor_id, domains_result)
              next err
            end
            if err = install_role_templates(txn, envelope, map, identity, manifest, counters)
              next err
            end
            if err = install_roles(txn, envelope, roles, actor, reinstall, counters)
              next err
            end
            if err = install_apps(txn, envelope, map, manifest, actor, actor_id, reinstall, counters)
              next err
            end
            if err = install_seed(txn, envelope, map, counters)
              next err
            end

            # The record — the surfaces list fingerprints what actually
            # landed (read back from the projections, so the upgrade
            # service recomputes the same hashes from the same source).
            # A reinstall re-lands it through an update: the uninstalled
            # record still holds the id, and the audit trail (installed_at,
            # installed_by, the surfaces) refreshes onto the same row.
            surfaces = surface_entries(txn, envelope, map)
            record = {
              name:            manifest.name,
              package_version: manifest.version,
              publisher:       manifest.publisher,
              installed_at:    Time.utc.to_rfc3339,
              installed_by:    actor_id,
              domain_map:      map,
              surfaces:        surfaces,
              status:          "installed",
            }
            record_result = if reinstall
                              # The reinstall resets the upgrade trail: the package is at
                              # its installed version again, so a stale `upgraded_at` from
                              # an earlier upgrade cycle clears with the re-land.
                              patch = JSON.parse(record.to_json).as_h
                              patch["upgraded_at"] = JSON::Any.new(nil)
                              Document::Update.call(txn, "core", "InstalledPackage",
                                "core.InstalledPackage.#{manifest.name}", patch.to_json, actor,
                                actioner_id: actor_id, skip_authorization: true)
                            else
                              Document::Create.call(txn, "core", "InstalledPackage",
                                record.to_json, actor, doc_id: "core.InstalledPackage.#{manifest.name}")
                            end
            if record_result.is_a?(Facet::ServiceError)
              next record_result
            end

            Result.new(
              domains: domains_result,
              role_templates_created: counters.templates_created,
              role_templates_updated: counters.templates_updated,
              role_templates_unchanged: counters.templates_unchanged,
              roles_created: counters.roles_created,
              apps_created: counters.apps_created,
              deployments_created: counters.deployments_created,
              seed_documents_created: counters.seeds_created,
              surfaces: surfaces.size,
            )
          end
        rescue ex : Domain::Portable::Import::ImportError
          ex.to_service_error
        end
      end

      # One hosted app in the plan answers: the slug plus the count of
      # required rights its grants carry — one entry per grant action
      # (grant lines without an actions list contribute nothing). The
      # marketplace detail view renders the count beside the app, and the
      # upgrade plan reuses the same shape.
      record AppRights, slug : String, rights : Int32

      def self.app_rights(envelope : Archive::Envelope) : Array(AppRights)
        envelope.apps.sort_by(&.slug).map do |app|
          rights = app.content.as_h?.try(&.["grants"]?.try(&.as_a?)).try do |grants|
            grants.sum do |grant|
              grant.as_h?.try(&.["actions"]?.try(&.as_a?)).try(&.size) || 0
            end
          end || 0
          AppRights.new(app.slug, rights)
        end
      end

      # The checks that read no database: the archive's cross-reference
      # validation and the `facet` range against this build. Shared by the
      # install and the upgrade pre-flight.
      def self.verify_static(envelope : Archive::Envelope) : Facet::ServiceError?
        problems = Archive.validate(envelope)
        unless problems.empty?
          return Facet::ServiceError.new(422, "Package is not self-consistent: #{problems.first}")
        end

        unless Constraint.satisfied?(envelope.manifest.facet, FACET_VERSION)
          return Facet::ServiceError.new(422,
            "Package requires Facet #{envelope.manifest.facet}; this instance is #{FACET_VERSION}")
        end

        nil
      end

      # The package's own record must not hold a live install. The record
      # id is the package name (`core.InstalledPackage.{name}`), so a
      # second install of the same package could never land its record —
      # refuse at the gate with the escape named, instead of dying
      # mid-job on a unique collision (F12-N2a). An `uninstalled` record
      # is the reinstall's starting point and passes.
      private def self.verify_record(db : DB::Connection, envelope : Archive::Envelope) : Facet::ServiceError?
        prior = Records.find(db, envelope.manifest.name)
        return nil if prior.nil? || prior.status == "uninstalled"
        Facet::ServiceError.new(409,
          "Package '#{prior.name}' is already installed (version #{prior.version}) — " \
          "uninstall it before installing again, or upgrade it with facet package:upgrade")
      end

      # The database-dependent checks: `requires.domains` presence and
      # the target-name resolution — every provided domain lands under a
      # name no live domain holds (a fresh install never merges).
      private def self.verify_targets(db : DB::Connection, envelope : Archive::Envelope, into : Hash(String, String)) : Facet::ServiceError?
        envelope.manifest.requires_domains.each do |name|
          unless Util::Projections.exists?(db, "core", "Domain", name)
            return Facet::ServiceError.new(422,
              "Package requires domain '#{name}', which this instance does not have")
          end
        end

        unknown = into.keys - envelope.manifest.provides_domains
        unless unknown.empty?
          return Facet::ServiceError.new(422,
            "--into names '#{unknown.first}', which the package does not provide")
        end

        resolve_map(envelope, into).each do |provided, target|
          if Util::Projections.exists?(db, "core", "Domain", target)
            return Facet::ServiceError.new(409,
              "Domain '#{target}' already exists — a package domain cannot install over a live domain; " \
              "pass --into #{provided}=<other-name> to land it under a different name")
          end
        end

        nil
      end

      # Every template name the install would land — the package's own
      # `role_templates/` plus each domain bundle's — must be free or
      # carry this package's lineage. The live rows exist at plan time, so
      # a hand-authored or foreign-lineage collision answers here (and on
      # the CLI, whose install runs this same plan) instead of failing the
      # job mid-transaction (PKG-DETERMINISM-01). The write-time gate in
      # `Import.apply_stamped_role_template` stays: state can change
      # between plan and execution.
      def self.verify_template_names(db : DB::Connection, envelope : Archive::Envelope) : Facet::ServiceError?
        package = envelope.manifest.name
        version = envelope.manifest.version

        envelope.role_templates.sort_by(&.name).each do |rt|
          label = "Package document 'iam.RoleTemplate.#{rt.name}' (#{package} #{version})"
          if err = template_lineage_gate(db, rt.name, package, label)
            return err
          end
        end

        envelope.domains.sort_by(&.name).each do |entry|
          entry.bundle.role_templates.sort_by(&.name).each do |rt|
            label = "Bundle document 'iam.RoleTemplate.#{rt.name}' from role_templates/#{rt.name}.yml"
            if err = template_lineage_gate(db, rt.name, package, label)
              return err
            end
          end
        end

        nil
      end

      private def self.template_lineage_gate(db : DB::Connection, name : String, package : String, source_label : String) : Facet::ServiceError?
        existing = db.query_one?(
          "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'RoleTemplate' " \
          "AND id = $1 AND deleted_at IS NULL",
          "iam.RoleTemplate.#{name}",
          as: JSON::Any,
        )
        Domain::Portable::Import.template_lineage_refusal(existing, package, source_label)
      end

      # The suggested roles stay inside the installing caller's authority
      # (F12-N7): a real caller cannot tick a role whose declared level
      # sits above their own — the same ceiling a hand-written
      # `iam.Roles` create answers to (`RoleAuthority.authorize_roles`).
      # `caller` is nil on the headless paths (the CLI), and the system
      # and preview contexts bypass exactly as `authorize_transition`
      # does. The package write itself still runs under the system
      # context — the check is pre-flight, not a rewrite of the write
      # path.
      private def self.verify_role_levels(envelope : Archive::Envelope, roles : Array(String), caller : RBAC::AuthContext?) : Facet::ServiceError?
        return nil if caller.nil? || roles.empty?
        return nil if caller.system? || caller.preview?
        principal = caller.principal
        return nil unless principal.is_a?(RBAC::Principal::Real)

        caller_level = principal.active_role.level
        if caller_level.nil?
          return Facet::ServiceError.new(403,
            "Role authority refused this write: the elected role carries no usable authority level")
        end

        envelope.roles.sort_by(&.name).each do |role|
          next unless roles.includes?(role.name)
          level = role.content.as_h?.try(&.["level"]?).try(&.as_i?)
          next if level.nil?
          next unless level > caller_level
          return Facet::ServiceError.new(403,
            "Role authority refused this write: package role '#{role.name}' " \
            "(level #{level}) is above the caller level (#{caller_level})")
        end
        nil
      end

      # The anonymous role stays above any caller below the top authority
      # level. Package suggested roles and seed rows are written under the
      # System actor, so the caller preflight enforces the same gate
      # `RoleAuthority` applies to a hand-written write: a package cannot
      # mint `iam.Roles.anonymous` for a lower caller.
      private def self.verify_anonymous_writes(envelope : Archive::Envelope, roles : Array(String), caller : RBAC::AuthContext?) : Facet::ServiceError?
        return nil if caller.nil?
        return nil if caller.system? || caller.preview?

        envelope.roles.each do |role|
          next unless roles.includes?(role.name)
          next unless role.name == IAM::ANONYMOUS_ROLE_NAME || IAM.anonymous_role_content?(role.content)
          if err = RBAC::RoleAuthority.anonymous_write_denial(caller)
            return err
          end
        end

        envelope.seed.each_row do |source_qualified, doc|
          next unless IAM.anonymous_role_row?(source_qualified, doc.id, doc.entry.content)
          if err = RBAC::RoleAuthority.anonymous_write_denial(caller)
            return err
          end
        end
        nil
      end

      # The ticked roles must exist in the package, and every suggested
      # role is composed — a descriptor without template refs would land
      # as a permissionless custom role.
      private def self.verify_roles(envelope : Archive::Envelope, roles : Array(String)) : Facet::ServiceError?
        unknown = roles - envelope.roles.map(&.name)
        unless unknown.empty?
          return Facet::ServiceError.new(422,
            "--roles names '#{unknown.first}', which the package does not offer")
        end

        envelope.roles.each do |role|
          next unless roles.includes?(role.name)
          refs = role.content.as_h?.try(&.["template_refs"]?).try(&.as_a?) || [] of JSON::Any
          if refs.empty?
            return Facet::ServiceError.new(422,
              "roles/#{role.name}.yml: a suggested role must be composed — template_refs is empty")
          end
        end

        nil
      end

      # The name map: the admin's `--into` renames over the package's
      # default names (the bundle slot names).
      private def self.resolve_map(envelope : Archive::Envelope, into : Hash(String, String)) : Hash(String, String)
        map = {} of String => String
        envelope.manifest.provides_domains.each do |provided|
          map[provided] = into[provided]? || provided
        end
        map
      end

      # Phase 1 — the unchanged domain bundles, under the resolved target
      # names, stamped with the package identity. `Import.call` answers
      # a rejection with a `ServiceError`. The installing caller becomes
      # each domain's first editor (F12-N8): `Editors.grant` skips
      # non-account actioners, so a headless install — no real caller —
      # leaves no editor row, exactly like a system-created domain.
      # Without the grant the package domain would have no editor at all,
      # and no human, not even an admin wildcard, could draft from it.
      private def self.install_domains(
        txn : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        identity : Domain::Portable::Import::PackageIdentity,
        actor_id : String,
        domains_result : Array({provided: String, target: String, created: Bool}),
      ) : Facet::ServiceError?
        envelope.domains.sort_by(&.name).each do |entry|
          target = map[entry.name]
          result = Domain::Portable::Import.call(txn, entry.bundle, into: target, identity: identity,
            actioner_id: ACTIONER_ID)
          case result
          in Domain::Portable::Import::Result
            domains_result << {provided: entry.name, target: target, created: result.created}
            Domain::Editors.grant(txn, target, actor_id, actor_id)
          in Facet::ServiceError
            return result
          end
        end
        nil
      end

      # Phase 2 — role templates. The package lineage gate rewrites every
      # permission path per the map, stamps
      # `source: {package, version}`, and refuses a name held by a
      # hand-authored template or another package.
      private def self.install_role_templates(
        txn : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        identity : Domain::Portable::Import::PackageIdentity,
        manifest : Manifest,
        counters : Counters,
      ) : Facet::ServiceError?
        envelope.role_templates.sort_by(&.name).each do |rt|
          bare = Domain::Portable::Import.strip_source(rt.entry.content)
          bare = Domain::Portable::Rewrite.template_content(bare, map)
          label = "Package document 'iam.RoleTemplate.#{rt.name}' (#{manifest.name} #{manifest.version})"
          outcome = Domain::Portable::Import.apply_stamped_role_template(
            txn, rt.name, bare, rt.entry.meta, identity, manifest.name,
            false, label, "packages/#{manifest.name}/role_templates/#{rt.name}.yml",
            actioner_id: ACTIONER_ID,
          )
          case outcome.kind
          when .created?   then counters.templates_created += 1
          when .updated?   then counters.templates_updated += 1
          when .unchanged? then counters.templates_unchanged += 1
          end
        end
        nil
      end

      # Phase 3 — the suggested roles the admin ticked, always composed
      # (`RoleComposition` derives the rights from the templates during
      # the create). The System context is the bypass tier: an install
      # must not fail on the absent operator's level — the caller's
      # ceiling applies at the verify phase (`verify_role_levels`), not
      # here. On a reinstall the roles a prior uninstall detached are
      # re-attached through an update: the composition re-merges the
      # rights from the freshly landed templates, and the role's
      # out-of-package refs (the ones the uninstall preserved, or refs
      # an admin added) union with the descriptor's — see `role_patch`.
      private def self.install_roles(
        txn : DB::Connection,
        envelope : Archive::Envelope,
        roles : Array(String),
        actor : RBAC::AuthContext,
        reinstall : Bool,
        counters : Counters,
      ) : Facet::ServiceError?
        envelope.roles.sort_by(&.name).each do |role|
          next unless roles.includes?(role.name)
          # The role document id is the qualified form the seeds use
          # (`iam.Roles.<name>`); account documents reference that id.
          id = "iam.Roles.#{role.name}"
          # The live row read doubles as the existence check and carries
          # the role's current `template_refs` into the patch.
          result = if reinstall && (current = role_content(txn, id))
                     Document::Update.call(txn, "iam", "Roles", id,
                       role_patch(role, current).to_json, actor, skip_authorization: true)
                   else
                     Document::Create.call(txn, "iam", "Roles", role_body(role).to_json,
                       actor, doc_id: id)
                   end
          if result.is_a?(Facet::ServiceError)
            return result
          end
          counters.roles_created += 1
        end
        nil
      end

      # Phase 4 — apps: register `active` with the author's fields
      # (whitelisted) and rewritten grants, upload `dist/` into one
      # deployment, activate it. `host` stays empty (plan §8, D6): the
      # operator assigns it after the install.
      private def self.install_apps(
        txn : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        manifest : Manifest,
        actor : RBAC::AuthContext,
        actor_id : String,
        reinstall : Bool,
        counters : Counters,
      ) : Facet::ServiceError?
        envelope.apps.sort_by(&.slug).each do |app|
          if err = install_app(txn, app, map, manifest, actor, actor_id, reinstall)
            return err
          end
          counters.apps_created += 1
          counters.deployments_created += 1
        end
        nil
      end

      # Creates one packaged app and its activated deployment — or, on a
      # reinstall, reactivates the app a prior uninstall disabled (the
      # row was kept with its deployments and call log for the audit).
      # The create path stamps `client_id`; the deployment lands as the
      # next revision and `active_deployment` points at it — the same
      # two-step the deploy route runs. The reactivate path patches the
      # author's grant set (rewritten per the map — a renamed reinstall
      # points at the new domains) and lands a fresh deployment the same
      # way the upgrade's app pass runs.
      private def self.install_app(
        txn : DB::Connection,
        app : Archive::App,
        map : Hash(String, String),
        manifest : Manifest,
        actor : RBAC::AuthContext,
        actor_id : String,
        reinstall : Bool,
      ) : Facet::ServiceError?
        author = app.content.as_h? || {} of String => JSON::Any

        if reinstall && Util::Projections.exists?(txn, "app", "App", app.slug)
          patch = {} of String => JSON::Any
          patch["status"] = JSON::Any.new("active")
          if grants = author["grants"]?
            patch["grants"] = Rewrite.app_grants(grants, map)
          end
          updated = Document::Update.call(txn, "app", "App", app.slug, patch.to_json,
            actor, actioner_id: actor_id, skip_authorization: true)
          return updated if updated.is_a?(Facet::ServiceError)
          return create_deployment(txn, app, manifest, actor, actor_id)
        end

        body = {} of String => JSON::Any
        APP_CONTENT_FIELDS.each do |field|
          value = author[field]?
          body[field] = value if value
        end
        if grants = body["grants"]?
          body["grants"] = Rewrite.app_grants(grants, map)
        end
        body["slug"] = JSON::Any.new(app.slug)
        body["status"] = JSON::Any.new("active")

        created = Document::Create.call(txn, "app", "App", body.to_json,
          actor, doc_id: app.slug)
        return created if created.is_a?(Facet::ServiceError)

        create_deployment(txn, app, manifest, actor, actor_id)
      end

      # Uploads `dist/` and creates the activated `app.Deployment`.
      # Shared with `Package::Upgrade`, which re-deploys a packaged app
      # from the new release's `dist/` (the install path's two-step —
      # next revision, then activate — is the same move).
      def self.create_deployment(
        txn : DB::Connection,
        app : Archive::App,
        manifest : Manifest,
        actor : RBAC::AuthContext,
        actor_id : String,
      ) : Facet::ServiceError?
        dep_id = Util::ScriptHelpers.ulid
        files = [] of JSON::Any
        app.dist.keys.sort!.each_with_index do |path, i|
          result = app.dist[path].open do |io|
            Artifact::Uploader.upload(
              txn, io, path,
              actor, "app", "Deployment", dep_id,
              "files[#{i}].file", nil, mime_from_extension: true)
          end
          case result
          in Artifact::Uploader::Result
            files << JSON.parse({path: path, file: result.artifact_id}.to_json)
          in Artifact::Uploader::UploadError
            return Facet::ServiceError.new(result.status,
              "apps/#{app.slug}/dist/#{path}: #{result.message}")
          end
        end

        content = {
          "app_id"   => "app.App.#{app.slug}",
          "revision" => next_revision(txn, app.slug),
          "note"     => "installed by package #{manifest.name} #{manifest.version}",
          "spa"      => true,
          "files"    => files,
        }
        created = Document::Create.create_from_parsed(
          txn, "app", "Deployment", JSON.parse(content.to_json),
          actor, actor_id,
          doc_id: dep_id,
          allow_system_writes: true, # `revision` is read_only; the installer is its only writer
          skip_authorization: true,  # the installer is the gate — a CLI install has no caller to authorize
          trusted_reference_fields: Set{"app_id"},
        )
        return created if created.is_a?(Facet::ServiceError)

        patch = {"active_deployment" => "app.Deployment.#{dep_id}"}.to_json
        updated = Document::Update.call(txn, "app", "App", app.slug, patch,
          RBAC::AuthContext.system, actioner_id: actor_id)
        updated.is_a?(Facet::ServiceError) ? updated : nil
      end

      # The next `revision` for the app — mirrors the deploy route's
      # max+1 over the app's live deployments.
      private def self.next_revision(txn : DB::Connection, app_id : String) : Int64
        max = txn.query_one?(
          <<-SQL,
            SELECT COALESCE(MAX((content->>'revision')::bigint), 0)
            FROM projections
            WHERE domain = 'app' AND doc_type = 'Deployment'
              AND deleted_at IS NULL
              AND (content->>'app_id' = $1 OR content->>'app_id' = $2)
          SQL
          "app.App.#{app_id}", app_id,
          as: Int64,
        ) || 0_i64
        max + 1
      end

      # Phase 5 — seed reference data: the same gates a bundle row takes,
      # rewritten per the map in one pass. `import_documents` raises
      # `ImportError` on a refused row; the transaction unwinds and
      # `call` converts it.
      private def self.install_seed(
        txn : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        counters : Counters,
      ) : Facet::ServiceError?
        created = 0
        envelope.seed.each_row do |source_qualified, doc|
          documents = {source_qualified => [doc] of Domain::Portable::Archive::DocumentEntry}
          created += Domain::Portable::Import.import_documents(txn, documents, map,
            Domain::Portable::Import::ACTIONER_ID, source_section: "seed")
        end
        counters.seeds_created = created
        nil
      end

      # The `iam.Roles` create body for one suggested role: the
      # descriptor's `label` maps onto the role's `description` (the
      # doctype has no label field; the display name is the role name).
      private def self.role_body(role : Archive::Role) : JSON::Any
        body = {} of String => JSON::Any
        body["name"] = JSON::Any.new(role.name)
        role_patch(role).as_h.each { |key, value| body[key] = value }
        JSON::Any.new(body)
      end

      # The live content of one `iam.Roles` projection row, or nil when
      # the role does not exist (or is tombstoned).
      private def self.role_content(txn : DB::Connection, id : String) : JSON::Any?
        txn.query_one?("SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'Roles' " \
                       "AND id = $1 AND deleted_at IS NULL", id, as: JSON::Any)
      end

      # The `iam.Roles` update body a reinstall's re-attach carries — the
      # descriptor's power fields without `name` (the identity is fixed;
      # the doc id already pins it). The composition re-merges the
      # rights from `template_refs` on the write. `current_content` is
      # the live role's projection when one exists: its `template_refs`
      # union with the descriptor's — package refs first (package
      # order), then the role's remaining refs (stored order),
      # deduplicated — so a reinstall never drops a ref the package
      # does not own: the ones a prior uninstall preserved, or refs an
      # admin added by hand. Without it (the create body) the
      # descriptor's refs pass through verbatim.
      private def self.role_patch(role : Archive::Role, current_content : JSON::Any? = nil) : JSON::Any
        content = role.content.as_h? || {} of String => JSON::Any
        body = {} of String => JSON::Any
        if level = content["level"]?
          body["level"] = level
        end
        if label = content["label"]?
          body["description"] = label
        end
        if refs = content["template_refs"]?
          body["template_refs"] = if current_content
                                    union_refs(refs, current_content["template_refs"]? || JSON.parse("[]"))
                                  else
                                    refs
                                  end
        end
        JSON::Any.new(body)
      end

      # The union of two `template_refs` lists: the first list's names
      # in order, then the second list's additions in stored order —
      # deduplicated. A non-string entry is skipped (template names are
      # strings; nothing else resolves).
      private def self.union_refs(package_refs : JSON::Any, current_refs : JSON::Any) : JSON::Any
        merged = [] of String
        seen = Set(String).new
        [package_refs, current_refs].each do |list|
          next unless entries = list.as_a?
          entries.each do |entry|
            name = entry.as_s?
            next unless name
            next if seen.includes?(name)
            seen << name
            merged << name
          end
        end
        JSON.parse(merged.to_json)
      end

      # One surfaces entry per installed surface, fingerprinted from the
      # stored projections — the exact rows an upgrade will re-read.
      # Doctype definitions fingerprint their struct-canonical form, so
      # the raw bundle content the install stores and the re-serialized
      # content the publish stores agree. Role templates fingerprint their
      # content without the `source` stamp (the stamp carries the version,
      # not the governed rights); apps fingerprint their grant set (the
      # part the package owns — instance fields such as `host` change
      # legitimately).
      #
      # Shared with `Package::Upgrade`: the upgrade recomputes the same
      # list after its merge, so skipped (drifted) surfaces keep their
      # live fingerprints and upgraded ones refresh.
      def self.surface_entries(txn : DB::Connection, envelope : Archive::Envelope, map : Hash(String, String)) : Array(JSON::Any)
        surfaces = [] of JSON::Any

        envelope.domains.each do |entry|
          target = map[entry.name]

          # Doctype definition rows live in the `core` domain under
          # qualified ids (one `core.DocType` document per doctype).
          txn.query_all(
            "SELECT id, content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND deleted_at IS NULL AND id LIKE $1 || '.%'",
            target, as: {id: String, content: JSON::Any}).each do |row|
            surfaces << surface("doctype", row[:id], Domain::Portable::Import.doctype_fingerprint(row[:content]))
          end

          txn.query_all(
            <<-SQL,
              SELECT id, content FROM projections
              WHERE domain = 'core' AND doc_type = 'DocumentView' AND deleted_at IS NULL
                AND content->>'parent_doctype' LIKE $1 || '.%'
            SQL
            target, as: {id: String, content: JSON::Any}).each do |row|
            surfaces << surface("document_view", row[:id], Domain::Portable::Import.fingerprint(row[:content]))
          end

          txn.query_all(
            <<-SQL,
              SELECT id, content FROM projections
              WHERE domain = 'core' AND doc_type = 'CollectionView' AND deleted_at IS NULL
                AND meta->>'parent_id' LIKE $1 || '.%'
            SQL
            target, as: {id: String, content: JSON::Any}).each do |row|
            surfaces << surface("collection_view", row[:id], Domain::Portable::Import.fingerprint(row[:content]))
          end
        end

        envelope.role_templates.sort_by(&.name).each do |rt|
          id = "iam.RoleTemplate.#{rt.name}"
          content = txn.query_one?(
            "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'RoleTemplate' AND id = $1 AND deleted_at IS NULL",
            id, as: JSON::Any)
          next unless content
          surfaces << surface("role_template", id,
            Domain::Portable::Import.fingerprint(Domain::Portable::Import.strip_source(content)))
        end

        envelope.apps.sort_by(&.slug).each do |app|
          content = txn.query_one?(
            "SELECT content FROM projections WHERE domain = 'app' AND doc_type = 'App' AND id = $1 AND deleted_at IS NULL",
            app.slug, as: JSON::Any)
          next unless content
          grants = content.as_h?.try(&.["grants"]?) || JSON.parse("[]")
          surfaces << surface("app", "app.App.#{app.slug}", Domain::Portable::Import.fingerprint(grants))
        end

        surfaces.sort_by { |s| {s.as_h["kind"].as_s, s.as_h["id"].as_s} }
      end

      private def self.surface(kind : String, id : String, fingerprint : String) : JSON::Any
        JSON.parse({kind: kind, id: id, fingerprint: fingerprint}.to_json)
      end
    end
  end
end
