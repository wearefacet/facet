# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "kemal"

require "../../database"
require "../../http/helpers"
require "../../rbac"
require "../config"
require "../conversation"
require "./context"
require "./registrar"
require "./system_prompt"
require "../custom_prompt"
require "../language"
require "../route_gate"
require "../conversation_route"

module Facet
  module Assistant
    module Workspace
      # HTTP route for the workspace conversation surface.
      #
      # `POST /Api/assistant/workspace/conversations` creates the
      # conversation — the streaming endpoint is the same
      # `POST /Api/assistant/conversations/:id/stream` as for any other
      # conversation. The streaming route resolves the conversation kind
      # via `Context.from_conversation_context`, runs the workspace access
      # gate, and wires the workspace registrar onto the `Agent` (see
      # `src/assistant/routes.cr#handle_stream`).
      #
      # Reads have no workspace path of their own: the shared conversation
      # routes own them (`GET /Api/assistant/conversations/:id`). The GET
      # route below exists only to keep the conversation path away from the
      # REST catch-all: the catch-all reads `assistant.workspace` as a
      # document doctype and answers `404 "Unknown doctype:
      # assistant.workspace"` — a body that leaks resolution internals.
      # This route answers the standard opaque `404 "Not found"` instead.
      #
      # The create route is gated twice: unauthenticated callers get a 401,
      # and any authenticated caller whose held roles do not enable the
      # assistant gets a 403 before any row is written (see
      # `Assistant::Access`).
      module Routes
        # The HTTP route for creating a workspace conversation. Exposed as
        # a constant so the generic conversation-create handler can point
        # at it when it rejects a forged `context.kind = "workspace"`
        # payload (see `Assistant::Routes::RESERVED_CONTEXT_KINDS`).
        CREATE_ROUTE = "/Api/assistant/workspace/conversations"

        # Registers the workspace routes on the Kemal router.
        def self.register : Nil
          post CREATE_ROUTE do |env|
            handle_create(env)
          end

          # Static route segments win over the REST catch-all's path
          # parameters, so this opaque 404 answers before the catch-all can
          # resolve `assistant.workspace` as a document doctype.
          get "#{CREATE_ROUTE}/:id" do |env|
            next unless Facet::Assistant::RouteGate.require_authenticated(env)

            Facet::HTTP::Helpers.error_response(env, 404, "Not found")
          end
        end

        # ── Handler ───────────────────────────────────────────────

        private def self.handle_create(env) : Nil
          request = ConversationRoute.parse_request(env) || return
          parsed = request.parsed
          auth_context = request.auth_context
          account_id = request.account_id

          # Availability gate: at least one held role must carry
          # `assistant_access`. No conversation row is written on denial.
          allowed = Facet::Database.with_db(:read_only) do |db|
            Access.allowed?(db, auth_context)
          end
          unless allowed
            Facet::HTTP::Helpers.error_response(env, 403,
              "You do not have access to the workspace assistant")
            return
          end

          # The backend owns the model, endpoint, system prompt, and tool
          # set — the frontend is a pure consumer. The context names the
          # kind and the owner; the owner never comes from the request.
          context = Context.new(created_by: account_id)

          ConversationRoute.create(env, context.to_json, Registrar.tool_names.to_json) do |db|
            SystemPrompt.build(CustomPrompt.block(db), ConversationRoute.request_language(parsed))
          end
        end
      end
    end
  end
end
