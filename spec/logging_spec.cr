# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./spec_helper"
require "json"
require "log"
require "../src/logging"

# `Facet::Logging` — the explicit, config-driven log setup that replaces
# the require-time binding the shrine shard performs.
#
# The examples below never touch the process-wide `Log.builder`: they run
# against isolated builders or drive the formatters through hand-built
# `Log::Entry` values. `Log.setup` clears every binding on its target
# builder, and other spec files (e.g. `domain_watcher_spec`) hold capture
# bindings on the global builder that must survive this file.

# One isolated builder bound to an in-memory backend with the given
# formatter, plus the IO it writes to.
private def captured_log_builder(formatter : ::Log::Formatter, level : ::Log::Severity)
  io = IO::Memory.new
  backend = ::Log::IOBackend.new(io, dispatcher: ::Log::DispatchMode::Sync)
  backend.formatter = formatter
  builder = ::Log::Builder.new
  builder.bind("*", level, backend)
  {builder, io}
end

# A hand-built entry — the formatters are pure functions of one entry.
private def make_log_entry(severity : ::Log::Severity, message : String, source : String = "facet.probe", exception : Exception? = nil, context : ::Log::Metadata? = nil)
  ::Log::Entry.new(source, severity, message, context || ::Log::Metadata.empty, exception, timestamp: Time.utc(2026, 1, 1, 12, 0, 0))
end

# Runs the block with the given environment variables, restoring the
# previous values afterwards.
private def with_env(values : Hash(String, String?), &)
  previous = values.keys.map { |key| {key, ENV[key]?} }
  begin
    values.each do |key, value|
      if value
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
    yield
  ensure
    previous.each do |(key, value)|
      if value
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
  end
end

