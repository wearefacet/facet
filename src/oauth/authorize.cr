# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "base64"
require "log"
require "../database"
require "../app/origin_policy"
require "../mutation/client"
require "../iam/helpers"
require "../mcp/protected_resource"
require "../rbac/active_role"
require "../rbac/grant_resolver"
require "./client_store"
require "./code_store"
require "./endpoint_error"
require "./redirect_uri"

module Facet
  module OAuth
    # Validates an incoming authorize request, lists the account's usable roles
    # for the app, and (after consent + role election) issues an
    # authorization code into the `CodeStore`.
    #
    # The consent screen is **always** displayed: an account may hold several
    # roles, and logging into an app explicitly elects one. There is no
    # "silent consent because you consented before" path.
    #
    # ## Endpoint contract
    #
    # `GET /OAuth/authorize` (browser session required) — renders consent:
    # returns the app metadata + the list of usable roles + the resolved
    # effective scope per role. Never issues a code; never redirects with one.
    #
    # `POST /OAuth/authorize` (consent confirm; browser session required)
    # — body carries the authorize params + the elected `role`. Validates the
    # role is one of the usable candidates, then issues a code and returns
    # `{redirect_uri, code, state}` for the caller to redirect the browser.
    #
    # ## Security properties
    #
    # - `redirect_uri` matches the registered list exactly, except a
    #   registered entry whose port is `*` (http loopback hosts only — see
    #   `OAuth::RedirectUri`) matches any port, and an entry without a path
    #   matches any path. A mismatch → `InvalidRequest` rendered as an error
    #   (never redirected — see brief on the classic code-theft vector).
    # - Automatic address entries from `app_hosting.domains` join the
    #   registered redirect URIs for an active app that is not `no_asset`.
    # - `code_challenge_method` must be `S256`. `plain` → `InvalidRequest`.
    # - `client_id` must resolve to an `app.App` whose `status == "active"`.
    # - The authorized `role` must be `role_usable?(app, role)` — an account can
    #   only elect a role they actually hold and that satisfies the app's
    #   required actions.
    module Authorize
      # Standard OAuth authorize parameters, parsed and validated.
      #
      # `resource` (RFC 8707) is present only on the MCP branch — it names the
      # resource identifier the token is minted for and becomes its `aud`.
      record Params,
        client_id : String,
        redirect_uri : String,
        state : String?,
        code_challenge : String,
        scope : String?,
        resource : String? = nil

      # One of the account's own roles that was rejected for the app, with
      # the reason: `missing_required_actions` (carrying the gap computed by
      # `GrantResolver.missing_required_actions`) or `empty_scope` (the role
      # covers the required actions but the grant intersection is empty).
      record IneligibleRole,
        role_id : String,
        reason : String,
        missing_actions : Array(String)

      # The signed-in account shown on the consent screen so the user can
      # verify who is about to authorize the app (shared workstations, shared
      # browsers).
      record AccountInfo,
        id : String,
        email : String,
        display_name : String

      # The metadata response for the consent screen.
      record ConsentScreen,
        app : App,
        roles : Array(UsableRole),
        params : Params,
        requested_scope : String?,
        ineligible_roles : Array(IneligibleRole) = [] of IneligibleRole,
        account : AccountInfo? = nil

      # A Facet application registration as the authorize flow sees it.
      record App,
        id : String, # the projection id (ULID)
        client_id : String,
        slug : String,
        display_name : String,
        description : String?,
        redirect_uris : Array(String),
        allowed_origins : Array(String),
        status : String,
        client_type : String

      # A role the account holds that is usable with this app + its resolved
      # effective scope. The account elects one on the consent screen.
      record UsableRole,
        role_id : String, # the `iam.Roles.name`
        display_name : String?,
        effective_scope : RBAC::EffectiveScope

      # A request-scoped error: returned to the caller as an HTTP 4xx with
      # `{error, error_description}` JSON. Never triggers a redirect. It is
      # the authorize-surface name of the shared `OAuth::EndpointError`.
      class InvalidRequest < EndpointError
      end

      # `access_denied` is a redirect-eligible outcome: the client is known,
      # the redirect_uri is valid, but the account has zero usable roles for
      # this app. The route returns a redirect with `error=access_denied`.
      class AccessDenied < Exception
        getter redirect_uri : String
        getter state : String?

        def initialize(@redirect_uri : String, @state : String?)
          super("access_denied")
        end
      end

      # ── Parameter parsing & validation ──────────────────────────────────

      # Parses the standard OAuth authorize params from a flat hash (works
      # for both query-string and form bodies). Raises `InvalidRequest` on
      # any malformed/missing input.
      def self.parse_params(
        client_id : String?,
        redirect_uri : String?,
        state : String?,
        code_challenge : String?,
        code_challenge_method : String?,
        scope : String?,
        resource : String? = nil,
      ) : Params
        client_id = require_present(client_id, "client_id")
        redirect_uri = require_present(redirect_uri, "redirect_uri")
        code_challenge = require_present(code_challenge, "code_challenge")
        if code_challenge_method != "S256"
          raise InvalidRequest.new("invalid_request",
            "'code_challenge_method' must be S256", 400)
        end

        Params.new(
          client_id: client_id,
          redirect_uri: redirect_uri,
          state: normalize_optional(state),
          code_challenge: code_challenge,
          scope: normalize_optional(scope),
          resource: normalize_optional(resource),
        )
      end

      # Returns the value when present and non-empty; raises `InvalidRequest`
      # otherwise. Used for required OAuth params. Delegates to the shared
      # `OAuth.require_present`.
      private def self.require_present(value : String?, name : String) : String
        OAuth.require_present(value, name)
      end

      # Returns the value when present and non-empty; nil otherwise. Used
      # for optional OAuth params (`state`, `scope`) that are absent vs. blank.
      private def self.normalize_optional(value : String?) : String?
        return nil if value.nil? || value.empty?
        value
      end

      # ── App loading ─────────────────────────────────────────────────

      # Loads the raw `app.App` projection row for one client_id. Shared
      # row loader behind `load_app` (authorize surface) and
      # `find_active_app` (device surface and token tail). Returns nil
      # when no live row matches.
      private def self.app_row(db : DB::Connection, client_id : String) : NamedTuple(id: String, content: JSON::Any)?
        db.query_one?(
          <<-SQL,
            SELECT id, content
            FROM projections
            WHERE domain = 'app' AND doc_type = 'App'
              AND content->>'client_id' = $1
              AND deleted_at IS NULL
          SQL
          client_id,
        ) do |rs|
          {id: rs.read(String), content: rs.read(JSON::Any)}
        end
      end

      # Loads the `app.App` projection by `client_id` and validates the
      # redirect_uri against the registered list — exact match, the `*`
      # loopback-port rule, and no-path entries (`OAuth::RedirectUri.match?`).
      # The list includes the derived automatic addresses unless the app is
      # `no_asset`. Raises `InvalidRequest` if the app is missing, not
      # `active`, or the redirect_uri is not registered.
      def self.load_app(db : DB::Connection, params : Params) : App
        row = app_row(db, params.client_id)
        # No echo of the submitted value beyond the error code: the value is
        # untrusted input. The description names the mistake instead — the
        # document id is not the client_id — and points at the surface that
        # shows the real value. A `register` (RFC 7591) client has no app.App
        # row at all: its valid branch is the MCP one, so the message names
        # it too (B-388). The contract is public — discovery and
        # doc/backend/oauth.md both carry it.
        raise InvalidRequest.new("invalid_client",
          "No app.App document matches this client_id; copy client_id from the app's Credentials screen, not the document id (or authorize through the MCP branch with resource=<base>/Api/_mcp/<role_slug>)", 400) unless row

        content = row[:content].as_h
        status = content["status"]?.try(&.as_s?) || "draft"
        unless status == "active"
          raise InvalidRequest.new("unauthorized_client",
            "App is not active (status=#{status})", 403)
        end

        redirect_uris = redirect_uris_for(content)
        unless RedirectUri.match?(redirect_uris, params.redirect_uri)
          # Never redirect on redirect_uri mismatch — the target is
          # unvalidated. Render as an error.
          raise InvalidRequest.new("invalid_request",
            "redirect_uri does not match any registered URI", 400)
        end

        App.new(
          id: row[:id],
          client_id: params.client_id,
          slug: content["slug"]?.try(&.as_s?) || "",
          display_name: content["name"]?.try(&.as_s?) || "",
          description: content["description"]?.try(&.as_s?),
          redirect_uris: redirect_uris,
          allowed_origins: effective_allowed_origins(content),
          status: status,
          client_type: content["client_type"]?.try(&.as_s?) || "public",
        )
      end

      # Loads the `app.App` projection by `client_id` and checks
      # `status == "active"`. Returns nil when the client_id matches no
      # live row or the app is not active — the caller owns the failure
      # shape: the authorize endpoint raises its RFC error, the device
      # endpoints fold every failure into one non-disclosing answer. No
      # redirect-uri validation — the device flow carries none, and the
      # token tail re-checks only the live app state.
      def self.find_active_app(db : DB::Connection, client_id : String) : App?
        row = app_row(db, client_id)
        return nil unless row

        content = row[:content].as_h
        status = content["status"]?.try(&.as_s?) || "draft"
        return nil unless status == "active"

        App.new(
          id: row[:id],
          client_id: client_id,
          slug: content["slug"]?.try(&.as_s?) || "",
          display_name: content["name"]?.try(&.as_s?) || "",
          description: content["description"]?.try(&.as_s?),
          redirect_uris: redirect_uris_for(content),
          allowed_origins: effective_allowed_origins(content),
          status: status,
          client_type: content["client_type"]?.try(&.as_s?) || "public",
        )
      end

      # Effective redirect URIs: the stored list plus the derived automatic
      # address entries when app_hosting.domains is configured. The automatic
      # entry carries no path, so it matches any callback path on the app's
      # own derived host. `no_asset` apps have no automatic address.
      private def self.redirect_uris_for(content : Hash(String, JSON::Any)) : Array(String)
        uris = string_array(content["redirect_uris"]?)
        auto_origins(content).each do |origin|
          uris << origin unless uris.includes?(origin)
        end
        uris
      end

      # Effective allowed origins: stored entries plus the derived automatic
      # origins. Mirrors `OAuth::OriginCache` and keeps the consent surface
      # consistent with CORS. Stored entries that do not belong to the app
      # (e.g. legacy rows written before the ownership gate) are filtered
      # out rather than echoed.
      private def self.effective_allowed_origins(content : Hash(String, JSON::Any)) : Array(String)
        host = content["host"]?.try(&.as_s?)
        redirect_uris = string_array(content["redirect_uris"]?)
        slug = content["slug"]?.try(&.as_s?)
        no_asset = content["no_asset"]?.try(&.as_bool?) == true
        app_hosting = Facet::Config.instance.app_hosting
        origins = string_array(content["allowed_origins"]?).select do |origin|
          ::Facet::App::OriginPolicy.owned?(origin, host, redirect_uris, slug, no_asset, app_hosting)
        end
        auto_origins(content).each do |origin|
          origins << origin unless origins.includes?(origin)
        end
        origins
      end

      private def self.auto_origins(content : Hash(String, JSON::Any)) : Array(String)
        return [] of String if content["no_asset"]?.try(&.as_bool?) == true
        slug = content["slug"]?.try(&.as_s?) || ""
        Facet::Config.instance.app_hosting.origins_for(slug)
      end

      # ── Consent screen (GET /OAuth/authorize) ───────────────────────

      # Builds the consent screen data: the app metadata and, for every role
      # the account actually holds, whether it is usable for this app and (when
      # usable) its resolved `EffectiveScope`.
      #
      # Returns the screen even when no role is usable — the route will then
      # turn it into an `access_denied` redirect. This keeps the screen's
      # contract stable and lets the frontend show "no eligible role" when
      # the account reaches the endpoint manually.
      def self.build_consent(
        db : DB::Connection,
        account_id : String,
        params : Params,
      ) : ConsentScreen
        app = load_app(db, params)
        ineligible = [] of IneligibleRole
        usable = usable_roles_for_app(db, account_id, app, ineligible)
        account = account_info_for(db, account_id)

        ConsentScreen.new(
          app: app,
          roles: usable,
          params: params,
          requested_scope: params.scope,
          ineligible_roles: ineligible,
          account: account,
        )
      end

      # Public account summary for the consent surfaces. Returns nil when the
      # account disappeared between the session check and the screen render.
      def self.account_info_for(db : DB::Connection, account_id : String) : AccountInfo?
        row = IAM::Helpers.find_account_by_id(db, account_id)
        row.try { |r| account_info(r) }
      end

      # Builds the public account summary from an account row.
      def self.account_info(row : IAM::Helpers::AccountRow) : AccountInfo
        AccountInfo.new(
          id: row[:id],
          email: row[:email],
          display_name: row[:display_name],
        )
      end

      # Resolves every role the account holds that is usable with the
      # app's current grant set, each with its resolved `EffectiveScope`.
      # Shared by the browser consent screen (`build_consent`) and the
      # device-flow lookup — both surfaces must present the same
      # candidates, so the computation lives in one place. Raises
      # `InvalidRequest` for an unknown account.
      def self.usable_roles_for_app(
        db : DB::Connection,
        account_id : String,
        app : App,
        ineligible : Array(IneligibleRole)? = nil,
      ) : Array(UsableRole)
        app_scope = RBAC::AppScope.from_content(app.id,
          JSON.parse(%({"grants": #{content_grants_or_empty(db, app.id)}})))

        account = IAM::Helpers.find_account_by_id(db, account_id)
        raise InvalidRequest.new("invalid_request", "Unknown account", 400) unless account

        usable = [] of UsableRole
        account[:roles].each do |role_id|
          role_content = IAM::Helpers.find_role_content(db, role_id)
          next unless role_content
          active_role = RBAC::ActiveRole.from_projection_content(role_content)
          unless RBAC::GrantResolver.role_usable?(app_scope, active_role)
            missing = RBAC::GrantResolver.missing_required_actions(app_scope, active_role)
            reject_role(role_id, "missing_required_actions", missing, account_id, app.slug, ineligible)
            next
          end
          effective = RBAC::GrantResolver.resolve(app_scope, active_role)
          if effective.empty?
            reject_role(role_id, "empty_scope", [] of String, account_id, app.slug, ineligible)
            next
          end
          display_name = role_content["description"]?.try(&.as_s?)
          usable << UsableRole.new(
            role_id: role_id,
            display_name: display_name,
            effective_scope: effective,
          )
        end
        usable
      end

      # Records and logs one rejected role. The consent payload carries the
      # reason (the account's own roles on an authenticated screen); the server
      # log mirrors the app-owned API key path so an operator can diagnose an
      # `access_denied` the user never sees.
      private def self.reject_role(
        role_id : String,
        reason : String,
        missing : Array(String),
        account_id : String,
        app_slug : String,
        ineligible : Array(IneligibleRole)?,
      ) : Nil
        ineligible << IneligibleRole.new(role_id, reason, missing) if ineligible
        Log.warn do
          "OAuth consent role refused: account #{account_id}, role #{role_id}, app #{app_slug}, " \
          "reason #{reason}, missing actions #{missing.join(", ")}"
        end
      end

      # The device grant's election check: true when the account holds the
      # elected role, the role projection is live, and the role is usable
      # against the app's current grant set — the same rules
      # `issue_code` enforces on the authorize surface.
      #
      # The predicate form (no exceptions) fits the device approve
      # endpoint: it has no redirect to offer, so the redirect-eligible
      # `AccessDenied` split of the authorize branch does not apply. Every
      # failure maps to one `422 invalid_role` answer.
      def self.device_election_valid?(db : DB::Connection, account_id : String, app : App, elected_role : String) : Bool
        account = IAM::Helpers.find_account_by_id(db, account_id)
        return false unless account
        return false unless account[:roles].includes?(elected_role)

        role_content = IAM::Helpers.find_role_content(db, elected_role)
        return false unless role_content

        app_scope = RBAC::AppScope.from_content(app.id,
          JSON.parse(%({"grants": #{content_grants_or_empty(db, app.id)}})))
        active_role = RBAC::ActiveRole.from_projection_content(role_content)
        RBAC::GrantResolver.role_usable?(app_scope, active_role)
      end

      # ── Code issuance (POST /OAuth/authorize) ───────────────────

      # Validates the election shared by both issuance branches: the account
      # must exist, must hold the elected role, and the role projection
      # must still be live. Raises `InvalidRequest` for an unknown account
      # and `AccessDenied` (redirect-eligible) when the role is not held
      # or has vanished. Returns the role content for branch-specific
      # grant checks.
      private def self.validate_election(
        db : DB::Connection,
        account_id : String,
        params : Params,
        elected_role : String,
      ) : JSON::Any
        account = IAM::Helpers.find_account_by_id(db, account_id)
        raise InvalidRequest.new("invalid_request", "Unknown account", 400) unless account
        raise AccessDenied.new(params.redirect_uri, params.state) unless account[:roles].includes?(elected_role)

        role_content = IAM::Helpers.find_role_content(db, elected_role)
        unless role_content
          # The role disappeared between GET and POST. Treat as access_denied
          # (redirect) — the account's state is genuinely not eligable anymore.
          raise AccessDenied.new(params.redirect_uri, params.state)
        end

        role_content
      end

      # The inputs one code issuance shares across both authorize branches:
      # the elected consent plus the app binding and the audit attribution.
      # The MCP branch leaves `app` nil and sets `resource` / `mcp_role`.
      record Issuance,
        account_id : String,
        params : Params,
        elected_role : String,
        app_id : String,
        client_id : String,
        event_detail : String,
        app : String?,
        resource : String? = nil,
        mcp_role : String? = nil

      # Issues the code, writes the `consent_granted` audit event, and
      # builds the response. `app_id` is the app the code is bound to
      # ("" on the MCP branch). `app` on the audit event is nil on the
      # MCP branch — the MCP story is told by origin attribution in
      # mutations.meta, not by LoginEvent.app.
      private def self.issue_and_record(db : DB::Connection, iss : Issuance) : IssuedCode
        code = CodeStore.issue(
          account_id: iss.account_id,
          role_id: iss.elected_role,
          app_id: iss.app_id,
          client_id: iss.client_id,
          redirect_uri: iss.params.redirect_uri,
          code_challenge: iss.params.code_challenge,
          resource: iss.resource,
          mcp_role: iss.mcp_role,
        )
        IAM::Helpers.write_login_event(db, iss.account_id, "consent_granted", iss.event_detail, app: iss.app)
        IssuedCode.new(
          code: code,
          redirect_uri: iss.params.redirect_uri,
          state: iss.params.state,
          app_id: iss.app_id,
          role_id: iss.elected_role,
        )
      end

      # Issues an authorization code after the account has elected a role on
      # the consent screen. Validates the elected role is one of the usable
      # candidates (the account cannot self-escalate to a role they don't hold
      # or that fails the app's required actions), then delegates to
      # `CodeStore.issue`.
      #
      # A `consent_granted` `iam.LoginEvent` is written with app
      # attribution so an admin can answer "who authorized this app, under
      # which role, when" from the audit log alone.
      def self.issue_code(
        db : DB::Connection,
        account_id : String,
        params : Params,
        elected_role : String,
      ) : IssuedCode
        app = load_app(db, params)

        role_content = validate_election(db, account_id, params, elected_role)

        app_scope = RBAC::AppScope.from_content(app.id,
          JSON.parse(%({"grants": #{content_grants_or_empty(db, app.id)}})))
        active_role = RBAC::ActiveRole.from_projection_content(role_content)
        unless RBAC::GrantResolver.role_usable?(app_scope, active_role)
          raise AccessDenied.new(params.redirect_uri, params.state)
        end

        issue_and_record(db, Issuance.new(
          account_id: account_id,
          params: params,
          elected_role: elected_role,
          app_id: app.id,
          client_id: app.client_id,
          event_detail: "Role: #{elected_role} | App: #{app.slug}",
          app: app.id,
        ))
      end

      record IssuedCode,
        code : String,
        redirect_uri : String,
        state : String?,
        app_id : String,
        role_id : String

      # ── MCP branch ──────────────────────────────────────────────────

      # Builds the consent screen for the MCP branch of the authorize flow.
      # Skips `app.App` loading and `GrantResolver` entirely (decision D5):
      # MCP is not an app, so no grant intersection applies. Every role the
      # account holds is a candidate; the pinned `role` parameter narrows the
      # screen to it when present.
      #
      # `redirect_origin` is displayed on the consent screen as part of what
      # the account approves ("this will redirect to …") — the phase-1 control
      # for authorization-code solicitation.
      def self.build_mcp_consent(
        db : DB::Connection,
        account_id : String,
        params : Params,
        role : String?,
        redirect_origin : String,
      ) : MCPScreen
        validate_mcp_redirect_uri(db, params.client_id, params.redirect_uri)
        account = IAM::Helpers.find_account_by_id(db, account_id)
        raise InvalidRequest.new("invalid_request", "Unknown account", 400) unless account

        if role
          # A value that names no role document is a malformed request, not a
          # consent denial (B-157) — the client likely derived it from a stale
          # or hand-built resource URL. Answer `invalid_request` so the client
          # can fix the value. `access_denied` stays for a real role the
          # account does not hold.
          # `find_role_content` demands the qualified projection id and fails
          # loudly on any other shape, so a value without the `iam.Roles.`
          # prefix skips the lookup and falls into the B-201 answer below.
          role_content =
            if role.starts_with?("iam.Roles.")
              IAM::Helpers.find_role_content(db, role)
            end
          unless role_content
            # B-201: the 400 names the required shape — bare role names are
            # ambiguous across domains, the parameter always carries the
            # qualified projection id.
            raise InvalidRequest.new("invalid_request",
              "Unknown role '#{role}' — the role parameter is the qualified role id, e.g. `iam.Roles.admin`", 400)
          end
          unless account[:roles].includes?(role)
            # No silent fallback to default_role — reject outright.
            raise InvalidRequest.new("access_denied",
              "User does not hold the requested role '#{role}'", 403)
          end
          # A role whose connectivity excludes `mcp` cannot open the MCP
          # channel at all — the pinned screen denies with the same shape
          # as an unheld role.
          unless IAM::Helpers.mcp_channel?(role_content)
            raise InvalidRequest.new("access_denied",
              "Role '#{role}' does not exist or is not usable", 403)
          end
        end

        roles = mcp_usable_roles(db, account[:roles])
        unless roles.empty?
          held_ids = roles.map(&.role_id)
          if role && !held_ids.includes?(role)
            raise InvalidRequest.new("access_denied",
              "Role '#{role}' does not exist or is not usable", 403)
          end
        end

        MCPScreen.new(
          resource: required_resource(params),
          roles: roles,
          pinned_role: role,
          redirect_origin: redirect_origin,
          params: params,
          account: account_info(account),
        )
      end

      # Issues an authorization code on the MCP branch after consent.
      # Validates the elected role against the account's held roles (no silent
      # fallback), records `resource` + `mcp_role` into the code so the token
      # endpoint can bind `aud` without re-running app machinery.
      def self.issue_mcp_code(
        db : DB::Connection,
        account_id : String,
        params : Params,
        elected_role : String,
      ) : IssuedCode
        # The client_id must name a persisted registration whose registered
        # redirect list contains the presented target. Re-checking here as
        # well as at consent means a direct POST cannot skip the binding. A
        # violation is a request error, never a redirect (S7).
        validate_mcp_redirect_uri(db, params.client_id, params.redirect_uri)
        raise InvalidRequest.new("invalid_request", "Missing 'resource'", 400) if params.resource.nil?
        resource = params.resource.as(String)

        role_content = validate_election(db, account_id, params, elected_role)

        # The MCP branch is a connectivity channel: a role whose
        # `connectivity` list excludes `mcp` cannot elect into an MCP code.
        # Same denial shape as a role the account does not hold — a real
        # consent denial, not a malformed request. The gate lives here, not
        # in `validate_election`: delegated app tokens are never gated by
        # the field (see `doc/backend/oauth.md`).
        raise AccessDenied.new(params.redirect_uri, params.state) unless IAM::Helpers.mcp_channel?(role_content)

        # The URL pins the role: dispatch compares the token's `role` claim
        # against the `:role_slug` in the URL the token's `aud` points at, so
        # a code electing a role other than the resource names could only
        # mint a dead token. Runs after `validate_election` — a role the
        # account does not hold stays a redirect-eligible `access_denied`;
        # this gate is for an account that holds two roles and elects the
        # wrong one for this resource.
        resource_slug = MCP::ProtectedResource.role_slug_from_resource(resource)
        if resource_slug && resource_slug != elected_role
          raise InvalidRequest.new("invalid_request",
            "Role '#{elected_role}' does not match the requested resource", 403)
        end

        # `app` stays nil on MCP events — the MCP story is told by origin
        # attribution in mutations.meta, not by LoginEvent.app.
        issue_and_record(db, Issuance.new(
          account_id: account_id,
          params: params,
          elected_role: elected_role,
          app_id: "",
          client_id: params.client_id,
          event_detail: "Role: #{elected_role} | Resource: #{resource}",
          app: nil,
          resource: resource,
          mcp_role: elected_role,
        ))
      end

      # Validates an MCP authorize request's redirect URI against the persisted
      # client registration. The `client_id` must name a registration created
      # through `OAuth::Register`; the presented `redirect_uri` must pass the
      # shared shape rule (`OAuth::RedirectUri.valid_shape?`) and match one of
      # the registered `redirect_uris` exactly
      # (`OAuth::RedirectUri.match_exact?` — exact scheme, host, port, and
      # path, with only the explicit `*` loopback-port exception).
      # Raises `InvalidRequest` (rendered as a JSON error, never a redirect) on
      # a violation (S7).
      private def self.validate_mcp_redirect_uri(
        db : DB::Connection,
        client_id : String,
        redirect_uri : String,
      ) : Nil
        unless RedirectUri.valid_shape?(redirect_uri)
          raise InvalidRequest.new("invalid_request",
            "redirect_uri is not a usable redirect URI: https is allowed on any " \
            "host, http only on a loopback host (localhost, *.localhost, " \
            "127.0.0.1, ::1)", 400)
        end

        client = ClientStore.find(db, client_id)
        unless client
          raise InvalidRequest.new("invalid_client",
            "No registered OAuth client matches this client_id; register through /OAuth/register", 400)
        end

        unless RedirectUri.match_exact?(client.redirect_uris, redirect_uri)
          raise InvalidRequest.new("invalid_request",
            "redirect_uri does not match any registered URI", 400)
        end
      end

      # The MCP consent screen payload. `roles` lists every role the account
      # holds (each with its live effective scope for display); when the
      # request pins a role, `pinned_role` names it and the UI pre-elects it.
      record MCPScreen,
        resource : String,
        roles : Array(UsableRole),
        pinned_role : String?,
        redirect_origin : String,
        params : Params,
        account : AccountInfo? = nil

      # Resolves every held role into a `UsableRole` without any app-scope
      # intersection — the role's own permission map is authoritative (the
      # narrowing-selector invariant).
      private def self.mcp_usable_roles(db : DB::Connection, held_roles : Array(String)) : Array(UsableRole)
        held_roles.compact_map do |role_id|
          role_content = IAM::Helpers.find_role_content(db, role_id)
          next nil unless role_content
          active_role = RBAC::ActiveRole.from_projection_content(role_content)
          display_name = role_content["description"]?.try(&.as_s?)
          UsableRole.new(
            role_id: role_id,
            display_name: display_name,
            effective_scope: RBAC::EffectiveScope.from_active_role(active_role),
          )
        end
      end

      private def self.required_resource(params : Params) : String
        raise InvalidRequest.new("invalid_request", "Missing 'resource'", 400) if params.resource.nil?
        params.resource.as(String)
      end

      # ── Internals ──────────────────────────────────────────────────────

      Log = ::Log.for("facet.oauth.authorize")

      # Loads the `grants` array (or empty JSON array) from the app
      # projection. COALESCE maps an absent `grants` key to `[]` — the key is
      # optional on `app.App`, and a SQL NULL column fails the JSON::Any read
      # (B-270). Tolerates the Lua-round-trip empty-Hash quirk on `app.App`
      # documented in `doc/backend/app-system.md` → Quirks. Shared with the
      # token endpoint (`OAuth::Token`), which re-resolves the grant at
      # redemption time.
      def self.content_grants_or_empty(db : DB::Connection, app_id : String) : String
        row = db.query_one?(
          "SELECT COALESCE(content->'grants', '[]'::jsonb) FROM projections WHERE id = $1 AND deleted_at IS NULL",
          app_id,
          as: JSON::Any,
        )
        return "[]" if row.nil?
        case row.raw
        when Array then row.to_json
        when Hash  then row.as_h.empty? ? "[]" : row.to_json
        else            "[]"
        end
      end

      private def self.string_array(raw : JSON::Any?) : Array(String)
        return [] of String if raw.nil?
        case raw.raw
        when Array
          raw.as_a.compact_map(&.as_s?)
        else
          [] of String
        end
      end
    end
  end
end
