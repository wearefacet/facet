# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "kemal"

require "../database"
require "../config"
require "../http/helpers"
require "../http/body_limit"
require "../rbac"
require "../rbac/write_enforcer"
require "../jobs/queries"
require "../artifact/store"
require "../artifact/uploader"
require "../util/projections"
require "../util/script_helpers"
require "../import_export/artifacts"
require "../import_export/caller_context"
require "./archive"
require "./install"
require "./upgrade"
require "./uninstall"
require "./records"
require "./registry"
require "./signature"
require "./install_job"
require "./upgrade_job"
require "./uninstall_job"

module Facet
  module Package
    # HTTP routes for the marketplace-package concern (plan §4.6).
    #
    # Registered by `HTTP::Server.routes` before the REST catch-all, so
    # `/Api/core/Package/*` answers the package concern, never the
    # document concern's flat routes for a (non-existent) `core.Package`
    # doctype.
    #
    # All routes authenticate through the normal JWT middleware. The
    # write-shaped POSTs require the `X-Requested-With` header (the CSRF
    # rule, with the IAM API-key-bearer bypass). The status route is
    # requester-scoped: the job payload carries the requesting
    # `account_id`, and the route answers only when it matches the
    # caller. An unknown job, a foreign account, and a foreign job kind
    # all answer `404`, never `403`, so job ids do not leak.
    #
    # The whole concern is configured into existence: a non-empty
    # `packages.registry_url` is what turns it on. Without it every route
    # answers `404` — the surface does not exist on the instance — and
    # `GET /Api/iam/me` reports `packages.enabled: false`, so the frontend
    # hides the Configure section and its route guard refuses the URL. An
    # instance that never configured a marketplace ships the feature
    # completely inert.
    #
    # Every route that can write gates before it reads the body. The install
    # and plan routes hold **create** on `core.Domain` and `iam.RoleTemplate`
    # (an install always creates its domains); the conditional **create**
    # `app.App` gate runs after the archive read — only a manifest that ships
    # apps demands it — and the conditional **create** `iam.Roles` gate runs
    # beside it when the request ticks suggested roles (the install writes
    # them as system). The upgrade route pre-gates on create or update
    # `core.Domain` before the read, then gates each surface against the
    # uploaded release: **update** on every existing surface and **create**
    # only for surfaces the release adds (domains, role templates, apps).
    # The catalog and its readme are reads: they hold **create**
    # `core.Domain` alone, the same key the `/Configure/packages` page's
    # section guard demands. The uninstall route holds **delete** on the same
    # two doctypes (it drops domains and deletes templates), plus **update**
    # `app.App` when the record lists apps.
    #
    # Trust (plan §4.5): an uploaded archive must carry its detached
    # Ed25519 signature — base64 in the `signature` query parameter; a
    # missing or unverifying signature refuses with `422` before the
    # archive is parsed. A `{name, version}` JSON body installs from the
    # registry instead: the instance fetches the index (itself
    # signature-verified), downloads the archive, and checks the entry's
    # sha256 and the archive's own signature. `--allow-unsigned` exists
    # on the CLI only.
    module Routes
      Log = ::Log.for("facet.package.routes")

      # The job kinds whose status the concern's route serves — one
      # status route for the three package job kinds.
      STATUS_JOB_KINDS = Set{"package_install", "package_upgrade", "package_uninstall"}

      def self.register : Nil
        get "/Api/core/Package/catalog" do |env|
          handle_catalog(env)
        end

        get "/Api/core/Package/catalog/:name/readme" do |env|
          handle_catalog_readme(env)
        end

        post "/Api/core/Package/plan" do |env|
          handle_plan(env)
        end

        post "/Api/core/Package/install" do |env|
          handle_install_enqueue(env)
        end

        post "/Api/core/Package/:name/upgrade" do |env|
          handle_upgrade(env)
        end

        post "/Api/core/Package/:name/uninstall" do |env|
          handle_uninstall(env)
        end

        get "/Api/core/Package/install/:job_id" do |env|
          handle_status(env)
        end
      end

      # ── Feature gate ─────────────────────────────────────────────

      # True when the instance points at a registry (`packages
      # .registry_url` non-empty). This is the concern's on-switch: the
      # catalog, the plan/install/upgrade/uninstall enqueue routes, and
      # the job status route all refuse when it reads false.
      private def self.registry_configured? : Bool
        !Config.instance.packages.registry_url.empty?
      end

      # The uniform answer of a disabled concern — `404`, the same shape
      # an unknown job answers with, so the routes leak nothing about
      # why the surface is missing.
      private def self.not_found(env)
        error(env, 404, "Not found")
      end

      # ── Catalog ──────────────────────────────────────────────────────

      # `GET /Api/core/Package/catalog` — the verified registry index,
      # marked with the installed version and status per package. The
      # route exists only when a registry is configured: a disabled
      # instance answers `404` like every other concern route (the
      # frontend hides the whole section on the `me` flag before it ever
      # calls).
      private def self.handle_catalog(env)
        return not_found(env) unless registry_configured?

        auth = HTTP::Helpers.auth_context(env)

        if gate_error = static_pre_gate_denied?(env, auth, templates: false)
          return error(env, gate_error.status, gate_error.message)
        end

        begin
          index = Registry.fetch_index
        rescue ex : Registry::Error
          return error(env, ex.status, ex.message || "The registry request failed")
        end

        installed = Database.with_db(:read_only) do |db|
          Records.installed_index(db)
        end

        packages = index.packages.map do |entry|
          state = installed[entry.name]?
          JSON.parse({
            name:       entry.name,
            title:      entry.title,
            summary:    entry.summary,
            publisher:  entry.publisher,
            readme_url: entry.readme_url,
            versions:   entry.versions.map(&.version),
            releases:   entry.versions.map do |v|
              {version: v.version, date: v.date, notes: v.notes}
            end,
            tags:              entry.tags,
            license:           entry.license,
            repository:        entry.repository,
            verified:          entry.verified,
            site:              entry.site,
            content:           content_body(entry.content),
            installed_version: state.try(&.[:version]),
            installed_status:  state.try(&.[:status]),
          }.to_json)
        end

        Facet::HTTP::Helpers.write_json(env, 200, {
          enabled:    true,
          fetched_at: Time.utc.to_rfc3339,
          packages:   packages,
        }.to_json)
      end

      # The optional content counts in the catalog answer — `null` when
      # the index entry does not carry them.
      private def self.content_body(content : Registry::Content?) : JSON::Any
        return JSON::Any.new(nil) unless content
        JSON.parse({
          domains:        content.domains,
          role_templates: content.role_templates,
          apps:           content.apps,
        }.to_json)
      end

      # `GET /Api/core/Package/catalog/:name/readme` — the package's
      # README, fetched from the registry server-side (the browser never
      # talks to the registry). `text/markdown; charset=utf-8`. A package
      # missing from the index, or one whose entry carries no readme_url,
      # answers `404`; an upstream failure is a `502` — the registry
      # being infrastructure.
      private def self.handle_catalog_readme(env)
        return not_found(env) unless registry_configured?

        auth = HTTP::Helpers.auth_context(env)

        if gate_error = static_pre_gate_denied?(env, auth, templates: false)
          return error(env, gate_error.status, gate_error.message)
        end

        name = env.params.url["name"]

        begin
          body = Registry.fetch_readme(name)
        rescue ex : Registry::Error
          return error(env, ex.status, ex.message || "The registry request failed")
        end

        env.response.status_code = 200
        env.response.content_type = "text/markdown; charset=utf-8"
        env.response.print(body)
        ""
      end

      # ── Plan (dry run) ──────────────────────────────────────────────

      # `POST /Api/core/Package/plan` — the synchronous dry run. Reads
      # nothing into the database: fetch or spool, verify the signature,
      # parse, gate, `Install.plan`, answer the plan JSON. The body is
      # either the package archive (upload, `signature` query parameter
      # required) or a JSON `{name, version, into?, roles?}` object that
      # resolves through the registry.
      private def self.handle_plan(env)
        return not_found(env) unless registry_configured?
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        auth = HTTP::Helpers.auth_context(env)
        return error(env, 422, "Package install is not available in preview mode") if auth.preview?

        if gate_error = static_pre_gate_denied?(env, auth)
          return error(env, gate_error.status, gate_error.message)
        end

        prepared = prepare_archive(env)
        return error(env, prepared.status, prepared.message) if prepared.is_a?(ServiceError)

        begin
          if gate_error = roles_gate(env, auth, prepared.params.roles)
            return error(env, gate_error.status, gate_error.message)
          end

          if gate_error = app_gate(env, auth, prepared.envelope)
            return error(env, gate_error.status, gate_error.message)
          end

          plan = Database.with_db { |db| Install.plan(db, prepared.envelope, into: prepared.params.into, roles: prepared.params.roles, caller: auth) }
          if plan.is_a?(ServiceError)
            return error(env, plan.status, plan.message)
          end

          Facet::HTTP::Helpers.write_json(env, 200, plan_body(prepared.envelope, plan))
        ensure
          prepared.envelope.close
          File.delete?(prepared.path) unless prepared.is_a?(ServiceError)
        end
      end

      # ── Install enqueue ─────────────────────────────────────────────

      # `POST /Api/core/Package/install` — verifies synchronously (the
      # same steps as the plan route, so a refusal the verify phase
      # catches never enqueues), stages the archive as an ownerless
      # artifact, enqueues the `package_install` job, and answers `202`
      # with the job id and the status URL. The job re-runs the gates at
      # execution time.
      private def self.handle_install_enqueue(env)
        return not_found(env) unless registry_configured?
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        auth = HTTP::Helpers.auth_context(env)
        return error(env, 422, "Package install is not available in preview mode") if auth.preview?

        if gate_error = static_pre_gate_denied?(env, auth)
          return error(env, gate_error.status, gate_error.message)
        end

        prepared = prepare_archive(env)
        return error(env, prepared.status, prepared.message) if prepared.is_a?(ServiceError)

        begin
          if gate_error = roles_gate(env, auth, prepared.params.roles)
            return error(env, gate_error.status, gate_error.message)
          end

          if gate_error = app_gate(env, auth, prepared.envelope)
            return error(env, gate_error.status, gate_error.message)
          end

          plan = Database.with_db { |db| Install.plan(db, prepared.envelope, into: prepared.params.into, roles: prepared.params.roles, caller: auth) }
          if plan.is_a?(ServiceError)
            return error(env, plan.status, plan.message)
          end

          manifest = prepared.envelope.manifest
          artifact = Database.with_db do |db|
            ImportExport::Artifacts.put(db, File.open(prepared.path, "rb"),
              "#{manifest.name}-#{manifest.version}.facet-pkg", "application/zip")
          end

          job_id = enqueue_job(InstallJob::KIND, install_payload(auth, artifact.artifact_id, manifest, prepared.params))
          status_url = "/Api/core/Package/install/#{job_id}"

          Facet::HTTP::Helpers.write_json(env, 202, {
            job_id:     job_id,
            package:    manifest.name,
            version:    manifest.version,
            status_url: status_url,
          })
        ensure
          prepared.envelope.close
          File.delete?(prepared.path) unless prepared.is_a?(ServiceError)
        end
      end

      # ── Upgrade ─────────────────────────────────────────────────────

      # `POST /Api/core/Package/:name/upgrade` — the new release arrives
      # exactly like an install: either the archive uploads (`signature`
      # query parameter required) or a JSON `{name, version}` body
      # resolves through the registry. `dry_run=true` answers the upgrade
      # plan synchronously: the drift list, the template impact preview,
      # and the doctypes the release drops. Without it the route
      # pre-verifies (a drift refusal without `allow_partial=true`
      # answers `409` before any job row exists), stages the artifact,
      # and enqueues the `package_upgrade` job. An upgrade cannot rename
      # — the installed domain map is fixed.
      private def self.handle_upgrade(env)
        return not_found(env) unless registry_configured?
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        auth = HTTP::Helpers.auth_context(env)
        return error(env, 422, "Package upgrade is not available in preview mode") if auth.preview?

        if gate_error = upgrade_pre_gate_denied?(auth)
          return error(env, gate_error.status, gate_error.message)
        end

        prepared = prepare_upgrade_archive(env, env.params.url["name"])
        return error(env, prepared.status, prepared.message) if prepared.is_a?(ServiceError)

        begin
          envelope = prepared.envelope

          if gate_error = Database.with_db(:read_only) do |db|
               installed = Records.find(db, envelope.manifest.name)
               installed ? Upgrade.authorization_error(db, envelope, installed, auth) : nil
             end
            return error(env, gate_error.status, gate_error.message)
          end

          allow_partial = env.params.query["allow_partial"]? == "true"

          plan = Database.with_db { |db| Upgrade.plan(db, envelope) }
          if plan.is_a?(ServiceError)
            return error(env, plan.status, plan.message)
          end

          if env.params.query["dry_run"]? == "true"
            return Facet::HTTP::Helpers.write_json(env, 200, upgrade_plan_body(plan))
          end

          if !plan.drift.empty? && !allow_partial
            return error(env, 409,
              "Package surfaces were customized since the install — confirm a partial upgrade " \
              "with allow_partial=true to keep the edits and upgrade the rest")
          end

          manifest = envelope.manifest
          artifact = Database.with_db do |db|
            ImportExport::Artifacts.put(db, File.open(prepared.path, "rb"),
              "#{manifest.name}-#{manifest.version}.facet-pkg", "application/zip")
          end

          job_id = enqueue_job(UpgradeJob::KIND, upgrade_payload(auth, artifact.artifact_id, manifest, allow_partial))
          Facet::HTTP::Helpers.write_json(env, 202, {
            job_id:     job_id,
            package:    manifest.name,
            version:    manifest.version,
            status_url: "/Api/core/Package/install/#{job_id}",
          })
        ensure
          prepared.envelope.close
          File.delete?(prepared.path)
        end
      end

      # ── Uninstall enqueue ───────────────────────────────────────────

      # `POST /Api/core/Package/:name/uninstall` — enqueues the
      # `package_uninstall` job. No body. The strongest package gates:
      # delete on `core.Domain` (the uninstall drops domains) and on
      # `iam.RoleTemplate`, checked before the package record is read;
      # the conditional update `app.App` gate runs once the record names
      # apps; and the synchronous preflights refuse before the job row
      # exists — the branched-draft gate (the same refusal
      # `Domain::Drop.call` holds at execution time) and the dependents
      # gate (another live installed package that holds rights on a
      # domain this one provides). The job keeps both checks: state can
      # change between enqueue and execution. The plan step is
      # the admin UI's confirm dialog — it renders the record's own
      # domain map, templates, and apps, and points at the domain export
      # for the data the uninstall will drop.
      private def self.handle_uninstall(env)
        return not_found(env) unless registry_configured?
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        auth = HTTP::Helpers.auth_context(env)
        return error(env, 422, "Package uninstall is not available in preview mode") if auth.preview?

        name = env.params.url["name"]

        if gate_error = Database.with_db(:read_only) { |db| uninstall_pre_gate_denied?(db, auth) }
          return error(env, gate_error.status, gate_error.message)
        end

        installed = Database.with_db(:read_only) { |db| Records.find(db, name) }
        return error(env, 404, "Not found") unless installed
        return error(env, 409, "Package '#{name}' is already uninstalled") if installed.status == "uninstalled"

        if gate_error = Database.with_db(:read_only) { |db| uninstall_app_gate_denied?(db, auth, installed) }
          return error(env, gate_error.status, gate_error.message)
        end

        if gate_error = Database.with_db(:read_only) { |db| Uninstall.open_draft_refusal(db, installed) }
          return error(env, gate_error.status, gate_error.message)
        end

        if gate_error = Database.with_db(:read_only) { |db| Uninstall.dependents_refusal(db, installed) }
          return error(env, gate_error.status, gate_error.message)
        end

        job_id = enqueue_job(UninstallJob::KIND, uninstall_payload(auth, name))
        Facet::HTTP::Helpers.write_json(env, 202, {
          job_id:     job_id,
          package:    name,
          status_url: "/Api/core/Package/install/#{job_id}",
        })
      end

      # ── Status ──────────────────────────────────────────────────────

      # `GET /Api/core/Package/install/:job_id` — the job's caller-facing
      # outcome, one route for the three package job kinds. Requester-
      # scoped: another account's job id is a `404`. `result` is null
      # while the row is pending/running and carries the outcome counters
      # once written. A failed job surfaces the refusal's structured
      # `details` beside `error`; the internal `expected` marker is
      # dropped.
      private def self.handle_status(env)
        return not_found(env) unless registry_configured?

        job_id = env.params.url["job_id"]

        own = Database.with_db(:read_only) { |db| requester_payload(db, env, job_id) }
        return error(env, 404, "Not found") unless own

        outcome = Database.with_db(:read_only) { |db| Jobs::Queries.find_outcome(db, job_id) }
        return error(env, 404, "Not found") unless outcome

        result, details = split_result(outcome.result)
        Facet::HTTP::Helpers.write_json(env, 200, {
          id:      job_id,
          status:  outcome.status,
          error:   outcome.error,
          result:  result,
          details: details,
        })
      end

      # Splits the stored job result into the caller-facing `result` and
      # the `details` list. The `expected` marker and the embedded
      # `details` array are internal — a client that saw the marker could
      # forge a `422` mapping, and the array already answers under its
      # own key.
      private def self.split_result(result : JSON::Any?) : {JSON::Any?, JSON::Any?}
        hash = result.try(&.as_h?)
        return {result, nil} unless hash && hash.has_key?("expected")

        hash.delete("expected")
        details = hash.delete("details")
        # Nothing but the marker and the details were stored — no
        # caller-facing result remains.
        return {nil, details} if hash.empty?

        {JSON.parse(hash.to_json), details}
      end

      # ── Gates and parsing ───────────────────────────────────────────

      # The pre-parse gate: the unconditional package permissions —
      # create on `core.Domain`, plus create on `iam.RoleTemplate` for
      # the write-shaped routes. Read-only and run before the body is
      # read, so a caller without the keys never teaches the route
      # anything about an upload. The refusal names the missing key
      # (`action on domain.Doctype` — the same label the grant
      # diagnostics use), so a builder or an agent can self-correct.
      # The catalog and its readme are reads: the `/Configure/packages`
      # page that opens them gates on create `core.Domain` alone (the
      # frontend section guard), so they demand no more than the page —
      # opening the page never walks into a `403` the browse surface
      # alone raises.
      private def self.static_pre_gate_denied?(env, auth : RBAC::AuthContext, templates : Bool = true) : ServiceError?
        missing = Database.with_db(:read_only) do |db|
          next "create on core.Domain" unless RBAC::WriteEnforcer.authorize_create(db, "core", "Domain", auth)
          next "create on iam.RoleTemplate" if templates && !RBAC::WriteEnforcer.authorize_create(db, "iam", "RoleTemplate", auth)
          nil
        end
        missing ? ServiceError.new(403, "Forbidden — missing #{missing}") : nil
      end

      # The upgrade's pre-parse gate: a package always provides at least
      # one domain, so a caller with neither create nor update on
      # `core.Domain` cannot run any upgrade. The exact per-surface
      # update/create checks run after the archive parses — the surface
      # set depends on the uploaded release.
      private def self.upgrade_pre_gate_denied?(auth : RBAC::AuthContext) : ServiceError?
        return nil unless RBAC::WriteEnforcer.action_denied?("create", "core", "Domain", auth) &&
                          RBAC::WriteEnforcer.action_denied?("update", "core", "Domain", auth)
        ServiceError.new(403, "Forbidden — missing update or create on core.Domain")
      end

      # The uninstall's pre-parse gate: delete on the two doctypes the
      # teardown drives — class-level (the uninstall runs per-domain
      # teardown as the system actor; the row-level scopes do not apply
      # to a whole-domain drop).
      private def self.uninstall_pre_gate_denied?(db : DB::Connection, auth : RBAC::AuthContext) : ServiceError?
        return ServiceError.new(403, "Forbidden — missing delete on core.Domain") if RBAC::WriteEnforcer.action_denied?("delete", "core", "Domain", auth)
        return ServiceError.new(403, "Forbidden — missing delete on iam.RoleTemplate") if RBAC::WriteEnforcer.action_denied?("delete", "iam", "RoleTemplate", auth)
        nil
      end

      # The conditional app gate: a manifest that ships apps demands
      # create on `app.App` — the surface the install or upgrade would
      # drive. Runs after the archive read; a caller without the key
      # learns nothing about the target names (this answer precedes every
      # existence check).
      private def self.app_gate_denied?(
        db : DB::Connection,
        auth : RBAC::AuthContext,
        envelope : Archive::Envelope,
      ) : ServiceError?
        if !envelope.manifest.provides_apps.empty? &&
           !RBAC::WriteEnforcer.authorize_create(db, "app", "App", auth)
          return ServiceError.new(403, "Forbidden — missing create on app.App")
        end
        nil
      end

      private def self.app_gate(env, auth : RBAC::AuthContext, envelope : Archive::Envelope) : ServiceError?
        Database.with_db(:read_only) { |db| app_gate_denied?(db, auth, envelope) }
      end

      # The conditional roles gate: the ticked suggested roles land as
      # real `iam.Roles` documents (the install writes them as system;
      # only the level ceiling re-checks the caller inside the install),
      # so a request that ticks them demands create on `iam.Roles` — the
      # right a hand-written role create answers to. Runs after the body
      # read, beside the app gate; a caller without the key learns
      # nothing about the package.
      private def self.roles_gate_denied?(
        db : DB::Connection,
        auth : RBAC::AuthContext,
        roles : Array(String),
      ) : ServiceError?
        if !roles.empty? && !RBAC::WriteEnforcer.authorize_create(db, "iam", "Roles", auth)
          return ServiceError.new(403, "Forbidden — missing create on iam.Roles")
        end
        nil
      end

      private def self.roles_gate(env, auth : RBAC::AuthContext, roles : Array(String)) : ServiceError?
        Database.with_db(:read_only) { |db| roles_gate_denied?(db, auth, roles) }
      end

      # The uninstall's conditional app gate: the record lists apps, and
      # the caller cannot disable one.
      private def self.uninstall_app_gate_denied?(
        db : DB::Connection,
        auth : RBAC::AuthContext,
        installed : Records::Installed,
      ) : ServiceError?
        has_apps = installed.surfaces.any? do |surface|
          surface.as_h?.try(&.["kind"]?.try(&.as_s?)) == "app"
        end
        if has_apps && RBAC::WriteEnforcer.action_denied?("update", "app", "App", auth)
          return ServiceError.new(403, "Forbidden — missing update on app.App")
        end
        nil
      end

      # The detached-signature gate for uploads (plan §4.5): the
      # `signature` query parameter carries the base64 Ed25519 signature
      # over the archive's exact bytes. Refuses before the archive is
      # parsed. `--allow-unsigned` exists on the CLI only.
      private def self.verify_signature(env, path : String) : ServiceError?
        unless Signature.verify?(path, env.params.query["signature"]?)
          return ServiceError.new(422,
            "Package signature is missing or does not verify — pass the .sig content (base64) as the signature parameter")
        end
        nil
      end

      # The `into` renames (comma-separated provided=target pairs — the
      # CLI's grammar) and the ticked suggested roles (comma-separated
      # names), both query parameters: the request body is the archive.
      # Target names must satisfy the live-domain grammar — the same rule
      # the domain import route holds.
      private def self.request_params(env) : RequestParams | ServiceError
        into = {} of String => String
        if raw = env.params.query["into"]?
          raw.split(',').each do |pair|
            next if pair.strip.empty?
            provided, _, target = pair.partition('=')
            provided = provided.strip
            target = target.strip
            if provided.empty? || target.empty?
              return ServiceError.new(422, "into entries must be provided=target pairs (got: '#{pair}')")
            end
            if invalid_target_name(target)
              return ServiceError.new(422,
                "Target name '#{target}' is invalid — must be lowercase alphanumeric (a-z, 0-9, -), " \
                "start with a letter, and never start with '_'")
            end
            into[provided] = target
          end
        end

        roles = (env.params.query["roles"]? || "").split(',').map(&.strip).reject(&.empty?)

        RequestParams.new(into, roles)
      end

      # The JSON install body carries its own `into` and `roles`. A query
      # parameter of either name on this branch is refused: the documented
      # grammar puts the options in the body, and a silent discard is never
      # allowed.
      private def self.json_query_options_refusal(env) : ServiceError?
        %w[into roles].each do |name|
          next unless env.params.query[name]?
          return ServiceError.new(422,
            "The '#{name}' query parameter is not accepted with a JSON body. " \
            "Pass '#{name}' inside the JSON object.")
        end
        nil
      end

      # The JSON install source: `{name, version, into?, roles?}` — the
      # registry path. `into` is an object (`{"crm": "crm2"}`), `roles`
      # an array; both optional. Both are strict when present: a
      # wrong-typed value is a `422`, never a silent discard — the same
      # grammar strictness the upload path's query parameters hold. The
      # same target-name grammar applies.
      private def self.registry_params(env) : RequestParams | ServiceError
        body = Facet::HTTP::Helpers.parse_body(env, HTTP::BodyLimit::PACKAGE_JSON_BYTES)
        return ServiceError.new(422, "A JSON body with name and version is required") unless body
        begin
          parsed = JSON.parse(body)
        rescue ex : JSON::ParseException
          return ServiceError.new(422, "The JSON body does not parse: #{ex.message}")
        end
        h = parsed.as_h?
        return ServiceError.new(422, "The JSON body must be an object with name and version") unless h

        name = h["name"]?.try(&.as_s?)
        version = h["version"]?.try(&.as_s?)
        return ServiceError.new(422, "The JSON body must carry a name and a version") unless name && version

        into = registry_into(h)
        return into if into.is_a?(ServiceError)
        roles = registry_roles(h)
        return roles if roles.is_a?(ServiceError)

        RequestParams.new(into, roles).with_source(name, version)
      end

      # The registry body's optional `into` map: an object of provided →
      # target names, strict when present — a wrong-typed value is a
      # `422`, never a silent discard.
      private def self.registry_into(h : Hash(String, JSON::Any)) : Hash(String, String) | ServiceError
        return {} of String => String unless raw = h["into"]?
        map = raw.as_h?
        return ServiceError.new(422, "into must map provided names to target names") unless map

        into = {} of String => String
        map.each do |provided, target|
          t = target.as_s?
          return ServiceError.new(422, "into must map provided names to target names") unless t
          if invalid_target_name(t)
            return ServiceError.new(422,
              "Target name '#{t}' is invalid — must be lowercase alphanumeric (a-z, 0-9, -), " \
              "start with a letter, and never start with '_'")
          end
          into[provided] = t
        end
        into
      end

      # The registry body's optional `roles` array: strict when present —
      # a non-array, or an array with a non-string entry, is a `422`. The
      # upload path's query grammar refuses the same shapes.
      private def self.registry_roles(h : Hash(String, JSON::Any)) : Array(String) | ServiceError
        return [] of String unless raw = h["roles"]?
        entries = raw.as_a?
        return ServiceError.new(422, "roles must be an array of role names") unless entries

        roles = [] of String
        entries.each do |entry|
          role = entry.as_s?
          return ServiceError.new(422, "roles must be an array of role names") unless role
          roles << role
        end
        roles
      end

      # The live-domain name grammar, shared with `Domain::Publish` and
      # the portable import route: lowercase alphanumeric + dashes, no
      # `_` prefix (reserved for drafts).
      private def self.invalid_target_name(name : String) : Bool
        return true if name.starts_with?('_')
        !name.matches?(/^[a-z][a-z0-9\-]*$/)
      end

      # Reads the spooled archive. A parse failure is a `ServiceError`
      # with the reader's message (checksum verification included — the
      # spooled bytes are a built package).
      private def self.read_envelope(path : String) : Archive::Envelope | ServiceError
        begin
          Archive.read(path)
        rescue ex : Error
          ServiceError.new(422, "Unreadable package: #{ex.message}")
        end
      end

      # The common preparation for the plan and install routes: the body
      # is either a JSON `{name, version}` (registry source — fetch,
      # verify sha256 and signature) or the archive itself (spool,
      # verify the `signature` parameter, zip check). Returns the parsed
      # envelope, the request params (query for uploads, JSON body for
      # the registry), and the temp path the caller deletes.
      private def self.prepare_archive(env) : Prepared | ServiceError
        fetched = if env.request.headers["Content-Type"]?.try(&.starts_with?("application/json"))
                    fetch_registry_archive(env)
                  else
                    spool_upload_archive(env)
                  end
        return fetched if fetched.is_a?(ServiceError)

        path, params = fetched
        finalize_prepared(path, params)
      end

      # The registry (JSON body) branch of `prepare_archive`: refuse a query
      # `into`/`roles`, read the body params, and fetch the named package.
      # Returns the spooled path and the request params, or a `ServiceError`.
      private def self.fetch_registry_archive(env) : Tuple(String, RequestParams) | ServiceError
        if refused = json_query_options_refusal(env)
          return refused
        end

        params = registry_params(env)
        return params if params.is_a?(ServiceError)

        # registry_params always attaches the source; the nil branch is
        # unreachable but the compiler cannot see it.
        source = params.registry_source
        return ServiceError.new(422, "The JSON body must carry a name and a version") unless source

        begin
          path = Registry.fetch_package(source[:name], source[:version])
        rescue ex : Registry::Error
          return ServiceError.new(ex.status, ex.message || "The registry request failed")
        end
        {path, params}
      end

      # The upload branch of `prepare_archive`: spool the archive body,
      # verify the `signature` parameter, and read the query params. Returns
      # the spooled path and the request params, or a `ServiceError` (the
      # temp file is deleted on every refusal).
      private def self.spool_upload_archive(env) : Tuple(String, RequestParams) | ServiceError
        spooled = spool_upload(env)
        return spooled if spooled.is_a?(ServiceError)
        path = spooled.path

        if gate_error = verify_signature(env, path)
          File.delete?(path)
          return gate_error
        end

        params = request_params(env)
        if params.is_a?(ServiceError)
          File.delete?(path)
          return params
        end
        {path, params}
      end

      # The shared tail of `prepare_archive`: check the zip shape, read the
      # envelope, and build the `Prepared`. Deletes the temp file on every
      # refusal and on an exception.
      private def self.finalize_prepared(path : String, params : RequestParams) : Prepared | ServiceError
        envelope : (Archive::Envelope | ServiceError)? = nil
        begin
          unless Archive.zip?(path)
            File.delete?(path)
            return ServiceError.new(422, "Package must be a .facet-pkg (zip) archive")
          end
          envelope = read_envelope(path)
          if envelope.is_a?(ServiceError)
            File.delete?(path)
            return envelope
          end
          Prepared.new(path: path, envelope: envelope, params: params)
        rescue ex
          envelope.close if envelope.is_a?(Archive::Envelope)
          File.delete?(path)
          raise ex
        end
      end

      # The upgrade's archive: the body is either a JSON `{name,
      # version}` (registry source — fetch, verify sha256 and signature;
      # the body's `name` must match the route's) or the archive itself
      # (spool, verify the `signature` parameter). Both land on the zip
      # check, the parse, the package-name match against the route, and
      # the temp path the caller deletes. The registry download runs no
      # detached-signature gate of its own — the fetch already verified
      # the archive's sha256 and signature server-side.
      private def self.prepare_upgrade_archive(env, name : String) : UpgradePrepared | ServiceError
        envelope : (Archive::Envelope | ServiceError)? = nil
        if env.request.headers["Content-Type"]?.try(&.starts_with?("application/json"))
          fetched = fetch_registry_upgrade(env, name)
          return fetched if fetched.is_a?(ServiceError)
          path = fetched
        else
          spooled = spool_upload(env)
          return spooled if spooled.is_a?(ServiceError)
          path = spooled.path

          if gate_error = verify_signature(env, path)
            File.delete?(path)
            return gate_error
          end
        end

        begin
          unless Archive.zip?(path)
            File.delete?(path)
            return ServiceError.new(422, "Package must be a .facet-pkg (zip) archive")
          end
          envelope = read_envelope(path)
          if envelope.is_a?(ServiceError)
            File.delete?(path)
            return envelope
          end
          unless envelope.manifest.name == name
            envelope.close
            File.delete?(path)
            return ServiceError.new(422,
              "The archive holds package '#{envelope.manifest.name}', not '#{name}'")
          end
          UpgradePrepared.new(path: path, envelope: envelope)
        rescue ex
          envelope.close if envelope.is_a?(Archive::Envelope)
          File.delete?(path)
          raise ex
        end
      end

      # The upgrade's registry JSON source: parses `{name, version}` and
      # refuses a body naming another package, then downloads the release
      # to a temp file (sha256 + detached signature verified in the
      # fetch). Raises nothing — every refusal is a `ServiceError`.
      private def self.fetch_registry_upgrade(env, name : String) : String | ServiceError
        params = registry_params(env)
        return params if params.is_a?(ServiceError)

        source = params.registry_source
        return ServiceError.new(422, "The JSON body must carry a name and a version") unless source
        if source[:name] != name
          return ServiceError.new(422, "The JSON body names package '#{source[:name]}', not '#{name}'")
        end

        begin
          Registry.fetch_package(source[:name], source[:version])
        rescue ex : Registry::Error
          ServiceError.new(ex.status, ex.message || "The registry request failed")
        end
      end

      # Spools the request body to a temp file. `413` when the upload
      # exceeds `packages.max_bytes` — the package concern's own cap, so
      # a registry of large packages never lifts the artifact cap.
      # The cap is checked per chunk, before the whole body ever sits in
      # memory.
      #
      # Once the cap is crossed the body is drained and discarded up to a
      # hard ceiling before the 413 is written. Answering while the
      # client is still writing makes the edge (Caddy) see a half-read
      # upstream exchange and report 502 instead of relaying the 413 —
      # the drain keeps the status reliable. A body past the hard ceiling
      # is not drained: the connection closes and the caller reads a
      # transport error, which is the correct signal for an upload far
      # past the cap.
      private def self.spool_upload(env) : Spooled | ServiceError
        max_bytes = Config.instance.packages.max_bytes
        hard_ceiling = max_bytes * 2

        io = env.request.body
        return ServiceError.new(422, "Package install requires a request body") if io.nil?
        body = io

        path = File.tempname("facet-package-upload")
        begin
          spooled = spool_body(body, path, max_bytes, hard_ceiling)
          # The spooled bytes die with the request unless the caller took
          # ownership (the Spooled result): both cap refusals and any
          # mid-spool failure delete the temp file.
          File.delete?(path) unless spooled.is_a?(Spooled)
          spooled
        rescue ex
          File.delete?(path)
          raise ex
        end
      end

      # The per-chunk spool loop behind `spool_upload`. `413` once the
      # body passes `max_bytes` — past the hard ceiling without draining,
      # otherwise after the drain (the caller deletes the spooled file on
      # both refusals, and on any exception the spool raises).
      private def self.spool_body(body : IO, path : String, max_bytes : Int64, hard_ceiling : Int64) : Spooled | ServiceError
        total = 0_i64
        over_cap = false
        File.open(path, "wb") do |f|
          buf = Bytes.new(65_536)
          loop do
            read = body.read(buf)
            break if read == 0
            total += read
            if total > max_bytes
              over_cap = true
              return ServiceError.new(413, "Upload exceeds the maximum allowed size (#{max_bytes} bytes)") if total > hard_ceiling
              next
            end
            f.write(buf[0, read])
          end
        end

        if over_cap
          return ServiceError.new(413, "Upload exceeds the maximum allowed size (#{max_bytes} bytes)")
        end

        Spooled.new(path: path, size: total)
      end

      private record Spooled, path : String, size : Int64
      private record RequestParams, into : Hash(String, String), roles : Array(String), registry_source : {name: String, version: String}? = nil do
        def with_source(name : String, version : String) : RequestParams
          RequestParams.new(into, roles, {name: name, version: version})
        end
      end
      private record Prepared,
        path : String,
        envelope : Archive::Envelope,
        params : RequestParams
      private record UpgradePrepared, path : String, envelope : Archive::Envelope

      # ── Response and payload shapes ─────────────────────────────────

      # The plan response: the manifest identity (the dialog header), the
      # domain pairs with their default targets, the doctypes, the
      # templates, the offered suggested roles (the caller ticks a
      # subset), the apps, and the seed row count. The `facet` range and
      # the required domains ride along — the marketplace detail view
      # renders them as the package's requirements — with this build's
      # own `FACET_VERSION` so the view can say "You run 0.2.7."
      # beside the range.
      private def self.plan_body(envelope : Archive::Envelope, plan : Install::Plan) : JSON::Any
        manifest = envelope.manifest
        JSON.parse({
          manifest: {
            name:      manifest.name,
            version:   manifest.version,
            title:     manifest.title,
            publisher: manifest.publisher,
          },
          domains:          plan.domains,
          doctypes:         plan.doctypes,
          role_templates:   plan.role_templates,
          offered_roles:    envelope.roles.map(&.name).sort!,
          apps:             plan.apps.map { |app| {slug: app.slug, rights: app.rights} },
          seed_documents:   plan.seed_documents,
          facet:            manifest.facet,
          facet_version:    FACET_VERSION,
          requires_domains: manifest.requires_domains,
        }.to_json)
      end

      # The upgrade plan response: the version move, the drift list (the
      # customized surfaces the upgrade would skip or refuse), the seed
      # rows the kept definitions refuse, the template impact preview, and
      # the doctypes the release drops.
      private def self.upgrade_plan_body(plan : Upgrade::Plan) : JSON::Any
        JSON.parse({
          installed_version: plan.installed_version,
          target_version:    plan.target_version,
          domains:           plan.domains,
          doctypes:          plan.doctypes,
          role_templates:    plan.role_templates,
          apps:              plan.apps.map { |app| {slug: app.slug, rights: app.rights} },
          seed_documents:    plan.seed_documents,
          drift:             plan.drift.map { |d| {kind: d.kind, id: d.id, state: d.state} },
          seed_conflicts:    plan.seed_conflicts,
          template_impact:   plan.template_impact,
          removed_doctypes:  plan.removed_doctypes,
        }.to_json)
      end

      # The job payload: coordinates, identity references, and the
      # ownerless artifact id — never package content. The identity
      # fields let a failure notification name the package even when the
      # stored bytes never parsed.
      private def self.install_payload(
        auth : RBAC::AuthContext,
        artifact_id : String,
        manifest : Manifest,
        params : RequestParams,
      ) : JSON::Any
        payload = {
          "package_artifact_id" => JSON::Any.new(artifact_id),
          "package_name"        => JSON::Any.new(manifest.name),
          "package_version"     => JSON::Any.new(manifest.version),
          "into"                => JSON.parse(params.into.to_json),
          "roles"               => JSON.parse(params.roles.to_json),
          "account_id"          => JSON::Any.new(auth.account_id),
        } of String => JSON::Any

        append_caller(payload, auth)
        JSON.parse(payload.to_json)
      end

      private def self.upgrade_payload(
        auth : RBAC::AuthContext,
        artifact_id : String,
        manifest : Manifest,
        allow_partial : Bool,
      ) : JSON::Any
        payload = {
          "package_artifact_id" => JSON::Any.new(artifact_id),
          "package_name"        => JSON::Any.new(manifest.name),
          "package_version"     => JSON::Any.new(manifest.version),
          "allow_partial"       => JSON::Any.new(allow_partial),
          "account_id"          => JSON::Any.new(auth.account_id),
        } of String => JSON::Any

        append_caller(payload, auth)
        JSON.parse(payload.to_json)
      end

      private def self.uninstall_payload(auth : RBAC::AuthContext, name : String) : JSON::Any
        payload = {
          "package_name" => JSON::Any.new(name),
          "account_id"   => JSON::Any.new(auth.account_id),
        } of String => JSON::Any

        append_caller(payload, auth)
        JSON.parse(payload.to_json)
      end

      # The caller identity references the job rebuilds its authorization
      # context from at execution time.
      private def self.append_caller(payload : Hash(String, JSON::Any), auth : RBAC::AuthContext) : Nil
        if role_reference = ImportExport::CallerContext.role_reference(auth)
          payload["role_id"] = JSON::Any.new(role_reference)
        end
        if app_id = auth.app_id
          payload["app_id"] = JSON::Any.new(app_id)
        end
        if key_id = auth.api_key_id
          payload["api_key_id"] = JSON::Any.new(key_id)
        end
      end

      # ── Shared internals ────────────────────────────────────────────

      # The requester-scoping gate: the job row must exist, its kind must
      # be one of the concern's kinds, and its `account_id` must match
      # the caller. Every mismatch is a `nil` — the caller renders the
      # non-disclosing `404`.
      private def self.requester_payload(db : DB::Connection, env, job_id : String) : Jobs::Job?
        job = Jobs::Queries.find(db, job_id)
        return nil unless job
        return nil unless STATUS_JOB_KINDS.includes?(job.kind)
        return nil unless job.payload.as_h?.try(&.["account_id"]?.try(&.as_s?)) == HTTP::Helpers.auth_context(env).account_id

        job
      end

      # Enqueues through the jobs manager when the subsystem is up (the
      # manager inserts the row and wakes the running worker when one
      # exists) and falls back to a direct row insert in enqueue-only
      # mode — in test contexts without a manager the job row must still
      # exist, because the status route reads it. `max_attempts: 1`: a
      # job runs once, the caller fixes the input and submits again.
      private def self.enqueue_job(kind : String, payload : JSON::Any) : String
        lease_ttl_s = Config.instance.jobs.long_lease_ttl_s

        if mgr = Jobs::Manager.instance
          mgr.enqueue(kind, payload,
            max_attempts: 1,
            backoff: [] of Int32,
            lease_ttl_s: lease_ttl_s,
          )
        else
          Database.with_db do |db|
            id = Util::ScriptHelpers.ulid
            Jobs::Queries.insert(
              db, id, kind, payload,
              max_attempts: 1,
              backoff: [] of Int32,
              lease_ttl_s: lease_ttl_s,
            )
            id
          end
        end
      end

      private def self.error(env, status : Int32, message : String) : String
        Facet::HTTP::Helpers.error_response(env, status, message)
      end
    end
  end
end
