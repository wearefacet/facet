# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "../../src/http/metrics_handler"

class MetricsHandlerSpecTerminal
  include HTTP::Handler

  property status_code : Int32 = 200

  def call(context : HTTP::Server::Context) : Nil
    context.response.status_code = @status_code
  end
end

private def mb53_call_metrics_handler(method : String, path : String, status : Int32 = 200) : Nil
  terminal = MetricsHandlerSpecTerminal.new
  terminal.status_code = status
  handler = Facet::HTTP::MetricsHandler.new
  handler.next = terminal
  request = HTTP::Request.new(method, path)
  response = HTTP::Server::Response.new(IO::Memory.new)
  handler.call(HTTP::Server::Context.new(request, response))
end

describe Facet::HTTP::MetricsHandler do
  before_each { Facet::Metrics.reset }
  after_each { Facet::Metrics.reset }

  it "allowlists standard methods and the QUERY method" do
    methods = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "TRACE", "CONNECT", "QUERY"]
    methods.each { |method| mb53_call_metrics_handler(method, "/Healthcheck") }

    methods.each do |method|
      Facet::Metrics.value(
        "facet_http_requests_total",
        {"method" => method, "route" => "/Healthcheck", "status_class" => "2xx"}
      ).should eq(1.0)
    end
  end

  it "maps every other method token to other" do
    ["BREW", "PURGE", "get"].each { |method| mb53_call_metrics_handler(method, "/Healthcheck") }

    labels = {"method" => "other", "route" => "/Healthcheck", "status_class" => "2xx"}
    Facet::Metrics.value("facet_http_requests_total", labels).should eq(3.0)
    Facet::Metrics.render.should_not contain("method=\"BREW\"")
    Facet::Metrics.render.should_not contain("method=\"PURGE\"")
    Facet::Metrics.render.should_not contain("method=\"get\"")
  end

  it "preserves bounded route and status-class labels" do
    mb53_call_metrics_handler("GET", "/not-a-route", status: 503)

    labels = {"method" => "GET", "route" => "other", "status_class" => "5xx"}
    Facet::Metrics.value("facet_http_requests_total", labels).should eq(1.0)
  end
end
