# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "kemal"
require "./responders"

module Facet
  module HTTP
    # Kemal handler that refuses every request carrying an `If-Match` header
    # with `400`.
    #
    # Write responses carry an `ETag` (`Responders.write_result`), which
    # invites a client to echo it back as an `If-Match` precondition — but no
    # route evaluates one, so a stale `If-Match` on a write used to succeed
    # silently and a client that assumed optimistic concurrency had no
    # protection at all. Rather than ignore the header (RFC 9110 lets a
    # server that does not implement a precondition skip it), the handler
    # answers `400`: the header states an unambiguous intention, and a
    # silent ignore would leave that client convinced its writes are
    # protected. `400`, not `412` — `412` reports a precondition that was
    # evaluated and failed, which would send an automated client into a
    # refetch-and-retry loop that never converges. The concurrent-write
    # backstop stays server-side: a lost race answers `409` (SQLSTATE 23505).
    #
    # The check is pure request inspection and sits in front of the API
    # middleware: every route refuses the header, reads included. An app-host
    # deployment (dispatched earlier by `App::Hosting::Handler`) never
    # reaches it.
    class PreconditionHandler < Kemal::Handler
      def call(env)
        if env.request.headers["If-Match"]?
          Responders.error_response(env, 400, "If-Match is not supported by this server")
          return
        end
        call_next(env)
      end
    end
  end
end
