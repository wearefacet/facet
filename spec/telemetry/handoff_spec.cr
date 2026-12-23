# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"

private class HandoffSpecCaptureExporter
  include OpenTelemetry::Exporter

  getter traces = [] of OpenTelemetry::Exporter::Trace

  def trace(traces : Array(OpenTelemetry::Exporter::Trace)) : Nil
    @traces.concat(traces)
  end
end

private class HandoffSpecRaisingExporter
  include OpenTelemetry::Exporter

  getter calls = 0

  def trace(traces : Array(OpenTelemetry::Exporter::Trace)) : Nil
    @calls += 1
    raise RuntimeError.new("export failed")
  end
end

private class HandoffSpecDisconnect < Exception
end

private def handoff_spec_context(upgrade : Bool) : HTTP::Server::Context
  headers = HTTP::Headers.new
  headers["Upgrade"] = "websocket" if upgrade
  request = HTTP::Request.new("GET", upgrade ? "/Ws" : "/Api/core/Domain", headers: headers)
  HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
end

private def handoff_spec_spans(exporter : HandoffSpecCaptureExporter) : Array(OpenTelemetry::Proto::Trace::V1::Span)
  exporter.traces.flat_map do |resource_spans|
    libraries = resource_spans.instrumentation_library_spans ||
                [] of OpenTelemetry::Proto::Trace::V1::InstrumentationLibrarySpans
    libraries.flat_map do |library|
      library.spans || [] of OpenTelemetry::Proto::Trace::V1::Span
    end
  end
end

private def handoff_spec_names(exporter : HandoffSpecCaptureExporter) : Array(String)
  handoff_spec_spans(exporter).compact_map(&.name)
end

private def handoff_spec_status(span : OpenTelemetry::Proto::Trace::V1::Span) : Int64?
  attributes = span.attributes
  return nil unless attributes
  attributes.find { |attribute| attribute.key == "http.status_code" }.try(&.value).try(&.int_value)
end

