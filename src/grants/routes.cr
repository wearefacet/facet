# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "kemal"
require "../database"
require "../event"
require "../http/helpers"
require "../rbac"
require "../rbac/write_enforcer"
require "../mutation/client"
require "../replication/activation_backfill"

module Facet
  module Grants
    # Activate / deactivate routes for `core.DomainGrant` documents.
    #
    # These are not document actions — the route performs the internal
    # mutation directly and runs no Lua (`core.DomainGrant` carries no
    # lifecycle script; the `read_only` flag on `active` is the gate the
    # routes bypass). The caller needs the named action (`activate` /
    # `deactivate`) on `core.DomainGrant` — the producer's acceptance
    # right, held doctype-global (D5). Every transition lands in the audit
    # log attributed to the caller.
    module Routes
      def self.register : Nil
        post "/Api/core/DomainGrant/:id/activate" do |env|
          handle_transition(env, "activate", true)
        end

        post "/Api/core/DomainGrant/:id/deactivate" do |env|
          handle_transition(env, "deactivate", false)
        end
      end

      # ── Handlers ────────────────────────────────────────────────────────

      private def self.handle_transition(env, action : String, active : Bool)
        return unless HTTP::Helpers.require_csrf(env)

        auth_ctx = HTTP::Helpers.auth_context(env)
        grant_id = env.params.url["id"]

        result = Database.with_transaction do |db|
          # The named-action gate — doctype-global by design (D5): any
          # holder can activate or deactivate any grant; the audit log
          # records every transition.
          unless RBAC::WriteEnforcer.authorize_action(db, "core", "DomainGrant", grant_id, action, auth_ctx)
            next Facet::ServiceError.new(403, "Forbidden")
          end

          transition(db, grant_id, active, auth_ctx)
        end
        Event::Publisher.flush

        case result
        in Mutation::Client::Projection
          env.response.status_code = 200
          env.response.content_type = "application/json"
          {data: result.content, meta: HTTP::Helpers.document_meta(result, mutation_id: result.state)}.to_json
        in Facet::ServiceError
          HTTP::Helpers.error_response(env, result.status, result.message)
        end
      end

      # Flips the `active` flag through the internal update path. The
      # reentrant form allows the write to the read_only field and marks
      # the emitted event reentrant — the flag flip is platform
      # bookkeeping, never a hook or replication trigger. A same-value
      # write persists nothing (the update pipeline's empty-diff path
      # returns the existing projection).
      #
      # An activation also queues the mirror-row backfill (see
      # `Replication::ActivationBackfill`): every consumer doctype that
      # replicates from the producer gets one job, in the same transaction
      # as the flag flip, so a rolled-back activation queues nothing.
      # Deactivation queues nothing — the flag flip alone is the change.
      private def self.transition(
        db : DB::Connection,
        grant_id : String,
        active : Bool,
        auth_ctx : RBAC::AuthContext,
      ) : Mutation::Client::Projection | Facet::ServiceError
        patch = {active: active}.to_json
        result = Document::Update.call(
          db, "core", "DomainGrant", grant_id, patch,
          RBAC::AuthContext.system, # the named-action gate ran above
          reentrant: true,
          actioner_id: auth_ctx.account_id,
          skip_authorization: true,
        )
        case result
        in Document::Update::Result
          enqueue_activation_backfill(db, grant_id, auth_ctx) if active
          result.projection
        in Facet::ServiceError then result
        end
      end

      # Reads the grant's producer (its parent domain) and consumer and
      # queues the backfill jobs. Best effort: a malformed grant row logs
      # and leaves the activation untouched.
      private def self.enqueue_activation_backfill(
        db : DB::Connection,
        grant_id : String,
        auth_ctx : RBAC::AuthContext,
      ) : Nil
        content = Mutation::Client.fetch_content(db, "core", "DomainGrant", grant_id)

        # The producer is the grant's `meta.parent_id`, not a content field.
        parent_id = db.query_one?(
          "SELECT meta->>'parent_id' FROM projections WHERE domain = 'core' AND doc_type = 'DomainGrant' AND id = $1",
          grant_id, as: String?)
        return if parent_id.nil?

        producer_name = parent_id.starts_with?("core.Domain.") ? parent_id["core.Domain.".size..] : parent_id
        consumer_raw = content.as_h?.try(&.["consumer_domain"]?).try(&.as_s?)
        return if consumer_raw.nil?

        consumer_name = consumer_raw.starts_with?("core.Domain.") ? consumer_raw["core.Domain.".size..] : consumer_raw

        role_id = auth_ctx.principal.as?(RBAC::Principal::Real).try(&.active_role.role_id).try { |r| "iam.Roles.#{r}" }
        Replication::ActivationBackfill.enqueue(
          db, producer_name, consumer_name, auth_ctx.account_id, role_id,
        )
      end
    end
  end
end
