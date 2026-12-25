# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "http/server"
require "../support/webhook_helper"
require "../../src/webhook/transport"

# Dial-time gate regression specs (security review 14): a rejected or
# unresolved target must abort the dial instead of falling back to a
# hostname lookup, while an accepted target still dials its pinned address.
module Facet
  describe Webhook::Transport do
    it "gates dials on target checks and keeps the hostname on the pinned address" do
      # aborts the dial for a rejected private target
      with_webhook_config_raw([] of String, Config::WebhookConfig.new(allow_insecure_urls: true)) do
        ex = expect_raises(Webhook::TargetCheck::TargetRejectedError) do
          Webhook::Transport.post(URI.parse("http://127.0.0.1:9/hook"), "{}", ::HTTP::Headers.new)
        end
        ex.message.should eq(Webhook::TargetCheck::PRIVATE_TARGET_MESSAGE)
      end

      # aborts the dial for an unresolved target
      with_fake_resolver do
        with_webhook_config_raw([] of String, Config::WebhookConfig.new) do
          ex = expect_raises(Webhook::TargetCheck::TargetRejectedError) do
            Webhook::Transport.post(URI.parse("https://unresolved.test/hook"), "{}", ::HTTP::Headers.new)
          end
          ex.message.should eq(Webhook::TargetCheck::UNRESOLVED_TARGET_MESSAGE)
        end
      end

      # dials the accepted pinned address while keeping the original hostname
      received_host = Channel(String?).new(1)
      server = ::HTTP::Server.new do |ctx|
        received_host.send(ctx.request.headers["Host"]?)
        ctx.response.status_code = 200
        ctx.response.print("ok")
      end
      port = server.bind_tcp("127.0.0.1", 0).port
      spawn { server.listen }
      begin
        with_fake_resolver({"pinned.test" => ["127.0.0.1"]}) do
          with_webhook_config_raw(["pinned.test"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
            response = Webhook::Transport.post(
              URI.parse("http://pinned.test:#{port}/hook"),
              "{}",
              ::HTTP::Headers{"Content-Type" => "application/json"},
            )
            response.status_code.should eq(200)
            response.body.should eq("ok")
          end
        end
        received_host.receive.should eq("pinned.test")
      ensure
        server.close
      end
    end

    it "caps a large response body while streaming" do
      server = ::HTTP::Server.new do |ctx|
        ctx.response.status_code = 200
        ctx.response.content_type = "text/plain"
        ctx.response.print("a" * 300_000)
      end
      port = server.bind_tcp("127.0.0.1", 0).port
      spawn { server.listen }
      begin
        with_fake_resolver({"pinned.test" => ["127.0.0.1"]}) do
          with_webhook_config_raw(["pinned.test"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
            response = Webhook::Transport.post(
              URI.parse("http://pinned.test:#{port}/hook"),
              "{}",
              ::HTTP::Headers{"Content-Type" => "application/json"},
            )
            response.status_code.should eq(200)
            response.body.should end_with(Webhook::Transport::TRUNCATION_MARKER)
            response.body.bytesize.should eq(
              Webhook::Transport::MAX_RESPONSE_BODY_BYTES + Webhook::Transport::TRUNCATION_MARKER.bytesize
            )
          end
        end
      ensure
        server.close
      end
    end
  end
end