describe Facet::Logging do
  describe ".formatter" do
    it "raises on an unknown format" do
      expect_raises(ArgumentError, "logs.format") do
        Facet::Logging.formatter("xml")
      end
    end
  end

  describe ".setup" do
    it "binds the configured level and validates and replaces the builder" do
      # binds the configured level to every source
      builder = ::Log::Builder.new
      Facet::Logging.setup(Facet::Config::LogsConfig.new(format: "text", level: "warn"), builder: builder)
      builder.for("facet.probe").level.should eq(::Log::Severity::Warn)
      # raises on an invalid level
      builder = ::Log::Builder.new
      expect_raises(ArgumentError, "logs.level") do
        Facet::Logging.setup(Facet::Config::LogsConfig.new(format: "text", level: "bogus"), builder: builder)
      end
      # replaces a previously bound builder (the explicit setup wins)
      # Simulate the shrine require-time binding: LOG_LEVEL-driven, all
      # sources. The explicit setup must replace, not stack on, that
      # binding — `Log.setup` clears the builder first.
      ENV["LOG_LEVEL"] = "debug"
      builder = ::Log::Builder.new
      begin
        Log.setup_from_env(builder: builder)
        builder.for("facet.probe").level.should eq(::Log::Severity::Debug)

        Facet::Logging.setup(Facet::Config::LogsConfig.new(format: "text", level: "error"), builder: builder)
        builder.for("facet.probe").level.should eq(::Log::Severity::Error)
      ensure
        ENV.delete("LOG_LEVEL")
      end
    end
  end

  describe ".service_name" do
    it "defaults to facet and honours OTEL_SERVICE_NAME" do
      # defaults to facet
      with_env({"OTEL_SERVICE_NAME" => nil}) do
        Facet::Logging.service_name.should eq("facet")
      end
      # honours OTEL_SERVICE_NAME
      with_env({"OTEL_SERVICE_NAME" => "facet-cell-01"}) do
        Facet::Logging.service_name.should eq("facet-cell-01")
      end
    end
  end

  describe ".resource_attributes" do
    it "parses, validates, and preserves resource attribute pairs" do
      # is empty when the variable is unset
      with_env({"OTEL_RESOURCE_ATTRIBUTES" => nil}) do
        Facet::Logging.resource_attributes.should be_empty
      end
      # parses comma-separated key=value pairs
      with_env({"OTEL_RESOURCE_ATTRIBUTES" => "deployment.environment=prod,facet.cell=cell-01"}) do
        attributes = Facet::Logging.resource_attributes
        attributes["deployment.environment"].should eq("prod")
        attributes["facet.cell"].should eq("cell-01")
      end
      # keeps the value when it carries an equals sign
      with_env({"OTEL_RESOURCE_ATTRIBUTES" => "facet.note=a=b"}) do
        Facet::Logging.resource_attributes["facet.note"].should eq("a=b")
      end
      # drops malformed pairs and service.name
      with_env({"OTEL_RESOURCE_ATTRIBUTES" => "novalue,service.name=other,facet.cell=cell-01"}) do
        attributes = Facet::Logging.resource_attributes
        attributes.has_key?("novalue").should be_false
        attributes.has_key?("service.name").should be_false
        attributes["facet.cell"].should eq("cell-01")
      end
    end
  end

  describe "text format" do
    it "renders the stdlib short format" do
      io = IO::Memory.new
      Facet::Logging.formatter("text").format(make_log_entry(:info, "text line"), io)

      output = io.to_s
      output.should contain("INFO - facet.probe: text line")
      output.should_not contain("ts=")
    end
  end

  describe "JSON format" do
    it "renders entries, resources, exceptions, context, data, and filters" do
      # renders the entry shape
      io = IO::Memory.new
      Facet::Logging.formatter("json").format(make_log_entry(:info, "hello"), io)

      entry = JSON.parse(io.to_s)
      entry["ts"].as_s.should eq("2026-01-01T12:00:00.000Z")
      entry["level"].as_s.should eq("INFO")
      entry["service"].as_s.should eq(Facet::Logging.service_name)
      entry["source"].as_s.should eq("facet.probe")
      entry["message"].as_s.should eq("hello")
      as_object = entry.as_h
      as_object.has_key?("exception").should be_false
      as_object.has_key?("context").should be_false
      as_object.has_key?("domain").should be_false
      # carries the service and the resource attributes
      io = IO::Memory.new
      formatter = Facet::Logging::JsonFormatter.new(
        service: "facet-cell-01",
        resource: {"deployment.environment" => "prod", "facet.tenant" => "acme"},
      )
      formatter.format(make_log_entry(:info, "hello"), io)

      entry = JSON.parse(io.to_s)
      entry["service"].as_s.should eq("facet-cell-01")
      entry["resource"]["deployment.environment"].as_s.should eq("prod")
      # Tenant stays an ordinary attribute (high cardinality) — never a
      # dedicated field.
      entry["resource"]["facet.tenant"].as_s.should eq("acme")
      # omits the resource object when there are no attributes
      io = IO::Memory.new
      Facet::Logging::JsonFormatter.new(resource: {} of String => String)
        .format(make_log_entry(:info, "hello"), io)

      JSON.parse(io.to_s).as_h.has_key?("resource").should be_false
      # carries the exception class, message and a bounded backtrace
      io = IO::Memory.new
      exception = begin
        raise RuntimeError.new("boom")
      rescue ex
        ex
      end
      Facet::Logging.formatter("json").format(make_log_entry(:error, "failed", exception: exception), io)

      entry = JSON.parse(io.to_s)
      entry["level"].as_s.should eq("ERROR")
      entry["exception"]["class"].as_s.should eq("RuntimeError")
      entry["exception"]["message"].as_s.should eq("boom")
      backtrace = entry["exception"]["backtrace"].as_a
      backtrace.size.should be <= Facet::Logging::BACKTRACE_FRAMES
      backtrace.empty?.should be_false
      # carries the log context when non-empty
      builder, io = captured_log_builder(Facet::Logging.formatter("json"), :info)
      Log.context.clear
      begin
        # The entry captures the fiber-local context at emit time.
        Log.with_context(request_id: "abc-123") do
          builder.for("facet.probe").info { "with context" }
        end
      ensure
        Log.context.clear
      end

      entry = JSON.parse(io.to_s)
      entry["context"]["request_id"].as_s.should eq("abc-123")
      # promotes the domain from the context to its own field
      builder, io = captured_log_builder(Facet::Logging.formatter("json"), :info)
      Log.context.clear
      begin
        Log.with_context(domain: "crm") do
          builder.for("facet.probe").info { "in a request" }
        end
      ensure
        Log.context.clear
      end

      entry = JSON.parse(io.to_s)
      entry["domain"].as_s.should eq("crm")
      entry.as_h.has_key?("context").should be_false
      # carries structured emit data under data
      builder, io = captured_log_builder(Facet::Logging.formatter("json"), :info)
      builder.for("facet.request").info &.emit(
        "200 GET /Api/crm/Contact",
        http: {method: "GET", path: "/Api/crm/Contact", status: 200, duration_ms: 4.2},
      )

      entry = JSON.parse(io.to_s)
      entry["message"].as_s.should eq("200 GET /Api/crm/Contact")
      entry["data"]["http"]["method"].as_s.should eq("GET")
      entry["data"]["http"]["status"].as_i.should eq(200)
      entry["data"]["http"]["duration_ms"].as_f.should eq(4.2)
      # encodes a non-finite float as null
      builder, io = captured_log_builder(Facet::Logging.formatter("json"), :info)
      builder.for("facet.probe").info &.emit("weird", ratio: Float64::NAN)

      entry = JSON.parse(io.to_s)
      entry["data"]["ratio"].raw.should be_nil
      # filters entries below the bound level
      builder, io = captured_log_builder(Facet::Logging.formatter("json"), :warn)
      builder.for("facet.probe").info { "hidden" }
      builder.for("facet.probe").warn { "kept" }

      lines = io.to_s.lines
      lines.size.should eq(1)
      JSON.parse(lines[0])["message"].as_s.should eq("kept")
    end
  end
end
