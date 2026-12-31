# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "kemal"
require "http"
require "../database"
require "../event"
require "../http/helpers"
require "../http/body_limit"
require "../iam/helpers"
require "../iam/jwt"
require "./authorize"
require "./client_info"
require "./device_store"
require "./logout"
require "./dpop"
require "./replay_cache"
require "./token"
require "./refresh"
require "./rate_limiter"
require "./discovery"
require "../util/client_ip"

module Facet
  module OAuth
    # HTTP routes for the Facet app authorization server.
    #
    # All endpoints live under `/OAuth/...`. This is **not** a general
    # OAuth provider — the endpoints serve Facet-registered applications
    # only. Discovery metadata at `/.well-known/oauth-authorization-server`
    # advertises this surface for off-the-shelf OAuth client libraries.
    module Routes
      # Redis key prefix for the per-account failed-code counter of the
      # device consent endpoints. Distinct from `RateLimiter::KEY_PREFIX`
      # so the buckets can never collide with a token-endpoint counter.
      private DEVICE_CODE_LIMIT_PREFIX = "oauth_device_code_rl:"

      # Renders the 429 body the two rate-limited endpoints share (the token
      # grant and dynamic client registration). B-387: the counter increments
      # before the cap check, so `Throttled.count` is always at least cap + 1 —
      # the message caps the reported count at the cap instead of showing the
      # post-increment value.
      private def self.rate_limit_description(throttled : RateLimiter::Throttled) : String
        "Rate limit exceeded (#{Math.min(throttled.count, throttled.cap)}/#{throttled.cap} per #{throttled.window_s}s)"
      end

      # Registers all OAuth routes on the Kemal router. OAuth 2.0 for Facet
      # apps. Uppercase first segment — an application route, not a domain id.
      def self.register : Nil
        # ── GET /OAuth/authorize ────────────────────────────────────
        #
        # Renders the consent screen. Requires the browser session so the
        # server knows who is consenting. The response is JSON describing
        # the app, the user's usable roles, and the resolved effective
        # scope per role — the frontend renders the consent UI from this
        # shape.
        #
        # When the request carries an RFC 8707 `resource` parameter naming a
        # per-role MCP resource, the MCP branch builds the screen instead:
        # no app metadata, every held role listed, and the redirect origin
        # displayed as part of what the user approves.
        get "/OAuth/authorize" do |env|
          account_id = current_account_id(env)
          unless account_id
            # No browser session — bounce to the frontend login. The login
            # page carries the user back to this authorize URL (with the full
            # query) after a successful sign-in via its `redirectTo` param.
            next redirect_to_login(env)
          end

          handle_authorize_get(env, account_id.as(String))
        end

        # ── POST /OAuth/authorize ───────────────────────────────────
        #
        # Consent confirm. The user has elected a role (and thus consented
        # to that role's effective scope with this app). The body carries
        # the same authorize params as the GET, plus `role` (the elected
        # role name). Issued codes are 60 seconds, single-use, bound to
        # the request context.
        post "/OAuth/authorize" do |env|
          account_id = current_account_id(env)
          unless account_id
            # 303 (not 302) so the browser re-issues the return trip as a GET
            # — a POST must never be replayed against the login page.
            next redirect_to_login(env, status: 303)
          end

          handle_authorize_post(env, account_id.as(String))
        end

        # ── POST /OAuth/token ──────────────────────────────────────
        #
        # Two grant types share this endpoint:
        # - `grant_type=authorization_code` — PKCE-protected; does not require
        #   a browser session.
        # - `grant_type=refresh_token` — rotates an existing app session. No
        #   PKCE; the refresh token is the bearer secret.
        # - `grant_type=urn:ietf:params:oauth:grant-type:device_code` — the
        #   RFC 8628 device grant: the CLI polls until the user approves or
        #   denies on the browser leg. No PKCE; the device code is the
        #   poller's claim check and the user's decision is the approval.
        #
        # The rate limiter counts `authorization_code` exchanges only;
        # `refresh_token` is exempt (the refresh floor is its guard) and the
        # device grant is exempt (its pacing is the stored poll interval,
        # enforced by `Token#device_grant`). All grants return the same
        # success JSON body shape (`access_token`, `token_type`,
        # `expires_in`, `refresh_token`). CORS preflight handled by
        # `OAuth::Cors`.
        post "/OAuth/token" do |env|
          handle_token_request(env)
        end

        # ── POST /OAuth/register ────────────────────────────────
        #
        # RFC 7591 dynamic client registration for MCP clients (see
        # `OAuth::Register`). Public by contract — a client holds no
        # session and no app registration before this call. Rate limited
        # per IP; CORS preflight handled by `OAuth::Cors`.
        post "/OAuth/register" do |env|
          handle_register_request(env)
        end

        # ── POST /OAuth/device_authorization ────────────────────────
        #
        # RFC 8628 device authorization grant, step 1: the CLI presents
        # its client_id and receives the device_code, the user_code, and
        # the verification URL the user opens on a second device. Public:
        # the CLI holds no session by definition. Rate limited per IP.
        post "/OAuth/device_authorization" do |env|
          handle_device_authorization(env)
        end

        # ── POST /OAuth/device/lookup ───────────────────────────────
        #
        # RFC 8628, browser leg. The Facet frontend posts the user code
        # the user typed and receives the consent payload (app metadata +
        # usable roles + requester fields) to render the approval screen.
        # Browser session required — the user must be signed in before the
        # server shows which app asks for what. Not in PUBLIC_ROUTES and
        # not in OAuth::Cors: these three /OAuth/device/* routes serve only
        # the same-origin Facet frontend, so no preflight or cross-origin
        # echo applies.
        post "/OAuth/device/lookup" do |env|
          account_id = current_account_id(env)
          unless account_id
            next Facet::HTTP::Helpers.write_json(env, 401, {error: "Authentication required"})
          end
          handle_device_lookup(env, account_id.as(String))
        end

        # ── POST /OAuth/device/approve ──────────────────────────────
        #
        # Consent confirm for the device grant. Same session + CSRF rules
        # as the other mutating browser routes; the body carries the user
        # code and the elected role. A 204 tells the frontend to signal
        # the CLI; the CLI picks the token up by polling.
        post "/OAuth/device/approve" do |env|
          account_id = current_account_id(env)
          unless account_id
            next Facet::HTTP::Helpers.write_json(env, 401, {error: "Authentication required"})
          end
          handle_device_approve(env, account_id.as(String))
        end

        # ── POST /OAuth/device/deny ─────────────────────────────────
        #
        # Consent refusal for the device grant. Same session + CSRF rules;
        # a denied record answers `access_denied` on every CLI poll until
        # it expires.
        post "/OAuth/device/deny" do |env|
          account_id = current_account_id(env)
          unless account_id
            next Facet::HTTP::Helpers.write_json(env, 401, {error: "Authentication required"})
          end
          handle_device_deny(env, account_id.as(String))
        end

        # ── GET /OAuth/logout ──────────────────────────────────────────
        #
        # RP-Initiated Logout for the browser OAuth flow. A browser app that
        # signs its user out sends the browser here with its `client_id` and
        # a registered `post_logout_redirect_uri` (an app redirect URI). The
        # route ends the Facet browser session, clears the session cookies,
        # and redirects back to the app. The return address is guarded: an
        # unknown app or an unregistered URI is answered with a protocol
        # error, never a redirect. Public: the route reads the browser session
        # itself and an already-signed-out visit is idempotent.
        get "/OAuth/logout" do |env|
          handle_logout(env)
        end
        post "/OAuth/logout" do |env|
          handle_logout(env)
        end

        # ── GET /.well-known/oauth-authorization-server ────────────────
        get "/.well-known/oauth-authorization-server" do |env|
          Facet::HTTP::Helpers.write_json(env, 200, Discovery.metadata)
        end

        # ── GET /OAuth/client-info ─────────────────────────────────
        #
        # Public client metadata for first-party CLI clients: the CLI
        # resolves its `client_id` by app slug before it starts the PKCE
        # authorize flow. No session — whitelisted in
        # `AuthHandler::PUBLIC_ROUTES`. Every failure path (unknown slug,
        # missing param, non-active app, missing `client_id`) returns the
        # same `404 unknown_client` body — no draft/disabled disclosure.
        get "/OAuth/client-info" do |env|
          handle_client_info(env)
        end
      end

      # ── GET /OAuth/client-info body ────────────────────────────────
      #
      # Extracted out of `register` to keep the Kemal-router method under
      # ameba's cyclomatic-complexity budget. `ClientInfo.find` folds all
      # failure paths into `nil`; this handler maps `nil` and the success
      # case onto their responses.
      private def self.handle_client_info(env) : Nil
        slug = env.params.query["slug"]?
        info = Database.with_db(:read_only) { |db| ClientInfo.find(db, slug) }
        return Facet::HTTP::Helpers.write_json(env, 404, {error: "unknown_client"}) unless info

        Facet::HTTP::Helpers.write_json(env, 200, {
          slug:        info.slug,
          client_id:   info.client_id,
          name:        info.name,
          client_type: info.client_type,
        })
      end

      # ── GET /OAuth/authorize body ──────────────────────────────
      #
      # Extracted out of `register` to keep the Kemal-router method under
      # ameba's cyclomatic-complexity budget. Branches on the RFC 8707
      # `resource` parameter: an MCP resource builds the MCP consent screen
      # (no app metadata, redirect origin displayed), otherwise the app
      # consent screen renders as before.
      private def self.handle_authorize_get(env, account_id : String) : Nil
        # Browser navigation (Accept: text/html) → hand off to the frontend
        # consent route. The frontend's own data fetch sends
        # `Accept: application/json` and receives the JSON payload below.
        # Content negotiation keeps `/OAuth/authorize` the single source
        # of truth for both the browser surface and the JSON API.
        if accepts_html?(env)
          redirect_to_consent(env)
          return
        end

        begin
          # The parse sits inside the guard: `Authorize.parse_params`
          # delegates required-field checks to `OAuth.require_present`, which
          # raises the base `EndpointError` — a missing `client_id` /
          # `redirect_uri` / `code_challenge` must answer the RFC 6749 error
          # body, never a 500 (B-151).
          params = parse_authorize_params(env)
          mcp_resource = params.resource.try { |r| MCP::ProtectedResource.role_slug_from_resource(r) }
          if mcp_resource
            source = parse_authorize_source(env)
            # The URL pins the role. An explicit `role` parameter wins; a
            # client that sends no `role` (every spec-following MCP client)
            # gets the resource's role slug — the consent screen pre-elects
            # it and issuance validates the match.
            pinned_role = source["role"]?.try(&.to_s) || mcp_resource
            redirect_origin = redirect_origin_of(params.redirect_uri)
            screen = Database.with_db(:read_only) do |db|
              Authorize.build_mcp_consent(db, account_id, params, pinned_role, redirect_origin)
            end
            Facet::HTTP::Helpers.write_json(env, 200, serialize_mcp_consent(screen))
            return
          end
          reject_bare_mcp_resource(params)
          screen = Database.with_db(:read_only) do |db|
            Authorize.build_consent(db, account_id, params)
          end
          Facet::HTTP::Helpers.write_json(env, 200, serialize_consent(screen))
        rescue ex : EndpointError
          # The base class, not `InvalidRequest`: the shared
          # `OAuth.require_present` raises the base for a missing parameter,
          # and the base escaping this handler answered 500 (B-151). A
          # missing authorize parameter is a client error (RFC 6749 §4.1.1),
          # never a server fault.
          error_response(env, ex)
        end
      end

      # ── POST /OAuth/authorize body ──────────────────────────────
      #
      # Extracted out of `register` to keep the Kemal-router method under
      # ameba's cyclomatic-complexity budget. Validates the elected `role`
      # and issues a single-use, 60-second code through the app branch or
      # the MCP branch. The code binds to the request context.
      private def self.handle_authorize_post(env, account_id : String) : Nil
        # Parse the body once — `env.request.body` is a one-shot IO. The
        # authorize params come from the body on POST (form-encoded or
        # JSON), and the elected `role` field lives in the same parsed
        # source rather than being read again from a possibly-empty body.
        # The role is NEVER taken from the query string on a POST — that
        # path would let a cached GET with `?role=...` silently elect a
        # role for the user without their explicit confirm.
        source = parse_authorize_source(env)
        begin
          params = Authorize.parse_params(
            client_id: source["client_id"]?,
            redirect_uri: source["redirect_uri"]?,
            state: source["state"]?,
            code_challenge: source["code_challenge"]?,
            code_challenge_method: source["code_challenge_method"]?,
            scope: source["scope"]?,
            resource: source["resource"]?,
          )
        rescue ex : EndpointError
          # The base class: `Authorize.parse_params` delegates required-field
          # checks to `OAuth.require_present`, which raises the base — a
          # rescue of `InvalidRequest` alone let it escape as a 500 (B-151).
          error_response(env, ex)
          return
        end
        elected_role = source["role"]?.try(&.to_s) || ""
        if elected_role.empty?
          return Facet::HTTP::Helpers.write_json(env, 422, {error: "Missing 'role' field"})
        end

        begin
          issued = Database.with_db do |db|
            if params.resource.try { |r| MCP::ProtectedResource.role_slug_from_resource(r) }
              Authorize.issue_mcp_code(db, account_id, params, elected_role)
            else
              reject_bare_mcp_resource(params)
              Authorize.issue_code(db, account_id, params, elected_role)
            end
          end
          Facet::HTTP::Helpers.write_json(env, 200, serialize_issued_code(issued))
        rescue ex : Authorize::AccessDenied
          # Redirect-eligible: zero usable roles or the elected role no
          # longer satisfies the app's required actions. `AccessDenied` does
          # not inherit `EndpointError` — it keeps its own rescue.
          Facet::HTTP::Helpers.write_json(env, 200, serialize_access_denied(ex))
        rescue ex : EndpointError
          # The base class, not `InvalidRequest` — same reason as the GET
          # handler (B-151): a missing authorize parameter must answer the
          # RFC 6749 error body, not a 500.
          error_response(env, ex)
        end
      end

      # ── POST /OAuth/register body ──────────────────────────
      #
      # Parses the RFC 7591 client-metadata JSON body, applies the per-IP
      # rate limit, and renders the 201 registration response. The body is
      # JSON only (RFC 7591 §2); a malformed body is
      # `invalid_client_metadata`. Extracted out of `register` to keep the
      # Kemal-router method under ameba's cyclomatic-complexity budget.
      private def self.handle_register_request(env) : Nil
        ip = Facet::Util::ClientIp.resolve(env.request.headers, env.request.remote_address, Facet::Config.instance.trusted_proxies)
        if throttled = RateLimiter.check_ip(ip, "register")
          env.response.headers["Retry-After"] = throttled.window_s.to_s
          return Facet::HTTP::Helpers.write_json(env, 429, {
            error:             "slow_down",
            error_description: rate_limit_description(throttled),
          })
        end

        begin
          registered = Database.with_db(:read_write) do |db|
            Register.call(db, parse_register_body(env))
          end
          Facet::HTTP::Helpers.write_json(env, 201, Register.response(registered))
        rescue ex : Register::Error
          error_response(env, ex)
        end
      end

      # The registration request body is a JSON client-metadata document.
      private def self.parse_register_body(env) : JSON::Any
        body = Facet::HTTP::Helpers.parse_body(env, HTTP::BodyLimit::OAUTH_JSON_BYTES) || ""
        JSON.parse(body)
      rescue JSON::ParseException
        raise Register::Error.new("invalid_client_metadata",
          "Request body is not a JSON client-metadata document", 400)
      end

      # Rejects an RFC 8707 `resource` that sits under the MCP prefix but
      # names no role (e.g. the bare `…/Api/_mcp`). Such a resource can never
      # satisfy the URL-pins-role dispatch contract — the token's `aud`
      # would fail the exact-match check against every `/Api/_mcp/:role_slug`
      # route — so it answers `invalid_target` (RFC 8707 §4) instead of the
      # misleading app-branch "Unknown client_id". Well-behaved clients get
      # the role-pinned resource from the path-carrying PRM (see
      # `MCP::Routes#unauthorized_with_prm`).
      private def self.reject_bare_mcp_resource(params : Authorize::Params) : Nil
        resource = params.resource
        return unless resource
        prefix = "#{MCP.base_url}#{MCP::PATH_PREFIX}"
        return unless resource.starts_with?(prefix)

        raise Authorize::InvalidRequest.new("invalid_target",
          "'resource' must name a role-pinned MCP endpoint (#{prefix}/<role_slug>)", 400)
      end

      # ── POST /OAuth/token body ─────────────────────────────────────
      #
      # Extracted out of `register` to keep the Kemal-router method under
      # ameba's cyclomatic-complexity budget. Two grant types share this
      # endpoint:
      # - `grant_type=authorization_code` — PKCE-protected; does not require
      #   a browser session.
      # - `grant_type=refresh_token` — rotates an existing app session. No
      #   PKCE; the refresh token is the bearer secret.
      #
      # The rate limiter (`OAuth::RateLimiter`, keyed on `(client_id, IP)`)
      # governs the `authorization_code` grant only. The counter targets
      # interactive exchanges — a one-shot, human-paced event an abuser can
      # hammer. Refresh runs on a clock: CLIs and agents renew on a
      # schedule, so counting refreshes would starve long-lived sessions.
      # The refresh grant is guarded instead by the refresh floor
      # (`OAuth::Refresh.REFRESH_FLOOR_S`) plus rotation and reuse
      # detection. Both grants return the same JSON body shape
      # (`access_token`, `token_type`, `expires_in`, `refresh_token`); no
      # `scope` member — the server advertises no scope vocabulary, so the
      # optional member is omitted (RFC 6749 §5.1). CORS preflight handled
      # by `OAuth::Cors`.
      private def self.handle_token_request(env) : Nil
        body_params = params_body(env)
        grant_type = body_params["grant_type"]?.try(&.to_s) || ""
        client_id = body_params["client_id"]?

        ip = Facet::Util::ClientIp.resolve(env.request.headers, env.request.remote_address, Facet::Config.instance.trusted_proxies)
        user_agent = env.request.headers["User-Agent"]?
        # The counter governs interactive exchanges only (see the module
        # header above). `refresh_token` is exempt — the floor is its guard.
        if grant_type == "authorization_code" && client_id && (throttled = RateLimiter.check(client_id, ip))
          env.response.headers["Retry-After"] = throttled.window_s.to_s
          return Facet::HTTP::Helpers.write_json(env, 429, {
            error:             "slow_down",
            error_description: rate_limit_description(throttled),
          })
        end

        # DPoP header + reconstructed `htu`. Both are derived from the Kemal
        # request only — `htu` does **not** consult `X-Forwarded-Proto` / -Host
        # (attacker-controlled when the proxy is misconfigured; see
        # `OAuth::HTU.reconstruct`). The same `htu` reaches `Token.call` and
        # `Refresh.call` so the verifier can compare it against the proof's
        # `htu` claim.
        dpop_proof = env.request.headers["DPoP"]?
        htu = OAuth::HTU.reconstruct(env.request.path)

        begin
          issued = Database.with_db do |db|
            dispatch_token_grant(db, grant_type, body_params, client_id, ip, user_agent, dpop_proof, htu)
          end
          # `Token::Issued` and `Refresh::Issued` are structurally identical
          # (same fields, same JSON shape); serialize with the same helper
          # so the client treats issuance and refresh uniformly.
          Facet::HTTP::Helpers.write_json(env, 200, serialize_token_response(issued))
        rescue ex : EndpointError
          # The base class covers both per-module error types AND any raise
          # of the base itself (e.g. a shared helper) — a missing form field
          # is a client error (RFC 6749 §5.2 `invalid_request`, 400), never
          # a 500 the monitoring system counts as a server fault (B-24).
          error_response(env, ex)
        end
      end

      # Dispatches to the per-grant-type service. Pulled out so the
      # `begin … rescue` block in `handle_token_request` stays simple enough
      # for ameba's complexity check.
      private def self.dispatch_token_grant(
        db : DB::Connection,
        grant_type : String,
        body_params : URI::Params,
        client_id : String?,
        ip : String?,
        user_agent : String?,
        dpop_proof : String?,
        htu : String,
      ) : Token::Issued | Refresh::Issued
        case grant_type
        when "authorization_code"
          code = body_params["code"]?
          redirect_uri = body_params["redirect_uri"]?
          code_verifier = body_params["code_verifier"]?
          Token.call(db, grant_type, code, redirect_uri, code_verifier, client_id,
            dpop_proof: dpop_proof, htu: htu, ip: ip, user_agent: user_agent)
        when "refresh_token"
          refresh_token = body_params["refresh_token"]?
          if refresh_token.nil? || refresh_token.to_s.empty?
            raise Token::Error.new("invalid_request", "Missing 'refresh_token'", 400)
          end
          # Refresh dispatch branches on the explicit session kind: an MCP
          # session goes to `Refresh.call_mcp`, everything else to
          # `Refresh.call` (which rejects non-app kinds itself). A malformed
          # token fails in both paths identically. Both paths receive the body
          # `client_id` and compare it against the client the code was
          # exchanged with (B-150).
          sid = refresh_token.to_s.split('.', 2)[0]?
          if sid && !sid.empty? && mcp_session?(sid)
            Refresh.call_mcp(db, refresh_token.to_s, client_id: client_id,
              ip: ip, user_agent: user_agent, dpop_proof: dpop_proof, htu: htu)
          else
            Refresh.call(db, refresh_token.to_s, client_id: client_id,
              ip: ip, user_agent: user_agent, dpop_proof: dpop_proof, htu: htu)
          end
        when Token::DEVICE_GRANT_TYPE
          handle_device_grant(db, body_params, client_id, ip, user_agent, dpop_proof, htu)
        else
          raise Token::Error.new("unsupported_grant_type",
            "Only grant_type=authorization_code, grant_type=refresh_token, and the device_code grant are supported", 400)
        end
      end

      # True when the Redis session behind `sid` carries the explicit MCP
      # session kind. Browser and app sessions route to `Refresh.call` (which
      # rejects non-app kinds); a legacy row without a kind is never inferred
      # to be MCP.
      private def self.mcp_session?(sid : String) : Bool
        session = IAM::RedisSession.load(sid)
        return false unless session
        session.kind == IAM::RedisSession::KIND_MCP
      end

      # ── Device authorization grant (RFC 8628) ──────────────────────

      # POST /OAuth/device_authorization body. Resolves the client, rate
      # limits per IP, issues the device + user code pair, and renders the
      # RFC 8628 §3.2 response. Every client-resolution failure — unknown
      # client_id, non-active app, slug outside `Device.ALLOWED_SLUGS`, a
      # `confidential` client type — answers the same `400
      # unauthorized_client` body: the endpoint never discloses which
      # check failed. A `resource` parameter is the MCP branch's address:
      # the device flow has no MCP leg, so it is refused with
      # `invalid_target` (RFC 8707) before anything else runs.
      private def self.handle_device_authorization(env) : Nil
        ip = Facet::Util::ClientIp.resolve(env.request.headers, env.request.remote_address, Facet::Config.instance.trusted_proxies)
        if throttled = RateLimiter.check_ip(ip, "device_authorization")
          env.response.headers["Retry-After"] = throttled.window_s.to_s
          return Facet::HTTP::Helpers.write_json(env, 429, {
            error:             "slow_down",
            error_description: rate_limit_description(throttled),
          })
        end

        body = params_body(env)
        if resource = body["resource"]?
          unless resource.empty?
            return Facet::HTTP::Helpers.write_json(env, 400, {
              error:             "invalid_target",
              error_description: "The device grant serves no MCP branch — omit 'resource'",
            })
          end
        end

        client_id = body["client_id"]?
        app = Database.with_db(:read_only) do |db|
          Authorize.find_active_app(db, client_id) if client_id
        end
        unless app && app.client_type == "public" && Device.allowed_slug?(app.slug)
          return Facet::HTTP::Helpers.write_json(env, 400, {error: "unauthorized_client"})
        end

        issued = DeviceStore.issue(
          client_id: app.client_id,
          app_id: app.id,
          requester_ip: ip,
          requester_ua: env.request.headers["User-Agent"]?,
        )
        verification_uri = "#{Discovery.issuer}/OAuthDevice"
        Facet::HTTP::Helpers.write_json(env, 200, {
          device_code:               issued.device_code,
          user_code:                 issued.user_code,
          verification_uri:          verification_uri,
          verification_uri_complete: "#{verification_uri}?user_code=#{URI.encode_www_form(issued.user_code)}",
          expires_in:                issued.expires_in,
          interval:                  issued.interval,
        })
      end

      # POST /OAuth/device/lookup body. Resolves the user code through the
      # store's index and renders the consent payload. Unknown, expired,
      # and already-used codes all answer the same `404 invalid_user_code`
      # body — no disclosure of which one it was. The failure counter
      # (per IP and per account) runs on this path only, so a successful
      # lookup never burns budget.
      private def self.handle_device_lookup(env, account_id : String) : Nil
        raw_body = Facet::HTTP::Helpers.parse_body(env, HTTP::BodyLimit::OAUTH_JSON_BYTES) || ""
        body = Facet::HTTP::Helpers.parse_json_object(env, raw_body)
        return unless body

        normalized = Device.normalize_user_code(body["user_code"]?.try(&.as_s?))
        record = normalized.empty? ? nil : DeviceStore.find_by_user_code(normalized)
        app = record.try do |rec|
          loaded = Database.with_db(:read_only) { |db| Authorize.find_active_app(db, rec.client_id) }
          loaded if loaded && Device.allowed_slug?(loaded.slug)
        end

        if record.nil? || app.nil?
          return device_code_failure(env, account_id)
        end

        ineligible = [] of Authorize::IneligibleRole
        roles = [] of Authorize::UsableRole
        account : Authorize::AccountInfo? = nil
        Database.with_db(:read_only) do |db|
          roles = Authorize.usable_roles_for_app(db, account_id, app, ineligible)
          account = Authorize.account_info_for(db, account_id)
        end
        expires_at = (Time.parse_rfc3339(record.created_at) + Device::DEVICE_CODE_TTL_S.seconds).to_rfc3339

        # The consent payload the browser authorize branch serves, plus the
        # device-specific requester fields: the state / requested_scope
        # members are nil — the device flow carries no authorize params.
        Facet::HTTP::Helpers.write_json(env, 200, {
          "app"              => serialize_consent_app(app),
          "roles"            => serialize_consent_roles(roles),
          "ineligible_roles" => serialize_ineligible_roles(ineligible),
          "account"          => serialize_consent_account(account),
          "state"            => nil,
          "requested_scope"  => nil,
          "requester_ip"     => record.requester_ip,
          "requester_ua"     => record.requester_ua,
          "expires_at"       => expires_at,
        })
      end

      # POST /OAuth/device/approve body. Validates the election with the
      # same rules the authorize POST applies, then flips the record to
      # approved through the store's atomic single-decision script. Role
      # failures answer `422 invalid_role` (the code is valid; the
      # election is not); an already-decided code answers `409
      # already_decided`.
      private def self.handle_device_approve(env, account_id : String) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)
        raw_body = Facet::HTTP::Helpers.parse_body(env, HTTP::BodyLimit::OAUTH_JSON_BYTES) || ""
        body = Facet::HTTP::Helpers.parse_json_object(env, raw_body)
        return unless body

        normalized = Device.normalize_user_code(body["user_code"]?.try(&.as_s?))
        elected_role = body["role"]?.try(&.as_s?)
        record = normalized.empty? ? nil : DeviceStore.find_by_user_code(normalized)
        return device_code_failure(env, account_id) unless record

        app = Database.with_db(:read_only) { |db| Authorize.find_active_app(db, record.client_id) }
        return device_code_failure(env, account_id) unless app && Device.allowed_slug?(app.slug)
        return Facet::HTTP::Helpers.write_json(env, 422, {error: "invalid_role"}) if elected_role.nil? || elected_role.empty?

        valid = Database.with_db do |db|
          Authorize.device_election_valid?(db, account_id, app, elected_role)
        end
        return Facet::HTTP::Helpers.write_json(env, 422, {error: "invalid_role"}) unless valid

        return Facet::HTTP::Helpers.write_json(env, 409, {error: "already_decided"}) unless DeviceStore.approve(normalized, account_id, elected_role)

        Database.with_db do |db|
          IAM::Helpers.write_login_event(db, account_id, "device_authorization_approved",
            "Role: #{elected_role} | App: #{app.slug} | Requester IP: #{record.requester_ip} | Requester UA: #{record.requester_ua}",
            app: app.id)
        end
        env.response.status_code = 204
      end

      # POST /OAuth/device/deny body. Flips the record to denied through
      # the store's atomic single-decision script. The denial is final for
      # the record's TTL — every later CLI poll answers `access_denied`.
      private def self.handle_device_deny(env, account_id : String) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env, api_key_bypass: true)
        raw_body = Facet::HTTP::Helpers.parse_body(env, HTTP::BodyLimit::OAUTH_JSON_BYTES) || ""
        body = Facet::HTTP::Helpers.parse_json_object(env, raw_body)
        return unless body

        normalized = Device.normalize_user_code(body["user_code"]?.try(&.as_s?))
        record = normalized.empty? ? nil : DeviceStore.find_by_user_code(normalized)
        return device_code_failure(env, account_id) unless record

        return Facet::HTTP::Helpers.write_json(env, 409, {error: "already_decided"}) unless DeviceStore.deny(normalized)

        # The app id lands on the audit event when the app still resolves;
        # a user can deny a request whose app was disabled in the meantime,
        # and the denial must still go through.
        app = Database.with_db(:read_only) { |db| Authorize.find_active_app(db, record.client_id) }
        Database.with_db do |db|
          IAM::Helpers.write_login_event(db, account_id, "device_authorization_denied",
            "App: #{app.try(&.slug) || record.client_id} | Requester IP: #{record.requester_ip} | Requester UA: #{record.requester_ua}",
            app: app.try(&.id))
        end
        env.response.status_code = 204
      end

      # Renders the shared failure answer for a browser-leg route that could
      # not resolve a user code: a 429 `slow_down` when the failed-code
      # budget is spent, otherwise the non-disclosing 404 `invalid_user_code`.
      # Every browser-leg route (lookup, approve, deny) funnels its failure
      # path through here, so a guessed code burns the same budget whichever
      # route it hits.
      private def self.device_code_failure(env, account_id : String) : Nil
        if throttled = failed_device_code_limit(env, account_id)
          env.response.headers["Retry-After"] = throttled.window_s.to_s
          return Facet::HTTP::Helpers.write_json(env, 429, {
            error:             "slow_down",
            error_description: rate_limit_description(throttled),
          })
        end
        Facet::HTTP::Helpers.write_json(env, 404, {error: "invalid_user_code"})
      end

      # Increments the failed-code counters — per IP first, then per
      # account — and returns the first crossed cap, nil otherwise. Called
      # on the failure path of every browser-leg route that resolves a user
      # code (lookup, approve, deny). The per-account counter mirrors
      # `RateLimiter`'s fixed-window incr + TTL pattern under its own
      # `oauth_device_code_rl:` prefix, so the buckets stay disjoint from
      # the token-endpoint counters.
      private def self.failed_device_code_limit(env, account_id : String) : RateLimiter::Throttled?
        ip = Facet::Util::ClientIp.resolve(env.request.headers, env.request.remote_address, Facet::Config.instance.trusted_proxies)
        RateLimiter.check_ip(ip, "device_code",
          cap: Device::CODE_RATE_LIMIT_CAP, window_s: Device::CODE_RATE_LIMIT_WINDOW_S) ||
          check_device_code_account_limit(account_id)
      end

      # The per-account fixed-window counter for failed device-code
      # resolutions.
      private def self.check_device_code_account_limit(account_id : String) : RateLimiter::Throttled?
        RateLimiter.check_key(
          "#{DEVICE_CODE_LIMIT_PREFIX}#{account_id}",
          Device::CODE_RATE_LIMIT_CAP,
          Device::CODE_RATE_LIMIT_WINDOW_S,
        )
      end

      # The device grant's token-endpoint dispatch: extracts the device
      # code and hands the grant to `Token.device_grant`, which verifies
      # the DPoP proof, branches on the record status, and issues through
      # the shared `issue_for_app` tail. All error paths raise
      # `Token::Error` — the route renders the RFC 6749 error body.
      private def self.handle_device_grant(
        db : DB::Connection,
        body_params : URI::Params,
        client_id : String?,
        ip : String?,
        user_agent : String?,
        dpop_proof : String?,
        htu : String,
      ) : Token::Issued
        device_code = body_params["device_code"]?
        if device_code.nil? || device_code.to_s.empty?
          raise Token::Error.new("invalid_request", "Missing 'device_code'", 400)
        end
        Token.device_grant(db, device_code.to_s, client_id,
          dpop_proof: dpop_proof, htu: htu, ip: ip, user_agent: user_agent)
      end

      # ── GET /OAuth/logout ─────────────────────────────────────────────
      #
      # Validates the registered return address, ends the browser session
      # named by the browser-session token, clears the session cookies, and
      # redirects to the return address (or the local login page when none was
      # given). An invalid client or unregistered return address answers the
      # RFC 6749 error body and never redirects.
      private def self.handle_logout(env) : Nil
        query = env.request.query_params
        body = env.request.method == "GET" ? query : params_body(env)
        pick = ->(name : String) { body[name]? || query[name]? }
        client_id = pick.call("client_id")
        return_uri = pick.call("post_logout_redirect_uri") ||
                     pick.call("redirect_uri") || pick.call("return_to")
        state = pick.call("state")

        target = begin
          Database.with_db(:read_only) do |db|
            Logout.resolve_target(db, client_id, return_uri, state)
          end
        rescue ex : EndpointError
          error_response(env, ex)
          return
        end

        if session_id = current_session_id(env)
          Database.with_db { |db| Facet::IAM::Logout.call(db, session_id) }
        end
        Event::Publisher.flush

        clear_session_cookies(env)

        location = target.try(&.redirect_uri) || "/Login"
        env.response.status_code = 302
        env.response.headers["Location"] = location
        env.response.content_type = "text/plain"
        env.response.print("Redirecting…")
      end

      # Clears the browser-session cookies. Mirrors the `POST /Api/iam/logout`
      # route: an expired epoch clears both cookies on the Facet origin.
      private def self.clear_session_cookies(env) : Nil
        env.response.cookies << ::HTTP::Cookie.new("auth_token", "", path: "/", expires: Time.utc(2000, 1, 1))
        env.response.cookies << ::HTTP::Cookie.new("refresh_token", "", path: "/", expires: Time.utc(2000, 1, 1))
      end

      # Redirects an unauthenticated authorize request to the frontend login
      # page, embedding the original authorize URL (path + full query) as the
      # `redirectTo` param the login flow already understands.
      #
      # The Location is **relative** — same-origin by construction. The
      # backend never needs to know the frontend's address: in dev the Caddy
      # proxy serves both surfaces on one origin, and in production a reverse
      # proxy does the same. This is why no `frontend_url` config key exists.
      #
      # The target is built from the request itself, but it still passes
      # through `safe_return_to?` — the guard keeps the redirect contract
      # honest if a future change ever sources the target from client input.
      private def self.redirect_to_login(env, status : Int32 = 302) : Nil
        target = "/OAuth/authorize"
        unless env.request.query.to_s.empty?
          target += "?#{env.request.query}"
        end
        unless safe_return_to?(target)
          env.response.status_code = 400
          env.response.content_type = "application/json"
          return env.response.print({error: "Invalid return_to"}.to_json)
        end

        env.response.status_code = status
        env.response.headers["Location"] = "/Login?redirectTo=#{URI.encode_path_segment(target)}"
        env.response.content_type = "text/plain"
        env.response.print("Redirecting to login…")
      end

      # Redirects an authenticated browser navigation to the frontend consent
      # route, preserving the full authorize query so the page can re-fetch the
      # consent payload. Relative and same-origin by construction — mirrors the
      # `/Login` bounce; the backend never needs the frontend's address.
      private def self.redirect_to_consent(env) : Nil
        target = "/OAuthConsent"
        unless env.request.query.to_s.empty?
          target += "?#{env.request.query}"
        end
        env.response.status_code = 302
        env.response.headers["Location"] = target
        env.response.content_type = "text/plain"
        env.response.print("Redirecting to consent…")
      end

      # Content-negotiation discriminator: a browser navigation advertises
      # `text/html` in `Accept`; the frontend's consent fetch sends
      # `application/json`. Anything else (no header, `*/*`) is treated as a
      # JSON API call and returns the payload.
      private def self.accepts_html?(env) : Bool
        accept = env.request.headers["Accept"]?
        return false unless accept
        accept.includes?("text/html")
      end

      # Open-redirect guard for the login return path. Accepts only a
      # path-absolute URL whose path is exactly `/OAuth/authorize` —
      # same-origin, authorize-only. Rejects scheme-relative (`//host`),
      # absolute URLs to any origin, other paths, and control characters.
      private def self.safe_return_to?(url : String) : Bool
        return false if url.empty?
        return false if url.byte_at(0) != 0x2f # not '/'-prefixed
        return false if url.starts_with?("//") # scheme-relative
        return false if url.matches?(/[[:cntrl:]]/)

        uri = URI.parse(url)
        return false unless uri.host.nil? && uri.scheme.nil?
        uri.path == "/OAuth/authorize"
      end

      # Extracts the authenticated account_id from the browser session. Uses
      # the existing `auth_token` cookie JWT without going through the full
      # `AuthHandler` (which is by design disabled in tests and requires
      # the route to be on the protected list). Returns nil when there is no
      # session or the session is expired.
      #
      # Only a human browser-session token may consent. An app token (`typ:
      # "app"`) or a preview token (`typ: "preview"`) is a machine credential
      # minted for a third party: accepting one here would let any app the
      # account authorized approve a device code — or an authorize request —
      # as the account, electing any role it holds. An `aud`-bearing token is
      # an MCP resource token, scoped to one role endpoint, and is refused for
      # the same reason. The `typ` default mirrors `AuthHandler`: a token with
      # no `typ` is a legacy browser-session token.
      private def self.current_account_id(env) : String?
        browser_session_payload(env).try(&.["sub"]?.try(&.as_s?))
      end

      # The Redis session id of the verified browser-session token, if any.
      private def self.current_session_id(env) : String?
        browser_session_payload(env).try(&.["sid"]?.try(&.as_s?))
      end

      # Verified browser-session claims. Only a human browser-session token
      # may consent or sign out here: the token must be signed by Facet, carry
      # `typ: "access"` (or the legacy absent default), and carry no `aud`. An
      # app token (`typ: "app"`) or a preview token (`typ: "preview"`) is a
      # machine credential, and an `aud` token is an MCP resource token — both
      # are refused.
      private def self.browser_session_payload(env) : Hash(String, JSON::Any)?
        bearer = bearer_token(env)
        return nil unless bearer
        decoded = IAM::JWT.decode(bearer, IAM::TokenEmitter.keys) rescue nil
        return nil unless decoded
        payload = decoded.payload

        typ = payload["typ"]?.try(&.as_s) || IAM::JWT::ACCESS_TOKEN_TYP
        return nil unless typ == IAM::JWT::ACCESS_TOKEN_TYP
        return nil if payload["aud"]?

        payload
      end

      # Pulls the raw access token from cookie or Authorization header —
      # the shared extractor restricted to the `Bearer` scheme.
      private def self.bearer_token(env) : String?
        Facet::HTTP::Helpers.extract_access_token(env, schemes: ["Bearer"])
      end

      # Parses the OAuth authorize params from the request. On a GET the
      # source is the query string; on a POST it is the form (or JSON) body.
      # Validates the S256 challenge method. The RFC 8707 `resource`
      # parameter selects the MCP branch when present.
      private def self.parse_authorize_params(env) : Authorize::Params
        source = parse_authorize_source(env)
        Authorize.parse_params(
          client_id: source["client_id"]?,
          redirect_uri: source["redirect_uri"]?,
          state: source["state"]?,
          code_challenge: source["code_challenge"]?,
          code_challenge_method: source["code_challenge_method"]?,
          scope: source["scope"]?,
          resource: source["resource"]?,
        )
      end

      # The single source-of-truth body parser. On a GET it returns the query
      # string params (no body to consume); on any other method it parses the
      # request body once into a `URI::Params`. Calling this twice on the same
      # request would yield an empty body the second time — handlers that need
      # both the OAuth params and the elected `role` field must capture the
      # return value once and reuse it.
      private def self.parse_authorize_source(env) : URI::Params
        if env.request.method == "GET"
          return env.request.query_params
        end
        params_body(env)
      end

      # Parses the POST body as URL-encoded form parameters. The token
      # endpoint receives `application/x-www-form-urlencoded` per RFC 6749.
      # The authorize POST accepts either form-encoded or JSON; both go
      # through this parser for simplicity.
      private def self.params_body(env) : URI::Params
        body = Facet::HTTP::Helpers.parse_body(env, HTTP::BodyLimit::OAUTH_JSON_BYTES) || ""
        content_type = env.request.headers["Content-Type"]? || ""
        if content_type.includes?("application/json")
          begin
            parsed = JSON.parse(body).as_h
            params = URI::Params.new
            parsed.each do |k, v|
              params[k] = v.to_s
            end
            return params
          rescue JSON::ParseException
            return URI::Params.new
          end
        end
        URI::Params.parse(body)
      end

      # Renders an OAuth endpoint error response. All OAuth protocol errors
      # subclass `EndpointError` (`Authorize::InvalidRequest`, `Token::Error`,
      # `Refresh::Error`, `Register::Error`, and the base itself); the base
      # parameter type lets a single helper serve the authorize and token
      # endpoints. The body is the RFC 6749 §5.2 shape (`error` +
      # `error_description`), so this stays a local wrapper beside
      # `HTTP::Helpers.error_response`.
      private def self.error_response(env, ex : EndpointError) : Nil
        env.response.status_code = ex.status
        env.response.content_type = "application/json"
        env.response.print({
          error:             ex.error_code,
          error_description: ex.message,
        }.to_json)
      end

      # The app metadata block of the consent payload. Shared by the
      # browser consent response (`serialize_consent`) and the device
      # lookup — one shape, two surfaces.
      private def self.serialize_consent_app(app : Authorize::App)
        {
          "id"              => app.id,
          "client_id"       => app.client_id,
          "slug"            => app.slug,
          "display_name"    => app.display_name,
          "description"     => app.description,
          "redirect_uris"   => app.redirect_uris,
          "allowed_origins" => app.allowed_origins,
          "status"          => app.status,
        }
      end

      # The usable-role list of the consent payload.
      private def self.serialize_consent_roles(roles : Array(Authorize::UsableRole))
        roles.map do |r|
          {
            "role_id"         => r.role_id,
            "display_name"    => r.display_name,
            "effective_scope" => Facet::OAuth.serialize_scope(r.effective_scope),
          }
        end
      end

      # The rejected roles of the consent payload — the caller's own roles,
      # each with its reason and (for missing_required_actions) the gap.
      private def self.serialize_ineligible_roles(roles : Array(Authorize::IneligibleRole))
        roles.map do |r|
          {
            "role_id"         => r.role_id,
            "reason"          => r.reason,
            "missing_actions" => r.missing_actions,
          }
        end
      end

      # The public account summary shown on the consent surfaces. `nil` when
      # the account vanished between session verification and screen render.
      private def self.serialize_consent_account(account : Authorize::AccountInfo?)
        return nil unless account
        {
          "id"           => account.id,
          "email"        => account.email,
          "display_name" => account.display_name,
        }
      end

      private def self.serialize_consent(screen : Authorize::ConsentScreen)
        {
          "app"              => serialize_consent_app(screen.app),
          "roles"            => serialize_consent_roles(screen.roles),
          "ineligible_roles" => serialize_ineligible_roles(screen.ineligible_roles),
          "account"          => serialize_consent_account(screen.account),
          "state"            => screen.params.state,
          "requested_scope"  => screen.requested_scope,
        }
      end

      # Serializes the MCP consent screen. Shape mirrors `serialize_consent`
      # minus the app block, plus the resource identifier and the redirect
      # origin the user is approving.
      private def self.serialize_mcp_consent(screen : Authorize::MCPScreen)
        roles = screen.roles.map do |r|
          {
            "role_id"         => r.role_id,
            "display_name"    => r.display_name,
            "effective_scope" => Facet::OAuth.serialize_scope(r.effective_scope),
          }
        end
        {
          "mcp"             => true,
          "resource"        => screen.resource,
          "roles"           => roles,
          "pinned_role"     => screen.pinned_role,
          "redirect_origin" => screen.redirect_origin,
          "account"         => serialize_consent_account(screen.account),
          "state"           => screen.params.state,
          "requested_scope" => screen.params.scope,
        }
      end

      # The scheme + host + port of a redirect URI — what the consent screen
      # displays as the destination the code will be sent to.
      private def self.redirect_origin_of(redirect_uri : String) : String
        uri = URI.parse(redirect_uri)
        host = uri.host || ""
        if uri.port
          "#{uri.scheme}://#{host}:#{uri.port}"
        else
          "#{uri.scheme}://#{host}"
        end
      end

      private def self.serialize_issued_code(issued : Authorize::IssuedCode)
        {
          "redirect_uri" => issued.redirect_uri,
          "code"         => issued.code,
          "state"        => issued.state,
          "app_id"       => issued.app_id,
          "role_id"      => issued.role_id,
          # RFC 9207 — the issuer identifier travels with the authorization
          # response so the client can verify the code came from the AS it
          # talked to (AS mix-up defence). Clients validate this before
          # redeeming the code.
          "iss" => Facet::OAuth::Discovery.issuer,
        }
      end

      private def self.serialize_access_denied(denied : Authorize::AccessDenied)
        {
          "redirect_uri" => denied.redirect_uri,
          "error"        => "access_denied",
          "state"        => denied.state,
        }
      end

      # Serializes a token-endpoint success response. `Token::Issued` and
      # `Refresh::Issued` are structurally identical records; both define the
      # same four fields. The union parameter type lets the same serializer
      # serve the `authorization_code` and `refresh_token` grant types. No
      # `scope` member — see `Token::Issued`.
      private def self.serialize_token_response(issued : Token::Issued | Refresh::Issued) : JSON::Any
        JSON::Any.new({
          "access_token"  => JSON::Any.new(issued.access_token),
          "token_type"    => JSON::Any.new(issued.token_type),
          "expires_in"    => JSON::Any.new(issued.expires_in),
          "refresh_token" => JSON::Any.new(issued.refresh_token),
        })
      end
    end
  end
end
