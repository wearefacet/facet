# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "http"
require "../../src/http/min_lsn_handler"

# `MinLSNHandler` runs first on every request. The HTTP server reuses one
# fiber across the keep-alive requests of a connection, so the handler must
# reset the request-scoped fiber state a previous request may have left
# behind — otherwise a bulk write (e.g. an MCP batch) leaks `write_class`,
# `commit_lsn`, and `primary_required` into later requests on that fiber.
describe Facet::HTTP::MinLSNHandler do
  it "resets the request-scoped fiber state before the routes run" do
    fiber = Fiber.current
    fiber.write_class = Facet::WriteClass::Bulk
    fiber.commit_lsn = Facet::LSN.parse?("FF/0")
    fiber.primary_required = true

    handler = Facet::HTTP::MinLSNHandler.new
    handler.next = ->(context : HTTP::Server::Context) { context.response.print("ok") }

    response = HTTP::Server::Response.new(IO::Memory.new)
    context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/Api/crm/Contact"), response)
    handler.call(context)

    fiber.write_class.should eq(Facet::WriteClass::Interactive)
    fiber.commit_lsn.should be_nil
    fiber.primary_required?.should be_false
  end
end
