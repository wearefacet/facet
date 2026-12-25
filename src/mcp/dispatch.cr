# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "http/server"
require "../config"
require "../database"
require "../iam/jwt"
require "../iam/token_emitter"
require "../iam/helpers"
require "../iam/live_principal"
require "../rbac/auth_context"
require "../util/crypto"
require "../http/helpers"
require "../oauth/dpop"
require "../agent_tools"

module Facet
  module MCP
    # Verifies a bearer token and builds the request's `AuthContext` for the
    # MCP dispatch path.
    #
    # Enforcement order (every step rejects with `401` + `WWW-Authenticate:
    # Bearer error="invalid_token"` before any tool dispatch, before any DB
    # read):
    #
    # 1. Token decodes and verifies (ES256, alg-pinned).
    # 2. `aud` present and exactly equal to this route's resource identifier
    #    (`https://<origin>/Api/_mcp/<role_slug>`). No prefix match, no
    #    Host-header derivation.
    # 3. URL `:role_slug` equals the token's elected `role` claim.
    # 4. Account is `active` and not soft-deleted, and still holds the role.
    # 5. Role still exists and its connectivity includes `mcp`.
    # 6. `AuthContext.authenticated` built; `system?` asserted false.
    module Dispatch
      class Unauthorized < Exception
        getter www_authenticate : String

        def initialize(description : String)
          @www_authenticate = "Bearer error=\"invalid_token\", error_description=\"#{description}\""
          super(description)
        end
      end

      record Verified,
        auth_context : RBAC::AuthContext,
        session_id : String,
        role_id : String

      # Runs the full verification chain for a POST to `/Api/_mcp/:role_slug`.
      # `env` is the request context, used to verify the DPoP proof of a
      # `cnf`-bound token; omit it only when the token is unbound (specs).
      def self.verify(token : String?, role_slug : String, env : ::HTTP::Server::Context? = nil) : Verified
        raise Unauthorized.new("Missing bearer token") if token.nil? || token.empty?

        decoded = IAM::JWT.decode(token, IAM::TokenEmitter.keys) rescue nil
        raise Unauthorized.new("Token verification failed") unless decoded

        payload = decoded.payload
        aud = payload["aud"]?.try(&.as_s?)
        unless aud && Util::Crypto.constant_time_eq?(aud, MCP.resource_identifier(role_slug))
          raise Unauthorized.new("Token audience does not match this resource")
        end

        account_id = payload["sub"]?.try(&.as_s)
        token_role = payload["role"]?.try(&.as_s)
        sid = payload["sid"]?.try(&.as_s)
        raise Unauthorized.new("Token missing required claims") unless account_id && token_role && sid

        unless Util::Crypto.constant_time_eq?(role_slug, token_role)
          raise Unauthorized.new("Token role does not match the mounted URL")
        end

        verify_dpop_binding!(payload, token, env)

        verified = load_verified_principal(account_id: account_id, role_id: token_role, sid: sid)
        verified
      rescue ArgumentError
        raise Unauthorized.new("Principal construction failed")
      end

      # Verifies the DPoP proof when the token carries a `cnf.jkt` binding
      # (RFC 7800 / RFC 9449). Mirrors `AuthHandler.verify_dpop_for_payload?`:
      # the token must travel under the `DPoP` scheme, a proof must be
      # present for this request (method, reconstructed `htu`, token `ath`),
      # the proof's thumbprint must match `cnf.jkt` (constant-time), and the
      # `jti` must be fresh. An unbound token stays a plain bearer.
      private def self.verify_dpop_binding!(
        payload : Hash(String, JSON::Any),
        token : String,
        env : ::HTTP::Server::Context?,
      ) : Nil
        cnf = payload["cnf"]?.try(&.as_h?)
        bound_jkt = cnf ? cnf["jkt"]?.try(&.as_s?) : nil
        header = env ? env.request.headers["Authorization"]? : nil
        scheme = Facet::HTTP::Helpers.parse_authorization(header, ["Bearer", "DPoP"]).try(&.[1])

        if bound_jkt.nil?
          # An unbound token is a bearer token; presenting it under the DPoP
          # scheme is a client-side scheme mismatch (the same rule `AuthHandler`
          # enforces on the REST surface).
          if scheme == "dpop"
            raise Unauthorized.new("DPoP scheme presented an unbound token")
          end
          return
        end

        raise Unauthorized.new("DPoP-bound token requires a DPoP proof") unless env

        unless scheme == "dpop"
          raise Unauthorized.new("DPoP-bound token must be presented under the DPoP scheme")
        end

        proof = env.request.headers["DPoP"]?
        raise Unauthorized.new("Missing DPoP proof") unless proof

        htu = Facet::OAuth::HTU.reconstruct(env.request.path)
        ath = Facet::OAuth::DPoP.compute_ath(token)
        verified = begin
          Facet::OAuth::DPoP.verify(proof, htm: env.request.method, htu: htu, ath: ath)
        rescue ex : Facet::OAuth::DPoP::Error
          raise Unauthorized.new("Invalid DPoP proof: #{ex.error_code}")
        rescue
          raise Unauthorized.new("Invalid DPoP proof")
        end

        unless Util::Crypto.constant_time_eq?(verified.jkt, bound_jkt)
          raise Unauthorized.new("DPoP proof key does not match the token binding")
        end

        unless Facet::OAuth::ReplayCache.check_and_mark(verified.jkt, verified.jti)
          raise Unauthorized.new("DPoP proof was already used")
        end
      end

      # Loads live state and builds the principal. Split out of `verify` so
      # the block's return type is explicit for the compiler.
      private def self.load_verified_principal(account_id : String, role_id : String, sid : String) : Verified
        Database.with_db do |db|
          # Account must be active, not soft-deleted, and still hold the role,
          # mirroring the browser-session check. The finder is scoped to
          # `iam.Account` and fails closed on a missing row or status.
          account = IAM::Helpers.find_account_by_id(db, account_id)
          raise Unauthorized.new("Account not found") unless account
          begin
            IAM::LivePrincipal.ensure_account_active!(account)
          rescue IAM::LivePrincipal::Invalid
            raise Unauthorized.new("Account is not active")
          end
          begin
            IAM::LivePrincipal.ensure_role_assigned!(account, account_id, role_id)
          rescue IAM::LivePrincipal::Invalid
            raise Unauthorized.new("Role is no longer assigned to the account")
          end

          role_content = IAM::Helpers.find_role_content(db, role_id)
          raise Unauthorized.new("Role not found") unless role_content
          unless IAM::Helpers.mcp_channel?(role_content)
            raise Unauthorized.new("Role's connectivity excludes the 'mcp' channel")
          end

          active_role = RBAC::ActiveRole.from_projection_content(role_content)
          # The MCP surface builds an MCP-principal context: the URL-pinned
          # role rides on the context as `acting_role`, which the mutation
          # services stamp into `mutations.meta.acting_role` (audit
          # invariant — one role per MCP session).
          auth_context = RBAC::AuthContext.mcp(account_id, active_role, role_id)

          # D6: `AuthContext.system` is forbidden on this path. The explicit
          # assertion makes the invariant mechanical rather than conventional.
          if auth_context.system?
            raise Unauthorized.new("System principal is forbidden on the MCP surface")
          end

          Verified.new(auth_context: auth_context, session_id: sid, role_id: role_id)
        end
      end

      # Per-`sid` concurrency semaphore. Parallel agent traffic shares one
      # session; the cap bounds pool pressure. Requests over the cap wait
      # rather than fail. The mutex guards the map and both counters.
      # `users` counts all registered calls; `waiters` counts the subset
      # that has not acquired a slot yet.
      class SessionEntry
        getter channel : Channel(Nil)
        property users : Int32 = 0
        property waiters : Int32 = 0

        def initialize(@channel : Channel(Nil))
        end
      end

      @@semaphores = Hash(String, SessionEntry).new
      @@semaphores_mutex = Mutex.new

      def self.with_session_slot(sid : String, &)
        cap = Facet::Config.instance.mcp.max_concurrency_per_sid
        entry = @@semaphores_mutex.synchronize do
          session = @@semaphores[sid] ||= begin
            ch = Channel(Nil).new(cap)
            cap.times { ch.send(nil) }
            SessionEntry.new(ch)
          end
          session.users += 1
          session.waiters += 1
          session
        end

        acquired = false
        begin
          entry.channel.receive
          acquired = true
          @@semaphores_mutex.synchronize do
            entry.waiters -= 1
          end
          yield
        ensure
          entry.channel.send(nil) if acquired
          @@semaphores_mutex.synchronize do
            entry.users -= 1
            entry.waiters -= 1 unless acquired
            if entry.users == 0 && entry.waiters == 0
              @@semaphores.delete(sid)
            end
          end
        end
      end

      # Number of live session entries. Spec helper only.
      def self.semaphore_count : Int32
        @@semaphores_mutex.synchronize { @@semaphores.size }
      end

      # Registered-call and waiter counts for one session. Spec helper only.
      def self.semaphore_counts(sid : String) : Tuple(Int32, Int32)?
        @@semaphores_mutex.synchronize do
          entry = @@semaphores[sid]?
          entry ? {entry.users, entry.waiters} : nil
        end
      end
    end
  end
end
