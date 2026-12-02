# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "redis"
require "opentelemetry"

# Facet-owned replacement for the upstream `opentelemetry/integrations/redis`.
#
# The upstream integration wraps every Redis command in a bare
# `OpenTelemetry.trace`, which bypasses `Facet::Telemetry.trace` and so
# cannot be suppressed. A bulk publish (the import event flush) would then
# append one span per Redis command - each holding its packed payload - to
# the enclosing trace, retaining them until the root span ends. This version
# emits the same span (same name and attributes) through
# `Facet::Telemetry.trace`, so `Facet::Telemetry.suppress` stops it and the
# guard's failure isolation applies too.
#
# This file must load INSTEAD of `opentelemetry/integrations/redis`;
# `previous_def` reaches the shard's original `Redis::Connection#run`.
class Redis::Connection
  def run(command, retries = 5)
    span_name = command[0..1].join(' ')

    Facet::Telemetry.trace(span_name) do |span|
      span["db.system"] = "redis"
      span["net.peer.name"] = @uri.host
      case @socket
      when TCPSocket, OpenSSL::SSL::Socket::Client
        span["net.transport"] = "ip_tcp"
      when UNIXSocket
        span["net.transport"] = "Unix"
      end
      span["db.statement"] = command.map(&.inspect_unquoted).join(' ')
      span["db.redis.database_index"] = (@uri.path.presence || "/")[1..].presence
      span.kind = :client

      previous_def
    end
  end
end
