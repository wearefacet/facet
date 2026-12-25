# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"

private class ExporterSpecCapture
  include OpenTelemetry::Exporter

  getter batches = [] of Array(OpenTelemetry::Exporter::Trace)

  def trace(traces : Array(OpenTelemetry::Exporter::Trace)) : Nil
    @batches << traces.dup
  end
end

private class ExporterSpecBlocking
  include OpenTelemetry::Exporter

  getter started = Channel(Nil).new
  getter release = Channel(Nil).new

  def initialize
    @calls = 0
    @mutex = Mutex.new
  end

  def trace(traces : Array(OpenTelemetry::Exporter::Trace)) : Nil
    first = @mutex.synchronize do
      @calls += 1
      @calls == 1
    end
    if first
      @started.send(nil)
      @release.receive
    end
  end
end

private class ExporterSpecLogSink < Log::Backend
  getter lines = [] of String

  def initialize
    super(Log::DispatchMode::Sync)
  end

  def write(entry : Log::Entry) : Nil
    @lines << entry.message
  end
end

private def telemetry_exporter_trace : OpenTelemetry::Exporter::Trace
  OpenTelemetry::API::Trace.new.to_protobuf
end

private def large_telemetry_exporter_trace : OpenTelemetry::Exporter::Trace
  trace = OpenTelemetry::API::Trace.new
  span = OpenTelemetry::API::Span.new("large", trace.id, nil, :internal)
  span["payload"] = "x" * (16 * 1024 * 1024)
  span.started!
  span.ended!
  trace.spans << span
  trace.to_protobuf
end

describe "Facet telemetry exporter defaults" do
  it "applies bounds and timeouts through the existing constructors" do
    batch = OpenTelemetry::BatchExporter.new(ExporterSpecCapture.new, duration: 1.hour)
    http = OpenTelemetry::HTTPExporter.new(endpoint: URI.parse("http://127.0.0.1:1"))

    batch.pending_capacity.should eq(1024)
    batch.max_size.should eq(100)
    batch.dropped_count.should eq(0)
    http.connect_timeout.should eq(2.seconds)
    http.read_timeout.should eq(5.seconds)
    http.write_timeout.should eq(5.seconds)
  end
end

describe OpenTelemetry::BatchExporter do
  it "bounds pending traces, counts drops, and uses max_size as threshold" do
    exporter = ExporterSpecBlocking.new
    sink = ExporterSpecLogSink.new
    log = Log.for("spec.facet_telemetry_batch_exporter")
    Log.builder.bind("spec.facet_telemetry_batch_exporter", :warn, sink)
    batch = OpenTelemetry::BatchExporter.new(
      exporter,
      duration: 1.hour,
      max_size: 1,
      log: log,
      pending_capacity: 2,
    )

    begin
      batch.trace([telemetry_exporter_trace])
      select
      when exporter.started.receive
      when timeout(2.seconds)
        fail "batch drain did not reach the blocking exporter"
      end

      batch.trace([telemetry_exporter_trace, telemetry_exporter_trace])
      produced = Channel(Nil).new(1)
      spawn do
        batch.trace([telemetry_exporter_trace])
        produced.send(nil)
      end

      select
      when produced.receive
      when timeout(1.second)
        fail "producer blocked on a full pending queue"
      end

      batch.pending_count.should eq(2)
      batch.dropped_count.should eq(1)
      batch.max_size.should eq(1)
      batch.pending_capacity.should eq(2)
      sink.lines.count(&.includes?("dropped trace count: 1")).should eq(1)
    ensure
      exporter.release.send(nil)
      Log.builder.unbind("spec.facet_telemetry_batch_exporter", :warn, sink)
    end

    # uses max_size only as the batch threshold
    capture = ExporterSpecCapture.new
    batch = OpenTelemetry::BatchExporter.new(
      capture,
      duration: 20.milliseconds,
      max_size: 2,
      pending_capacity: 8,
    )

    batch.trace([telemetry_exporter_trace, telemetry_exporter_trace, telemetry_exporter_trace])
    wait_for(timeout: 2.0, interval: 0.01) { capture.batches.size >= 2 }.should be_truthy

    capture.batches.map(&.size).should eq([2, 1])
    batch.dropped_count.should eq(0)
    batch.max_size.should eq(2)
    batch.pending_capacity.should eq(8)
  end
end

describe OpenTelemetry::HTTPExporter do
  it "applies timeouts and restarts the drain after read/write timeouts" do
    exporter = OpenTelemetry::HTTPExporter.new(
      endpoint: URI.parse("http://127.0.0.1:1"),
      connect_timeout: 11.milliseconds,
      read_timeout: 12.milliseconds,
      write_timeout: 13.milliseconds,
    )

    exporter.connect_timeout.should eq(11.milliseconds)
    exporter.read_timeout.should eq(12.milliseconds)
    exporter.write_timeout.should eq(13.milliseconds)

    # restarts the drain after a slow HTTP read times out
    requests = Channel(Nil).new
    server = HTTP::Server.new do |context|
      context.request.body.try(&.gets_to_end)
      requests.send(nil)
      sleep 100.milliseconds
      begin
        context.response.print("ok")
      rescue IO::Error
      end
    end
    port = server.bind_tcp("127.0.0.1", 0).port
    spawn { server.listen }
    exporter = OpenTelemetry::HTTPExporter.new(
      endpoint: URI.parse("http://127.0.0.1:#{port}"),
      connect_timeout: 100.milliseconds,
      read_timeout: 20.milliseconds,
      write_timeout: 100.milliseconds,
    )

    begin
      exporter.trace([telemetry_exporter_trace])
      exporter.trace([telemetry_exporter_trace])
      2.times do
        select
        when requests.receive
        when timeout(2.seconds)
          fail "HTTP drain did not restart after the read timeout"
        end
      end
    ensure
      server.close
    end

    # restarts the drain after a slow HTTP write times out
    requests2 = Channel(Nil).new
    tcp_server = TCPServer.new("127.0.0.1", 0)
    first_socket = nil.as(TCPSocket?)
    second_socket = nil.as(TCPSocket?)
    spawn do
      first = tcp_server.accept
      first_socket = first
      # Keep the first peer open but do not read its large request.
      second = tcp_server.accept
      second_socket = second
      second.gets
      requests2.send(nil)
      second << "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    rescue IO::Error
    end
    exporter = OpenTelemetry::HTTPExporter.new(
      endpoint: URI.parse("http://127.0.0.1:#{tcp_server.local_address.port}"),
      connect_timeout: 100.milliseconds,
      read_timeout: 5.seconds,
      write_timeout: 20.milliseconds,
    )

    begin
      exporter.trace([large_telemetry_exporter_trace])
      exporter.trace([telemetry_exporter_trace])
      select
      when requests2.receive
      when timeout(2.seconds)
        fail "HTTP drain did not restart after the write timeout"
      end
    ensure
      tcp_server.close
      first_socket.try(&.close)
      second_socket.try(&.close)
    end
  end
end
