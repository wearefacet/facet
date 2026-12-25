# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/http/server"
require "../support/http_helper"

# Global precondition gate (`HTTP::PreconditionHandler`).
#
# No route evaluates an `If-Match` precondition, so the handler refuses
# every request that carries the header with `400` — a silent ignore would
# fake optimistic concurrency on the write routes (F02-N2). The specs drive
# the raw request shape through `call_api_raw`. The probe path sits outside
# `/Api/` on purpose (the CSRF pattern): the handler answers before any
# route runs, so no database is needed.
HTTPTest.init

describe "global precondition handler" do
  it "rejects If-Match on write and read requests and lets a clean request through" do
    # answers 400 for a PATCH carrying If-Match
    request = HTTP::Request.new(
      "PATCH", "/PreconditionSpec/Probe",
      HTTP::Headers{
        "Content-Type" => "application/json",
        "If-Match"     => "\"01JZZZZZZZZZZZZZZZZZZZZZZZZ\"",
      },
      "{}",
    )
    resp = call_api_raw(request)

    assert_http_status(resp, 400)
    JSON.parse(resp.body)["error"].as_s.should eq("If-Match is not supported by this server")

    # answers 400 for a read carrying If-Match
    request = HTTP::Request.new("GET", "/PreconditionSpec/Probe", HTTP::Headers{"If-Match" => "*"})
    resp = call_api_raw(request)

    assert_http_status(resp, 400)
    JSON.parse(resp.body)["error"].as_s.should eq("If-Match is not supported by this server")

    # lets a request without If-Match through to the router
    request = HTTP::Request.new(
      "PATCH", "/PreconditionSpec/Probe",
      HTTP::Headers{"Content-Type" => "application/json"},
      "{}",
    )
    resp = call_api_raw(request)

    # The probe path matches no route, so the request reaches the router and
    # comes back as the JSON 404 — a deterministic downstream answer that
    # never carries the precondition body.
    assert_http_status(resp, 404)
    resp.body.should_not contain("If-Match is not supported")
  end
end
