# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "log/json"
require "json"
require "../lib/opentelemetry/src/ext/fiber"
require "./config"
require "./service"

module Facet
  # Explicit, config-driven log setup.
  #
  # Logging must not hang on a transitive shard call: the `shrine` shard
  # runs `Log.setup_from_env` at require time (level from `LOG_LEVEL`,
  # stdlib `Log::ShortFormat` to STDOUT), and every entry point inherits
  # that binding only because `src/artifact/uploader.cr` requires shrine.
  # `Facet::Logging.setup` runs afterwards from `Facet::CLI.run` and
  # replaces the binding — `Log.setup` clears the builder first, so the
  # explicit setup always wins over the require-time one.
  #
  # Config keys live in the optional `logs:` section of
  # `config.{env}.yml` (`logs.format`, `logs.level`, `logs.stream`) — the
  # YAML file is the single source of truth. `LOG_LEVEL` does not affect
  # the app process (shrine still reads it first at require time; our setup
  # replaces the binding).
  #
  # Service identity follows the OpenTelemetry conventions, so a log line
  # and a span name the same service: `OTEL_SERVICE_NAME` (default
  # `facet`) and `OTEL_RESOURCE_ATTRIBUTES` (comma-separated `key=value`,
  # emitted verbatim). No `service` key exists in the Facet config — the
  # Helm chart sets the environment variables per customer.
  #
  # See `doc/backend/logging.md`.
  module Logging
    # The service name reported when `OTEL_SERVICE_NAME` is unset — the
    # same default `Facet::Telemetry.init` passes to the shard.
    DEFAULT_SERVICE_NAME = "facet"

    # Backtrace frames carried on an exception object. Matches the spec
    # capture bound (`SpecLogCapture`) and the HTTP 500 handlers, so every
    # consumer sees the same depth.
    BACKTRACE_FRAMES = 15

    # Text mode delegates to the stdlib `Log::ShortFormat` — the exact
    # formatter the accidental shrine setup used, so the switch from the
    # require-time binding to this module is byte-identical on stdout.
    private struct TextFormatter
      include ::Log::Formatter

      def initialize
      end

      def format(entry : ::Log::Entry, io : IO) : Nil
        ::Log::ShortFormat.format(entry, io)
      end
    end

    # One JSON line per entry, built for machine consumption.
    #
    # Fields:
    # - `ts` — RFC-3339 UTC with milliseconds
    # - `level` — severity label (`INFO`, `WARN`, …)
    # - `service` — `OTEL_SERVICE_NAME` (default `facet`)
    # - `resource` — parsed `OTEL_RESOURCE_ATTRIBUTES` (only when present)
    # - `source` — log source (`facet.http`, `kemal`, …)
    # - `trace_id` / `span_id` — the active OpenTelemetry span (only when
    #   one is active on the emitting fiber)
    # - `domain` — the request's domain, from `Log.context` (only when set)
    # - `message` — the entry message
    # - `data` — structured `&.emit` data (only when non-empty)
    # - `context` — fiber-local `Log` context, minus `domain` (only when
    #   non-empty)
    # - `exception` — `{class, message, backtrace}` (only when present)
    #
    # The `http` object is written by `HTTP::RequestLogHandler` through the
    # entry data, so the formatter needs no HTTP knowledge.
    struct JsonFormatter
      include ::Log::Formatter

      def initialize(
        @service : String = Logging.service_name,
        @resource : Hash(String, String) = Logging.resource_attributes,
      )
      end

      def format(entry : ::Log::Entry, io : IO) : Nil
        domain = entry.context[:domain]?.try(&.raw).as?(String)

        JSON.build(io) do |json|
          json.object do
            json.field("ts", entry.timestamp.to_utc.to_rfc3339(fraction_digits: 3))
            json.field("level", entry.severity.label)
            json.field("service", @service)
            unless @resource.empty?
              json.field("resource") do
                json.object do
                  @resource.each { |key, value| json.field(key, value) }
                end
              end
            end
            json.field("source", entry.source)

            if trace_id = Logging.current_trace_id_hex
              json.field("trace_id", trace_id)
              if span_id = Logging.current_span_id_hex
                json.field("span_id", span_id)
              end
            end

            json.field("domain", domain) if domain

            json.field("message", entry.message)

            write_data(json, entry.data)
            write_context(json, entry.context, domain)

            if ex = entry.exception
              json.field("exception") do
                json.object do
                  json.field("class", ex.class.name)
                  json.field("message", ex.message)
                  if frames = ex.backtrace?
                    json.field("backtrace") do
                      json.array do
                        frames.first(BACKTRACE_FRAMES).each { |frame| json.string(frame) }
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end

      # `&.emit` data rides its own object, so a structured field never
      # collides with the fixed envelope. Non-finite floats encode as
      # `null`: strict JSON consumers reject `NaN` / `Infinity`.
      private def write_data(json : JSON::Builder, data : Log::Metadata) : Nil
        return if data.empty?
        json.field("data") do
          json.object do
            data.each { |key, value| write_metadata_value(json, key.to_s, value) }
          end
        end
      end

      private def write_context(json : JSON::Builder, context : Log::Metadata, domain : String?) : Nil
        remaining = context.to_a.reject { |(key, _)| key == :domain }
        return if remaining.empty?
        json.field("context") do
          json.object do
            remaining.each { |(key, value)| write_metadata_value(json, key.to_s, value) }
          end
        end
      end

      private def write_metadata_value(json : JSON::Builder, key : String, value : Log::Metadata::Value) : Nil
        raw = value.raw
        json.field(key) do
          case raw
          when Float64
            raw.finite? ? json.number(raw) : json.null
          when Float32
            raw.finite? ? json.number(raw.to_f64) : json.null
          else
            raw.to_json(json)
          end
        end
      end
    end

    # The service name for log lines: `OTEL_SERVICE_NAME` when set, else
    # `facet`. Same default the telemetry shard receives, so traces and
    # logs agree on the service.
    def self.service_name : String
      ENV["OTEL_SERVICE_NAME"]?.presence || DEFAULT_SERVICE_NAME
    end

    # Parses `OTEL_RESOURCE_ATTRIBUTES` (`key=value,key=value`) into the
    # attributes emitted on every line. Malformed pairs — no `=`, empty
    # key — are dropped silently, matching the shard's lenient parsing.
    # `service.name` is skipped: the service is its own field.
    def self.resource_attributes : Hash(String, String)
      raw = ENV["OTEL_RESOURCE_ATTRIBUTES"]?
      return {} of String => String if raw.nil? || raw.empty?

      attributes = {} of String => String
      raw.split(',').each do |pair|
        parts = pair.split('=', 2)
        next if parts.size < 2
        key = parts[0].strip
        value = parts[1]
        next if key.empty? || key == "service.name"
        attributes[key] = value.strip
      end
      attributes
    end

    # The active trace id as lowercase hex, or nil when no span is active
    # on the emitting fiber. Process-local until inbound trace-context
    # propagation lands (see `doc/backend/telemetry.md`).
    def self.current_trace_id_hex : String?
      OpenTelemetry.current_trace_id.try(&.to_slice.hexstring)
    end

    # The active span id as lowercase hex, or nil.
    def self.current_span_id_hex : String?
      OpenTelemetry.current_span.try(&.id.to_slice.hexstring)
    end

    # Binds every log source to one backend with the configured level,
    # format and stream. Raises on an invalid `level` — the config loader
    # already validates both keys, so this is the defensive net for
    # callers that build a `LogsConfig` by hand. The `builder` keyword
    # mirrors the stdlib `Log.setup` shape; specs pass an isolated
    # builder so examples never re-bind the process-wide one.
    def self.setup(config : Config::LogsConfig, *, builder : ::Log::Builder = ::Log.builder) : Nil
      severity = parse_severity(config.level)
      backend = ::Log::IOBackend.new(stream(config.stream), formatter: formatter(config.format))
      ::Log.setup(severity, backend, builder: builder)
    end

    # The formatter for a configured format name. Raises on anything but
    # `text` / `json` (same contract as the config loader).
    def self.formatter(format : String) : ::Log::Formatter
      case format
      when "text" then TextFormatter.new
      when "json" then JsonFormatter.new
      else
        raise ArgumentError.new("Invalid logs.format '#{format}' — expected 'text' or 'json'.")
      end
    end

    private def self.stream(name : String) : IO
      case name
      when "stdout" then STDOUT
      when "stderr" then STDERR
      else
        raise ArgumentError.new("Invalid logs.stream '#{name}' — expected 'stdout' or 'stderr'.")
      end
    end

    private def self.parse_severity(level : String) : ::Log::Severity
      ::Log::Severity.parse?(level) ||
        raise ArgumentError.new("Invalid logs.level '#{level}' — expected one of " \
                                "trace, debug, info, notice, warn, error, fatal.")
    end
  end
end
