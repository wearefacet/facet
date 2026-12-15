# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"

# OTEL-LOG-01: the boot INFO line must name the exporter that was actually
# installed, not the environment variable. An unreachable endpoint downgrades
# to the NullExporter, so `Facet::Telemetry.installed_exporter` must report
# `null` in that case.
private SPEC_EXPORTER_ORIGINAL = OpenTelemetry::CONFIG.exporter

# Runs the block with `OTEL_EXPORTER_OTLP_ENDPOINT` set to *url* (or unset
# when nil), then restores the environment, the exporter, and the module
# state the boot left behind.
private def with_otlp_env(url : String?, &)
  previous = ENV["OTEL_EXPORTER_OTLP_ENDPOINT"]?
  if url
    ENV["OTEL_EXPORTER_OTLP_ENDPOINT"] = url
  else
    ENV.delete("OTEL_EXPORTER_OTLP_ENDPOINT")
  end
  begin
    yield
  ensure
    if previous
      ENV["OTEL_EXPORTER_OTLP_ENDPOINT"] = previous
    else
      ENV.delete("OTEL_EXPORTER_OTLP_ENDPOINT")
    end
    OpenTelemetry.configure(&.exporter=(SPEC_EXPORTER_ORIGINAL))
    Facet::Telemetry.init
  end
end

describe "Facet::Telemetry.installed_exporter (OTEL-LOG-01)" do
  it "reports null when no endpoint is configured" do
    with_otlp_env(nil) do
      Facet::Telemetry.init
      Facet::Telemetry.installed_exporter.should eq("null")
    end
  end

  it "reports null when the endpoint is unreachable (NullExporter downgrade)" do
    # Port 1 on loopback refuses a connection — the probe fails fast, so the
    # installed exporter is the NullExporter even though the variable is set.
    with_otlp_env("http://127.0.0.1:1/v1/traces") do
      Facet::Telemetry.init
      Facet::Telemetry.installed_exporter.should eq("null")
    end
  end

  it "reports the OTLP endpoint when the exporter is installed" do
    # A listening socket accepts the probe's TCP handshake, so the exporter
    # stays installed. The backlog completes the connect without an accept.
    server = TCPServer.new("127.0.0.1", 0)
    begin
      endpoint = "http://127.0.0.1:#{server.local_address.port}/v1/traces"
      with_otlp_env(endpoint) do
        Facet::Telemetry.init
        Facet::Telemetry.installed_exporter.should eq("otlp:#{endpoint}")
      end
    ensure
      server.close
    end
  end
end
