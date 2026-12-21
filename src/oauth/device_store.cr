# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "base64"
require "openssl"
require "redis"
require "../iam/redis"

module Facet
  module OAuth
    # Constants and small helpers for the RFC 8628 device authorization
    # grant. The grant serves `facet-cli`, the first-party command line
    # client: the CLI holds no browser, so the user approves the request on
    # a separate device through the Facet frontend.
    #
    # `ALLOWED_SLUGS` names the apps that may use the grant. The list is a
    # constant for v1 (decision D2 of the plan): no `app.App` schema field.
    # A per-app flag on the document is the next step when a second client
    # needs the grant — extend the `app.App` content with a boolean, then
    # replace this set with a read of that field.
    module Device
      # The app slugs allowed to start the device grant.
      ALLOWED_SLUGS = {"facet-cli"}

      # Lifetime of a device code and its user-code index, in seconds.
      # The user approves within this window; the record dies with it.
      DEVICE_CODE_TTL_S = 600

      # The polling interval the endpoint returns to the CLI, in seconds.
      # The token endpoint enforces it with `slow_down` (RFC 8628 §3.5).
      POLL_INTERVAL_S = 5

      # Size of the user code. 8 characters over a 20-letter alphabet give
      # 2.5 × 10^10 combinations — enough entropy for a 10-minute window
      # behind a rate-limited lookup.
      USER_CODE_LENGTH = 8

      # The user-code alphabet: 20 chars, no vowels, no look-alikes. No
      # vowels stop the code from spelling a word; no look-alikes (`0/O`,
      # `1/I/L`) stop a mistyped code from matching another code.
      USER_CODE_ALPHABET = "BCDFGHJKLMNPQRSTVWXZ"

      # The failed-code rate limit on the browser-leg routes (lookup,
      # approve, deny): per IP and per account, 10 failures per 600 seconds.
      # A user who mistypes needs a handful of tries; a brute-force sweep
      # hits the cap. The budget is shared across the three routes so a
      # guessed code burns it whichever route it hits — approve/deny cannot
      # be used to bypass the lookup throttle.
      CODE_RATE_LIMIT_CAP      =  10
      CODE_RATE_LIMIT_WINDOW_S = 600

      # True when the slug may start the device grant.
      def self.allowed_slug?(slug : String) : Bool
        ALLOWED_SLUGS.includes?(slug)
      end

      # Generates one user code: `USER_CODE_LENGTH` characters drawn from
      # the alphabet with a cryptographically secure generator. The string
      # carries no dash — `format_user_code` adds the display form.
      def self.generate_user_code : String
        String.build(USER_CODE_LENGTH) do |builder|
          USER_CODE_LENGTH.times do
            builder << USER_CODE_ALPHABET[Random::Secure.rand(USER_CODE_ALPHABET.size)]
          end
        end
      end

      # Renders the display form `XXXX-XXXX`. The dash breaks the code in
      # two so a user can read it aloud over a call. A string that is not
      # the expected length passes through unchanged.
      def self.format_user_code(normalized : String) : String
        half = USER_CODE_LENGTH // 2
        return normalized unless normalized.size == USER_CODE_LENGTH
        "#{normalized[0, half]}-#{normalized[half..]}"
      end

      # Normalizes a user code for lookup: uppercase, then dashes and
      # spaces removed. Users type the code with or without the dash, in
      # any case; all forms resolve to the same stored value.
      def self.normalize_user_code(code : String?) : String
        return "" if code.nil?
        code.upcase.delete("- ")
      end
    end

    # Redis-backed store for the RFC 8628 device authorization grant.
    # Mirrors `OAuth::CodeStore`: same record style, same key layout, same
    # Lua-driven atomic operations, same `Facet::Redis.client` factory.
    #
    # One issue creates two keys with equal TTLs:
    #
    # - `oauth_device:<sha256(device_code)>` — the record hash. The CLI
    #   holds the raw `device_code`; only its SHA-256 hex lands in Redis,
    #   so a Redis dump does not leak usable device codes.
    # - `oauth_user_code:<NORMALIZED>` — the index. It maps the code the
    #   user types to the device record key. The browser surfaces resolve
    #   the record through it; the CLI never sees a user code.
    #
    # ## Security properties
    #
    # - **One decision.** `approve` and `deny` flip the record's `status`
    #   through a Lua script that fires only while the status is
    #   `pending`. A second decision of either kind returns `false` — the
    #   route answers `409 already_decided`.
    # - **Single-use approval.** `redeem` reads the record, requires
    #   `status == "approved"`, and deletes both keys in the same atomic
    #   step. Two concurrent redeems cannot both see the record; the
    #   loser answers `nil` and the token endpoint answers
    #   `expired_token`.
    # - **Denial is final for the window.** `deny` keeps the record (with
    #   `status = denied`) until the TTL ends. Every later poll answers
    #   `access_denied` instead of a misleading `expired_token`. Only a
    #   successful redeem deletes the record early.
    # - **TTL-bounded.** Both keys expire after
    #   `Device::DEVICE_CODE_TTL_S`. An abandoned request cleans itself
    #   up; `find_by_user_code` answers `nil` for expired codes.
    module DeviceStore
      # The device record hash prefix; the suffix is the SHA-256 hex of the
      # raw device code.
      KEY_PREFIX = "oauth_device:"

      # The user-code index prefix; the suffix is the normalized user code.
      USER_CODE_PREFIX = "oauth_user_code:"

      # Record status values.
      STATUS_PENDING  = "pending"
      STATUS_APPROVED = "approved"
      STATUS_DENIED   = "denied"

      # Retry budget for user-code allocation. The alphabet gives
      # 2.5 × 10^10 combinations, so a collision needs bad luck or a
      # deliberate flood; five attempts absorb the race, and exhaustion
      # raises instead of overwriting another request's index.
      USER_CODE_ATTEMPTS = 5

      # The step added to the stored interval on every `slow_down`
      # (RFC 8628 §3.5).
      SLOW_DOWN_STEP_S = 5

      # Raised when `issue` cannot allocate a unique user code within its
      # retry budget. The route surfaces it as a 500 — a store that cannot
      # allocate is a server fault, not a client error.
      class Error < Exception
      end

      # The issuance response fields the route returns to the CLI. The
      # verification URIs are not stored and not carried here — the route
      # composes them from `Discovery.issuer` at response time.
      record IssuedDevice,
        device_code : String,
        user_code : String, # display form "XXXX-XXXX"
        expires_in : Int32,
        interval : Int32

      # The device record, as the store reads it back. `account_id` and
      # `role_id` are nil until the user approves; `last_poll_at` is nil
      # until the first token-endpoint poll.
      record Record,
        client_id : String,
        app_id : String,
        status : String,
        user_code : String, # normalized form
        created_at : String,
        interval : Int32,
        account_id : String? = nil,
        role_id : String? = nil,
        last_poll_at : String? = nil,
        requester_ip : String? = nil,
        requester_ua : String? = nil

      # Issues both keys in one atomic step. The script refuses when the
      # user-code index key already exists — the caller retries with a
      # fresh code instead of stealing another request's lookup.
      ISSUE_LUA = <<-LUA
        local device_key = KEYS[1]
        local code_key = KEYS[2]
        local ttl = tonumber(ARGV[1])
        local code_sha = ARGV[2]
        if redis.call("EXISTS", code_key) == 1 then
          return 0
        end
        for i = 3, #ARGV, 2 do
          redis.call("HSET", device_key, ARGV[i], ARGV[i + 1])
        end
        redis.call("EXPIRE", device_key, ttl)
        redis.call("SET", code_key, code_sha, "EX", ttl)
        return 1
      LUA

      # Flips `pending` to `approved` and binds the account and role. The
      # script fires only while the status is `pending` — one decision,
      # atomic against concurrent approvals and denials.
      APPROVE_LUA = <<-LUA
        local device_key = KEYS[1]
        if redis.call("EXISTS", device_key) == 0 then
          return 0
        end
        local status = redis.call("HGET", device_key, "status")
        if status ~= "pending" then
          return 0
        end
        redis.call("HSET", device_key, "status", "approved",
          "account_id", ARGV[1], "role_id", ARGV[2])
        return 1
      LUA

      # Flips `pending` to `denied`. Same single-decision rule as the
      # approval; the record stays in place so later polls answer
      # `access_denied` for the rest of the TTL.
      DENY_LUA = <<-LUA
        local device_key = KEYS[1]
        if redis.call("EXISTS", device_key) == 0 then
          return 0
        end
        local status = redis.call("HGET", device_key, "status")
        if status ~= "pending" then
          return 0
        end
        redis.call("HSET", device_key, "status", "denied")
        return 1
      LUA

      # Single-use redeem. Requires `status == "approved"`, returns the
      # record fields, and deletes both keys in the same atomic step. A
      # pending or denied record answers `nil` and survives.
      REDEEM_LUA = <<-LUA
        local device_key = KEYS[1]
        local code_key = KEYS[2]
        if redis.call("EXISTS", device_key) == 0 then
          return nil
        end
        local status = redis.call("HGET", device_key, "status")
        if status ~= "approved" then
          return nil
        end
        local fields = redis.call("HGETALL", device_key)
        redis.call("DEL", device_key)
        redis.call("DEL", code_key)
        return fields
      LUA

      # Raises the stored interval by `SLOW_DOWN_STEP_S`. The read and the
      # write are one atomic step, so two racing polls cannot lose an
      # increment and let a fast client reset the pace.
      SLOW_DOWN_LUA = <<-LUA
        local device_key = KEYS[1]
        if redis.call("EXISTS", device_key) == 0 then
          return nil
        end
        local interval = tonumber(redis.call("HGET", device_key, "interval"))
        if interval == nil then
          interval = tonumber(ARGV[1])
        end
        redis.call("HSET", device_key, "interval", tostring(interval + tonumber(ARGV[2])))
        return 1
      LUA

      # Stamps a live record only. A poll that raced expiry must not recreate
      # a partial hash without a TTL.
      RECORD_POLL_LUA = <<-LUA
        local device_key = KEYS[1]
        if redis.call("EXISTS", device_key) == 0 then
          return nil
        end
        redis.call("HSET", device_key, "last_poll_at", ARGV[1])
        return 1
      LUA

      # Creates a device record and its user-code index. Returns the
      # issuance response the route returns to the CLI. The raw
      # `device_code` exists only here and in the response — Redis holds
      # its SHA-256.
      def self.issue(
        client_id : String,
        app_id : String,
        requester_ip : String?,
        requester_ua : String?,
      ) : IssuedDevice
        Facet::Redis.with_client do |redis|
          USER_CODE_ATTEMPTS.times do
            device_code = Random::Secure.urlsafe_base64(32)
            sha = device_code_hash(device_code)
            normalized = Device.generate_user_code
            args = [
              Device::DEVICE_CODE_TTL_S.to_s,
              sha,
              "client_id", client_id,
              "app_id", app_id,
              "status", STATUS_PENDING,
              "user_code", normalized,
              "created_at", Time.utc.to_rfc3339,
              "interval", Device::POLL_INTERVAL_S.to_s,
            ]
            args += ["requester_ip", requester_ip] if requester_ip
            args += ["requester_ua", requester_ua] if requester_ua

            result = redis.eval(ISSUE_LUA, keys: [key_for(sha), user_code_key_for(normalized)], args: args)
            if result.is_a?(Int64) && result == 1_i64
              return IssuedDevice.new(
                device_code: device_code,
                user_code: Device.format_user_code(normalized),
                expires_in: Device::DEVICE_CODE_TTL_S,
                interval: Device::POLL_INTERVAL_S,
              )
            end
            # Collision: the user code is already indexed by another live
            # request. Retry with a fresh pair.
          end
          raise Error.new("Could not allocate a unique user code after #{USER_CODE_ATTEMPTS} attempts")
        end
      end

      # Reads the record for a raw device code. Non-destructive — the
      # token endpoint polls it on every request and branches on the
      # status. Returns nil for an unknown or expired code.
      def self.find_by_device_code(device_code : String) : Record?
        find_by_key(key_for(device_code_hash(device_code)))
      end

      # Reads the record through the user-code index. Returns nil for an
      # unknown code — the index dies with the record, so an expired or
      # redeemed code resolves to nil the same way.
      def self.find_by_user_code(normalized_code : String) : Record?
        sha = Facet::Redis.with_client do |redis|
          redis.get(user_code_key_for(normalized_code))
        end
        return nil unless sha.is_a?(String)
        find_by_key(key_for(sha))
      end

      # Approves the request: flips `pending` to `approved` and binds the
      # account and role the user elected. Returns false when the code is
      # unknown, expired, or already decided — the route maps false to its
      # `409 already_decided` answer.
      def self.approve(normalized_code : String, account_id : String, role_id : String) : Bool
        Facet::Redis.with_client do |redis|
          sha = redis.get(user_code_key_for(normalized_code))
          return false unless sha.is_a?(String)
          result = redis.eval(APPROVE_LUA, keys: [key_for(sha)], args: [account_id, role_id])
          result.is_a?(Int64) && result == 1_i64
        end
      end

      # Denies the request: flips `pending` to `denied`. The record stays
      # until the TTL ends, so a CLI that polls after the denial keeps
      # seeing `access_denied` (RFC 8628 §3.5). Returns false when the
      # code is unknown, expired, or already decided.
      def self.deny(normalized_code : String) : Bool
        Facet::Redis.with_client do |redis|
          sha = redis.get(user_code_key_for(normalized_code))
          return false unless sha.is_a?(String)
          result = redis.eval(DENY_LUA, keys: [key_for(sha)], args: [] of String)
          result.is_a?(Int64) && result == 1_i64
        end
      end

      # Redeems an approved record. Reads the record to resolve the
      # user-code index key, then runs the atomic script — which re-checks
      # the status, so a denial or a concurrent redeem between the two
      # steps still answers nil. Returns the record on the first redeem;
      # nil for pending, denied, unknown, expired, and already-redeemed
      # codes.
      def self.redeem(device_code : String) : Record?
        record = find_by_device_code(device_code)
        return nil unless record

        Facet::Redis.with_client do |redis|
          result = redis.eval(REDEEM_LUA,
            keys: [key_for(device_code_hash(device_code)), user_code_key_for(record.user_code)],
            args: [] of String)
          return nil unless result.is_a?(Array)
          return nil if result.empty?
          build_record(result)
        end
      end

      # Stamps the moment of the latest token-endpoint poll. The token
      # endpoint compares it against the stored interval to answer
      # `slow_down`. Returns false when the record is missing; a live record
      # keeps its current TTL.
      def self.record_poll(device_code : String) : Bool
        Facet::Redis.with_client do |redis|
          result = redis.eval(RECORD_POLL_LUA,
            keys: [key_for(device_code_hash(device_code))],
            args: [Time.utc.to_rfc3339])
          result.is_a?(Int64) && result == 1_i64
        end
      end

      # Raises the stored interval by `SLOW_DOWN_STEP_S` (RFC 8628 §3.5).
      # The client reads the raised interval from the next
      # `authorization_pending` cycle's pacing — the endpoint answers
      # `slow_down` until the client respects it. Returns false when the record
      # is missing; a live record keeps its current TTL.
      def self.slow_down(device_code : String) : Bool
        Facet::Redis.with_client do |redis|
          result = redis.eval(SLOW_DOWN_LUA,
            keys: [key_for(device_code_hash(device_code))],
            args: [Device::POLL_INTERVAL_S.to_s, SLOW_DOWN_STEP_S.to_s])
          result.is_a?(Int64) && result == 1_i64
        end
      end

      # The SHA-256 hex of a raw device code — the record key suffix. Only
      # this digest is stored, so the raw code never rests in Redis.
      def self.device_code_hash(device_code : String) : String
        OpenSSL::Digest.new("SHA256").update(device_code).final.hexstring
      end

      # ── Internals ──────────────────────────────────────────────────────

      private def self.key_for(sha : String) : String
        "#{KEY_PREFIX}#{sha}"
      end

      private def self.user_code_key_for(normalized : String) : String
        "#{USER_CODE_PREFIX}#{normalized}"
      end

      # Reads a record hash non-destructively. An empty or missing key
      # answers nil.
      private def self.find_by_key(key : String) : Record?
        Facet::Redis.with_client do |redis|
          raw = redis.hgetall(key)
          return nil if raw.is_a?(Array) && raw.empty?
          return nil unless raw.is_a?(Array)
          build_record(raw)
        end
      end

      # Builds the record from a flat `[k1, v1, k2, v2, …]` array — the
      # HGETALL shape the Lua scripts and `hgetall` return. The mandatory
      # fields guard against a half-written record; the optional ones map
      # an absent field to nil.
      private def self.build_record(raw : Array) : Record?
        data = ::Redis.to_hash(raw)
        return nil if data.empty?

        client_id = string_value(data["client_id"]?)
        app_id = string_value(data["app_id"]?)
        status = string_value(data["status"]?)
        user_code = string_value(data["user_code"]?)
        created_at = string_value(data["created_at"]?)
        return nil unless client_id && app_id && status && user_code && created_at

        interval = string_value(data["interval"]?).try(&.to_i?) || Device::POLL_INTERVAL_S

        Record.new(
          client_id: client_id,
          app_id: app_id,
          status: status,
          user_code: user_code,
          created_at: created_at,
          interval: interval,
          account_id: string_value(data["account_id"]?).try(&.presence),
          role_id: string_value(data["role_id"]?).try(&.presence),
          last_poll_at: string_value(data["last_poll_at"]?).try(&.presence),
          requester_ip: string_value(data["requester_ip"]?).try(&.presence),
          requester_ua: string_value(data["requester_ua"]?).try(&.presence),
        )
      end

      # Narrows one Redis hash value to String — the store writes only
      # strings, and a non-string value means the field is absent.
      private def self.string_value(value : ::Redis::Value?) : String?
        value.is_a?(String) ? value : nil
      end
    end
  end
end
