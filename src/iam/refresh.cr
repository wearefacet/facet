# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../error"
require "./credential_revocation"
require "./roles"
require "./live_principal"

module Facet
  module IAM
    # Handles token rotation (refresh) with optional role change.
    #
    # ## Reuse detection
    #
    # If a presented `refresh_id` matches neither the stored `refresh_id`
    # nor `prev_refresh_id` (grace window), the session is considered
    # stolen: the session is deleted and a `refresh_reuse` event is written.
    #
    # ## Delivery mode
    #
    # The session stores how login delivered its tokens (cookie vs body).
    # Refresh enforces the same channel: a body-mode session refreshes only
    # with `cookie: false`; a cookie-mode session rejects `cookie: false`.
    # A mismatch answers `422` before any state changes: no rotation, no
    # grace entry, no delete, no event (B-278).
    #
    # Reuse detection runs before the delivery-mode gate: a stale refresh id
    # is theft whatever the request's delivery mode, so it answers the honest
    # `401` instead of a misleading `422`.
    #
    # A successful refresh writes no LoginEvent — it runs on a clock, so the
    # rows would flood the audit log. The backend log carries the trace.
    module Refresh
      Log = ::Log.for("facet.iam.refresh")

      record TokensEmitted,
        result : TokenEmitter::Result

      # Rotates tokens and optionally changes the active role.
      #
      # * `db` — database connection
      # * `refresh_token` — the opaque `session_id.refresh_id` token
      # * `role` — optional new role to switch to
      # * `cookie` — whether to set cookies (vs. returning tokens in body).
      #   Must match the delivery mode the session stored at login; a
      #   mismatch answers 422 and rotates nothing.
      def self.call(
        db : DB::Connection,
        refresh_token : String,
        role : String? = nil,
        cookie : Bool = true,
        user_agent : String? = nil,
        ip : String? = nil,
      ) : TokensEmitted | Facet::ServiceError
        # 1. Parse the refresh token
        parts = refresh_token.split('.', 2)
        if parts.size != 2
          return Facet::ServiceError.new(401, "Invalid refresh token format")
        end
        session_id, presented_refresh_id = parts

        # 2. Load the session from Redis
        session = RedisSession.load(session_id)
        if session.nil?
          return Facet::ServiceError.new(401, "Session expired or not found")
        end

        # A session that escaped Redis deletion after a password write cannot
        # refresh: the durable password slot outlives the Redis outage.
        if CredentialRevocation.password_changed?(db, session)
          RedisSession.delete(session_id)
          return Facet::ServiceError.new(401, "Session revoked due to password change")
        end

        # 3. Session-kind gate. Only browser sessions refresh here. App and
        # MCP sessions use the OAuth token endpoint; an unknown legacy kind is
        # rejected conservatively. It runs before reuse detection so a refused
        # request never mutates session state — the holder still refreshes it
        # on its own path.
        if err = session_kind_refusal(session)
          return err
        end

        # 4. Reuse detection. A stale refresh id is theft whatever the
        # request's delivery mode, so this runs before the delivery-mode gate:
        # a stale token answers the honest `401`, not a misleading `422`.
        if err = reuse_refusal(db, session, session_id, presented_refresh_id)
          return err
        end

        # 5. Delivery-mode gate. The request's delivery mode must match the one
        # login stored. A mismatch answers `422` and rotates nothing: no
        # rotation, no grace entry, no delete, no event (B-278).
        if err = delivery_mismatch(session, cookie)
          return err
        end

        # 6. Re-run the login and live-principal checks: the account must
        # exist and be active, the role must still be servable (a roleless
        # account keeps the anonymous fallback, B-120), and the role document
        # must still exist. A disabled or suspended account loses its session
        # here; a role switch to an unassigned role still fails.
        principal = resolve_refresh_principal(db, session, session_id, role)
        return principal if principal.is_a?(Facet::ServiceError)
        account, effective_role, role_content = principal
        assigned_roles = account[:roles]

        # 9. Rotate the session
        new_refresh_id = RedisSession.rotate(session_id, active_role: effective_role,
          user_agent: user_agent, ip: ip)
        if new_refresh_id.nil?
          return Facet::ServiceError.new(500, "Session rotation failed")
        end

        # 10. Build permission manifest
        manifest = Helpers.build_permission_manifest(role_content)
        visible_tags = Helpers.build_visible_tags(role_content)

        # 11. Emit new tokens
        emit_result = TokenEmitter.emit(
          cookie: cookie,
          account_id: session.account_id,
          email: account[:email],
          display_name: account[:display_name],
          mfa_enabled: account[:mfa_enabled],
          active_role: effective_role,
          available_roles: assigned_roles,
          permissions: manifest[:permissions],
          session_id: session_id,
          refresh_id: new_refresh_id,
          scopes: manifest[:scopes],
          visible_tags: visible_tags,
        )

        # Successful refreshes write no LoginEvent: a session refreshes on a
        # clock (the access-token TTL), so per-refresh rows would flood the
        # audit log. Retention never frees those rows — a LoginEvent document
        # holds a single mutation, and compaction refuses a cut at idx 1.
        # This log line is the per-refresh trace; the reuse and failure
        # events keep their LoginEvent rows.
        Log.info { refresh_trace(session, session_id, effective_role) }

        TokensEmitted.new(result: emit_result)
      end

      # ── Private ──────────────────────────────────────────────────

      # The per-refresh trace line. App-scoped sessions carry the app id.
      private def self.refresh_trace(session : RedisSession::Session, session_id : String, effective_role : String) : String
        app = app_for_event(session)
        app_part = app ? ", app=#{app}" : ""
        "Refresh ok (account_id=#{session.account_id}, " \
        "session=#{session_id}, role=#{effective_role}#{app_part})"
      end

      # Returns the `403` error when the session is not an explicit browser
      # session; `nil` for a browser session. `IAM::Refresh` mints a full user
      # token, so app and MCP sessions must not refresh here: app reach is the
      # app ceiling (grant ∩ role) and MCP reach is audience-pinned. They
      # refresh through `OAuth::Refresh`. An unknown legacy kind (missing kind
      # on an unbound row) is ambiguous between browser and MCP and is refused
      # conservatively. The session is left intact — the holder still refreshes
      # it on its own path.
      private def self.session_kind_refusal(session : RedisSession::Session) : Facet::ServiceError?
        case session.kind
        when RedisSession::KIND_BROWSER
          nil
        when RedisSession::KIND_APP
          Facet::ServiceError.new(403,
            "App sessions cannot refresh here. Use the OAuth token endpoint.")
        when RedisSession::KIND_MCP
          Facet::ServiceError.new(403,
            "MCP sessions cannot refresh here. Use the OAuth token endpoint.")
        else
          Facet::ServiceError.new(403,
            "Session cannot refresh here. Sign in again.")
        end
      end

      # Returns the `422` error when the request's `cookie` flag does not
      # match the session's stored delivery mode; `nil` when the request may
      # proceed. A body-mode session refreshes only with `cookie: false`. A
      # cookie-mode session refreshes with the flag absent or `true`.
      private def self.delivery_mismatch(session : RedisSession::Session, cookie : Bool) : Facet::ServiceError?
        if session.token_delivery == RedisSession::DELIVERY_BODY && cookie
          Facet::ServiceError.new(422,
            "Token delivery mismatch: this session uses body mode. Send \"cookie\": false.")
        elsif session.token_delivery == RedisSession::DELIVERY_COOKIE && !cookie
          Facet::ServiceError.new(422,
            "Token delivery mismatch: this session uses cookie mode. Do not send \"cookie\": false.")
        end
      end

      # Reuse detection. Returns the `401` theft error when
      # `presented_refresh_id` matches neither the current nor the grace-window
      # id — after deleting the session and writing the `refresh_reuse` event;
      # `nil` when the request may proceed (`:valid` or `:grace`).
      private def self.reuse_refusal(
        db : DB::Connection,
        session : RedisSession::Session,
        session_id : String,
        presented_refresh_id : String,
      ) : Facet::ServiceError?
        return nil unless RedisSession.validate_refresh_id(session, presented_refresh_id) == :stale
        RedisSession.delete(session_id)
        Helpers.write_login_event(db, session.account_id, "refresh_reuse",
          "Refresh token reuse detected for session #{session_id}",
          app: app_for_event(session))
        Facet::ServiceError.new(401, "Session revoked due to token reuse")
      end

      # Resolves the live account, effective role, and role content for a
      # refresh. The account must exist and be active (a missing or inactive
      # account also deletes its session); a pinned session cannot switch
      # roles; the role must be assigned (the anonymous fallback is admitted
      # only when no explicit role switch was requested, B-120); and the role
      # projection must exist.
      private def self.resolve_refresh_principal(
        db : DB::Connection,
        session : RedisSession::Session,
        session_id : String,
        role : String?,
      ) : {Helpers::AccountRow, String, JSON::Any} | Facet::ServiceError
        account = Helpers.find_account_by_id(db, session.account_id)
        unless account
          RedisSession.delete(session_id)
          return Facet::ServiceError.new(401, "Account not found")
        end
        begin
          LivePrincipal.ensure_account_active!(account)
        rescue LivePrincipal::Invalid
          RedisSession.delete(session_id)
          return Facet::ServiceError.new(401, "Account is not active")
        end

        if err = pinned_role_refusal(session, role)
          return err
        end
        effective_role = role || session.active_role
        begin
          LivePrincipal.ensure_role_assigned!(account, session.account_id, effective_role,
            allow_anonymous_fallback: role.nil?)
        rescue LivePrincipal::Invalid
          return Facet::ServiceError.new(403, "Role not assigned")
        end

        role_content = begin
          LivePrincipal.role_content!(db, effective_role)
        rescue LivePrincipal::Invalid
          return Facet::ServiceError.new(403, "Role not found or disabled")
        end

        {account, effective_role, role_content}
      end

      # Returns the `403` error when a pinned session asks for a role switch;
      # `nil` otherwise. Defense in depth behind the session-kind gate.
      private def self.pinned_role_refusal(session : RedisSession::Session, role : String?) : Facet::ServiceError?
        return nil unless role && role != session.active_role
        return nil unless session.role_pinned
        Facet::ServiceError.new(403, "Role is pinned for this session")
      end

      # Returns the `app` for a LoginEvent: the app id when the session is
      # app-scoped, `nil` for ordinary browser sessions. The session stores
      # `app` as an empty string (not nil) for browser sessions, so the empty
      # case is normalized here to keep call sites branch-free.
      private def self.app_for_event(session : RedisSession::Session) : String?
        session.app.empty? ? nil : session.app
      end
    end
  end
end
