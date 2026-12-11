# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "agent-cr"

require "../catalogue"

module Facet
  module Assistant
    module App
      # Registers the app assistant's tool set on an `Agent`.
      #
      # The toolset is the shared catalogue (`Assistant::Catalogue`): every
      # `AgentTools::Registry` entry except `ping`, delegated — not
      # re-implemented — so the surfaces that mount the plain catalogue stay
      # identical: same handlers, same RBAC, same caps, same error mapping.
      #
      # Every delegated call runs with the caller's own app-scoped
      # `RBAC::AuthContext`: the app grant ceiling (Layer-1), the role's
      # permission map, read scoping, and field visibility apply exactly as
      # on a REST call by the same account.
      #
      # No skills (the skill corpus is main-application guidance) and no UI
      # tools in v1 — the chat package renders none.
      module Registrar
        # The full list of tool names registered by this registrar: the
        # catalogue's names. Persisted onto `agent_conversations.enabled_tools`
        # at conversation-creation time so `Agent#load` can re-enable them
        # on resume.
        def self.tool_names : Array(String)
          Catalogue.tool_names
        end

        # Registers the document tool set onto `agent`. The callbacks close
        # over the caller's `auth_context`; the streaming turn that owns
        # `agent` runs under the same app-scoped identity, so the grant
        # ceiling holds for the whole turn.
        def self.register(agent : Agent, auth_context : RBAC::AuthContext) : Nil
          Catalogue.register(agent, auth_context)
        end
      end
    end
  end
end
