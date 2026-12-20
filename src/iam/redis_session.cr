# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "random/secure"
require "redis"
require "log"
require "./redis_script"

module Facet
  module IAM
    # Manages sessions in Redis.
    #
    # ## Key structure
    #
    # - `session:{session_id}` — hash: `{refresh_id, prev_refresh_id, account_id,
    #   active_role, created_at, last_used_at, refresh_issued_at, user_agent, ip,
    #   app, kind, audience, role_pinned, client_id, dpop_jkt, token_delivery}`
    # - `account_sessions:{account_id}` — set of session_id strings (device enumeration)
    #
    # ## Security model
    #
    # Session security comes from the `refresh_id` comparison and rotation,
    # not a signature. A session is a lookup key; the `refresh_id` is the
    # bearer secret presented by the client alongside the `session_id`.
    module RedisSession
      Log = ::Log.for("facet.iam.redis_session")
      # Ruby-compatible Redis key prefixes.
      #
      # `APP_SESSIONS_PREFIX` (`app_sessions:{app_id}`) is maintained only for
      # sessions created with a non-empty `app` field. Browser sessions leave
      # `app` empty and never touch that set.
      SESSION_PREFIX          = "session:"
      ACCOUNT_SESSIONS_PREFIX = "account_sessions:"
      APP_SESSIONS_PREFIX     = "app_sessions:"
      REFRESH_LIFETIME        = -> { Facet::Config.instance.iam.jwt.refresh_token_ttl }

      # Token-delivery mode of a session: how the login that created it
      # delivered the tokens. `DELIVERY_COOKIE` is the historical default —
      # the hash field is written only for body mode, so sessions without
      # the field read as cookie mode.
      TOKEN_DELIVERY_FIELD = "token_delivery"
      DELIVERY_COOKIE      = "cookie"
      DELIVERY_BODY        = "body"

      # Explicit session kind. Refresh routes accept only their own kind:
      # `IAM::Refresh` serves browser sessions, `OAuth::Refresh.call` serves app
      # sessions, and `OAuth::Refresh.call_mcp` serves MCP sessions.
      KIND_FIELD   = "kind"
      KIND_BROWSER = "browser"
      KIND_APP     = "app"
      KIND_MCP     = "mcp"
      # Missing kind on a legacy row with no app binding is ambiguous between
      # browser and MCP. It is kept unknown and rejected by every refresh path.
      KIND_UNKNOWN = ""

      AUDIENCE_FIELD         = "audience"
      ROLE_PINNED_FIELD      = "role_pinned"
      PASSWORD_VERSION_FIELD = "password_version"

      # An active session loaded from Redis.
      #
      # `app` is the `app.App` projection id for app sessions, or the
      # empty string for ordinary browser sessions. It is *not* consulted on the
      # access-token path — `AuthHandler` stays stateless. It is consulted only
      # at refresh (re-validation) and by the per-app revocation endpoints.
      #
      # `dpop_jkt` is the RFC 7638 JWK thumbprint the session's
      # tokens are bound to, or `nil` for plain bearer sessions. Set only at
      # app-session creation when the client presented a DPoP proof at
      # `/OAuth/token` (the opt-in path). Persisted across refreshes —
      # `rotate` never touches it. `OAuth::Refresh` requires a matching proof
      # whenever it is set.
      #
      # `refresh_issued_at` is the RFC-3339 stamp of the moment the current
      # `refresh_id` was issued (create or rotate). It backs the refresh
      # floor: `OAuth::Refresh` rejects a refresh presented sooner than
      # `REFRESH_FLOOR_S` after this moment. `last_used_at` would couple the
      # floor to the grace-window clock, so the floor reads this field
      # instead. A missing value fails open (the floor is skipped).
      #
      # `client_id` is the OAuth client that exchanged the code for an app
      # session. `OAuth::Refresh` requires the refresh grant to present the
      # same value; a mismatch answers `invalid_grant` and the session
      # survives. Browser sessions carry the empty string. `rotate` never
      # touches the field.
      #
      # `token_delivery` records how the login that created the session
      # delivered its tokens: `DELIVERY_BODY` when they rode the JSON body,
      # `DELIVERY_COOKIE` when they rode HttpOnly cookies. `IAM::Refresh`
      # gates on it — a body-mode session refreshes only with `cookie: false`.
      # The field is written only for body mode; absence reads as
      # `DELIVERY_COOKIE` (the historical default). Persists across
      # rotations — `rotate` never touches it.
      #
      # `password_version` is the version of the account's password slot when
      # the session was created. Refresh compares it with the live password
      # slot and revokes the session when the password changed. A legacy row
      # has no field (`nil`) and falls back to its creation time. `rotate`
      # never touches it.
      #
      # `kind` is the explicit session kind (`KIND_BROWSER`, `KIND_APP`,
      # `KIND_MCP`). `audience` is the MCP resource identifier on an MCP
      # session (empty otherwise). `role_pinned` locks the session role: app
      # and MCP sessions are pinned, browser sessions may switch roles.
      record Session,
        session_id : String,
        refresh_id : String,
        prev_refresh_id : String?,
        account_id : String,
        active_role : String,
        created_at : String,
        password_version : Int32?,
        last_used_at : String,
        user_agent : String?,
        ip : String?,
        app : String,
        client_id : String,
        dpop_jkt : String?,
        refresh_issued_at : String,
        token_delivery : String,
        kind : String,
        audience : String,
        role_pinned : Bool

      # ── Redis connection ─────────────────────────────────────────────

      # Returns a new Redis client for a long-lived owner. The caller must
      # close it. Per-call code must use `Facet::Redis.with_client` instead.
      # IAM shares the event system's Redis instance — there is no separate
      # IAM Redis config, and `event.url` is the single source of truth.
      def self.redis : ::Redis::Client
        Facet::Redis.client
      end

      # Creates the session hash and its account/app index entries in one
      # atomic step. KEYS contains the session key, the account set, and the
      # app set when the session has an app binding. ARGV contains the TTL,
      # the session id, then hash field/value pairs.
      CREATE_LUA = <<-LUA
        local ttl = tonumber(ARGV[1])
        if ttl == nil then
          return redis.error_reply("invalid TTL")
        end
        local session_id = ARGV[2]
        for i = 3, #ARGV, 2 do
          redis.call("HSET", KEYS[1], ARGV[i], ARGV[i + 1])
        end
        redis.call("EXPIRE", KEYS[1], ttl)
        redis.call("SADD", KEYS[2], session_id)
        redis.call("EXPIRE", KEYS[2], ttl)
        if #KEYS == 3 then
          redis.call("SADD", KEYS[3], session_id)
          redis.call("EXPIRE", KEYS[3], ttl)
        end
        return 1
      LUA

      # ── Create ─────────────────────────────────────────────────────

      # Creates a new browser session and stores it in Redis.
      #
      # Returns `{session_id, refresh_id}`. The session is explicitly marked
      # `KIND_BROWSER`; its `app` and `client_id` fields are empty. MCP sessions
      # use `create_mcp_session` and app sessions use `create_app_session`.
      def self.create(
        account_id : String,
        active_role : String,
        user_agent : String? = nil,
        ip : String? = nil,
        dpop_jkt : String? = nil,
        cookie_delivery : Bool = true,
        password_version : Int32? = nil,
      ) : {String, String}
        create_session(account_id, active_role, "", "", KIND_BROWSER, "", false,
          user_agent, ip, dpop_jkt, cookie_delivery, password_version)
      end

      # Creates a new app session. The session carries the `app.App`
      # projection id so `OAuth::Refresh` can re-load the app projection on the
      # next refresh. The opaque refresh token returned to the caller is the
      # same `{session_id}.{refresh_id}` shape as a browser-session token —
      # public clients hold it in memory only (no cross-site
      # cookie transport); reload costs one silent `/OAuth/authorize`
      # round-trip.
      #
      # `client_id` (required): the OAuth client that exchanged the code.
      # Stored on the session; `OAuth::Refresh` requires the refresh grant
      # to present the same value, so the token stays bound to the client
      # that earned it.
      #
      # `dpop_jkt` (optional): when the client presented a DPoP proof
      # at `/OAuth/token`, the JWK thumbprint is bound to the session and
      # required on every subsequent refresh. `nil` (the default) leaves a
      # plain bearer app session.
      def self.create_app_session(
        account_id : String,
        active_role : String,
        app : String,
        client_id : String,
        user_agent : String? = nil,
        ip : String? = nil,
        dpop_jkt : String? = nil,
        password_version : Int32? = nil,
      ) : {String, String}
        create_session(account_id, active_role, app, client_id, KIND_APP, "", true,
          user_agent, ip, dpop_jkt, password_version: password_version)
      end

      # Creates a new MCP session. The session is marked `KIND_MCP`, carries the
      # pinned `audience` (the MCP resource identifier) and the `client_id` that
      # exchanged the code, and pins its role. `OAuth::Refresh.call_mcp` requires
      # all three on refresh.
      def self.create_mcp_session(
        account_id : String,
        active_role : String,
        client_id : String,
        audience : String,
        user_agent : String? = nil,
        ip : String? = nil,
        dpop_jkt : String? = nil,
        password_version : Int32? = nil,
      ) : {String, String}
        create_session(account_id, active_role, "", client_id, KIND_MCP, audience, true,
          user_agent, ip, dpop_jkt, password_version: password_version)
      end

      # Shared write path. One Lua script writes the hash, sets its TTL, and
      # adds the session to the account's session set plus — when `app` is
      # non-empty — the app's session set with the same TTL. Optional fields
      # stay absent when they have no value.
      private def self.create_session(
        account_id : String,
        active_role : String,
        app : String,
        client_id : String,
        kind : String,
        audience : String,
        role_pinned : Bool,
        user_agent : String?,
        ip : String?,
        dpop_jkt : String? = nil,
        cookie_delivery : Bool = true,
        password_version : Int32? = nil,
      ) : {String, String}
        session_id = Random::Secure.hex(32)
        refresh_id = Random::Secure.hex(32)
        now = Time.utc.to_rfc3339

        fields = [
          "refresh_id", refresh_id,
          "account_id", account_id,
          "active_role", active_role,
          "created_at", now,
          "last_used_at", now,
          "refresh_issued_at", now,
          "user_agent", user_agent || "",
          "ip", ip || "",
          "app", app,
          KIND_FIELD, kind,
          AUDIENCE_FIELD, audience,
          ROLE_PINNED_FIELD, role_pinned ? "true" : "false",
        ]
        # Optional fields stay absent when they have no value.
        fields << "client_id" << client_id unless client_id.empty?
        fields << "dpop_jkt" << dpop_jkt if dpop_jkt
        fields << PASSWORD_VERSION_FIELD << password_version.to_s if password_version
        fields << TOKEN_DELIVERY_FIELD << DELIVERY_BODY unless cookie_delivery

        lifetime = REFRESH_LIFETIME.call
        key = "#{SESSION_PREFIX}#{session_id}"
        keys = [key, "#{ACCOUNT_SESSIONS_PREFIX}#{account_id}"]
        keys << "#{APP_SESSIONS_PREFIX}#{app}" unless app.empty?
        Facet::Redis.with_client do |redis|
          redis.eval(CREATE_LUA, keys: keys, args: [lifetime.to_s, session_id] + fields)
        end

        {session_id, refresh_id}
      end

      # ── Load ─────────────────────────────────────────────────────────

      # Loads a session by ID.
      #
      # Returns `nil` if the session does not exist or is expired.
      def self.load(session_id : String) : Session?
        Facet::Redis.with_client do |redis|
          raw = redis.hgetall("#{SESSION_PREFIX}#{session_id}")
          return nil if raw.is_a?(Array) && raw.empty?

          data = ::Redis.to_hash(raw.as(Array))
          return nil if data.empty?

          to_s = ->(v : ::Redis::Value) { v.is_a?(String) ? v : v.to_s }
          build_session(session_id, data, to_s)
        end
      end

      # Extracts a `Session` record from the parsed Redis hash. Pulled out of
      # `load` so ameba's cyclomatic-complexity check stays satisfied (`load`
      # drops to ~5 once the eight optional fields live in their own method).
      private def self.build_session(
        session_id : String,
        data : Hash(String, ::Redis::Value),
        to_s : ::Redis::Value -> String,
      ) : Session
        app = to_s.call(data["app"]? || "")
        kind = session_kind(to_s.call(data[KIND_FIELD]? || ""), app)
        role_pinned = role_pinned?(data[ROLE_PINNED_FIELD]?, kind, to_s)
        Session.new(
          session_id: session_id,
          refresh_id: to_s.call(data["refresh_id"]? || ""),
          prev_refresh_id: data["prev_refresh_id"]?.try { |v| to_s.call(v) },
          account_id: to_s.call(data["account_id"]? || ""),
          active_role: to_s.call(data["active_role"]? || ""),
          created_at: to_s.call(data["created_at"]? || ""),
          password_version: data[PASSWORD_VERSION_FIELD]?.try { |v| to_s.call(v).to_i? },
          last_used_at: to_s.call(data["last_used_at"]? || ""),
          user_agent: data["user_agent"]?.try { |v| to_s.call(v) }.try(&.presence),
          ip: data["ip"]?.try { |v| to_s.call(v) }.try(&.presence),
          app: app,
          client_id: to_s.call(data["client_id"]? || ""),
          dpop_jkt: data["dpop_jkt"]?.try { |v| to_s.call(v) }.try(&.presence),
          refresh_issued_at: to_s.call(data["refresh_issued_at"]? || ""),
          token_delivery: to_s.call(data[TOKEN_DELIVERY_FIELD]? || DELIVERY_COOKIE),
          kind: kind,
          audience: to_s.call(data[AUDIENCE_FIELD]? || ""),
          role_pinned: role_pinned,
        )
      end

      # Reads the explicit session kind. Rows written before session kinds
      # existed carry no field: an app-bound row is unambiguously app, while an
      # unbound row is ambiguous between browser and MCP and stays unknown.
      private def self.session_kind(raw : String, app : String) : String
        return raw unless raw.empty?
        app.empty? ? KIND_UNKNOWN : KIND_APP
      end

      # Reads the role-pinning flag. When the field is absent (legacy row), the
      # role is pinned for every kind except an explicit browser session.
      private def self.role_pinned?(raw : ::Redis::Value?, kind : String, to_s : ::Redis::Value -> String) : Bool
        if raw
          value = to_s.call(raw)
          return value == "true" || value == "1"
        end
        kind != KIND_BROWSER
      end

      # ── Rotation ─────────────────────────────────────────────────────

      # Rotates the refresh token: stores the current `refresh_id` as
      # `prev_refresh_id`, generates a new one, and resets the TTL.
      #
      # Returns the new `refresh_id`.
      #
      # ## Grace window
      #
      # After rotation, the previous `refresh_id` is accepted for a short
      # window (configured via `refresh_grace_window`) to handle parallel
      # refresh requests from legitimate clients.
      #
      # ## Atomicity
      #
      # The whole read-compare-write runs as one Lua script. The same script
      # restores the account/app memberships and aligns their TTLs with the
      # session TTL. The MCP workload
      # refreshes in parallel by default (agents fire concurrent tool calls);
      # the previous multi-round-trip implementation let two concurrent
      # rotations interleave their HSETs, and a third racing refresh could
      # trip reuse detection and revoke a legitimate session mid-conversation.
      # The script makes rotate atomic for REST and MCP alike.
      ROTATE_LUA = <<-LUA
        local k = KEYS[1]
        local ttl = tonumber(ARGV[1])
        local new_refresh = ARGV[2]
        local session_id = ARGV[3]
        if ttl == nil then
          return redis.error_reply("invalid TTL")
        end
        if redis.call("EXISTS", k) == 0 then
          return nil
        end
        local current = redis.call("HGET", k, "refresh_id")
        if not current or current == "" then
          return nil
        end
        local pinned = redis.call("HGET", k, "role_pinned")
        local role_locked = pinned == "true" or pinned == "1"
        if not pinned then
          local app = redis.call("HGET", k, "app")
          role_locked = app and app ~= ""
        end
        if role_locked then
          for i = 4, #ARGV, 2 do
            if ARGV[i] == "active_role" then
              return nil
            end
          end
        end
        local account_id = redis.call("HGET", k, "account_id")
        local app = redis.call("HGET", k, "app")
        redis.call("HSET", k, "prev_refresh_id", current)
        for i = 4, #ARGV, 2 do
          redis.call("HSET", k, ARGV[i], ARGV[i + 1])
        end
        redis.call("EXPIRE", k, ttl)
        if account_id and account_id ~= "" then
          local account_key = "account_sessions:" .. account_id
          redis.call("SADD", account_key, session_id)
          redis.call("EXPIRE", account_key, ttl)
        end
        if app and app ~= "" then
          local app_key = "app_sessions:" .. app
          redis.call("SADD", app_key, session_id)
          redis.call("EXPIRE", app_key, ttl)
        end
        return new_refresh
      LUA

      def self.rotate(
        session_id : String,
        active_role : String? = nil,
        user_agent : String? = nil,
        ip : String? = nil,
      ) : String?
        Facet::Redis.with_client do |redis|
          key = "#{SESSION_PREFIX}#{session_id}"

          new_refresh = Random::Secure.hex(32)
          now = Time.utc.to_rfc3339

          args = [REFRESH_LIFETIME.call.to_s, new_refresh, session_id,
                  "refresh_id", new_refresh, "last_used_at", now,
                  "refresh_issued_at", now]
          args << "active_role" << active_role if active_role
          args << "user_agent" << user_agent if user_agent
          args << "ip" << ip if ip

          result = redis.eval(ROTATE_LUA, keys: [key], args: args)
          result.is_a?(String) && result == new_refresh ? new_refresh : nil
        end
      rescue ex
        Log.error { "RedisSession.rotate failed: #{ex.message}" }
        nil
      end

      # ── Validation / Reuse detection ─────────────────────────────────

      # Validates a presented `refresh_id` against a loaded session.
      #
      # Returns:
      # - `:valid` — the presented ID matches the current `refresh_id`.
      # - `:grace` — the presented ID matches `prev_refresh_id` and is within
      #   the configured grace window (default 10 seconds).
      # - `:stale` — no match (possible theft).
      def self.validate_refresh_id(session : Session, presented : String) : Symbol
        if session.refresh_id == presented
          :valid
        elsif session.prev_refresh_id == presented
          grace_window = Facet::Config.instance.iam.jwt.refresh_grace_window
          last_used = Time.parse_rfc3339(session.last_used_at)
          if Time.utc - last_used <= grace_window.seconds
            :grace
          else
            :stale
          end
        else
          :stale
        end
      end

      # ── Delete ─────────────────────────────────────────────────────

      # Deletes the session hash and removes its account/app memberships in
      # one atomic step. Extra index keys let revocation clean a known set
      # even when the primary hash expired after enumeration.
      DELETE_LUA = <<-LUA
        local session_id = ARGV[1]
        local account_id = redis.call("HGET", KEYS[1], "account_id")
        local app = redis.call("HGET", KEYS[1], "app")
        redis.call("DEL", KEYS[1])
        if account_id and account_id ~= "" then
          redis.call("SREM", "account_sessions:" .. account_id, session_id)
        end
        if app and app ~= "" then
          redis.call("SREM", "app_sessions:" .. app, session_id)
        end
        for i = 2, #KEYS do
          redis.call("SREM", KEYS[i], session_id)
        end
        return 1
      LUA

      # Deletes a session and removes it from the account's session set and —
      # when the session was app-scoped — the app's session set. Idempotent.
      def self.delete(session_id : String) : Nil
        delete_with_indexes(session_id, [] of String)
      end

      private def self.delete_with_indexes(session_id : String, index_keys : Array(String)) : Nil
        Facet::Redis.with_client do |redis|
          delete_with_indexes(redis, session_id, index_keys)
        end
      end

      private def self.delete_with_indexes(redis : ::Redis::Client, session_id : String, index_keys : Array(String)) : Nil
        keys = ["#{SESSION_PREFIX}#{session_id}"] + index_keys
        redis.eval(DELETE_LUA, keys: keys, args: [session_id])
        nil
      end

      # Deletes every session bound to an app. Used by the per-app revocation
      # endpoint — the live access tokens remain valid until their ≤15-minute
      # TTL; the next refresh fails because the session is
      # gone. Idempotent.
      def self.delete_app_sessions(app : String) : Int32
        Facet::Redis.with_client do |redis|
          app_key = "#{APP_SESSIONS_PREFIX}#{app}"
          Facet::Redis::Script.reconcile_set(redis, app_key, SESSION_PREFIX)
          members = redis.smembers(app_key)
          arr = members.is_a?(Array) ? members : [] of ::Redis::Value
          arr.each do |sid|
            delete_with_indexes(redis, sid.to_s, [app_key])
          end
          # Do not delete the whole set: a session added after the enumeration
          # must keep its index entry.
          arr.size
        end
      end

      # Deletes every session bound to an account. Used by credential
      # revocation after a password reset/change or operator recovery — the
      # live access tokens remain valid until their short TTL, and every
      # refresh fails because the session is gone. Idempotent.
      def self.delete_account_sessions(account_id : String) : Int32
        Facet::Redis.with_client do |redis|
          account_key = "#{ACCOUNT_SESSIONS_PREFIX}#{account_id}"
          Facet::Redis::Script.reconcile_set(redis, account_key, SESSION_PREFIX)
          members = redis.smembers(account_key)
          arr = members.is_a?(Array) ? members : [] of ::Redis::Value
          arr.each { |sid| delete_with_indexes(redis, sid.to_s, [account_key]) }
          # Do not delete the whole set: a session added after the enumeration
          # must keep its index entry.
          arr.size
        end
      end

      # Lists the session ids an account holds for a specific app. The
      # app session set (`app_sessions:{app_id}`) is maintained only on app
      # sessions; this returns the intersection with the account's own session set
      # so the listing is scoped to the caller's sessions. Empty array when the
      # account holds no matching sessions. Returned in arbitrary order.
      def self.list_account_app_sessions(account_id : String, app : String) : Array(String)
        Facet::Redis.with_client do |redis|
          account_key = "#{ACCOUNT_SESSIONS_PREFIX}#{account_id}"
          app_key = "#{APP_SESSIONS_PREFIX}#{app}"
          Facet::Redis::Script.reconcile_set(redis, account_key, SESSION_PREFIX)
          Facet::Redis::Script.reconcile_set(redis, app_key, SESSION_PREFIX)
          account_members = redis.smembers(account_key)
          account_arr = account_members.is_a?(Array) ? account_members : [] of ::Redis::Value
          return [] of String if account_arr.empty?
          app_members = redis.smembers(app_key)
          app_arr = app_members.is_a?(Array) ? app_members : [] of ::Redis::Value
          return [] of String if app_arr.empty?
          app_set = app_arr.map(&.to_s).to_set
          account_arr.map(&.to_s).select { |sid| app_set.includes?(sid) }
        end
      end

      # ── List account sessions ───────────────────────────────────────────

      # Returns all session IDs for an account (device enumeration).
      def self.list_account_sessions(account_id : String) : Array(String)
        Facet::Redis.with_client do |redis|
          account_key = "#{ACCOUNT_SESSIONS_PREFIX}#{account_id}"
          Facet::Redis::Script.reconcile_set(redis, account_key, SESSION_PREFIX)
          result = redis.smembers(account_key)
          arr = result.is_a?(Array) ? result : [] of ::Redis::Value
          arr.map(&.to_s)
        end
      end
    end
  end
end
