# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "http/client"
require "openssl"
require "socket"
require "uri"
require "../../util/bounded_cache"
require "../../http/body_limit"
require "../../webhook/target_check"

module Facet
  module IAM
    module OIDC
      Log = ::Log.for("facet.iam.oidc")

      # Error raised by every denied OIDC step. The `code` is stable and
      # machine-readable for the audit log; the browser only ever sees the
      # generic denial.
      class Error < ::RuntimeError
        getter code : String

        def initialize(@code : String, message : String)
          super(message)
        end
      end

      # Result of one HTTP fetch: status plus raw body.
      alias FetchResult = NamedTuple(status: Int32, body: String)

      # Destination gate for every server-side OIDC fetch (discovery, JWKS,
      # token exchange). The URL must be HTTPS and the host must resolve
      # through `Webhook::TargetCheck.public_dial_target` to a public address:
      # loopback, link-local, RFC 1918 / unique-local, carrier NAT,
      # benchmarking, documentation, multicast, reserved, and unresolved hosts
      # are refused (fail closed). The public-only check does not consult
      # `webhook.allowed_hosts`. The accepted resolved address is pinned for
      # the dial, so the transport never performs a second hostname lookup.
      module Destination
        record Allowed, uri : URI, address : Socket::IPAddress
        record Denied, reason : String

        def self.check(url : String) : Allowed | Denied
          uri = URI.parse(url)
          return Denied.new("only https URLs are allowed") unless uri.scheme == "https"
          host = uri.host
          return Denied.new("the URL has no host") if host.nil? || host.empty?

          case decision = Webhook::TargetCheck.public_dial_target(url)
          when Webhook::TargetCheck::PinnedTarget
            Allowed.new(uri, decision.address)
          when Webhook::TargetCheck::RejectedTarget
            Denied.new(decision.message)
          else
            Denied.new("the host does not resolve")
          end
        rescue URI::Error
          Denied.new("the URL is malformed")
        end

        def self.validate!(url : String, what : String) : Allowed
          result = check(url)
          return result if result.is_a?(Allowed)
          raise Error.new("discovery_failed", "OIDC #{what} URL rejected: #{result.reason}")
        end
      end

      # The single injectable HTTP entry point for the OIDC subsystem.
      # Discovery, JWKS, and the token exchange all go through `call` —
      # specs replace `impl` to serve responses without a live IdP (the
      # project ships no WebMock; cross-check note 2.2.7). Every call runs
      # the `Destination` gate before the transport, and production dials
      # the pinned address while keeping the URL host for SNI and `Host`.
      module Fetcher
        TIMEOUT = 5.seconds

        # Cap for one OIDC response body (discovery, JWKS, token exchange).
        # The body is streamed through `HTTP::BodyLimit.read_response` so an
        # oversized or endless response is rejected while it arrives instead
        # of being buffered whole by `HTTP::Client::Response#body`.
        MAX_RESPONSE_BYTES = 1_048_576_i64

        @@impl : Proc(String, String?, ::HTTP::Headers, String?, FetchResult)? = nil

        # Replaces the fetch implementation. Production code never calls
        # this — specs install a stub and `reset!` afterwards.
        def self.impl=(proc : Proc(String, String?, ::HTTP::Headers, String?, FetchResult)) : Nil
          @@impl = proc
        end

        def self.reset! : Nil
          @@impl = nil
        end

        # Performs `method` against `url`. Network failures degrade to a
        # `status: 0` result — every caller treats any non-200 as a deny.
        # A destination rejection raises `Error` (`discovery_failed`) so
        # every caller denies with the reason in the audit log.
        def self.call(
          method : String,
          url : String,
          headers : ::HTTP::Headers = ::HTTP::Headers.new,
          body : String? = nil,
        ) : FetchResult
          target = Destination.validate!(url, "fetch")
          if impl = @@impl
            return impl.call(method, url, headers, body)
          end

          fetch_pinned(method, target.uri, target.address, headers, body)
        rescue ex : Error
          raise ex
        rescue ex
          Log.warn { "OIDC fetch failed (#{method} #{url}): #{ex.message}" }
          {status: 0, body: ""}
        end

        private def self.fetch_pinned(
          method : String,
          uri : URI,
          address : Socket::IPAddress,
          headers : ::HTTP::Headers,
          body : String?,
        ) : FetchResult
          host = uri.host || ""
          sni = host.starts_with?('[') && host.ends_with?(']') ? host[1..-2] : host
          port = uri.port || 443
          socket = TCPSocket.new(address.address, port, connect_timeout: TIMEOUT)
          begin
            # The TLS handshake reads and writes through this socket, so its
            # timeouts must be set before the SSL client starts the handshake.
            socket.read_timeout = TIMEOUT
            socket.write_timeout = TIMEOUT
            context = OpenSSL::SSL::Context::Client.new
            io = OpenSSL::SSL::Socket::Client.new(socket, context: context, sync_close: true, hostname: sni)
            effective = ::HTTP::Headers.new
            headers.each { |name, values| values.each { |v| effective.add(name, v) } }
            effective["Host"] ||= port == 443 ? host : "#{host}:#{port}"
            client = ::HTTP::Client.new(io)
            client.connect_timeout = TIMEOUT
            client.read_timeout = TIMEOUT
            client.write_timeout = TIMEOUT
            request = ::HTTP::Request.new(method.upcase, uri.request_target, effective, body)
            client.exec(request) do |response|
              response_body = if body_io = response.body_io?
                                Facet::HTTP::BodyLimit.read_response(body_io, MAX_RESPONSE_BYTES, "OIDC response body")
                              else
                                ""
                              end
              {status: response.status_code, body: response_body}
            end
          ensure
            socket.close
          end
        end
      end

      record Endpoints,
        authorization : String,
        token : String,
        jwks_uri : String

      record JWK,
        kty : String,
        kid : String?,
        alg : String?,
        crv : String?,
        n : String?,
        e : String?,
        x : String?,
        y : String?

      # OIDC discovery + JWKS cache. Each issuer map has an LRU bound and an
      # absolute TTL. An unknown `kid` (key rotation) triggers exactly one
      # forced JWKS refresh — the rotation path, not a general re-fetch loop.
      module Discovery
        TTL                 = 300.seconds
        DEFAULT_MAX_ISSUERS = 128

        private class State
          getter endpoints : Util::BoundedCache(String, Endpoints)
          getter keys : Util::BoundedCache(String, Hash(String, JWK))

          def initialize(max_issuers : Int32, ttl : Time::Span, clock : Proc(Time::Instant))
            @endpoints = Util::BoundedCache(String, Endpoints).new(
              max_entries: max_issuers, ttl: -> { ttl }, clock: clock
            )
            @keys = Util::BoundedCache(String, Hash(String, JWK)).new(
              max_entries: max_issuers, ttl: -> { ttl }, clock: clock
            )
          end
        end

        @@state : State = State.new(DEFAULT_MAX_ISSUERS, TTL, -> { Time.instant })
        @@mutex = Mutex.new(:checked)
        @@generation : UInt64 = 0_u64

        # Replaces the cache bounds and clears both maps. Call this during
        # boot before discovery traffic starts.
        def self.configure(
          max_issuers : Int32 = DEFAULT_MAX_ISSUERS,
          ttl : Time::Span = TTL,
          clock : Proc(Time::Instant) = -> { Time.instant },
        ) : Nil
          raise ArgumentError.new("max_issuers must be positive") unless max_issuers > 0
          raise ArgumentError.new("ttl must be positive") unless ttl > Time::Span.zero

          @@mutex.synchronize do
            @@state = State.new(max_issuers, ttl, clock)
            @@generation = @@generation &+ 1_u64
          end
          nil
        end

        # Clears both caches. Specs use this between examples so a stubbed
        # fetcher is not shadowed by cached state.
        def self.reset! : Nil
          invalidate
        end

        # Invalidates one issuer in both maps, or every issuer when no issuer
        # is given. The generation check stops an older in-flight fetch from
        # inserting data after this invalidation.
        def self.invalidate(issuer : String? = nil) : Nil
          @@mutex.synchronize do
            if issuer
              @@state.endpoints.delete(issuer)
              @@state.keys.delete(issuer)
            else
              @@state.endpoints.clear
              @@state.keys.clear
            end
            @@generation = @@generation &+ 1_u64
          end
          nil
        end

        # Removes expired endpoint and JWKS entries without reading them first.
        def self.sweep_expired : NamedTuple(endpoints: Int32, keys: Int32)
          @@mutex.synchronize do
            {
              endpoints: @@state.endpoints.sweep_expired,
              keys:      @@state.keys.sweep_expired,
            }
          end
        end

        # Fetches (or returns the cached) discovery endpoints for an issuer.
        # Raises `Error` with code `discovery_failed` on any failure — the
        # caller denies the login (fail closed).
        def self.endpoints(issuer : String) : Endpoints
          cached, generation = @@mutex.synchronize do
            {@@state.endpoints.get(issuer), @@generation}
          end
          return cached if cached

          raw = fetch_json("#{issuer}/.well-known/openid-configuration", "discovery document")
          authorization = string_member(raw, "authorization_endpoint", issuer)
          token = string_member(raw, "token_endpoint", issuer)
          jwks_uri = string_member(raw, "jwks_uri", issuer)
          Destination.validate!(authorization, "authorization endpoint")
          Destination.validate!(token, "token endpoint")
          Destination.validate!(jwks_uri, "JWKS URI")
          endpoints = Endpoints.new(authorization, token, jwks_uri)
          @@mutex.synchronize do
            @@state.endpoints.put(issuer, endpoints) if generation == @@generation
          end
          endpoints
        end

        # Returns the JWKS keys of an issuer indexed by `kid`. Set `refresh`
        # to force a re-fetch — the unknown-`kid` path calls this once.
        def self.keys(issuer : String, jwks_uri : String, refresh : Bool = false) : Hash(String, JWK)
          cached, generation = @@mutex.synchronize do
            {refresh ? nil : @@state.keys.get(issuer), @@generation}
          end
          return cached if cached

          raw = fetch_json(jwks_uri, "JWKS")
          nodes = raw["keys"]?.try(&.as_a?)
          unless nodes
            raise Error.new("discovery_failed", "JWKS of issuer #{issuer} has no 'keys' array")
          end

          by_kid = {} of String => JWK
          nodes.each do |node|
            jwk = parse_jwk(node)
            if kid = jwk.kid
              by_kid[kid] = jwk
            end
          end
          @@mutex.synchronize do
            @@state.keys.put(issuer, by_kid) if generation == @@generation
          end
          by_kid
        end

        # ── Private ────────────────────────────────────────────────────────

        private def self.fetch_json(url : String, what : String) : JSON::Any
          Destination.validate!(url, what)
          result = Fetcher.call("GET", url)
          unless result[:status] == 200
            raise Error.new("discovery_failed", "Fetching the OIDC #{what} failed (HTTP #{result[:status]})")
          end
          JSON.parse(result[:body])
        rescue ex : Error
          raise ex
        rescue JSON::ParseException
          raise Error.new("discovery_failed", "The OIDC #{what} is not valid JSON")
        end

        private def self.string_member(raw : JSON::Any, member : String, issuer : String) : String
          value = raw[member]?.try(&.as_s?)
          unless value
            raise Error.new("discovery_failed", "Discovery document of #{issuer} is missing '#{member}'")
          end
          value
        end

        private def self.parse_jwk(node : JSON::Any) : JWK
          h = node.as_h?
          unless h
            raise Error.new("discovery_failed", "JWKS entry is not a JSON object")
          end
          JWK.new(
            kty: h["kty"]?.try(&.as_s?) || "",
            kid: h["kid"]?.try(&.as_s?),
            alg: h["alg"]?.try(&.as_s?),
            crv: h["crv"]?.try(&.as_s?),
            n: h["n"]?.try(&.as_s?),
            e: h["e"]?.try(&.as_s?),
            x: h["x"]?.try(&.as_s?),
            y: h["y"]?.try(&.as_s?),
          )
        end
      end
    end
  end
end
