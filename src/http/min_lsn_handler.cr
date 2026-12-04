# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "http"
require "../lsn"

module Facet
  module HTTP
    # Reads the `X-Facet-Min-LSN` request header into the fiber's consistency
    # context, so a read of this request waits for (or bypasses) a lagging
    # read replica. A malformed value is ignored — it must never fail a
    # request.
    #
    # Mounted on every request, before the routes. Inert when the read
    # replica is not configured: nothing consumes `min_lsn` then.
    #
    # See `doc/backend/read-replica.md`.
    class MinLSNHandler
      include ::HTTP::Handler

      def call(context : ::HTTP::Server::Context) : Nil
        # The HTTP server reuses one fiber across the keep-alive requests of a
        # connection, so request-scoped state must be reset here, at the start
        # of every request. A bulk surface (an MCP batch, a background job)
        # sets `write_class` and never resets it; without this reset, later
        # requests on the same connection would inherit Bulk and pace instead
        # of getting the interactive throttle. `commit_lsn` and
        # `primary_required` leak the same way.
        fiber = Fiber.current
        fiber.write_class = Facet::WriteClass::Interactive
        fiber.commit_lsn = nil
        fiber.primary_required = false

        fiber.min_lsn = Facet::LSN.parse?(context.request.headers["X-Facet-Min-LSN"]?)
        call_next(context)
      end
    end
  end
end
