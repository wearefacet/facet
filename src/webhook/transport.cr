# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "http/client"
require "http/headers"
require "openssl"
require "socket"
require "../config"
require "../http/body_limit"
require "./target_check"

module Facet
  module Webhook
    # The shared delivery transport: one POST per call with the connect +
    # read timeouts from the webhook config. Both the background dispatcher
    # and the test-delivery route run their POSTs through here — the runtime
    # behaviour (timeout sourcing, per-call connection) lives once.
    #
    # The response body is streamed through `HTTP::BodyLimit.read_capped`
    # behind a 4 KB cap and returned as an in-memory snippet. Never call
    # `response.body` on a live webhook response: that buffers the whole body
    # first, and a hostile receiver can stream without end.
    #
    # Both callers keep their own `post` seam (`Dispatcher#post` as an
    # instance method, `Test.post` on the module) so the specs can stub the
    # transport — a subclass override for the dispatcher, a module reopen
    # for the test route — and delegate to this module when unstubbed.
    #
    # ## Pinned dial (S9)
    #
    # The target gate resolves the webhook host once. A second, independent
    # resolution at dial time lets a rebinding resolver answer public at
    # check time and private at dial time. To close that window the transport
    # resolves the host again through the gate (`TargetCheck.dial_target`)
    # and dials the address it returns, while keeping the original hostname
    # for the TLS SNI and the `Host` header. A rejection or resolution failure
    # aborts the dial — it never falls back to a hostname lookup. Only a
    # hostname-only allowlist entry with no DNS answer has no address to pin
    # to; the transport then dials by name, which is the explicit
    # operator-approved internal case.
    module Transport
      # Caps the captured response body — the receiver can return megabytes
      # and the call log only needs enough to identify the failure.
      MAX_RESPONSE_BODY_BYTES = 4096
      TRUNCATION_MARKER       = "… [truncated]"

      # One POST with connect + read timeouts from the config. The response
      # body is read through a streaming cap so a huge or endless body is
      # never buffered whole. No real network is expected in tests — the
      # callers stub this seam.
      def self.post(
        uri : URI,
        body : String,
        headers : ::HTTP::Headers,
        max_response_bytes : Int64 = MAX_RESPONSE_BODY_BYTES.to_i64,
      ) : ::HTTP::Client::Response
        timeout = Facet::Config.instance.webhook.timeout_s.seconds
        decision = TargetCheck.dial_target(uri.to_s)
        if decision.is_a?(TargetCheck::PinnedTarget)
          post_pinned(uri, decision.address, body, headers, timeout, max_response_bytes)
        elsif decision.is_a?(TargetCheck::UnpinnedTarget)
          post_unpinned(uri, body, headers, timeout, max_response_bytes)
        else
          raise TargetCheck::TargetRejectedError.new(decision.message)
        end
      end

      # Wall time of one POST, in whole milliseconds.
      def self.elapsed_ms(started : Time::Instant) : Int64
        (Time.instant - started).total_milliseconds.to_i64
      end

      # Dials the checked address while presenting the original hostname: the
      # TCP socket connects to `address`, the TLS client sets SNI and verifies
      # the certificate against the URL host, and the `Host` header carries
      # the URL host. The `Host` header is set here only when the caller has
      # not supplied one — the signing path never sets `Host`, so the check is
      # belt-and-braces.
      private def self.post_pinned(
        uri : URI,
        address : Socket::IPAddress,
        body : String,
        headers : ::HTTP::Headers,
        timeout : Time::Span,
        max_response_bytes : Int64,
      ) : ::HTTP::Client::Response
        port = uri.port || (uri.scheme == "https" ? 443 : 80)
        host = uri.host || ""
        socket = TCPSocket.new(address.address, port, connect_timeout: timeout)
        # The connect timeout only bounds the TCP handshake. Set the read and
        # write timeouts on the socket itself so the TLS handshake and the
        # response read are bounded too: `HTTP::Client#read_timeout=` set
        # after `HTTP::Client.new(io)` does not reach an already-open socket,
        # so a hostile receiver could otherwise stall the handshake or the
        # body read forever and pin a job slot.
        socket.read_timeout = timeout
        socket.write_timeout = timeout
        begin
          if uri.scheme == "https"
            context = OpenSSL::SSL::Context::Client.new
            io = OpenSSL::SSL::Socket::Client.new(socket, context: context, sync_close: true, hostname: host)
          else
            io = socket
          end
          post_on(io, uri, host, body, headers, timeout, max_response_bytes)
        ensure
          socket.close
        end
      end

      # Sends the request on an already-open socket and reads the response.
      # A fresh `HTTP::Client` per call over the pinned socket keeps the
      # timeout handling in one place (the stdlib client cannot dial a fixed
      # address).
      private def self.post_on(
        io : IO,
        uri : URI,
        host : String,
        body : String,
        headers : ::HTTP::Headers,
        timeout : Time::Span,
        max_response_bytes : Int64,
      ) : ::HTTP::Client::Response
        effective = ::HTTP::Headers.new
        headers.each { |name, values| values.each { |v| effective.add(name, v) } }
        # Host always matches the target URL host (the dial address and TLS
        # SNI already use it); a caller-supplied Host cannot override it.
        effective["Host"] = host
        client = ::HTTP::Client.new(io)
        client.connect_timeout = timeout
        client.read_timeout = timeout
        client.exec("POST", uri.request_target, headers: effective, body: body) do |response|
          capped_response(response, max_response_bytes)
        end
      end

      # The unpinned case: the host resolves at dial time. Reached only for
      # the explicit operator allowlist case — a hostname-only allowlist
      # entry with no DNS answer to pin to. Rejected targets raise before
      # reaching this method.
      private def self.post_unpinned(
        uri : URI,
        body : String,
        headers : ::HTTP::Headers,
        timeout : Time::Span,
        max_response_bytes : Int64,
      ) : ::HTTP::Client::Response
        client = ::HTTP::Client.new(uri)
        client.connect_timeout = timeout
        client.read_timeout = timeout
        begin
          client.exec("POST", uri.request_target, headers: headers, body: body) do |response|
            capped_response(response, max_response_bytes)
          end
        ensure
          client.close
        end
      end

      # Streams the response body through a bounded read and returns an
      # in-memory response carrying only the capped snippet. The live
      # `body_io` is closed when the client block exits, so the rest of an
      # oversized body is never buffered or drained.
      private def self.capped_response(
        response : ::HTTP::Client::Response,
        max_bytes : Int64,
      ) : ::HTTP::Client::Response
        body : String? = nil
        if body_io = response.body_io?
          snippet = Facet::HTTP::BodyLimit.read_capped(body_io, max_bytes)
          captured = snippet[:body]
          captured += TRUNCATION_MARKER if snippet[:truncated]
          body = captured
        end
        body = nil unless ::HTTP::Client::Response.mandatory_body?(response.status)
        ::HTTP::Client::Response.new(response.status, body: body, headers: response.headers)
      end
    end
  end
end
