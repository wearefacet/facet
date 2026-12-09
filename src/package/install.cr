# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"

require "./constraint"
require "./manifest"
require "./archive"
require "./rewrite"
require "../database"
require "../error"
require "../rbac"
require "../util/projections"
require "../util/script_helpers"
require "../document/create"
require "../document/update"
require "../artifact/uploader"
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
    # P1 scope (plan §5): CLI-driven fresh installs only. Signature
    # verification, the registry, the HTTP surface, and the upgrade /
    # uninstall services land in the phases that follow.
    module Install
      Log = ::Log.for("facet.package.install")

      # Actioner id stamped on the mutations the installer writes itself
      # (the role and app documents, the InstalledPackage record) —
      # distinguishable from `system:import` and `system:publish` in the
      # audit log. The seed pass keeps `Import`'s `system:import`.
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
        apps : Array(String),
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
      # duration of one `call`.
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
      # the `requires.domains` presence, the target-name resolution with
      # collision refusal, and the ticked-roles check.
      def self.plan(db : DB::Connection, envelope : Archive::Envelope, into : Hash(String, String) = {} of String => String, roles : Array(String) = [] of String) : Plan | Facet::ServiceError
        verify_static(envelope).try { |err| return err }
        verify_targets(db, envelope, into).try { |err| return err }
        verify_roles(envelope, roles).try { |err| return err }

        map = resolve_map(envelope, into)
        Plan.new(
          domains: envelope.domains.sort_by(&.name).map { |entry| {provided: entry.name, target: map[entry.name]} },
          doctypes: envelope.domains.flat_map { |entry| entry.bundle.doctypes.map(&.[:doctype]) }.sort!,
          role_templates: envelope.role_templates.map(&.name).sort!,
          roles: roles.sort,
          apps: envelope.apps.map(&.slug).sort!,
          seed_documents: envelope.seed.values.sum(&.size),
        )
      end

      # Installs `envelope` in one outer transaction. Returns `Result` on
      # success or a `Facet::ServiceError` describing the refusal.
      def self.call(db : DB::Connection, envelope : Archive::Envelope, into : Hash(String, String) = {} of String => String, roles : Array(String) = [] of String, actor_id : String = "system") : Result | Facet::ServiceError
        verify_static(envelope).try { |err| return err }
        verify_targets(db, envelope, into).try { |err| return err }
        verify_roles(envelope, roles).try { |err| return err }

        map = resolve_map(envelope, into)
        manifest = envelope.manifest
        identity = Domain::Portable::Import::PackageIdentity.new(manifest.name, manifest.version)
        actor = RBAC::AuthContext.system(ACTIONER_ID)
        counters = Counters.new
        domains_result = [] of {provided: String, target: String, created: Bool}

        begin
          Database.with_transaction(db, ignore_if_set: true) do |txn|
            if err = install_domains(txn, envelope, map, identity, domains_result)
              next err
            end
            if err = install_role_templates(txn, envelope, map, identity, manifest, counters)
              next err
            end
            if err = install_roles(txn, envelope, roles, actor, counters)
              next err
            end
            if err = install_apps(txn, envelope, map, manifest, actor, actor_id, counters)
              next err
            end
            if err = install_seed(txn, envelope, map, counters)
              next err
            end

            # The record — the surfaces list fingerprints what actually
            # landed (read back from the projections, so the upgrade
            # service recomputes the same hashes from the same source).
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
            record_result = Document::Create.call(txn, "core", "InstalledPackage",
              record.to_json, actor, doc_id: "core.InstalledPackage.#{manifest.name}")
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

      # ── Private ─────────────────────────────────────────────────────────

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
      # a rejection with a `ServiceError`.
      private def self.install_domains(
        txn : DB::Connection,
        envelope : Archive::Envelope,
        map : Hash(String, String),
        identity : Domain::Portable::Import::PackageIdentity,
        domains_result : Array({provided: String, target: String, created: Bool}),
      ) : Facet::ServiceError?
        envelope.domains.sort_by(&.name).each do |entry|
          target = map[entry.name]
          result = Domain::Portable::Import.call(txn, entry.bundle, into: target, identity: identity)
          case result
          in Domain::Portable::Import::Result
            domains_result << {provided: entry.name, target: target, created: result.created}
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
      # must not fail on the absent operator's level.
      private def self.install_roles(
        txn : DB::Connection,
        envelope : Archive::Envelope,
        roles : Array(String),
        actor : RBAC::AuthContext,
        counters : Counters,
      ) : Facet::ServiceError?
        envelope.roles.sort_by(&.name).each do |role|
          next unless roles.includes?(role.name)
          # The role document id is the qualified form the seeds use
          # (`iam.Roles.<name>`); account documents reference that id.
          result = Document::Create.call(txn, "iam", "Roles", role_body(role).to_json,
            actor, doc_id: "iam.Roles.#{role.name}")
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
        counters : Counters,
      ) : Facet::ServiceError?
        envelope.apps.sort_by(&.slug).each do |app|
          if err = install_app(txn, app, map, manifest, actor, actor_id)
            return err
          end
          counters.apps_created += 1
          counters.deployments_created += 1
        end
        nil
      end

      # Creates one packaged app and its activated deployment. The create
      # hook stamps `client_id`; the deployment lands as the next
      # revision and `active_deployment` points at it — the same
      # two-step the deploy route runs.
      private def self.install_app(
        txn : DB::Connection,
        app : Archive::App,
        map : Hash(String, String),
        manifest : Manifest,
        actor : RBAC::AuthContext,
        actor_id : String,
      ) : Facet::ServiceError?
        author = app.content.as_h? || {} of String => JSON::Any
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
          result = Artifact::Uploader.upload(
            txn, IO::Memory.new(app.dist[path]), path,
            actor, "app", "Deployment", dep_id,
            "files[#{i}].file", nil, mime_from_extension: true)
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
        counters.seeds_created = Domain::Portable::Import.import_documents(txn, envelope.seed, map,
          Domain::Portable::Import::ACTIONER_ID, source_section: "seed")
        nil
      end

      # The `iam.Roles` create body for one suggested role: the
      # descriptor's `label` maps onto the role's `description` (the
      # doctype has no label field; the display name is the role name).
      private def self.role_body(role : Archive::Role) : JSON::Any
        content = role.content.as_h? || {} of String => JSON::Any
        body = {} of String => JSON::Any
        body["name"] = JSON::Any.new(role.name)
        if level = content["level"]?
          body["level"] = level
        end
        if label = content["label"]?
          body["description"] = label
        end
        if refs = content["template_refs"]?
          body["template_refs"] = refs
        end
        JSON::Any.new(body)
      end

      # One surfaces entry per installed surface, fingerprinted from the
      # stored projections — the exact rows an upgrade will re-read.
      # Role templates fingerprint their content without the `source`
      # stamp (the stamp carries the version, not the governed rights);
      # apps fingerprint their grant set (the part the package owns —
      # instance fields such as `host` change legitimately).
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
            surfaces << surface("doctype", row[:id], Domain::Portable::Import.fingerprint(row[:content]))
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
