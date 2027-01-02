# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "kemal"
require "base64"
require "../database"
require "../config"
require "../mutation/client"
require "../event"
require "../http/helpers"
require "../http/caching"
require "../app/discovery_cache"
require "../fiber_state"
require "../assistant/access"
require "../assistant/app/gate"
require "../system_settings"
require "../util/client_ip"
require "../util/time_helper"
require "./policy"
require "./credential_revocation"
require "./service_accounts"
require "./oidc/providers"

module Facet
  module IAM
    # HTTP routes for the IAM subsystem.
    #
    # All routes are under `/Api/iam`. State-changing requests require an
    # `X-Requested-With` header (CSRF defense for cookie auth) — enforced by
    # `HTTP::Helpers.require_csrf` with the API-key-bearer bypass. A rejected
    # request answers `403` with the shared JSON error body.
    module Routes
      # Maximum failed `old_password` attempts at `/Api/iam/change-password`
      # before the account is throttled (429). Matches the login-challenge
      # limiter (5 attempts, 5-minute window).
      MAX_CHANGE_PASSWORD_ATTEMPTS = 5

      # Confirmation fields accepted on MFA management routes. A caller must
      # supply the account's current password or a code from the active MFA
      # enrollment (TOTP or single-use backup code).
      CONFIRM_PASSWORD_FIELDS = ["password", "current_password", "old_password", "confirm_password"]
      CONFIRM_MFA_FIELDS      = ["mfa_code", "current_code", "totp_code", "otp", "confirmation_code", "backup_code"]

      # A browser session minted within this window counts as a recent
      # authentication for the MFA management routes: the login that minted
      # it proved the password. `setup` and `verify` accept such a session in
      # place of a password or MFA confirmation, so the `preferred`-mode
      # enrollment prompt right after a login does not ask for the password
      # again. Matches the enroll-token TTL (`EnrollToken::ENROLL_TTL`).
      MFA_FRESH_SESSION_WINDOW_S = 300

      # The refusal for a service account on the self-service key routes:
      # a leaked key must not mint new keys, and there is no password-change
      # flow to bulk-revoke a service account's keys.
      SERVICE_ACCOUNT_SELF_SERVICE_REFUSAL = "Service accounts cannot manage their own API keys — an operator manages them from the account page"

      # Registers all IAM routes on the Kemal router. Grouped by concern —
      # one private method per group, each holding only the route
      # declarations. Each route block calls one `handle_*` method that
      # holds the endpoint body.
      def self.register : Nil
        register_session_routes
        register_profile_routes
        register_api_key_routes
        register_account_admin_routes
        register_service_account_routes
        register_role_template_routes
        register_mfa_routes
        register_password_routes
        register_session_admin_routes
        register_account_session_routes
      end

      # ── Login / challenge / refresh / logout ────────────────────────────

      private def self.register_session_routes : Nil
        post "/Api/iam/login" do |env|
          handle_login(env)
        end
        post "/Api/iam/challenge" do |env|
          handle_challenge(env)
        end
        post "/Api/iam/refresh" do |env|
          handle_refresh(env)
        end
        post "/Api/iam/logout" do |env|
          handle_logout(env)
        end
      end

      # ── POST /Api/iam/login ───────────────────────────────────────────
      private def self.handle_login(env) : Nil
        body = guard(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return
        email = require_field(env, parsed, "email") || return
        password = require_field(env, parsed, "password") || return
        cookie = parsed["cookie"]?.try(&.as_bool?) != false
        role = parsed["role"]?.try(&.as_s?)

        result = Database.with_db do |db|
          Facet::IAM::Login.call(
            db,
            email: email,
            password: password,
            cookie: cookie,
            role: role,
            ip: Facet::Util::ClientIp.resolve(env.request.headers, env.request.remote_address, Facet::Config.instance.trusted_proxies),
            user_agent: env.request.headers["User-Agent"]?,
          )
        end
        Event::Publisher.flush

        case result
        in Facet::IAM::Login::TokensEmitted
          emit_http_response(env, result.result, cookie)
        in Facet::IAM::Login::MFARequired
          Facet::HTTP::Helpers.write_json(env, 200, {mfa: true, challenge_id: result.challenge_id, type: "totp"})
        in Facet::IAM::Login::EnrollmentRequired
          enforcement = Database.with_db do |db|
            Facet::IAM::Policy.mfa_enforcement(db)
          end
          Facet::HTTP::Helpers.write_json(env, 200, {mfa_enroll_required: true, enroll_token: result.enroll_token,
                                                     secret: result.secret, otpauth_uri: result.otpauth_uri,
                                                     mfa_enforcement: enforcement})
        in Facet::IAM::Login::PasswordChangeRequired
          Facet::HTTP::Helpers.write_json(env, 200, {must_change_password: true, change_token: result.change_token})
        in Facet::ServiceError
          Facet::HTTP::Helpers.write_service_error(env, result)
        end
      end

      # ── POST /Api/iam/challenge ───────────────────────────────────────
      private def self.handle_challenge(env) : Nil
        body = guard(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return
        challenge_id = require_field(env, parsed, "challenge_id") || return
        code = require_field(env, parsed, "result") || return
        method = parsed["method"]?.try(&.as_s?) || "totp"
        unless method == "totp" || method == "backup_code"
          return Facet::HTTP::Helpers.error_response(env, 422, "Unknown challenge method")
        end

        result = Database.with_db do |db|
          Facet::IAM::Challenge.call(db, challenge_id, code, method)
        end
        Event::Publisher.flush

        case result
        in Facet::IAM::Challenge::TokensEmitted
          emit_http_response(env, result.result, result.result.cookie)
        in Facet::ServiceError
          Facet::HTTP::Helpers.write_service_error(env, result)
        end
      end

      # ── POST /Api/iam/refresh ────────────────────────────────────────
      private def self.handle_refresh(env) : Nil
        body = guard(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return

        # Get the refresh token from body or cookie
        refresh_token = parsed["refresh_token"]?.try(&.as_s?) ||
                        env.request.cookies["refresh_token"]?.try(&.value)
        if refresh_token.nil? || refresh_token.empty?
          return Facet::HTTP::Helpers.error_response(env, 401, "Missing refresh token")
        end

        role = parsed["role"]?.try(&.as_s?)
        cookie = parsed["cookie"]?.try(&.as_bool?) != false

        # A refresh issued by the frontend server during SSR carries the server's
        # socket address and Node User-Agent, not the account's device. Preserve
        # the session metadata already stored at login.
        ip : String? = nil
        user_agent : String? = nil
        unless env.request.headers["X-Facet-SSR-Refresh"]? == "1"
          ip = Facet::Util::ClientIp.resolve(env.request.headers, env.request.remote_address, Facet::Config.instance.trusted_proxies)
          user_agent = env.request.headers["User-Agent"]?
        end

        result = Database.with_db do |db|
          Facet::IAM::Refresh.call(
            db,
            refresh_token: refresh_token,
            role: role,
            cookie: cookie,
            ip: ip,
            user_agent: user_agent,
          )
        end
        Event::Publisher.flush

        case result
        in Facet::IAM::Refresh::TokensEmitted
          emit_http_response(env, result.result, cookie)
        in Facet::ServiceError
          Facet::HTTP::Helpers.write_service_error(env, result)
        end
      end

      # ── POST /Api/iam/logout ────────────────────────────────────────
      private def self.handle_logout(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        # Extract session_id from the access token cookie or Authorization header
        session_id = extract_session_id(env)

        if session_id
          Database.with_db { |db| Facet::IAM::Logout.call(db, session_id) }
        end
        Event::Publisher.flush

        # Clear cookies
        env.response.cookies << ::HTTP::Cookie.new("auth_token", "", path: "/", expires: Time.utc(2000, 1, 1))
        env.response.cookies << ::HTTP::Cookie.new("refresh_token", "", path: "/", expires: Time.utc(2000, 1, 1))

        Facet::HTTP::Helpers.write_json(env, 200, {ok: true})
      end

      # ── Profile reads (me, apps, SSO providers) ─────────────────────────

      private def self.register_profile_routes : Nil
        get "/Api/iam/me" do |env|
          handle_me(env)
        end
        get "/Api/iam/apps" do |env|
          handle_apps(env)
        end
        get "/Api/iam/apps/:slug/discovery" do |env|
          handle_app_discovery(env)
        end
        get "/Api/iam/oidc/providers" do |env|
          handle_oidc_providers(env)
        end
      end

      # ── GET /Api/iam/me ─────────────────────────────────────────
      #
      # Returns the authenticated account's profile, token expiration,
      # permission manifest, and assistant availability. Used by the
      # frontend's universal layout load to build the sidebar nav model
      # (filtered by RBAC) and to gate the assistant dock on real data.
      #
      # The permission manifest follows the credential. A session caller
      # gets the active role's manifest. An app-scoped caller — an app
      # token (`typ: "app"`) or an app-owned API key — gets the effective
      # scope instead (`AuthContext#app_grant`, the grant ∩ role
      # intersection `AuthHandler` resolves per request): from the app's
      # perspective, a document its grant does not name does not exist, so
      # the manifest lists only the granted doctypes, with the
      # `{key}.except.{action}` carve-outs folded per key. The `assistant`
      # block for an app-scoped caller is the AND of the role's
      # `assistant_access` and the app's own `assistant_enabled` flag — the
      # same gate `Assistant::App::Gate` applies on the conversation create
      # route.
      #
      # The identity comes from the request's auth context, so both
      # authentication channels answer: a browser session (JWT cookie or
      # Bearer) and a static API key (`Bearer fct_…`, B-136). A session
      # caller also gets `expires_at` (the access token's `exp` claim); a
      # key caller has no token to expire, so the field reads null. The
      # `channel` field names the channel that served the request:
      # `"api"` for a key-authenticated (or otherwise machine-scoped)
      # principal, `"session"` for a plain browser session.
      #
      # Protected by AuthHandler — a 401 is returned automatically if the
      # access token is missing or invalid.
      private def self.handle_me(env) : Nil
        caller = require_caller(env) || return
        account_id = caller[:account_id]

        result = Database.with_db(:read_only) do |db|
          account = Facet::IAM::Helpers.find_account_by_id(db, account_id)
          if account.nil?
            nil
          else
            # The wire `active_role` is the qualified role reference
            # (`iam.Roles.admin`): the refresh response, the role-switch
            # request, and `find_role_content` all speak that form. Prefer
            # the access token's `role` claim — the exact reference the
            # login minted. A key caller carries no token, so the reference
            # is recovered from the account's assignment (see
            # `resolve_active_role_ref`).
            active_role = caller[:token_role] ||
                          resolve_active_role_ref(db, account[:roles], caller[:role_name])
            expires_at = extract_expires_at(env)
            role_content = active_role ? Facet::IAM::Helpers.find_role_content(db, active_role) : nil
            manifest = me_manifest(role_content, caller[:context].app_grant)
            # The active role's field-tag visibility set (B-176). Loaded from
            # the same content the manifest just consumed — no extra query.
            visible_tags = Facet::IAM::Helpers.build_visible_tags(role_content)
            core_settings = Facet::Settings::Service.get(db, account_id, Facet::Settings::CORE_APP)
            # Asymmetric by design: `access` rides the one active role (the
            # content is already loaded for the manifest — one role query),
            # while `token_budget` stays the account-wide MAX over held
            # roles (`Assistant::Access`). A missing role projection fails
            # closed.
            assistant_access = me_assistant_access(db, role_content, caller[:context].app_id)
            assistant_budget = Facet::Assistant::Access.effective_budget(db, account_id)
            assistant_name = Facet::SystemSettings::AssistantView.display_name(db)
            # Whether an API key resolves (sealed settings slot, then the
            # file's `!env?` value). Independent of the role gate: `access`
            # asks what the role may open, `configured` asks whether the
            # installation has a provider at all. `false` keeps the dock
            # visible but disables conversation creation client-side.
            assistant_configured = Facet::SystemSettings::AssistantView.configured?(db)
            # The active role's connectivity list — the same array the
            # assistant gate reads. The frontend hides the affordances the
            # channels govern (Settings → API keys, the assistant dock is
            # already gated on `assistant.access`). A missing role reads as
            # an empty list.
            connectivity = role_content.try(&.["connectivity"]?.try(&.as_a?).try(&.compact_map(&.as_s?))) || [] of String
            # Whether the marketplace-package concern exists on this
            # instance — a non-empty `packages.registry_url`. The frontend
            # hides the Configure packages section and refuses its route
            # guard when the flag reads false; the package routes answer
            # `404` on the same condition. Instance-static, so no role
            # query rides along.
            packages_enabled = !Facet::Config.instance.packages.registry_url.empty?
            mfa_enforcement = Facet::IAM::Policy.mfa_enforcement(db)
            mfa_type = Facet::IAM::Policy.mfa_type(db)
            {
              account:      account,
              expires_at:   expires_at,
              permissions:  manifest[:permissions],
              scopes:       manifest[:scopes],
              active_role:  active_role,
              settings:     core_settings,
              assistant:    {access: assistant_access, configured: assistant_configured, token_budget: assistant_budget, name: assistant_name},
              packages:     {enabled: packages_enabled},
              app_hosting:  Facet::Config.instance.app_hosting.to_json_value,
              connectivity: connectivity,
              enforcement:  mfa_enforcement,
              factor_type:  mfa_type,
              visible_tags: visible_tags,
              channel:      caller[:channel],
            }
          end
        end

        if result.nil?
          return Facet::HTTP::Helpers.error_response(env, 401, "Account not found")
        end

        response = {
          account: {
            id:              result[:account][:id],
            display_name:    result[:account][:display_name],
            email:           result[:account][:email],
            mfa_enabled:     result[:account][:mfa_enabled],
            mfa_enforcement: result[:enforcement],
            mfa_type:        result[:factor_type],
          },
          active_role:     result[:active_role],
          available_roles: result[:account][:roles],
          expires_at:      result[:expires_at],
          assistant:       result[:assistant],
          packages:        result[:packages],
          app_hosting:     result[:app_hosting],
          connectivity:    result[:connectivity],
          channel:         result[:channel],
        }
        if perms = result[:permissions]
          response = response.merge({permissions: perms})
        end
        if scopes = result[:scopes]
          response = response.merge({scopes: scopes})
        end
        if tags = result[:visible_tags]
          response = response.merge({visible_tags: tags})
        end
        response = response.merge({settings: result[:settings]})

        Facet::HTTP::Helpers.write_json(env, 200, response)
      end

      # The `/Api/iam/me` permission manifest follows the credential: an
      # app-scoped caller (an app token, an app-owned API key) reads the
      # resolved grant ∩ role — the app sees only the doctypes its grant
      # reaches, a document outside the grant does not exist for it — and
      # every other caller reads the active role's own manifest.
      private def self.me_manifest(
        role_content : JSON::Any?,
        app_grant : Facet::RBAC::EffectiveScope?,
      ) : NamedTuple(permissions: Hash(String, Array(String))?, scopes: Hash(String, Hash(String, Array(String)))?)
        return Facet::IAM::Helpers.build_effective_manifest(app_grant) if app_grant
        role_content ? Facet::IAM::Helpers.build_permission_manifest(role_content) : {permissions: nil, scopes: nil}
      end

      # The `/Api/iam/me` assistant availability. The role flag decides for
      # every caller; an app-scoped caller answers to the app's own
      # `assistant_enabled` flag too — the same AND
      # `Assistant::App::Gate.allowed?` applies on the conversation create
      # route. The token already names the app, so only the flag remains; a
      # missing app row fails closed.
      private def self.me_assistant_access(
        db : DB::Connection,
        role_content : JSON::Any?,
        app_id : String?,
      ) : Bool
        access = role_content ? Facet::Assistant::Access.role_enabled?(role_content) : false
        return false if app_id && !access
        return access unless app_id

        app_content = Facet::Assistant::App::Gate.load_app(db, app_id)
        app_content.try(&.["assistant_enabled"]?).try(&.as_bool?) == true
      end

      # ── GET /Api/iam/apps ───────────────────────────────────────────
      #
      # Returns the `app.App` registrations for the dashboard launcher list.
      # Every active app is listed (`AppLauncher.launcher_apps`) — client
      # type does not filter, and `no_launcher` hides a headless
      # registration. `usable` is false when the active role does not
      # satisfy every required grant action. The dashboard shows that card
      # in a disabled state with a notice.
      #
      # AuthHandler-protected: a 401 is returned automatically if the
      # access token is missing or invalid.
      private def self.handle_apps(env) : Nil
        Facet::HTTP::Helpers.require_account(env) || return
        active_role = Facet::HTTP::Helpers.require_role(env) || return

        # `require_role` returns the role content name (the JWT claim's
        # bare segment, e.g. `admin`); the launcher resolves the role
        # projection by its qualified id — the same re-qualification the
        # discovery route's `principal_role_ref` applies.
        apps = Database.with_db(:read_only) do |db|
          Facet::IAM::AppLauncher.launcher_apps(db, "iam.Roles.#{active_role}")
        end

        payload = apps.map do |a|
          entry = {
            id:           a.id,
            slug:         a.slug,
            display_name: a.display_name,
            usable:       a.usable,
          }
          desc = a.description
          desc.nil? ? entry : entry.merge({description: desc})
        end

        Facet::HTTP::Helpers.write_json(env, 200, payload)
      end

      # ── GET /Api/iam/apps/:slug/discovery ───────────────────────────────
      #
      # The app's data cross-section: the effective manifest (grant ∩ role),
      # the declared grants with their per-role activity, and the doctype
      # definitions the effective scope reaches, field-masked to the role's
      # visible tags. An agent calls it at build time with a user
      # credential; the app calls it at run time with its own credential —
      # for the same role the two answers are byte-identical.
      #
      # The gate is the launcher predicate (plan D1): a caller that can open
      # the app can discover it — no `read` right on `app.App` is needed.
      # An unknown slug, a non-active app, and an app the role cannot open
      # all answer the same `404` (D4, non-disclosing). An app-scoped
      # caller (an app token, an app-owned API key) may only ask for its
      # own app — another slug answers `404` (D5) — and `?role=` answers
      # `422` because the credential pins the role (D5). `?role=` for
      # everyone else must name an assigned role, else `422` (D3).
      #
      # The payload is a pure function of `(app, role)`, so the bytes come
      # from `App::DiscoveryCache` (invalidated by the app, role, and
      # doctype fanouts, bounded by `cache.staleness_ttl_s`). The gate runs
      # **before** the ETag comparison — a role that lost access gets `404`,
      # never `304`. A hit answers `200` with a strong ETag computed from
      # the body, `Cache-Control: private, no-cache` (the answer depends on
      # the credential), and `Vary: Authorization, Cookie`; a matching
      # `If-None-Match` answers `304` with no body.
      private def self.handle_app_discovery(env) : Nil
        caller = require_caller(env) || return
        slug = Facet::HTTP::Helpers.require_path_param(env, "slug") || return
        requested_role = env.params.query["role"]?
        context = caller[:context]

        targets = if app_id_ctx = context.app_id
                    app_scoped_targets(env, app_id_ctx, principal_role_ref(context), slug, requested_role)
                  else
                    user_targets(env, caller, slug, requested_role)
                  end
        return if targets.nil?
        app_id, role_ref = targets

        # The gate and the build are one cache step: a refused caller (the
        # role cannot open the app, the app is not active, the scope is
        # empty) answers 404 from a cached non-usable entry, and the
        # gate-before-ETag rule holds — the comparison below only runs once
        # a usable entry came back. The rebuild runs on the primary: a
        # change notification publishes once the write commits, so a
        # rebuild against a lagging replica could cache the old payload and
        # pin it behind a 304 until the staleness timeout.
        entry = Facet::App::DiscoveryCache.fetch(app_id, role_ref) do
          Database.with_db(:read_write) do |db|
            Facet::App::DiscoveryCache.build_entry(db, app_id, role_ref)
          end
        end
        return discovery_not_found(env) unless entry.usable

        write_discovery_response(env, entry)
      end

      # The qualified role reference of a real principal — the same form
      # `find_role_content` and the cache key speak. Only called for
      # principals that carry an app id, which are always Real.
      private def self.principal_role_ref(context : Facet::RBAC::AuthContext) : String
        principal = context.principal.as(Facet::RBAC::Principal::Real)
        "iam.Roles.#{principal.active_role.role_id}"
      end

      # Resolves the discovery targets for an app-scoped caller (D5): the
      # role is pinned by the credential, `?role=` is refused, and the slug
      # must name the credential's own app. Writes the error response and
      # returns nil on refusal.
      private def self.app_scoped_targets(
        env,
        app_id : String,
        role_ref : String,
        slug : String,
        requested_role : String?,
      ) : {String, String}?
        unless requested_role.nil?
          Facet::HTTP::Helpers.error_response(env, 422, "Role not assignable to an app credential")
          return nil
        end

        row = Database.with_db(:read_only) do |db|
          db.query_one?(<<-SQL, app_id, as: JSON::Any)
            SELECT content FROM projections
            WHERE id = $1 AND domain = 'app' AND doc_type = 'App' AND deleted_at IS NULL
          SQL
        end
        if row.nil? || row.as_h["slug"]?.try(&.as_s?) != slug
          discovery_not_found(env)
          return nil
        end
        {app_id, role_ref}
      end

      # Resolves the discovery targets for a user caller (D3): the active
      # role, or `?role=` out of the account's assigned roles — the
      # assignment check is per account, so it runs on every request,
      # outside the cache. Then loads the app by slug with the launcher's
      # active-only rule. Writes the error response and returns nil on
      # refusal.
      private def self.user_targets(
        env,
        caller : NamedTuple(account_id: String, role_name: String, channel: String, token_role: String?, context: Facet::RBAC::AuthContext),
        slug : String,
        requested_role : String?,
      ) : {String, String}?
        role_ref = Database.with_db(:read_only) do |db|
          account = Facet::IAM::Helpers.find_account_by_id(db, caller[:account_id])
          next nil if account.nil?

          if requested_role
            next nil unless account[:roles].includes?(requested_role)
            # An assigned role must also resolve to a live projection — a
            # role deleted after assignment answers the same 422, the shape
            # `Refresh` enforces at role switch. The check stays outside the
            # cache: it reads the account's own row, one projection read.
            next nil if Facet::IAM::Helpers.find_role_content(db, requested_role).nil?
            requested_role
          else
            active_role = caller[:token_role] ||
                          resolve_active_role_ref(db, account[:roles], caller[:role_name])
            next nil if active_role.nil?
            active_role
          end
        end
        if role_ref.nil?
          Facet::HTTP::Helpers.error_response(env, 422, "Role not assigned")
          return nil
        end

        app_row = Database.with_db(:read_only) do |db|
          Facet::IAM::AppLauncher.find_active_by_slug(db, slug)
        end
        if app_row.nil?
          discovery_not_found(env)
          return nil
        end
        {app_row[0], role_ref}
      end

      # Writes the discovery answer with its revalidation headers. A
      # matching `If-None-Match` answers 304 with no body; the gate already
      # ran, so the ETag comparison can never resurrect a refused caller.
      private def self.write_discovery_response(env, entry : Facet::App::DiscoveryCache::Entry) : Nil
        tag = entry.etag
        env.response.headers["ETag"] = "\"#{tag}\""
        env.response.headers["Cache-Control"] = "private, no-cache"
        env.response.headers["Vary"] = "Authorization, Cookie"
        if Facet::HTTP::Caching.not_modified?(env, tag)
          env.response.status_code = 304
          return
        end
        Facet::HTTP::Helpers.write_json(env, 200, entry.body)
      end

      # The non-disclosing 404 every discovery refusal shares: unknown slug,
      # non-active app, an app the role cannot open, an empty effective
      # scope, an app-scoped caller asking for another app. The body names
      # nothing (plan D4) and carries `Cache-Control: no-store` like every
      # error, so a proxy never holds the refusal.
      private def self.discovery_not_found(env) : Nil
        Facet::HTTP::Helpers.error_response(env, 404, "Not found")
      end

      # ── GET /Api/iam/oidc/providers ────────────────────────────
      # Public: the login page fetches the SSO button list before any
      # session exists (exact entry in `AuthHandler::PUBLIC_ROUTES`).
      # The body carries the authentication mode next to the provider
      # list so one pre-auth read gates the whole page: under
      # `oidc_only` the password form and the reset link do not render.
      # Display names only — issuer, client id, and secret never leave
      # the server.
      private def self.handle_oidc_providers(env) : Nil
        result = Database.with_db(:read_only) do |db|
          {auth_mode: Facet::IAM::Policy.auth_mode(db), providers: Facet::IAM::OIDC::Providers.summaries(db)}
        end
        Facet::HTTP::Helpers.write_json(env, 200, result)
      end

      # ── API keys ───────────────────────────────────────────────────────

      private def self.register_api_key_routes : Nil
        post "/Api/iam/keys" do |env|
          handle_create_key(env)
        end
        get "/Api/iam/keys" do |env|
          handle_list_keys(env)
        end
        delete "/Api/iam/keys/:key_id" do |env|
          handle_delete_key(env)
        end
      end

      # ── POST /Api/iam/keys ─────────────────────────────────────────────
      #
      # Creates an API key for the caller. Self-service: the account id
      # comes from the auth context, never from the URL or body. The pair
      # {account, role} is fixed at creation — the role must already be
      # assigned to the caller. The raw key is returned exactly once.
      private def self.handle_create_key(env) : Nil
        body = guard(env) || return
        account_id = require_key_creation_account(env) || return
        return if refuse_service_account_self_service(env, account_id)
        caller_role = caller_stored_role_id(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return

        params = validate_key_params(env, parsed) || return

        result = create_key_result(account_id, params[:role], params[:name], params[:expires_at], caller_role)
        Event::Publisher.flush

        case result
        in Facet::ServiceError
          Facet::HTTP::Helpers.write_service_error(env, result)
        in Facet::IAM::ApiKey::Created
          Facet::HTTP::Helpers.write_json(env, 201, {
            id:             result.id,
            key:            result.key,
            display_prefix: result.display_prefix,
            expires_at:     result.expires_at,
          })
        end
      end

      # Validates the create-key payload. Writes the 422 error and returns
      # `nil` when validation fails. Returns the name, the role, and the
      # normalized expiry. The name and expiry rules live on
      # `ApiKey.name_error` / `ApiKey.expiry_error` so the CLI surface
      # (`keys:create`) refuses exactly the same values.
      private def self.validate_key_params(env, parsed : Hash(String, JSON::Any)) : NamedTuple(name: String, role: String, expires_at: String?)?
        name = validate_key_name(env, parsed) || return nil
        role = require_field(env, parsed, "role") || return nil
        expiry = validate_optional_expiry(env, parsed)
        return nil unless expiry[:valid]

        {name: name, role: role, expires_at: expiry[:value]}
      end

      # Validates the required `name` of a key create body. Writes the 422
      # error and returns `nil` on failure.
      private def self.validate_key_name(env, parsed : Hash(String, JSON::Any)) : String?
        name = require_field(env, parsed, "name") || return nil
        if message = Facet::IAM::ApiKey.name_error(name)
          Facet::HTTP::Helpers.error_response(env, 422, message)
          return nil
        end
        name
      end

      # Validates the optional `expires_at` of a key create body: normalized
      # to UTC RFC-3339 and checked as a future datetime. Writes the 422 error
      # and returns `valid: false` on failure.
      private def self.validate_optional_expiry(
        env,
        parsed : Hash(String, JSON::Any),
      ) : NamedTuple(valid: Bool, value: String?)
        raw_expires = parsed["expires_at"]?.try(&.as_s?)
        return {valid: true, value: nil} if raw_expires.nil?

        normalized = Facet::Util::TimeHelper.to_utc_rfc3339(raw_expires)
        if normalized.nil?
          Facet::HTTP::Helpers.error_response(env, 422,
            "'expires_at' is not a valid ISO-8601 datetime")
          return {valid: false, value: nil}
        end
        if message = Facet::IAM::ApiKey.expiry_error(normalized)
          Facet::HTTP::Helpers.error_response(env, 422, message)
          return {valid: false, value: nil}
        end
        {valid: true, value: normalized}
      end

      # Creates the key through the shared service (`ApiKey.issue`), which
      # returns the created key or the service error naming the real cause:
      # a role reference that is not qualified, a role the account does not
      # hold, a role that does not exist, or a role whose connectivity
      # excludes the `api` channel.
      private def self.create_key_result(account_id : String, role : String, name : String, expires_at : String?, restrict_to_role : String? = nil) : Facet::IAM::ApiKey::Created | Facet::ServiceError
        Database.with_db do |db|
          Facet::IAM::ApiKey.issue(db, account_id, role, name, expires_at, source: "http", restrict_to_role: restrict_to_role)
        end
      end

      # ── GET /Api/iam/keys ──────────────────────────────────────────────
      #
      # Lists the caller's keys. Never exposes the secret — only the
      # display prefix identifies a key.
      private def self.handle_list_keys(env) : Nil
        account_id = require_account_id(env) || return
        return if refuse_service_account_self_service(env, account_id)

        keys = Database.with_db(:read_only) do |db|
          Facet::IAM::ApiKey.list(db, account_id)
        end

        Facet::HTTP::Helpers.write_json(env, 200, keys.map do |row|
          {
            id:             row.id,
            name:           row.name,
            display_prefix: row.display_prefix,
            role_id:        row.role_id,
            created_at:     row.created_at.to_rfc3339,
            expires_at:     row.expires_at.try(&.to_rfc3339),
            last_used_at:   row.last_used_at.try(&.to_rfc3339),
            revoked_at:     row.revoked_at.try(&.to_rfc3339),
          }
        end)
      end

      # ── DELETE /Api/iam/keys/:id ───────────────────────────────────────
      #
      # Soft-revokes one of the caller's keys. Idempotent: a repeated
      # delete on an already-revoked key still returns 200. The caller
      # must own the key — a missing or foreign key is a non-disclosing
      # 404.
      private def self.handle_delete_key(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        account_id = require_account_id(env) || return
        return if refuse_service_account_self_service(env, account_id)
        key_id = Facet::HTTP::Helpers.require_path_param(env, "key_id") || return

        result = Database.with_db do |db|
          row = Facet::IAM::ApiKey.find_owned(db, account_id, key_id)
          unless row
            next nil
          end

          # Idempotent: a second delete on an already-revoked key is still
          # 200; only the first revoke writes the lifecycle event.
          revoked_now = Facet::IAM::ApiKey.revoke(db, account_id, key_id)
          if revoked_now
            Facet::IAM::Helpers.write_login_event(db, account_id, "api_key_revoked",
              "Name=#{row.name} Key=#{row.id}")
          end
          {revoked: revoked_now}
        end
        Event::Publisher.flush

        unless result
          return Facet::HTTP::Helpers.error_response(env, 404, "Not found")
        end

        Facet::HTTP::Helpers.write_json(env, 200, {ok: true})
      end

      # ── Service accounts and their operator-managed keys ──────────────

      private def self.register_service_account_routes : Nil
        post "/Api/iam/service-accounts" do |env|
          handle_create_service_account(env)
        end
        get "/Api/iam/accounts/:id/keys" do |env|
          handle_list_account_keys(env)
        end
        post "/Api/iam/accounts/:id/keys" do |env|
          handle_create_account_key(env)
        end
        delete "/Api/iam/accounts/:id/keys/:key_id" do |env|
          handle_delete_account_key(env)
        end
      end

      # ── POST /Api/iam/service-accounts ───────────────────────────────
      #
      # Operator action: create a standalone service account. The caller
      # assigns qualified role references; the account authority check
      # refuses any role above the caller level. Gate chain mirrors
      # `handle_invite`.
      private def self.handle_create_service_account(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        ac = authorize(env, "create", "iam.Account") || return
        Facet::HTTP::Helpers.require_browser_session_account(env) || return
        body = Facet::HTTP::Helpers.require_body(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return

        fields = parse_service_account_create_body(env, parsed) || return

        result = Database.with_db do |db|
          Facet::IAM::ServiceAccounts.create(db, fields[:id], fields[:name], fields[:roles], ac,
            organizational_unit: fields[:organizational_unit])
        end
        Event::Publisher.flush

        if result.is_a?(Facet::ServiceError)
          Facet::HTTP::Helpers.write_service_error(env, result)
          return
        end

        Facet::HTTP::Helpers.write_json(env, 201, {
          id:                  result.id,
          email:               result.email,
          name:                result.name,
          roles:               result.roles,
          default_role:        result.default_role,
          organizational_unit: result.organizational_unit,
        })
      end

      # Parses the service-account create body: required `id` / `name`, the
      # `roles` array, and the optional `organizational_unit`. Answers 422 on
      # the first invalid field and returns nil.
      private def self.parse_service_account_create_body(
        env,
        parsed : Hash(String, JSON::Any),
      ) : NamedTuple(id: String, name: String, roles: Array(String), organizational_unit: String?)?
        id = parsed["id"]?.try(&.as_s?)
        if id.nil? || id.strip.empty?
          Facet::HTTP::Helpers.error_response(env, 422, "Missing or blank 'id' field")
          return nil
        end

        name = parsed["name"]?.try(&.as_s?)
        if name.nil? || name.strip.empty?
          Facet::HTTP::Helpers.error_response(env, 422, "Missing or blank 'name' field")
          return nil
        end

        roles = parse_service_account_roles(env, parsed)
        return nil if roles.nil?

        ou = parse_optional_organizational_unit(env, parsed)
        return nil unless ou[:valid]

        {id: id.strip, name: name.strip, roles: roles, organizational_unit: ou[:value]}
      end

      # Parses the optional `organizational_unit` of the service-account
      # create body: nil when absent, null, or blank, else the trimmed path.
      private def self.parse_optional_organizational_unit(
        env,
        parsed : Hash(String, JSON::Any),
      ) : NamedTuple(valid: Bool, value: String?)
        raw = parsed["organizational_unit"]?
        return {valid: true, value: nil} if raw.nil? || raw.raw.nil?

        ou = raw.as_s?
        if ou.nil?
          Facet::HTTP::Helpers.error_response(env, 422, "'organizational_unit' must be a string")
          return {valid: false, value: nil}
        end
        trimmed = ou.strip
        {valid: true, value: trimmed.empty? ? nil : trimmed}
      end

      # Parses the `roles` array of the service-account create body: a
      # non-empty array of unique non-empty strings.
      private def self.parse_service_account_roles(
        env,
        parsed : Hash(String, JSON::Any),
      ) : Array(String)?
        raw = parsed["roles"]?
        if raw.nil?
          Facet::HTTP::Helpers.error_response(env, 422, "Missing 'roles' field")
          return nil
        end
        entries = raw.as_a?
        if entries.nil?
          Facet::HTTP::Helpers.error_response(env, 422, "'roles' must be an array of role references")
          return nil
        end
        if entries.empty?
          Facet::HTTP::Helpers.error_response(env, 422, "'roles' must not be empty")
          return nil
        end
        roles = [] of String
        entries.each do |entry|
          ref = entry.as_s?
          if ref.nil? || ref.strip.empty?
            Facet::HTTP::Helpers.error_response(env, 422, "'roles' entries must be non-empty strings")
            return nil
          end
          roles << ref
        end
        if roles.uniq.size != roles.size
          Facet::HTTP::Helpers.error_response(env, 422, "'roles' must not contain duplicate entries")
          return nil
        end
        roles
      end

      # ── GET /Api/iam/accounts/:id/keys ────────────────────────────────
      #
      # Operator read: list one service account's keys. Never exposes the
      # secret — only the display prefix identifies a key. A human account
      # answers 422 (self-service only); a target above the caller ceiling
      # answers 403.
      private def self.handle_list_account_keys(env) : Nil
        ac = authorize(env, "read", "iam.Account") || return
        Facet::HTTP::Helpers.require_browser_session_account(env) || return
        account_id = Facet::HTTP::Helpers.require_path_param(env, "id") || return

        result = Database.with_db(:read_only) do |db|
          target = Facet::IAM::ServiceAccounts.validate_key_target(db, account_id, ac)
          if target.is_a?(Facet::ServiceError)
            target
          else
            Facet::IAM::ApiKey.list(db, account_id)
          end
        end

        if result.is_a?(Facet::ServiceError)
          Facet::HTTP::Helpers.write_service_error(env, result)
          return
        end

        Facet::HTTP::Helpers.write_json(env, 200, result.map do |row|
          {
            id:             row.id,
            name:           row.name,
            display_prefix: row.display_prefix,
            role_id:        row.role_id,
            created_at:     row.created_at.to_rfc3339,
            expires_at:     row.expires_at.try(&.to_rfc3339),
            last_used_at:   row.last_used_at.try(&.to_rfc3339),
            revoked_at:     row.revoked_at.try(&.to_rfc3339),
          }
        end)
      end

      # ── POST /Api/iam/accounts/:id/keys ───────────────────────────────
      #
      # Operator action: issue an API key for a service account. No
      # auto-revoke: a standalone service account may hold several active
      # keys. The raw key is returned exactly once.
      private def self.handle_create_account_key(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        ac = authorize(env, "provision_credentials", "iam.Account") || return
        Facet::HTTP::Helpers.require_browser_session_account(env) || return
        account_id = Facet::HTTP::Helpers.require_path_param(env, "id") || return
        body = Facet::HTTP::Helpers.require_body(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return

        name = validate_key_name(env, parsed) || return
        expiry = validate_optional_expiry(env, parsed)
        return unless expiry[:valid]
        expires_at = expiry[:value]

        role_ref = parsed["role"]?.try(&.as_s?).try(&.strip)
        role_ref = nil if role_ref.try(&.empty?)

        result = Database.with_db do |db|
          Facet::IAM::ServiceAccounts.issue_key_for_account(
            db, account_id, name, role_ref, expires_at, ac)
        end
        Event::Publisher.flush

        if result.is_a?(Facet::ServiceError)
          Facet::HTTP::Helpers.write_service_error(env, result)
          return
        end

        Facet::HTTP::Helpers.write_json(env, 201, {
          id:             result.id,
          key:            result.key,
          display_prefix: result.display_prefix,
          expires_at:     result.expires_at,
          role_id:        result.role_id,
        })
      end

      # ── DELETE /Api/iam/accounts/:id/keys/:key_id ─────────────────────
      #
      # Operator action: revoke one key of a service account. Idempotent:
      # a repeated delete answers `revoked: false`. Ownership-gated: a key
      # of another account or an unknown key is a non-disclosing 404.
      private def self.handle_delete_account_key(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        ac = authorize(env, "provision_credentials", "iam.Account") || return
        Facet::HTTP::Helpers.require_browser_session_account(env) || return
        account_id = Facet::HTTP::Helpers.require_path_param(env, "id") || return
        key_id = Facet::HTTP::Helpers.require_path_param(env, "key_id") || return

        result = Database.with_db do |db|
          target = Facet::IAM::ServiceAccounts.validate_key_target(db, account_id, ac)
          if target.is_a?(Facet::ServiceError)
            target
          elsif row = Facet::IAM::ApiKey.find_owned(db, account_id, key_id)
            revoked_now = Facet::IAM::ApiKey.revoke(db, account_id, key_id)
            if revoked_now
              Facet::IAM::Helpers.write_login_event(db, account_id, "api_key_revoked",
                "Name=#{row.name} Key=#{row.id} By=#{ac.account_id}")
            end
            {revoked: revoked_now}
          else
            Facet::ServiceError.new(404, "Not found")
          end
        end
        Event::Publisher.flush

        if result.is_a?(Facet::ServiceError)
          Facet::HTTP::Helpers.write_service_error(env, result)
          return
        end

        Facet::HTTP::Helpers.write_json(env, 200, {revoked: result[:revoked]})
      end

      # ── Operator account administration ────────────────────────────────

      private def self.register_account_admin_routes : Nil
        post "/Api/iam/accounts/:id/temporary-password" do |env|
          handle_temporary_password(env)
        end
        post "/Api/iam/accounts/:id/invite" do |env|
          handle_invite(env)
        end
        get "/Api/iam/accounts/credential-states" do |env|
          handle_credential_states(env)
        end
      end

      # ── POST /Api/iam/accounts/:id/temporary-password ────────────────
      #
      # Operator action: generate a temporary password for an invited
      # account. The plaintext is returned exactly once — never stored,
      # emailed, or logged. Gate chain mirrors `mfa_disable`: CSRF check,
      # AuthHandler, `provision_credentials` on `iam.Account`, system
      # bypass rejected.
      private def self.handle_temporary_password(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        ac = authorize(env, "provision_credentials", "iam.Account") || return
        Facet::HTTP::Helpers.require_browser_session_account(env) || return
        account_id = Facet::HTTP::Helpers.require_path_param(env, "id") || return

        result = Database.with_db do |db|
          # The target-account authority ceiling is enforced inside the
          # credential transaction (under the target row lock) — see
          # `Invite.generate_temporary_password`.
          Facet::IAM::Invite.generate_temporary_password(db, account_id,
            set_by: ac.account_id, auth_context: ac)
        end
        Event::Publisher.flush

        case result
        in Facet::IAM::Invite::Generated
          Facet::HTTP::Helpers.write_json(env, 200, {temporary_password: result.password})
        in Facet::ServiceError
          Facet::HTTP::Helpers.write_service_error(env, result)
        end
      end

      # ── POST /Api/iam/accounts/:id/invite ────────────────────────────
      #
      # Operator action: email a single-use invite link. A second invite
      # replaces the pending link, so the previous email dies. Gate chain
      # mirrors `mfa_disable`.
      private def self.handle_invite(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        ac = authorize(env, "provision_credentials", "iam.Account") || return
        Facet::HTTP::Helpers.require_browser_session_account(env) || return
        account_id = Facet::HTTP::Helpers.require_path_param(env, "id") || return

        result = Database.with_db do |db|
          # The target-account authority ceiling is enforced inside the invite
          # transaction (under the target row lock) — see `Invite.send_invite`.
          Facet::IAM::Invite.send_invite(db, account_id,
            set_by: ac.account_id, auth_context: ac)
        end
        Event::Publisher.flush

        case result
        in Facet::IAM::Invite::InviteSent
          Facet::HTTP::Helpers.write_json(env, 200, {ok: true, first_invite: result.first_invite})
        in Facet::ServiceError
          Facet::HTTP::Helpers.write_service_error(env, result)
        end
      end

      # ── GET /Api/iam/accounts/credential-states ──────────────────────
      #
      # Operator read for the account admin table: one credential-state
      # entry per `id` query parameter. Gate chain mirrors `mfa_disable`
      # (minus the CSRF check — a GET carries no state change).
      private def self.handle_credential_states(env) : Nil
        ac = authorize(env, "provision_credentials", "iam.Account") || return
        Facet::HTTP::Helpers.require_browser_session_account(env) || return

        # Accepts repeated `id` parameters and comma-joined values. The
        # grammar matches the list `select` parameter.
        account_ids = env.request.query_params.fetch_all("id")
          .flat_map(&.split(','))
          .map(&.strip)
          .reject(&.empty?)
        if account_ids.empty?
          return Facet::HTTP::Helpers.error_response(env, 422, "Missing 'id' query parameter")
        end

        denial = Database.with_db(:read_only) do |db|
          found : Facet::ServiceError? = nil
          account_ids.each do |account_id|
            if d = Facet::RBAC::RoleAuthority.target_account_ceiling_denial(db, account_id, ac)
              found = d
              break
            end
          end
          found
        end
        if denial
          Facet::HTTP::Helpers.write_service_error(env, denial)
          return
        end

        states = Database.with_db(:read_only) do |db|
          Facet::IAM::Invite.credential_states(db, account_ids)
        end

        Facet::HTTP::Helpers.write_json(env, 200, {states: states.map do |s|
          {
            id:                  s.id,
            has_password:        s.has_password,
            must_change_pw:      s.must_change_pw,
            mfa_enabled:         s.mfa_enabled,
            invite_pending:      s.invite_pending,
            federated:           s.federated,
            resend_available_at: s.resend_available_at,
          }
        end})
      end

      # ── Role templates ─────────────────────────────────────────────────

      private def self.register_role_template_routes : Nil
        post "/Api/iam/RoleTemplate/:name/impact" do |env|
          handle_role_template_impact(env)
        end
      end

      # ── POST /Api/iam/RoleTemplate/:name/impact ──────────────────────
      #
      # Dry-run impact of a proposed template content on every composed
      # role that references it. No write. The body is the same partial
      # write the save PATCH takes: it resolves over the stored template
      # with the write plane's merge-patch semantics (missing = unchanged,
      # `null` removes), so the preview reports exactly the change the
      # save would land — a permissions-only proposal never reports the
      # tags removed. The caller needs `update iam.RoleTemplate`, and the
      # save's ceiling gate applies: a template referenced by a composed
      # role above the caller level answers `403` — the preview is the
      # save's pre-step, so it never shows content the caller could not
      # write.
      private def self.handle_role_template_impact(env) : Nil
        Facet::HTTP::Helpers.require_browser_session_account(env) || return
        context = authorize(env, "update", "iam.RoleTemplate") || return
        name = env.params.url["name"]?
        return Facet::HTTP::Helpers.error_response(env, 422, "Missing template name") if name.nil? || name.empty?

        body = Facet::HTTP::Helpers.require_body(env)
        return Facet::HTTP::Helpers.error_response(env, 422, "Request body is required") if body.nil?
        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return
        patch = JSON::Any.new(parsed)

        result = Database.with_db(:read_only) do |db|
          denial = Facet::RBAC::RoleAuthority.impact_denial(db, name, context)
          if denial
            Facet::HTTP::Helpers.error_response(env, denial.status, denial.message, denial.details, denial.meta)
            next nil
          end
          stored = Facet::RBAC::RoleComposition.load_template(db, name) ||
                   JSON::Any.new({} of String => JSON::Any)
          proposed = Facet::Document::Update.merge_patch(stored, patch)
          Facet::RBAC::RoleTemplateImpact.call(db, name, proposed)
        end
        return if result.nil?

        Facet::HTTP::Helpers.write_json(env, 200, result)
      end

      # ── MFA ────────────────────────────────────────────────────────────

      private def self.register_mfa_routes : Nil
        post "/Api/iam/mfa/totp/setup" do |env|
          handle_mfa_setup(env)
        end
        post "/Api/iam/mfa/totp/verify" do |env|
          handle_mfa_verify(env)
        end
        post "/Api/iam/mfa/enroll/verify" do |env|
          handle_mfa_enroll_verify(env)
        end
        post "/Api/iam/mfa/disable" do |env|
          handle_mfa_disable(env)
        end
      end

      # ── POST /Api/iam/mfa/totp/setup ─────────────────────────────
      private def self.handle_mfa_setup(env) : Nil
        body = guard(env) || return
        account_id = Facet::HTTP::Helpers.require_browser_session_account(env) || return

        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return
        return unless fresh_browser_session?(env, account_id) ||
                      confirm_mfa_management(env, parsed, account_id, allow_code: true)
        account_name = parsed["account"]?.try(&.as_s?) || account_id

        result = Database.with_db do |db|
          Facet::IAM::MFA.setup(db, account_id, account_name)
        end
        Event::Publisher.flush

        case result
        in Facet::IAM::MFA::SetupResult
          Facet::HTTP::Helpers.write_json(env, 200, {secret: result.secret, otpauth_uri: result.otpauth_uri})
        in Facet::ServiceError
          Facet::HTTP::Helpers.write_service_error(env, result)
        end
      end

      # ── POST /Api/iam/mfa/totp/verify ────────────────────────────────
      private def self.handle_mfa_verify(env) : Nil
        body = guard(env) || return
        account_id = Facet::HTTP::Helpers.require_browser_session_account(env) || return

        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return
        code = require_field(env, parsed, "code") || return
        return unless fresh_browser_session?(env, account_id) ||
                      confirm_mfa_management(env, parsed, account_id, allow_code: false)

        result = Database.with_db do |db|
          Facet::IAM::MFA.verify(db, account_id, code)
        end
        Event::Publisher.flush

        case result
        in Facet::IAM::MFA::VerifyResult
          Facet::HTTP::Helpers.write_json(env, 200,
            {ok: true, mfa_enabled: true, backup_codes: result.backup_codes})
        in Facet::ServiceError
          Facet::HTTP::Helpers.write_service_error(env, result)
        end
      end

      # ── POST /Api/iam/mfa/enroll/verify ──────────────────────────────
      #
      # Completes the enroll-at-login flow (MFA enforcement `always`).
      # Public — no session exists yet; the one-shot enroll token returned
      # by the login branch is the authorization. CSRF-checked like every
      # state-changing route.
      private def self.handle_mfa_enroll_verify(env) : Nil
        body = guard(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return
        enroll_token = require_field(env, parsed, "enroll_token") || return
        code = require_field(env, parsed, "code") || return

        result = Database.with_db do |db|
          Facet::IAM::Enroll.verify(db, enroll_token, code)
        end
        Event::Publisher.flush

        case result
        in Facet::IAM::Enroll::TokensEmitted
          emit_http_response(env, result.result, result.result.cookie, result.backup_codes)
        in Facet::ServiceError
          Facet::HTTP::Helpers.write_service_error(env, result)
        end
      end

      # ── POST /Api/iam/mfa/disable ────────────────────────────────────
      private def self.handle_mfa_disable(env) : Nil
        body = guard(env) || return
        caller_id = Facet::HTTP::Helpers.require_browser_session_account(env) || return

        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return
        target_account_id = require_field(env, parsed, "account_id") || return

        # RBAC gate: authorize via mfa_disable action on iam.Account.
        # System bypass is rejected — this is a user-facing admin action.
        ac = authorize(env, "mfa_disable", "iam.Account") || return
        return unless confirm_mfa_management(env, parsed, caller_id, allow_code: true)

        result = Database.with_db do |db|
          # Target-account authority ceiling: a caller may not disable MFA on
          # an account whose role ceiling sits above the caller level. Without
          # this a lower-level custom role holding `mfa_disable` could strip
          # the second factor from a higher-level administrator.
          if denial = Facet::RBAC::RoleAuthority.target_account_ceiling_denial(db, target_account_id, ac)
            next denial
          end
          Facet::IAM::MFA.disable(db, target_account_id)
        end
        Event::Publisher.flush

        case result
        in Nil
          Facet::HTTP::Helpers.write_json(env, 200, {ok: true})
        in Facet::ServiceError
          Facet::HTTP::Helpers.write_service_error(env, result)
        end
      end

      # ── Password change / reset ────────────────────────────────────────

      private def self.register_password_routes : Nil
        post "/Api/iam/change-password" do |env|
          handle_change_password(env)
        end
        post "/Api/iam/password-reset/request" do |env|
          handle_password_reset_request(env)
        end
        post "/Api/iam/password-reset/confirm" do |env|
          handle_password_reset_confirm(env)
        end
      end

      # ── POST /Api/iam/change-password ────────────────────────────────
      #
      # Two authorization paths, both CSRF-checked:
      #   1. Bootstrap: a one-shot `change_token` returned by login when
      #      `must_change_pw` is true. Consumed on use.
      #   2. Authenticated: a valid access token (session-based change).
      # The `old_password` is always verified against the stored hash to
      # keep the failure surface identical across both paths.
      #
      # The route is public (no session needed on the bootstrap path), so a
      # wrong `old_password` must not be an unbounded oracle: a per-account
      # attempt counter (`LoginThrottle`) refuses with 429 after
      # `MAX_CHANGE_PASSWORD_ATTEMPTS` failures in the window. The counter
      # runs on both paths, so a stolen session token cannot probe faster
      # than a stolen change token.
      private def self.handle_change_password(env) : Nil
        body = guard(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return
        new_password = require_field(env, parsed, "new_password") || return
        if new_password.size < 8
          return Facet::HTTP::Helpers.error_response(env, 422,
            "New password must be at least 8 characters")
        end

        old_password = require_field(env, parsed, "old_password") || return

        # Resolve account_id from one of the two authorization paths.
        token = parsed["change_token"]?.try(&.as_s?)
        account_id = resolve_change_password_account(env, token) || return

        # Throttle gate — refuse before the bcrypt burn once the window is full.
        if Facet::IAM::LoginThrottle.get_change_password_attempts(account_id) >= MAX_CHANGE_PASSWORD_ATTEMPTS
          return Facet::HTTP::Helpers.error_response(env, 429, "Too many attempts. Try again later.")
        end

        # Verify the old password against the stored hash. A missing slot
        # (`nil`) and a mismatch (`false`) both fail — the nil path burns a
        # dummy bcrypt comparison so both cost the same time.
        verified = Database.with_db do |db2|
          Facet::Secrets.verify(db2, "iam.Account.#{account_id}", "password", old_password)
        end
        unless verified
          Facet::IAM::LoginThrottle.increment_change_password_attempts(account_id)
          return Facet::HTTP::Helpers.error_response(env, 403, "Current password is incorrect")
        end

        Facet::IAM::LoginThrottle.reset_change_password_attempts(account_id)
        apply_password_change(account_id, new_password, token)
        Event::Publisher.flush

        Facet::HTTP::Helpers.write_json(env, 200, {ok: true})
      end

      # Resolves the account id for a password change. A one-shot
      # `change_token` takes priority over the session. Writes the error
      # and returns `nil` when a path fails. A token that the used marker
      # names gets its own message: the change succeeded, so the caller
      # signs in with the new password.
      private def self.resolve_change_password_account(env, token : String?) : String?
        if token
          account_id = Facet::IAM::PwdChangeToken.consume_pwd_change_token(token)
          if account_id.nil?
            if Facet::IAM::PwdChangeToken.used_pwd_change_token?(token)
              Facet::HTTP::Helpers.error_response(env, 401,
                "Change token already used — the password change succeeded. Sign in with the new password.")
              return nil
            end
            Facet::HTTP::Helpers.error_response(env, 401, "Change token is invalid or expired")
            return nil
          end

          # A disabled account cannot complete the bootstrap: the token may
          # have been issued before the account was disabled. Answer the same
          # non-disclosing 401 as an invalid token so a probe learns nothing.
          status = Database.with_db(:read_only) do |db|
            Facet::IAM::Helpers.find_account_by_id(db, account_id).try(&.[:status])
          end
          if status == "disabled"
            Facet::HTTP::Helpers.error_response(env, 401, "Change token is invalid or expired")
            return nil
          end
          return account_id
        end

        Facet::HTTP::Helpers.require_account(env)
      end

      # Applies the password change in one transaction: the new hash, the
      # reset-link clear, and the status flag. Burns the used one-shot
      # change token after success and leaves a short-TTL marker, so a
      # retry can report the successful change.
      private def self.apply_password_change(account_id : String, new_password : String, token : String?) : Nil
        # The new hash and the flag flip must not split: a password set
        # without clearing `must_change_pw` would loop the account back into
        # the bootstrap on next login.
        Database.with_db do |db2|
          Facet::Database.with_transaction(db2, ignore_if_set: true) do |txn|
            Facet::Secrets.set(txn, "iam.Account.#{account_id}", "password", new_password,
              mode: "hash", set_by: account_id)
            # Convergence rule: a password write clears any pending reset
            # link in the same transaction — a slot write never touches
            # another slot, so the clear must be explicit.
            Facet::Secrets.clear(txn, "iam.Account.#{account_id}", "reset")
            Facet::IAM::AccountPatch.call(txn, account_id,
              {"must_change_pw" => JSON::Any.new(false)})
            # Bootstrap completion: a change through the one-shot
            # `change_token` path is the invited account's first
            # credential. Only a `pending` account flips to `active` — a
            # `disabled` or `suspended` status is never lifted here. The
            # authenticated (session) path is not a login and does not flip.
            if token
              current = Facet::IAM::Helpers.find_account_by_id(txn, account_id)
              if current && current[:status] == "pending"
                Facet::IAM::AccountPatch.call(txn, account_id,
                  {"status" => JSON::Any.new("active")})
              end
            end
            Facet::IAM::Helpers.write_login_event(txn, account_id, "password_change")
            # API-key revocation joins the password transaction so it
            # commits with the new password and cannot be skipped by a
            # Redis failure.
            Facet::IAM::CredentialRevocation.revoke_api_keys(txn, account_id)
          end
          # A password change revokes every Redis session minted under the
          # old password.
          Facet::IAM::CredentialRevocation.delete_sessions(account_id)
        end
        # Token is single-use. Mark the burn first, then delete: a crash
        # between the two steps still leaves the marker, so a retry can
        # tell "change succeeded" from "token never valid".
        if token
          Facet::IAM::PwdChangeToken.mark_pwd_change_token_used(token)
          Facet::IAM::PwdChangeToken.delete_pwd_change_token(token)
        end
      end

      # ── POST /Api/iam/password-reset/request ───────────────────────────
      #
      # Anti-enumeration: always returns 200 `{ok: true}` whether or not
      # the email exists. A reset link is emailed only when the account
      # exists. The link is valid for the effective
      # `iam.change_password_expiration` seconds (runtime key on
      # `core.SystemSettings`, the file value as fallback; default 24h);
      # the response carries it as `link_ttl_seconds` so the frontend
      # confirmation copy can state the effective window.
      # The link base is `Config#scheme_base_url`.
      # The request carries the resolved client IP into `PasswordReset.request`
      # so the per-IP and per-account cooldowns can refuse a repeated request
      # silently (200, no token rotation, no email).
      # Under `oidc_only` the whole password path is refused (`422`) —
      # there is no password to reset, and minting a working reset flow
      # would contradict the mode.
      private def self.handle_password_reset_request(env) : Nil
        body = guard(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return
        email = require_field(env, parsed, "email") || return

        mode_refused = Database.with_db do |db|
          Facet::IAM::Policy.oidc_only?(db)
        end
        if mode_refused
          return Facet::HTTP::Helpers.error_response(env, 422,
            "Password reset is unavailable: this server authenticates through SSO only",
            meta: {"reason" => "auth_mode"})
        end

        # Outbound email reset link. `Config#scheme_base_url` is the
        # scheme-normalized public base URL — handles both scheme-bearing
        # hosts (`https://localhost:3443`, the dev Caddy form) and
        # scheme-less ones (`localhost:3000`), so the reset link is always
        # fully-qualified regardless of the deployed topology.
        reset_link_base = "#{Facet::Config.instance.scheme_base_url}/ResetPassword"
        ip = Facet::Util::ClientIp.resolve(env.request.headers, env.request.remote_address, Facet::Config.instance.trusted_proxies)
        # The response states the same window the minted token carries —
        # read it the way the issuing paths do (`IAM::Policy`).
        link_ttl = Database.with_db do |db2|
          ttl = Facet::IAM::Policy.change_password_expiration(db2)
          Facet::IAM::PasswordReset.request(db2, email, reset_link_base, ip: ip)
          ttl
        end
        Event::Publisher.flush

        Facet::HTTP::Helpers.write_json(env, 200,
          {ok: true, link_ttl_seconds: link_ttl})
      end

      # ── POST /Api/iam/password-reset/confirm ─────────────────────────
      #
      # Validates the token, enforces password minimum length, then
      # updates the password. Token is single-use — consumed on the first
      # call regardless of success or failure. When the confirm sets the
      # account's FIRST credential (an operator invite accepted), a
      # session is emitted and the response carries the same body shape
      # as `/Api/iam/login` — except under MFA enforcement `always` with an
      # un-enrolled account: no session is emitted (B-141), the response is
      # `{ok: true}`, and the sign-in that follows holds at enrollment.
      # Otherwise `{ok: true}` and the account logs in with the new password.
      private def self.handle_password_reset_confirm(env) : Nil
        body = guard(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_object(env, body) || return
        token = require_field(env, parsed, "token") || return
        new_password = require_field(env, parsed, "new_password") || return
        cookie = parsed["cookie"]?.try(&.as_bool?) != false

        # `oidc_only` refuses before the token is consumed — the
        # first-credential branch auto-logs in, which would bypass the
        # mode. Provisioning goes through OIDC JIT instead; the invite
        # link mint routes stay open but the links cannot complete while
        # the mode holds.
        mode_refused = Database.with_db do |db2|
          Facet::IAM::Policy.oidc_only?(db2)
        end
        if mode_refused
          return Facet::HTTP::Helpers.error_response(env, 422,
            "Password setup is unavailable: this server authenticates through SSO only",
            meta: {"reason" => "auth_mode"})
        end

        result = Database.with_db do |db2|
          Facet::IAM::PasswordReset.confirm(db2, token, new_password, cookie: cookie,
            ip: Facet::Util::ClientIp.resolve(env.request.headers, env.request.remote_address, Facet::Config.instance.trusted_proxies),
            user_agent: env.request.headers["User-Agent"]?)
        end
        Event::Publisher.flush

        case result
        in Facet::IAM::PasswordReset::SessionStarted
          emit_http_response(env, result.result, result.result.cookie)
        in Facet::IAM::PasswordReset::EnrollmentHeld
          # B-141: under `always` the un-enrolled invitee gets no session.
          # The client sends the account to the login step, where the
          # login pipeline holds at the enrollment step.
          Facet::HTTP::Helpers.write_json(env, 200, {ok: true})
        in Facet::IAM::PasswordReset::Confirmed
          Facet::HTTP::Helpers.write_json(env, 200, {ok: true})
        in Facet::IAM::PasswordReset::Requested
          # Unreachable — confirm never returns Requested.
          Facet::HTTP::Helpers.error_response(env, 500, "Unexpected response")
        in Facet::ServiceError
          Facet::HTTP::Helpers.write_service_error(env, result)
        end
      end

      # ── Session inventory / revocation ─────────────────────────────────

      private def self.register_session_admin_routes : Nil
        get "/Api/iam/sessions" do |env|
          handle_list_sessions(env)
        end
        delete "/Api/iam/sessions" do |env|
          handle_revoke_all_sessions(env)
        end
        delete "/Api/iam/sessions/:session_id" do |env|
          handle_revoke_session(env)
        end
        delete "/Api/iam/apps/:app_id/sessions" do |env|
          handle_revoke_app_sessions(env)
        end
      end

      # ── Operator session administration ────────────────────────────────
      #
      # Admin-scoped session inventory and revocation for a target account.
      # Distinct from the self-service routes above (`/Api/iam/sessions`),
      # which act on the caller's own account. Gate chain mirrors the other
      # operator account routes: CSRF on the DELETEs, `manage_sessions` on
      # `iam.Account`, a plain browser session, and the target-account
      # authority ceiling.
      private def self.register_account_session_routes : Nil
        get "/Api/iam/accounts/:id/sessions" do |env|
          handle_list_account_sessions(env)
        end
        delete "/Api/iam/accounts/:id/sessions" do |env|
          handle_revoke_account_sessions(env)
        end
        delete "/Api/iam/accounts/:id/sessions/:session_id" do |env|
          handle_revoke_account_session(env)
        end
      end

      # ── GET /Api/iam/sessions ────────────────────────────────────────
      #
      # Lists the caller's own sessions (browser + app). The
      # response surfaces the `app` field for display (e.g. "this app is
      # signed in"). No refresh tokens are returned — only session ids +
      # metadata. AuthHandler-protected: 401 if no session.
      private def self.handle_list_sessions(env) : Nil
        account_id = Facet::HTTP::Helpers.require_browser_session_account(env) || return
        Facet::HTTP::Helpers.write_json(env, 200, {sessions: account_session_dtos(account_id)})
      end

      # ── DELETE /Api/iam/sessions/:session_id ──────────────────────────
      #
      # Revokes one of the caller's own sessions. Authorization: the loaded
      # session's `account_id` must equal the caller's `sub`). State-changing
      # — CSRF-protected. The live access token (if any) stays valid until
      # its ≤15-min TTL — the next refresh fails because the session row is
      # gone.
      private def self.handle_revoke_session(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        caller_id = Facet::HTTP::Helpers.require_browser_session_account(env) || return
        target_id = Facet::HTTP::Helpers.require_path_param(env, "session_id") || return

        session = Facet::IAM::RedisSession.load(target_id)
        if session.nil?
          # Idempotent: deleting a non-existent session is still a success,
          # but the body says so — `revoked: false` keeps a stale or mistyped
          # id visible to the caller.
          return Facet::HTTP::Helpers.write_json(env, 200, {ok: true, revoked: false})
        end

        target_session = session.as(Facet::IAM::RedisSession::Session)
        unless target_session.account_id == caller_id
          # Non-disclosing 403 — the caller may not revoke someone else's
          # session.
          return Facet::HTTP::Helpers.error_response(env, 403, "Forbidden")
        end

        Facet::IAM::RedisSession.delete(target_id)
        Database.with_db do |db|
          Facet::IAM::Helpers.write_login_event(db, target_session.account_id, "session_revoked",
            "Session=#{target_id}")
        end
        Event::Publisher.flush

        Facet::HTTP::Helpers.write_json(env, 200, {ok: true, revoked: true})
      end

      # ── DELETE /Api/iam/sessions ──────────────────────────────────
      #
      # Revokes every session the caller holds EXCEPT the one serving this
      # request. A bulk "sign out everywhere else": the caller's current
      # browser session (or API-key request, which holds no session) must
      # survive the call or the revoke would immediately log the requester
      # out with no way to see the result. Each revoked session writes its
      # own `session_revoked` event, mirroring the single-session route.
      # State-changing — CSRF-protected. The live access tokens stay valid
      # until their ≤15-min TTL — the next refresh fails because the session
      # row is gone.
      private def self.handle_revoke_all_sessions(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        caller_id = Facet::HTTP::Helpers.require_browser_session_account(env) || return
        current_sid = extract_session_id(env)

        revoked = [] of String
        Facet::IAM::RedisSession.list_account_sessions(caller_id).each do |sid|
          next if sid == current_sid
          Facet::IAM::RedisSession.delete(sid)
          revoked << sid
        end

        Database.with_db do |db|
          revoked.each do |sid|
            Facet::IAM::Helpers.write_login_event(db, caller_id, "session_revoked",
              "Session=#{sid}")
          end
        end
        Event::Publisher.flush

        Facet::HTTP::Helpers.write_json(env, 200, {ok: true, revoked: revoked.size})
      end

      # ── DELETE /Api/iam/apps/:app_id/sessions ──────────────────────
      #
      # Revokes every session the caller holds for a given app.
      # This is the per-app revocation surface. Same tradeoff: the access
      # tokens remain valid until their TTL; the next refresh fails.
      private def self.handle_revoke_app_sessions(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        caller_id = Facet::HTTP::Helpers.require_browser_session_account(env) || return
        app_id = Facet::HTTP::Helpers.require_path_param(env, "app_id") || return

        session_ids = Facet::IAM::RedisSession.list_account_app_sessions(caller_id, app_id)
        session_ids.each { |sid| Facet::IAM::RedisSession.delete(sid) }

        Database.with_db do |db|
          Facet::IAM::Helpers.write_login_event(db, caller_id, "app_sessions_revoked",
            "App=#{app_id} count=#{session_ids.size}")
        end
        Event::Publisher.flush

        Facet::HTTP::Helpers.write_json(env, 200, {ok: true, revoked: session_ids.size})
      end

      # ── GET /Api/iam/accounts/:id/sessions ────────────────────────────
      #
      # Operator read: the target account's browser and app sessions. Same
      # DTO as the self-service listing (ids + metadata, no refresh tokens).
      # Gate chain mirrors `credential-states` (minus the CSRF check — a GET
      # carries no state change).
      private def self.handle_list_account_sessions(env) : Nil
        ac = authorize(env, "manage_sessions", "iam.Account") || return
        Facet::HTTP::Helpers.require_browser_session_account(env) || return
        account_id = Facet::HTTP::Helpers.require_path_param(env, "id") || return

        denial = Database.with_db(:read_only) do |db|
          Facet::RBAC::RoleAuthority.target_account_ceiling_denial(db, account_id, ac)
        end
        if denial
          Facet::HTTP::Helpers.write_service_error(env, denial)
          return
        end

        Facet::HTTP::Helpers.write_json(env, 200, {sessions: account_session_dtos(account_id)})
      end

      # ── DELETE /Api/iam/accounts/:id/sessions/:session_id ─────────────
      #
      # Operator action: revoke one session of the target account. The
      # session must belong to the named account (a foreign id answers a
      # non-disclosing 404). Idempotent — an unknown id answers
      # `revoked: false`. State-changing — CSRF-protected.
      private def self.handle_revoke_account_session(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        ac = authorize(env, "manage_sessions", "iam.Account") || return
        caller_id = Facet::HTTP::Helpers.require_browser_session_account(env) || return
        account_id = Facet::HTTP::Helpers.require_path_param(env, "id") || return
        target_id = Facet::HTTP::Helpers.require_path_param(env, "session_id") || return

        denial = Database.with_db(:read_only) do |db|
          Facet::RBAC::RoleAuthority.target_account_ceiling_denial(db, account_id, ac)
        end
        if denial
          Facet::HTTP::Helpers.write_service_error(env, denial)
          return
        end

        session = Facet::IAM::RedisSession.load(target_id)
        if session.nil?
          # Idempotent: deleting a non-existent session is still a success,
          # but the body says so — `revoked: false` keeps a stale or mistyped
          # id visible to the caller.
          return Facet::HTTP::Helpers.write_json(env, 200, {ok: true, revoked: false})
        end

        target_session = session.as(Facet::IAM::RedisSession::Session)
        unless target_session.account_id == account_id
          # Non-disclosing 404 — the session does not belong to the named
          # account.
          return Facet::HTTP::Helpers.error_response(env, 404, "Session not found")
        end

        Facet::IAM::RedisSession.delete(target_id)
        Database.with_db do |db|
          Facet::IAM::Helpers.write_login_event(db, account_id, "session_revoked",
            "Session=#{target_id} by=#{caller_id}")
        end
        Event::Publisher.flush

        Facet::HTTP::Helpers.write_json(env, 200, {ok: true, revoked: true})
      end

      # ── DELETE /Api/iam/accounts/:id/sessions ─────────────────────────
      #
      # Operator action: revoke every session of the target account. When
      # the target is the caller's own account, the session serving this
      # request survives (a bulk revoke must not log the caller out
      # mid-call). Each revoked session writes its own `session_revoked`
      # event. State-changing — CSRF-protected.
      private def self.handle_revoke_account_sessions(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)

        ac = authorize(env, "manage_sessions", "iam.Account") || return
        caller_id = Facet::HTTP::Helpers.require_browser_session_account(env) || return
        account_id = Facet::HTTP::Helpers.require_path_param(env, "id") || return

        denial = Database.with_db(:read_only) do |db|
          Facet::RBAC::RoleAuthority.target_account_ceiling_denial(db, account_id, ac)
        end
        if denial
          Facet::HTTP::Helpers.write_service_error(env, denial)
          return
        end

        current_sid = account_id == caller_id ? extract_session_id(env) : nil

        revoked = [] of String
        Facet::IAM::RedisSession.list_account_sessions(account_id).each do |sid|
          next if sid == current_sid
          Facet::IAM::RedisSession.delete(sid)
          revoked << sid
        end

        Database.with_db do |db|
          revoked.each do |sid|
            Facet::IAM::Helpers.write_login_event(db, account_id, "session_revoked",
              "Session=#{sid} by=#{caller_id}")
          end
        end
        Event::Publisher.flush

        Facet::HTTP::Helpers.write_json(env, 200, {ok: true, revoked: revoked.size})
      end

      # ── Private helpers ─────────────────────────────────────────────────

      # Builds the JSON-ready session DTO shared by the self-service and
      # operator session listings. No refresh tokens — ids and metadata only.
      private def self.session_dto(sid : String, s : Facet::IAM::RedisSession::Session)
        {
          session_id: sid,
          created_at: s.created_at,
          last_used:  s.last_used_at,
          user_agent: s.user_agent,
          ip:         s.ip,
          app:        (s.app.empty? ? nil : s.app),
          role:       s.active_role,
        }
      end

      # Enumerates an account's sessions as DTOs, skipping ids whose primary
      # key expired between the set read and the load.
      private def self.account_session_dtos(account_id : String)
        Facet::IAM::RedisSession.list_account_sessions(account_id).compact_map do |sid|
          s = Facet::IAM::RedisSession.load(sid)
          next nil unless s
          session_dto(sid, s)
        end
      end

      # Refuses a service-account caller on the self-service key routes.
      # Writes the 403 refusal and returns true when the caller's account is
      # a service account.
      private def self.refuse_service_account_self_service(env, account_id : String) : Bool
        service = Database.with_db(:read_only) do |db|
          Facet::IAM::Helpers.find_account_by_id(db, account_id).try(&.[:service_account]) == true
        end
        return false unless service
        Facet::HTTP::Helpers.error_response(env, 403, SERVICE_ACCOUNT_SELF_SERVICE_REFUSAL)
        true
      end

      # Shared plumbing for state-changing IAM routes: reads the request body
      # and enforces the CSRF header (with the API-key-bearer bypass). Writes
      # the error response and returns `nil` when either step fails. Use with
      # `|| next`.
      private def self.guard(env) : String?
        body = Facet::HTTP::Helpers.require_body(env)
        return nil if body.nil?
        return nil unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)
        body
      end

      # RBAC gate for the operator account routes. Reads the request's auth
      # context, so it also rejects a system principal before any account
      # lookup — the bypass is rejected even when no JWT is presented.
      # Writes the 403 JSON and returns nil when refused. Use with `|| next`.
      private def self.authorize(env, action : String, target : String) : Facet::RBAC::AuthContext?
        ac = Facet::HTTP::Helpers.auth_context(env)
        if ac.system? || !ac.can?(action, target).is_a?(Facet::RBAC::CanResult::All)
          Facet::HTTP::Helpers.error_response(env, 403, "Forbidden")
          return nil
        end
        ac
      end

      # Extracts a required string field from the parsed JSON body. Writes
      # the 422 error and returns `nil` when the field is missing or not
      # a string. Use with `|| next`.
      private def self.require_field(env, parsed : Hash(String, JSON::Any), name : String) : String?
        field = parsed[name]?.try(&.as_s?)
        return field unless field.nil?

        Facet::HTTP::Helpers.error_response(env, 422, "Missing '#{name}' field")
        nil
      end

      # Checks the recent confirmation credential on an MFA management route
      # and writes the 403 error when it is missing or wrong. `allow_code`
      # lets the unprefixed `code` field name the current MFA code on routes
      # that do not already use `code` for the new enrollment.
      private def self.confirm_mfa_management(
        env,
        parsed : Hash(String, JSON::Any),
        account_id : String,
        *,
        allow_code : Bool,
      ) : Bool
        password = confirmation_field(parsed, CONFIRM_PASSWORD_FIELDS)
        mfa_code = confirmation_field(parsed, CONFIRM_MFA_FIELDS)
        mfa_code ||= confirmation_field(parsed, ["code"]) if allow_code

        result = Database.with_db do |db|
          Facet::IAM::MFA.confirm_recent(db, account_id, password, mfa_code)
        end
        return true if result.nil?

        Facet::HTTP::Helpers.write_service_error(env, result)
        false
      end

      # First non-empty string among `fields` in the parsed JSON body.
      private def self.confirmation_field(parsed : Hash(String, JSON::Any), fields : Array(String)) : String?
        fields.each do |field|
          value = parsed[field]?.try(&.as_s?)
          return value if !value.nil? && !value.empty?
        end
        nil
      end

      # Extracts the account id from the request's auth context (set by
      # AuthHandler for both browser sessions and Bearer API keys), or writes
      # an error and returns `nil`. Use with `|| next`. Unlike
      # `HTTP::Helpers.require_account`, this works for API-key callers,
      # whose requests carry no JWT to decode.
      #
      # Key management is a self-service surface for plain account
      # credentials only. An app-scoped credential (an app token or an
      # app-owned API key) is refused with 403: a self-service key row has no
      # `app_id`, so it would receive the full role instead of the caller's
      # app-grant intersection and escape the grant. A preview credential is
      # refused with 403 too: it has a real account id but only draft-domain
      # access, so minting an unscoped key (or listing or revoking the
      # account's keys) would escape the preview restriction.
      private def self.require_account_id(env) : String?
        context = Fiber.current.auth_context
        if context.nil? || context.system? || context.account_id == "anonymous"
          Facet::HTTP::Helpers.error_response(env, 401, "Authentication required")
          return nil
        end
        if context.app_scoped? || context.preview?
          Facet::HTTP::Helpers.error_response(env, 403, "Forbidden")
          return nil
        end
        context.account_id
      end

      # Resolves the account for API key creation. A browser access token
      # remains valid until its short TTL after the Redis session is deleted
      # or the password changes, so the auth context alone is not enough to
      # mint a non-expiring key. The browser session must still exist in
      # Redis and must be bound to the current password. A self-service API
      # key carries persistent access already and is revoked inside the
      # password transaction, so it carries no browser session to check.
      private def self.require_key_creation_account(env) : String?
        context = Fiber.current.auth_context
        account_id = require_account_id(env) || return nil
        return account_id if context.try(&.api_key_id)

        return nil unless require_live_password_session(env, account_id)
        account_id
      end

      # The caller's elected role as the qualified `iam.Roles.<name>` id —
      # the form `api_keys.role_id` and the account `roles` array use. A
      # synthetic marker role has no stored id and is refused.
      private def self.caller_stored_role_id(env) : String?
        context = Fiber.current.auth_context
        principal = context.try(&.principal)
        stored = principal.is_a?(Facet::RBAC::Principal::Real) ? principal.active_role.stored_role_id : nil
        if stored.nil?
          Facet::HTTP::Helpers.error_response(env, 403, "Forbidden")
          return nil
        end
        stored
      end

      # Checks that the browser access token maps to a live Redis session
      # for `account_id` minted under the current password. Writes the 401
      # error and returns false otherwise. A stale-password session is
      # deleted (matching `IAM::Refresh`) and refused.
      private def self.require_live_password_session(env, account_id : String) : Bool
        session_id = extract_session_id(env)
        session = session_id.try { |sid| Facet::IAM::RedisSession.load(sid) }
        if session.nil? || session.account_id != account_id
          Facet::HTTP::Helpers.error_response(env, 401, "Session expired or not found")
          return false
        end

        changed = Database.with_db(:read_only) do |db|
          Facet::IAM::CredentialRevocation.password_changed?(db, session)
        end
        if changed
          Facet::IAM::RedisSession.delete(session.session_id)
          Facet::HTTP::Helpers.error_response(env, 401, "Session revoked due to password change")
          return false
        end
        true
      end

      # True when the caller's browser session was minted within
      # `MFA_FRESH_SESSION_WINDOW_S`. A just-created session is itself a
      # recent authentication — the login that minted it proved the password
      # — so `setup` and `verify` accept it in place of a password or MFA
      # confirmation. A session past the window still needs the confirmation.
      # `disable` never uses this: it targets another account.
      private def self.fresh_browser_session?(env, account_id : String) : Bool
        session_id = extract_session_id(env)
        session = session_id.try { |sid| Facet::IAM::RedisSession.load(sid) }
        return false if session.nil? || session.account_id != account_id

        created_at = parse_session_time(session.created_at)
        return false if created_at.nil?

        Time.utc - created_at <= MFA_FRESH_SESSION_WINDOW_S.seconds
      end

      # Parses a session timestamp; `nil` for an empty or malformed value.
      private def self.parse_session_time(raw : String) : Time?
        return nil if raw.empty?
        Time.parse_rfc3339(raw)
      rescue
        nil
      end

      # Extracts the caller identity for the profile reads. The verified auth
      # context (`Fiber.current.auth_context`, set by `AuthHandler` after the
      # JWT signature check) is the identity source. The identity never comes
      # from an unverified token claim, so a forged `auth_token` cookie cannot
      # name another account. A static API key carries no JWT — the context is
      # its only identity source too.
      #
      # In test mode `AuthHandler` is disabled and no context is pinned; the
      # route then verifies the presented token's signature itself
      # (`Helpers.extract_account_id` — ES256, never a raw decode) so it stays
      # answerable with a real identity.
      #
      # A presented token whose verified `sub` names a different account than
      # the context's principal is a mismatch and is rejected (403): the two
      # credentials disagree, so neither is trusted. Writes the error and
      # returns `nil` when neither source names a real, non-anonymous account:
      # the system bypass, the preview capability, the anonymous fallback, and
      # a missing context all refuse.
      private def self.require_caller(env) : NamedTuple(account_id: String, role_name: String, channel: String, token_role: String?, context: Facet::RBAC::AuthContext)?
        context = Facet::HTTP::Helpers.auth_context(env)
        principal = context.principal

        machine_principal = principal.is_a?(Facet::RBAC::Principal::Real) &&
                            principal.account_id != "anonymous"
        account_id = machine_principal ? principal.account_id : nil
        # Test mode: no pinned principal — the verified token names the caller.
        account_id ||= Helpers.extract_account_id(env) unless Facet::HTTP::AuthHandler.enabled?
        unless account_id
          Facet::HTTP::Helpers.error_response(env, 401, "Authentication required")
          return nil
        end

        # A presented token must name the same account the context verified.
        # The decoded claim is signature-checked (`Helpers.extract_account_id`).
        token_account = Helpers.extract_account_id(env)
        if token_account && token_account != account_id
          Facet::HTTP::Helpers.error_response(env, 403, "Forbidden")
          return nil
        end

        context_role = machine_principal ? principal.as(Facet::RBAC::Principal::Real).active_role.role_id : ""
        machine = machine_channel?(env, context, token_account)
        token_role = Helpers.extract_role(env)
        {account_id: account_id, role_name: context_role, channel: machine ? "api" : "session", token_role: token_role, context: context}
      end

      # True when the request is machine-shaped. A presented non-`access`
      # token (an app token, an MCP bearer) is machine-shaped; a key caller
      # presents no token, so the context provenance decides — an API key, an
      # app token, or an MCP session all read `api`, and a real principal
      # carrying none of those tags authenticated through a browser session.
      private def self.machine_channel?(env, context : Facet::RBAC::AuthContext, token_account : String?) : Bool
        if token_account
          typ = Helpers.decode_jwt_claim(env, "typ")
          !typ.nil? && typ != Facet::IAM::JWT::ACCESS_TOKEN_TYP
        else
          !(context.api_key_id || context.app_id || context.acting_role).nil?
        end
      end

      # Resolves the qualified role reference (`iam.Roles.admin`) for the
      # request's active role. The auth context carries only the role's
      # content name (`RBAC::ActiveRole.role_id`, e.g. `admin`), while the
      # profile read and `find_role_content` speak the qualified projection
      # id. Every auth path (login, refresh, API-key verify) checks that the
      # active role is one of the account's assigned roles, so matching the
      # content name over the assignment recovers the reference without a
      # new context field. Returns `nil` when no assigned role carries the
      # name — the profile then degrades exactly as for a missing role
      # projection (no manifest, no visibility set).
      private def self.resolve_active_role_ref(db, assigned_roles : Array(String), role_name : String) : String?
        assigned_roles.each do |ref|
          content = Facet::IAM::Helpers.find_role_content(db, ref)
          next unless content
          return ref if content.as_h["name"]?.try(&.as_s?) == role_name
        end
        nil
      end

      # Extracts the session_id from the access token.
      private def self.extract_session_id(env) : String?
        Helpers.decode_jwt_claim(env, "sid")
      end

      # Extracts the `exp` (expiration) claim from the access token as an Int64.
      private def self.extract_expires_at(env) : Int64?
        Helpers.extract_expires_at(env)
      end

      # Emits the token response: sets cookies or returns tokens in body.
      # `backup_codes` rides along only on the enroll-at-login response —
      # the raw recovery codes are shown exactly once, so they travel with
      # the session emission.
      private def self.emit_http_response(env, result : TokenEmitter::Result, cookie : Bool, backup_codes : Array(String)? = nil) : Nil
        env.response.content_type = "application/json"
        if cookie
          TokenEmitter.set_cookies(env, result)
          Facet::HTTP::Helpers.write_json(env, 200, TokenEmitter.response_body(result, backup_codes))
        else
          Facet::HTTP::Helpers.write_json(env, 200, TokenEmitter.full_body(result, backup_codes))
        end
      end
    end
  end
end
