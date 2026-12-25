# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../database"
require "../error"
require "../http/helpers"
require "../rbac/auth_context"
require "../util/script_helpers"
require "./conversation"
require "./route_gate"

module Facet
  module Assistant
    # Shared HTTP plumbing for the assistant conversation-create routes
    # (`workspace` and `app` surfaces): CSRF + authentication checks, body
    # parsing, caller resolution, conversation creation, and the 201/error
    # response shape. Each surface supplies its own access gate, context,
    # registrar tool names, and system-prompt assembly.
    module ConversationRoute
      # The authenticated create-request pieces after the common gates
      # pass. `env` stays with the caller — only the values are needed here.
      record Request,
        parsed : JSON::Any,
        auth_context : RBAC::AuthContext,
        account_id : String

      # Runs the shared CSRF / authentication / body gates and resolves the
      # caller account. Returns nil after writing the failure response when
      # any gate fails.
      def self.parse_request(env) : Request?
        return nil unless Facet::HTTP::Helpers.require_csrf(env)
        return nil unless Facet::Assistant::RouteGate.require_authenticated(env)

        body = Facet::HTTP::Helpers.require_body(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_body(env, body) || return

        auth_context = Facet::HTTP::Helpers.auth_context(env)

        # Unauthenticated callers get 401, not 403 — the surface gate below
        # answers an authorization question, and the denied principal fails
        # closed there anyway.
        account_id = caller_account_id(auth_context)
        unless account_id
          Facet::HTTP::Helpers.error_response(env, 401, "Authentication required")
          return nil
        end

        Request.new(parsed, auth_context, account_id)
      end

      # The language tag from the create body. `nil` when absent or not a
      # string — `Language.block` guards the value again.
      def self.request_language(parsed : JSON::Any) : String?
        parsed["language"]?.try(&.as_s?)
      end

      # The account id the conversation is attributed to, or `nil` when the
      # request carries no real identity: the fail-closed denied principal
      # (`anonymous`). The system bypass is an internal caller and passes
      # this check — the app gate refuses it next (a bypass principal cannot
      # carry an app id).
      def self.caller_account_id(auth_context : RBAC::AuthContext) : String?
        id = auth_context.account_id
        return nil if id.empty? || id == "anonymous"
        id
      end

      # Creates the conversation and renders the shared 201 / error response.
      # The block builds the system prompt inside the transaction: the
      # custom-instructions setting is read there and baked into the row at
      # create, and later turns reuse the stored prompt.
      def self.create(
        env,
        context_json : String,
        enabled_tools : String,
        &system_prompt : Proc(DB::Connection, String)
      ) : Nil
        session_id = Facet::Util::ScriptHelpers.ulid
        cache_key = Facet::Util::ScriptHelpers.ulid

        result = Facet::Database.with_transaction do |db|
          Facet::Assistant::Conversation.create(
            db,
            session_id: session_id,
            cache_key: cache_key,
            system_prompt: system_prompt.call(db),
            context: context_json,
            enabled_tools: enabled_tools,
          )
        end

        case result
        when Facet::Assistant::Conversation::Result::Created
          env.response.status_code = 201
          env.response.print({data: Facet::Assistant::Conversation.api_hash(result.record)}.to_json)
        when Facet::ServiceError
          Facet::HTTP::Helpers.write_service_error(env, result)
        else
          # Unreachable — the transaction's result union narrows above.
          Facet::HTTP::Helpers.error_response(env, 500, "Unexpected result type")
        end
      end
    end
  end
end
