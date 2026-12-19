# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../http/helpers"
require "../rbac/auth_context"
require "./access"

module Facet
  module Assistant
    # Request gate shared by every `/Api/assistant/...` route.
    #
    # The anonymous-role fallback and the fail-closed denied principal are
    # refused with 401. The system bypass and the preview capability are
    # authenticated identities and pass. Each route handler calls this
    # before reading state or exercising its own kind-specific gates.
    module RouteGate
      # Returns true when the caller may continue, or writes the 401 JSON
      # response and returns false for an anonymous principal.
      def self.require_authenticated(env) : Bool
        return true unless Access.anonymous?(Facet::HTTP::Helpers.auth_context(env))

        Facet::HTTP::Helpers.error_response(env, 401, "Authentication required")
        false
      end
    end
  end
end
