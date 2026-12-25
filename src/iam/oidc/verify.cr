# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "openssl"
require "jwt"
require "json"
require "base64"
require "crypto/subtle"
require "../../util/jwk"
require "./discovery"

module Facet
  module IAM
    module OIDC
      # id_token verification for inbound OIDC logins.
      #
      # The header is never trusted to select the algorithm:
      # `alg` must be in the pinned allowlist {RS256, ES256}
      # — `none` and every HMAC variant are rejected before any key is
      # touched — and the selected JWK's `kty` must match the pinned
      # algorithm (RSA for RS256, EC P-256 for ES256), which closes the
      # algorithm-confusion window. Unlike `IAM::JWT` (ES256-only, for our
      # own tokens), this verifier is a separate concern by design.
      module Verify
        ALLOWED_ALGS = %w[RS256 ES256]

        # An id_token issued more than a day ago is rejected even when its
        # signature is valid — it bounds replay of a captured token beyond
        # the `exp` check.
        IAT_MAX_AGE = 24.hours

        # Verifies an id_token against the provider's JWKS, refreshing the
        # key set exactly once when the token's `kid` is unknown (rotation).
        # Returns the verified payload; raises `Error` on any failure.
        def self.call(
          token : String,
          provider : Provider,
          nonce : String,
        ) : Hash(String, JSON::Any)
          endpoints = Discovery.endpoints(provider.issuer)
          keys = Discovery.keys(provider.issuer, endpoints.jwks_uri)
          begin
            verify_with_keys(token, provider, nonce, keys)
          rescue ex : Error
            if ex.code == "unknown_kid"
              refreshed = Discovery.keys(provider.issuer, endpoints.jwks_uri, refresh: true)
              return verify_with_keys(token, provider, nonce, refreshed)
            end
            raise ex
          end
        end

        # Verifies against an explicit key set. Exposed for specs — the
        # verification matrix exercises claim and signature failures
        # without an HTTP round-trip.
        def self.verify_with_keys(
          token : String,
          provider : Provider,
          nonce : String,
          keys : Hash(String, JWK),
        ) : Hash(String, JSON::Any)
          parts = token.split('.')
          unless parts.size == 3
            raise Error.new("invalid_token", "Malformed id_token (expected 3 segments)")
          end

          header = parse_segment(parts[0])
          alg = header["alg"]?.try(&.as_s?) || ""
          unless ALLOWED_ALGS.includes?(alg)
            raise Error.new("invalid_alg", "id_token alg '#{alg}' is not allowed")
          end

          key = select_key(keys, header["kid"]?.try(&.as_s?), provider)
          check_key_matches_alg(key, alg)

          pem = jwk_to_pem(key)
          jwt_alg = alg == "RS256" ? ::JWT::Algorithm::RS256 : ::JWT::Algorithm::ES256
          decoded = ::JWT.decode(token, pem, jwt_alg, verify: true, validate: true)
          payload = decoded[0].as_h

          check_claims(payload, provider, nonce)
          payload
        rescue ex : Error
          raise ex
        rescue ::JWT::ExpiredSignatureError
          raise Error.new("expired_token", "id_token is expired")
        rescue ::JWT::Error
          raise Error.new("invalid_signature", "id_token signature verification failed")
        rescue JSON::ParseException
          raise Error.new("invalid_token", "id_token header or payload is not valid JSON")
        end

        # ── Private ────────────────────────────────────────────────────────

        private def self.parse_segment(segment : String) : Hash(String, JSON::Any)
          JSON.parse(Base64.decode_string(segment)).as_h? ||
            raise Error.new("invalid_token", "id_token segment is not a JSON object")
        end

        private def self.select_key(keys : Hash(String, JWK), kid : String?, provider) : JWK
          if kid
            return keys[kid]? || raise Error.new("unknown_kid", "id_token kid '#{kid}' is not in the JWKS of #{provider.name}")
          end
          # Tokens without a `kid` are only unambiguous when the key set
          # holds exactly one key.
          if keys.size == 1
            return keys.values.first
          end
          raise Error.new("invalid_token", "id_token carries no kid and the JWKS holds #{keys.size} keys")
        end

        private def self.check_key_matches_alg(key : JWK, alg : String) : Nil
          expected_kty = alg == "RS256" ? "RSA" : "EC"
          unless key.kty == expected_kty
            raise Error.new("invalid_token", "JWK kty '#{key.kty}' does not match pinned alg #{alg}")
          end
          if alg == "ES256" && key.crv != "P-256"
            raise Error.new("invalid_token", "ES256 requires an EC P-256 key, got curve '#{key.crv}'")
          end
        end

        private def self.check_claims(
          payload : Hash(String, JSON::Any),
          provider : Provider,
          nonce : String,
        ) : Nil
          iss = payload["iss"]?.try(&.as_s?)
          unless iss == provider.issuer
            raise Error.new("invalid_iss", "id_token iss does not match the provider issuer")
          end

          aud = payload["aud"]?.try(&.as_s?)
          unless aud == provider.client_id
            raise Error.new("invalid_aud", "id_token aud does not match this client")
          end

          exp = int_claim(payload, "exp")
          unless exp > Time.utc.to_unix
            raise Error.new("expired_token", "id_token exp is not in the future")
          end

          iat = int_claim(payload, "iat")
          unless iat >= Time.utc.to_unix - IAT_MAX_AGE.total_seconds.to_i64
            raise Error.new("invalid_iat", "id_token iat is too far in the past")
          end

          token_nonce = payload["nonce"]?.try(&.as_s?) || ""
          unless Crypto::Subtle.constant_time_compare(token_nonce, nonce)
            raise Error.new("invalid_nonce", "id_token nonce does not match the stored nonce")
          end
        end

        private def self.int_claim(payload : Hash(String, JSON::Any), claim : String) : Int64
          value = payload[claim]?.try(&.as_i64?) ||
                  payload[claim]?.try(&.as_s?.try(&.to_i64?))
          unless value
            raise Error.new("invalid_token", "id_token is missing the '#{claim}' claim")
          end
          value
        end

        # ── JWK → PEM ─────────────────────────────────────────────────────

        # Reconstructs a JWK into a PEM-encoded SubjectPublicKeyInfo. EC
        # and RSA DER encoding live in `Util::Jwk`, shared with DPoP.
        private def self.jwk_to_pem(key : JWK) : String
          case key.kty
          when "RSA"
            Util::Jwk.rsa_public_key_pem(decode_member(key.n, "n"), decode_member(key.e, "e"))
          else
            Util::Jwk.ec_public_key_pem(decode_member(key.x, "x"), decode_member(key.y, "y"))
          end
        end

        private def self.decode_member(value : String?, member : String) : Bytes
          unless value
            raise Error.new("invalid_token", "JWK is missing the '#{member}' member")
          end
          Base64.decode(value)
        rescue ArgumentError
          raise Error.new("invalid_token", "JWK member '#{member}' is not valid base64")
        end
      end
    end
  end
end
