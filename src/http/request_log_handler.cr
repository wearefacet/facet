# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "kemal"

module Facet
  module HTTP
    # First-party replacement for `Kemal::RequestLogHandler`.
    #
    # One INFO line per handled request on the `facet.request` source, with
    # the HTTP facts as structured entry data instead of a formatted string:
    # the JSON formatter emits them under a `http` object, so a log store
    # can index method, path, status and duration without parsing text.
    #
    # Kemal's built-in request log handler is disabled and this handler is
    # registered in the slot Kemal reserves for it (see
    # `Facet::HTTP::Server.routes`): position 1, right after `InitHandler`.
    # It is therefore the outermost Facet handler and measures every
    # downstream handler, including route matching, so `duration_ms` is the
    # end-to-end request time.
    class RequestLogHandler < Kemal::Handler
      Log = ::Log.for("facet.request")

      def call(env)
        elapsed = Time.measure { call_next(env) }
        record(env, elapsed)
        env
      end

      private def record(env, elapsed : Time::Span) : Nil
        status = env.response.status_code
        method = env.request.method
        path = env.request.path
        duration_ms = elapsed.total_milliseconds.round(3)

        Log.info &.emit(
          "#{status} #{method} #{path} #{duration_ms}ms",
          http: {
            method:      method,
            path:        path,
            status:      status,
            duration_ms: duration_ms,
            host:        env.request.hostname,
          },
        )
      end
    end
  end
end
