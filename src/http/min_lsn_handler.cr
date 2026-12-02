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
        Fiber.current.min_lsn = Facet::LSN.parse?(context.request.headers["X-Facet-Min-LSN"]?)
        call_next(context)
      end
    end
  end
end