describe "Facet::Telemetry WebSocket handoff" do
  around_each do |example|
    original = OpenTelemetry::CONFIG.exporter
    begin
      example.run
    ensure
      OpenTelemetry.configure(&.exporter=(original))
      Facet::Telemetry.reset_trace!
    end
  end

  it "traces ordinary HTTP, exports at upgrade and resets the root on disconnect or upgrade failure" do
    # keeps ordinary HTTP tracing unchanged
    exporter = HandoffSpecCaptureExporter.new
    OpenTelemetry.configure(&.exporter=(exporter))
    context = handoff_spec_context(false)
    middleware = Facet::Telemetry::Middleware.new(Facet::Telemetry::ROOT_SPAN_NAME)
    middleware.next = ->(ctx : HTTP::Server::Context) {
      Facet::Telemetry.trace("ordinary.child") { nil }
      ctx.response.status_code = 201
      nil
    }

    middleware.call(context)

    handoff_spec_names(exporter).should eq([Facet::Telemetry::ROOT_SPAN_NAME, "ordinary.child"])
    handoff_spec_status(handoff_spec_spans(exporter).first).should eq(201_i64)
    Fiber.current.current_otel_span.should be_nil
    OpenTelemetry.current_trace_id.should be_nil
    Fiber.current.current_otel_trace.should be_nil

    # exports at upgrade and retains no child spans in the old root during frame work
    Facet::Telemetry.reset_trace!
    exporter = HandoffSpecCaptureExporter.new
    OpenTelemetry.configure(&.exporter=(exporter))
    context = handoff_spec_context(true)
    middleware = Facet::Telemetry::Middleware.new(Facet::Telemetry::ROOT_SPAN_NAME)
    root_trace = nil.as(OpenTelemetry::API::Trace?)
    middleware.next = ->(ctx : HTTP::Server::Context) {
      ctx.response.status_code = 101
      root_trace = OpenTelemetry.current_trace
      Facet::Telemetry.handoff!(ctx).should_not be_nil
      exporter.traces.size.should eq(1)
      Fiber.current.current_otel_span.should be_nil
      OpenTelemetry.current_trace_id.should be_nil
      Fiber.current.current_otel_trace.should be_nil

      25.times do
        Facet::Telemetry.trace_root("websocket.frame") do |span|
          span["websocket.frame.direction"] = "inbound"
          Facet::Telemetry.suppress do
            Facet::Telemetry.trace("websocket.child") { nil }
          end
        end
        Fiber.current.current_otel_span.should be_nil
        OpenTelemetry.current_trace_id.should be_nil
        Fiber.current.current_otel_trace.should be_nil
      end

      root_trace.as(OpenTelemetry::API::Trace).spans.should be_empty
      exporter.traces.size.should eq(26)
      nil
    }

    middleware.call(context)

    exporter.traces.size.should eq(26)
    names = handoff_spec_names(exporter)
    names.count(Facet::Telemetry::ROOT_SPAN_NAME).should eq(1)
    names.count("websocket.frame").should eq(25)
    names.should_not contain("websocket.child")
    handoff_spec_status(handoff_spec_spans(exporter).first).should eq(101_i64)
    root_trace.as(OpenTelemetry::API::Trace).spans.should be_empty

    # preserves an exceptional disconnect without a second root export
    Facet::Telemetry.reset_trace!
    exporter = HandoffSpecCaptureExporter.new
    OpenTelemetry.configure(&.exporter=(exporter))
    context = handoff_spec_context(true)
    middleware = Facet::Telemetry::Middleware.new(Facet::Telemetry::ROOT_SPAN_NAME)
    middleware.next = ->(ctx : HTTP::Server::Context) {
      Facet::Telemetry.handoff!(ctx)
      raise HandoffSpecDisconnect.new("disconnect failed")
    }

    expect_raises(HandoffSpecDisconnect, "disconnect failed") do
      middleware.call(context)
    end

    exporter.traces.size.should eq(1)
    Fiber.current.current_otel_span.should be_nil
    OpenTelemetry.current_trace_id.should be_nil
    Fiber.current.current_otel_trace.should be_nil

    # ends and resets the root when an upgrade fails before handoff
    Facet::Telemetry.reset_trace!
    exporter = HandoffSpecCaptureExporter.new
    OpenTelemetry.configure(&.exporter=(exporter))
    context = handoff_spec_context(true)
    middleware = Facet::Telemetry::Middleware.new(Facet::Telemetry::ROOT_SPAN_NAME)
    middleware.next = ->(_ctx : HTTP::Server::Context) {
      raise HandoffSpecDisconnect.new("upgrade failed")
    }

    expect_raises(HandoffSpecDisconnect, "upgrade failed") do
      middleware.call(context)
    end

    exporter.traces.size.should eq(1)
    exported_span = handoff_spec_spans(exporter).first
    handoff_spec_status(exported_span).should eq(200_i64)
    exported_span.status.try(&.code.try(&.error?)).should be_true
    Fiber.current.current_otel_span.should be_nil
    OpenTelemetry.current_trace_id.should be_nil
    Fiber.current.current_otel_trace.should be_nil
  end

  it "contains exporter failures and keeps the route exception" do
    # contains an exporter failure at handoff and still resets fiber state
    Facet::Telemetry.reset_trace!
    exporter = HandoffSpecRaisingExporter.new
    OpenTelemetry.configure(&.exporter=(exporter))
    context = handoff_spec_context(true)
    middleware = Facet::Telemetry::Middleware.new(Facet::Telemetry::ROOT_SPAN_NAME)
    middleware.next = ->(ctx : HTTP::Server::Context) {
      Facet::Telemetry.handoff!(ctx)
      Fiber.current.current_otel_span.should be_nil
      OpenTelemetry.current_trace_id.should be_nil
      Fiber.current.current_otel_trace.should be_nil
      nil
    }

    middleware.call(context)

    exporter.calls.should eq(1)
    Fiber.current.current_otel_span.should be_nil
    OpenTelemetry.current_trace_id.should be_nil
    Fiber.current.current_otel_trace.should be_nil

    # keeps the route exception when the handoff exporter also fails
    Facet::Telemetry.reset_trace!
    exporter = HandoffSpecRaisingExporter.new
    OpenTelemetry.configure(&.exporter=(exporter))
    context = handoff_spec_context(true)
    middleware = Facet::Telemetry::Middleware.new(Facet::Telemetry::ROOT_SPAN_NAME)
    middleware.next = ->(_ctx : HTTP::Server::Context) {
      raise HandoffSpecDisconnect.new("route failed")
    }

    expect_raises(HandoffSpecDisconnect, "route failed") do
      middleware.call(context)
    end

    exporter.calls.should eq(1)
    Fiber.current.current_otel_span.should be_nil
    OpenTelemetry.current_trace_id.should be_nil
    Fiber.current.current_otel_trace.should be_nil
  end
end
