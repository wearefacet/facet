# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "opentelemetry"
require "./mpsc_patch"

# Keeps the pinned BatchExporter drain and batching logic. Only construction
# and production change: the buffer has a fixed capacity, and full-queue drops
# are counted instead of growing the pending queue without bound.
class OpenTelemetry::BatchExporter
  DEFAULT_PENDING_CAPACITY = 1024
  DROP_LOG_INTERVAL        = 1024

  @pending_capacity : Int32 = DEFAULT_PENDING_CAPACITY
  getter pending_capacity : Int32

  @dropped_count = Atomic(Int64).new(0)

  def self.new(exporter : Exporter, duration = 1.second, max_size = 100, log = Log.for(self), pending_capacity = DEFAULT_PENDING_CAPACITY)
    new([exporter] of Exporter, duration, max_size, log, pending_capacity)
  end

  def initialize(@exporters : Array(Exporter), @duration : Time::Span = 1.second, @max_size = 100, @log = Log.for(self.class), @pending_capacity : Int32 = DEFAULT_PENDING_CAPACITY)
    @buffer = Buffer.new(@pending_capacity)
    previous_def(@exporters, @duration, @max_size, @log)
  end

  def pending_count : Int32
    @buffer.size
  end

  def dropped_count : Int64
    @dropped_count.get
  end

  def trace(traces : Array(Trace))
    @log.trace { "Received #{traces.size} traces" }
    traces.each do |trace|
      record_drop unless @buffer.try_send(trace)
    end
  end

  private def record_drop : Nil
    dropped = @dropped_count.add(1) + 1
    return unless dropped == 1 || dropped % DROP_LOG_INTERVAL == 0

    @log.warn { "Telemetry pending queue full — dropped trace count: #{dropped}" }
  end
end

# The pool block must set timeouts before each client is used. Calling the
# original initialize would already have built that block, so this pinned
# initializer replaces it and keeps the original channel and worker logic.
class OpenTelemetry::HTTPExporter
  DEFAULT_CONNECT_TIMEOUT = 2.seconds
  DEFAULT_READ_TIMEOUT    = 5.seconds
  DEFAULT_WRITE_TIMEOUT   = 5.seconds

  @connect_timeout : Time::Span = DEFAULT_CONNECT_TIMEOUT
  @read_timeout : Time::Span = DEFAULT_READ_TIMEOUT
  @write_timeout : Time::Span = DEFAULT_WRITE_TIMEOUT

  getter connect_timeout : Time::Span
  getter read_timeout : Time::Span
  getter write_timeout : Time::Span

  def initialize(@endpoint : URI, @headers : HTTP::Headers = HTTP::Headers.new, @connect_timeout : Time::Span = DEFAULT_CONNECT_TIMEOUT, @read_timeout : Time::Span = DEFAULT_READ_TIMEOUT, @write_timeout : Time::Span = DEFAULT_WRITE_TIMEOUT)
    pool_options = DB::Pool::Options.new(
      max_idle_pool_size: ENV.fetch("OTEL_HTTP_EXPORTER_MAX_POOL_IDLE_SIZE", "6").to_i,
      max_pool_size: ENV.fetch("OTEL_HTTP_EXPORTER_MAX_POOL_SIZE", "6").to_i,
    )

    @pool = DB::Pool.new(pool_options) do
      http = HTTP::Client.new(@endpoint)
      http.connect_timeout = @connect_timeout
      http.read_timeout = @read_timeout
      http.write_timeout = @write_timeout
      http.before_request do |request|
        headers = request.headers
        @headers.each do |key, value|
          headers[key] = value
        end
        headers["content-type"] = "application/x-protobuf"
        headers["connection"] = "keep-alive"
      end
      http
    end

    spawn do
      loop do
        traces = @channel.receive

        @pool.checkout do |http|
          begin
            @log.debug { "Sending #{traces.size} traces" }
            http.post "/v1/traces", body: Proto::Collector::Trace::V1::ExportTraceServiceRequest.new(resource_spans: traces).to_protobuf.to_slice
          rescue ex
            # A failed request can leave a partial write on the socket.
            # Close the client before the pool releases it for another trace.
            http.close
            raise ex
          end
        end
      rescue ex
        @log.warn { "#{ex}\n#{ex.backtrace.join("\n")}" }
      end
    end
  end
end
