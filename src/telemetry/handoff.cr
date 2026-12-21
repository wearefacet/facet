# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "opentelemetry"

module Facet
  module Telemetry
    WEBSOCKET_HANDOFF_KEY = "facet.telemetry.websocket_handoff"

    # Clears all OpenTelemetry state on the current fiber.
    def self.reset_trace! : Nil
      Fiber.current.current_otel_span = nil
      Fiber.current.telemetry_handoff = nil
      OpenTelemetry.current_trace_id = nil
      OpenTelemetry.reset_current_trace!
    end

    # Runs one trace without a parent, then restores the previous fiber state.
    # The normal `trace` guard still controls export failures and block errors.
    def self.trace_root(name : String, & : ::OpenTelemetry::API::Span -> T) : T forall T
      previous_trace = Fiber.current.current_otel_trace
      previous_trace_id = OpenTelemetry.current_trace_id
      previous_span = OpenTelemetry.current_span
      previous_handoff = Fiber.current.telemetry_handoff
      reset_trace!

      begin
        trace(name) { |span| yield span }
      ensure
        reset_trace!
        Fiber.current.current_otel_trace = previous_trace
        OpenTelemetry.current_trace_id = previous_trace_id
        Fiber.current.current_otel_span = previous_span
        Fiber.current.telemetry_handoff = previous_handoff
      end
    end

    # Ends the HTTP root trace when the WebSocket route hands off the socket.
    def self.handoff!(context : ::HTTP::Server::Context) : TraceHandoff?
      return nil unless context.get?(WEBSOCKET_HANDOFF_KEY).as?(String)

      handoff = Fiber.current.telemetry_handoff
      handoff.try(&.call)
      handoff
    end

    # Owns the root trace of one WebSocket upgrade. The ordinary HTTP
    # middleware does not use this class, so the dependency's normal trace
    # ensure remains unchanged for every non-upgrade request.
    class TraceHandoff
      Log = ::Log.for("facet.telemetry")

      @span : ::OpenTelemetry::API::Span? = nil
      @trace : ::OpenTelemetry::API::Trace? = nil
      @previous_trace : ::OpenTelemetry::API::Trace? = nil
      @previous_trace_id : Bytes? = nil
      @previous_span : ::OpenTelemetry::API::Span? = nil
      @previous_handoff : TraceHandoff? = nil
      @called = false

      def initialize(@name : String, @context : ::HTTP::Server::Context)
      end

      def run(& : ::OpenTelemetry::API::Span -> T) : T forall T
        span = start
        captured = [] of T

        begin
          captured << yield span
        rescue ex
          span.status = ::OpenTelemetry::Proto::Trace::V1::Status.new(
            code: :error,
            message: "#{ex.class.name}: #{ex.message}",
          )
          raise ex
        ensure
          begin
            call
          ensure
            restore_previous
          end
        end

        captured.first
      end

      # Stamps, exports, and clears the root once. Telemetry failures do not
      # escape into the socket route.
      def call : Nil
        return if @called
        @called = true
        span = @span.as(::OpenTelemetry::API::Span)

        begin
          stamp_response(span)
        rescue ex
          Log.warn(exception: ex) { "Telemetry response stamping failed at WebSocket handoff" }
        ensure
          begin
            end_root(span)
          rescue ex
            Log.warn(exception: ex) { "Telemetry export failed at WebSocket handoff — continuing without the trace" }
          ensure
            Facet::Telemetry.reset_trace!
          end
        end
      end

      # Clears any frame state that an exceptional socket exit leaves behind.
      def reset : Nil
        Facet::Telemetry.reset_trace!
      end

      private def start : ::OpenTelemetry::API::Span
        @previous_trace = Fiber.current.current_otel_trace
        @previous_trace_id = OpenTelemetry.current_trace_id
        @previous_span = OpenTelemetry.current_span
        @previous_handoff = Fiber.current.telemetry_handoff
        Facet::Telemetry.reset_trace!

        trace = OpenTelemetry.current_trace
        trace.resource = OpenTelemetry::CONFIG.resource
        trace_id = Random::Secure.random_bytes(16)
        OpenTelemetry.current_trace_id = trace_id
        span = ::OpenTelemetry::API::Span.new(@name, trace_id, nil, :server)
        OpenTelemetry.current_span = span
        span["service.name"] = OpenTelemetry::CONFIG.service_name
        span.started!
        trace.spans << span
        @trace = trace
        @span = span
        span
      end

      private def end_root(span : ::OpenTelemetry::API::Span) : Nil
        trace = @trace.as(::OpenTelemetry::API::Trace)
        span.ended!
        Facet::Telemetry.reset_trace!

        begin
          OpenTelemetry::CONFIG.exporter.trace(trace.to_protobuf)
        ensure
          trace.spans.clear
          Facet::Telemetry.reset_trace!
        end
      end

      private def stamp_response(span : ::OpenTelemetry::API::Span) : Nil
        span["http.status_code"] = @context.response.status_code.to_i64
        if @context.response.status_code < 400 && span.status.try(&.code.try(&.error?)) != true
          span.status = ::OpenTelemetry::Proto::Trace::V1::Status.new(code: :ok)
        end
      end

      private def restore_previous : Nil
        Fiber.current.current_otel_trace = @previous_trace
        OpenTelemetry.current_trace_id = @previous_trace_id
        Fiber.current.current_otel_span = @previous_span
        Fiber.current.telemetry_handoff = @previous_handoff
      end
    end
  end
end

class Fiber
  property telemetry_handoff : Facet::Telemetry::TraceHandoff?
end
