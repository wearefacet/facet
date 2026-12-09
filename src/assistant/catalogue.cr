# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "agent-cr"

require "../agent_tools"
require "../mutation/provenance"
require "../rbac/auth_context"
require "./tools"
require "./refusal_guard"

module Facet
  module Assistant
    # The shared delegated document-tool set — "the catalogue" — mounted on
    # an `Agent` under one `RBAC::AuthContext`.
    #
    # Document tools are **delegated, not re-implemented**: the registrar
    # mounts every `AgentTools::Registry` entry except `ping` (a session
    # probe with no assistant use). Delegation keeps every surface's
    # toolset identical — same handlers, same RBAC, same caps, same error
    # mapping — and new registry entries land here automatically. Tool
    # schemas flow through `Assistant::Tools.schema_parameters`, so a
    # schema is defined once, in the registry.
    #
    # Every delegated call runs with the caller's own `RBAC::AuthContext`,
    # so `ReadEnforcer` / `WriteEnforcer` apply exactly as on REST, and
    # each write carries a root `assistant` cause, so the mutations its
    # write tools make are auditable as assistant-driven.
    #
    # Serves the surfaces that mount the plain catalogue: the app assistant
    # (`App::Registrar`) and the generic conversation kind (the
    # `POST /Api/assistant/conversations` create route — a conversation
    # without tools is useless, and the tool set is server-owned). No
    # skills and no UI tools here: the corpus and the two chat-UI tools
    # belong to the workspace surface, which layers them on top.
    module Catalogue
      # Registers the catalogue tool set onto `agent`. Document tools open
      # their own connection through `AgentTools::Registry.execute`, so the
      # registrar captures no connection.
      def self.register(agent : Agent, auth_context : RBAC::AuthContext) : Nil
        cause = Mutation::Cause.root(Mutation::CauseKind::Assistant)
        # One guard per turn: the registrar runs once per streaming turn,
        # so the refusal counts never outlive the turn. Tool callbacks run
        # sequentially in the agent fiber, so no lock is needed.
        guard = RefusalGuard.new

        AgentTools::Registry.entries.each do |entry|
          next if entry.name == PING

          agent.register_tool(
            entry.name,
            entry.description,
            parameters: Tools.schema_parameters(entry.input_schema),
          ) do |args|
            begin
              result = AgentTools::Registry.execute(auth_context, entry.name, JSON::Any.new(args), cause)
              Tools.ok(result)
            rescue e : AgentTools::ToolError
              guard.result(entry.name, args, tool_error_envelope(e))
            end
          end
        end
      end

      # The full list of tool names the registrar mounts: every registry
      # entry except `ping`. Persisted onto
      # `agent_conversations.enabled_tools` at conversation-creation time
      # so `Agent#load` can re-enable them on resume.
      #
      # A def, not a constant: the list reaches into
      # `AgentTools::Registry.entries`, whose descriptions read
      # `Config.instance`. A constant would load the config at require
      # time — before `main.cr` loads dotenv — so every `!env` value
      # would resolve to unset.
      def self.tool_names : Array(String)
        AgentTools::Registry.entries.reject { |e| e.name == PING }.map(&.name).sort!
      end

      # The registry entry the registrar deliberately excludes (an MCP
      # session probe; see the toolset rule in the design doc).
      private PING = "ping"

      # Renders a failed registry call as the tool error envelope. The
      # registry's message is already non-disclosing where REST is
      # (a class-level denial surfaces as a bare refusal, an invisible
      # document as not-found). The structured payload rides as `details`
      # so the model keeps the per-field diagnostics of validation failures.
      private def self.tool_error_envelope(e : AgentTools::ToolError) : String
        message = e.message || "Tool failed"
        if data = e.data
          {ok: false, error: message, details: data}.to_json
        else
          Tools.error(message)
        end
      end
    end
  end
end
