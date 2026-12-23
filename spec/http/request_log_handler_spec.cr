# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "log"
require "../../src/logging"
require "../../src/http/request_log_handler"

# Captures the JSON line the request log handler emits for one request.
# The handler logs through the process-wide `Log` builder (its `Log` is a
# `::Log.for` source), so the capture backend binds on the global builder
# for the `facet.request` source and unbinds after the example — the same
# pattern `spec/shutdown_spec.cr` uses.
private def run_request_log(method : String, path : String, status : Int32) : JSON::Any
  io = IO::Memory.new
  backend = ::Log::IOBackend.new(io, dispatcher: ::Log::DispatchMode::Sync)
  backend.formatter = Facet::Logging::JsonFormatter.new(service: "facet", resource: {} of String => String)
  Log.builder.bind("facet.request", ::Log::Severity::Info, backend)

  begin
    terminal = ->(context : HTTP::Server::Context) do
      context.response.status_code = status
      context.response.print("ok")
    end

    handler = Facet::HTTP::RequestLogHandler.new
    handler.next = terminal

    response = HTTP::Server::Response.new(IO::Memory.new)
    context = HTTP::Server::Context.new(HTTP::Request.new(method, path), response)
    handler.call(context)
  ensure
    Log.builder.unbind("facet.request", ::Log::Severity::Info, backend)
  end

  JSON.parse(io.to_s)
end

describe Facet::HTTP::RequestLogHandler do
  it "emits structured log lines with the final upstream status" do
    # emits one structured line per request
    entry = run_request_log("GET", "/Api/crm/Contact", 200)

    entry["source"].as_s.should eq("facet.request")
    entry["level"].as_s.should eq("INFO")
    entry["message"].as_s.should contain("200 GET /Api/crm/Contact")

    http = entry["data"]["http"]
    http["method"].as_s.should eq("GET")
    http["path"].as_s.should eq("/Api/crm/Contact")
    http["status"].as_i.should eq(200)
    http["duration_ms"].as_f.should be >= 0

    # records the final status code set downstream
    entry = run_request_log("POST", "/Api/crm/Contact", 422)

    entry["data"]["http"]["status"].as_i.should eq(422)
    entry["message"].as_s.should start_with("422 POST")
  end
end
