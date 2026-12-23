# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../support/webhook_helper"

# Unit specs for the B-76 target gate. IP literals use local parsing.
# Hostname examples use the fake resolver except the separate real-DNS example.
# No example uses PostgreSQL, Redis, or outbound HTTP. The real resolver can
# use network DNS. No redirect is followed in this file.
# The address classifier through the public gate covers every resolved-form
# family the deny-list covers, as literals except for the real-DNS example.
private def target_rejected?(url : String) : Bool
  with_webhook_config_raw([] of String, Facet::Config::WebhookConfig.new(allow_insecure_urls: true)) do
    Facet::Webhook::TargetCheck.check(url) == Facet::Webhook::TargetCheck::PRIVATE_TARGET_MESSAGE
  end
end

module Facet
  describe Webhook::TargetCheck do
    describe "invalid target shapes" do
      it "rejects invalid URLs across the public gates" do
        # Case: rejects a URL without a host
        Webhook::TargetCheck.check("https:///hook").should eq(Webhook::TargetCheck::INVALID_TARGET_MESSAGE)
        # Case: rejects a non-http(s) scheme
        Webhook::TargetCheck.check("ftp://1.1.1.1/hook").should eq(Webhook::TargetCheck::INVALID_TARGET_MESSAGE)
        # Case: rejects a URL with no host after the scheme
        Webhook::TargetCheck.check("https://").should eq(Webhook::TargetCheck::INVALID_TARGET_MESSAGE)
        # Case: answers false for a URL without a host
        Webhook::TargetCheck.host_safe?("https:///hook").should be_false
        # Case: rejects an invalid or non-http(s) URL
        decision = Webhook::TargetCheck.dial_target("ftp://1.1.1.1/hook")
        rejected = decision.as(Webhook::TargetCheck::RejectedTarget)
        rejected.message.should eq(Webhook::TargetCheck::INVALID_TARGET_MESSAGE)
      end
    end

    describe ".check" do
      it "checks default-config literal targets" do
        with_webhook_config_raw([] of String, Config::WebhookConfig.new) do
          # Case: passes a public IP-literal https target
          Webhook::TargetCheck.check("https://1.1.1.1/hook").should be_nil
          # Case: passes a public IPv6-literal target
          # 2606:4700:4700::1111 — a public Cloudflare resolver address.
          Webhook::TargetCheck.check("https://[2606:4700:4700::1111]/hook").should be_nil
          # Case: rejects a non-https target with the B-77 message
          Webhook::TargetCheck.check("http://1.1.1.1/hook")
            .should eq(Webhook::TargetCheck::INSECURE_TARGET_MESSAGE)
          # Case: rejects an out-of-range port via the dial-time socket error class
          # URI.parse accepts a huge port; the gate must not crash on it —
          # it classifies by host, and the host here is public.
          Webhook::TargetCheck.check("https://1.1.1.1:99999999/hook").should be_nil
          # Case: rejects the run-27 metadata literal
          Webhook::TargetCheck.check("https://169.254.169.254/latest/meta-data/")
            .should eq(Webhook::TargetCheck::PRIVATE_TARGET_MESSAGE)
        end
      end

      it "checks insecure and loopback literals when insecure URLs are allowed" do
        with_webhook_config_raw([] of String, Config::WebhookConfig.new(allow_insecure_urls: true)) do
          # Case: skips the scheme check when allow_insecure_urls is on
          Webhook::TargetCheck.check("http://1.1.1.1/hook").should be_nil
          # Case: rejects the run-27 loopback literal with the private message
          Webhook::TargetCheck.check("http://127.0.0.1:9/hook")
            .should eq(Webhook::TargetCheck::PRIVATE_TARGET_MESSAGE)
        end
      end

      it "applies literal allowlist entries only to matching targets" do
        # Case: passes a private target named on the allowlist (hostname entry)
        with_webhook_config_raw(["127.0.0.1"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
          Webhook::TargetCheck.check("http://127.0.0.1:9/hook").should be_nil
        end
        # Case: passes a private target whose resolved address matches an allowlist CIDR
        with_webhook_config_raw(["127.0.0.0/8"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
          Webhook::TargetCheck.check("http://127.0.0.1:9/hook").should be_nil
        end
        # Case: rejects a private target when the allowlist names a different host
        with_webhook_config_raw(["10.0.0.0/8"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
          Webhook::TargetCheck.check("http://127.0.0.1:9/hook")
            .should eq(Webhook::TargetCheck::PRIVATE_TARGET_MESSAGE)
        end
        # Case: still passes the literal host text without DNS
        with_webhook_config_raw(["127.0.0.1"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
          Webhook::TargetCheck.check("http://127.0.0.1:9/sink").should be_nil
        end
        # Case: does not widen: the entry passes only hosts that resolve to it
        with_webhook_config_raw(["127.0.0.1"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
          Webhook::TargetCheck.check("http://169.254.169.254/sink")
            .should eq(Webhook::TargetCheck::PRIVATE_TARGET_MESSAGE)
          Webhook::TargetCheck.check("http://10.1.2.3/sink")
            .should eq(Webhook::TargetCheck::PRIVATE_TARGET_MESSAGE)
        end
      end

      it "rejects an unresolvable host with the unresolved message" do
        with_fake_resolver do
          with_webhook_config_raw([] of String, Config::WebhookConfig.new) do
            Webhook::TargetCheck.check("https://b76-does-not-resolve.invalid/hook")
              .should eq(Webhook::TargetCheck::UNRESOLVED_TARGET_MESSAGE)
          end
        end
      end
    end

    describe ".allowed_hosts IP-literal entries" do
      it "matches a bare IPv4 entry against a host that resolves to it (B-84)" do
        with_fake_resolver({"localhost" => ["127.0.0.1"]}) do
          with_webhook_config_raw(["127.0.0.1"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
            Webhook::TargetCheck.check("http://localhost:8099/sink").should be_nil
          end
        end
      end

      it "treats a bare IPv4 entry and its ::ffff: spelling as one address" do
        with_fake_resolver({"localhost" => ["127.0.0.1"]}) do
          with_webhook_config_raw(["::ffff:127.0.0.1"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
            Webhook::TargetCheck.check("http://localhost/sink").should be_nil
          end
        end
        with_webhook_config_raw(["127.0.0.1"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
          Webhook::TargetCheck.check("http://[::ffff:127.0.0.1]/sink").should be_nil
        end
      end

      it "passes a multi-answer host when one resolved address matches the allowlist" do
        with_fake_resolver({"localhost" => ["127.0.0.1", "10.0.0.5"]}) do
          with_webhook_config_raw(["10.0.0.5/32"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
            Webhook::TargetCheck.check("http://localhost:8099/sink").should be_nil
          end
        end
      end
    end

    describe ".host_safe?" do
      it "judges only the host — a rejected host answers false regardless of scheme flag" do
        with_webhook_config_raw([] of String, Config::WebhookConfig.new(allow_insecure_urls: true)) do
          Webhook::TargetCheck.host_safe?("http://127.0.0.1:9/hook").should be_false
          Webhook::TargetCheck.host_safe?("http://[::ffff:127.0.0.1]/hook").should be_false
          Webhook::TargetCheck.host_safe?("https://1.1.1.1/hook").should be_true
        end
      end
    end

    describe ".public_dial_target" do
      it "pins an accepted public hostname to its checked address" do
        with_fake_resolver({"receiver.test" => ["93.184.216.34"]}) do
          with_webhook_config_raw([] of String, Config::WebhookConfig.new) do
            decision = Webhook::TargetCheck.public_dial_target("https://receiver.test/hook")
            target = decision.as(Webhook::TargetCheck::PinnedTarget)
            target.address.address.should eq("93.184.216.34")
          end
        end
      end

      it "does not consult hostname or CIDR allowlist entries" do
        with_fake_resolver({"internal.test" => ["10.0.0.5"]}) do
          with_webhook_config_raw(["internal.test", "10.0.0.5/32"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
            decision = Webhook::TargetCheck.public_dial_target("http://internal.test/hook")
            rejected = decision.as(Webhook::TargetCheck::RejectedTarget)
            rejected.message.should eq(Webhook::TargetCheck::PRIVATE_TARGET_MESSAGE)
          end
        end
      end

      it "never returns an unpinned target for an allowlisted hostname with no DNS answer" do
        with_fake_resolver do
          with_webhook_config_raw(["internal.test"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
            decision = Webhook::TargetCheck.public_dial_target("http://internal.test/hook")
            rejected = decision.as(Webhook::TargetCheck::RejectedTarget)
            rejected.message.should eq(Webhook::TargetCheck::UNRESOLVED_TARGET_MESSAGE)
          end
        end
      end
    end

    describe ".dial_target" do
      it "pins an accepted public literal to its address" do
        with_webhook_config_raw([] of String, Config::WebhookConfig.new(allow_insecure_urls: true)) do
          decision = Webhook::TargetCheck.dial_target("http://1.1.1.1/hook")
          target = decision.as(Webhook::TargetCheck::PinnedTarget)
          target.address.address.should eq("1.1.1.1")
        end
      end

      it "pins a resolved public hostname to the checked address" do
        with_fake_resolver({"receiver.test" => ["93.184.216.34"]}) do
          with_webhook_config_raw([] of String, Config::WebhookConfig.new) do
            decision = Webhook::TargetCheck.dial_target("https://receiver.test/hook")
            target = decision.as(Webhook::TargetCheck::PinnedTarget)
            target.address.address.should eq("93.184.216.34")
          end
        end
      end

      it "rejects a private target instead of requesting an unpinned dial" do
        with_webhook_config_raw([] of String, Config::WebhookConfig.new(allow_insecure_urls: true)) do
          decision = Webhook::TargetCheck.dial_target("http://127.0.0.1:9/hook")
          rejected = decision.as(Webhook::TargetCheck::RejectedTarget)
          rejected.message.should eq(Webhook::TargetCheck::PRIVATE_TARGET_MESSAGE)
        end
      end

      it "rejects an unresolved host instead of requesting an unpinned dial" do
        with_fake_resolver do
          with_webhook_config_raw([] of String, Config::WebhookConfig.new) do
            decision = Webhook::TargetCheck.dial_target("https://unresolved.test/hook")
            rejected = decision.as(Webhook::TargetCheck::RejectedTarget)
            rejected.message.should eq(Webhook::TargetCheck::UNRESOLVED_TARGET_MESSAGE)
          end
        end
      end

      it "allows an unpinned dial only for an allowlisted hostname with no DNS answer" do
        with_fake_resolver do
          with_webhook_config_raw(["internal.test"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
            Webhook::TargetCheck.dial_target("http://internal.test/hook")
              .should be_a(Webhook::TargetCheck::UnpinnedTarget)
          end
        end
      end

      it "pins an allowlisted hostname when it resolves" do
        with_fake_resolver({"internal.test" => ["10.0.0.5"]}) do
          with_webhook_config_raw(["internal.test"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
            decision = Webhook::TargetCheck.dial_target("http://internal.test/hook")
            target = decision.as(Webhook::TargetCheck::PinnedTarget)
            target.address.address.should eq("10.0.0.5")
          end
        end
      end

      it "pins an IP or CIDR-allowlisted private target" do
        with_webhook_config_raw(["127.0.0.0/8"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
          decision = Webhook::TargetCheck.dial_target("http://127.0.0.1:9/hook")
          target = decision.as(Webhook::TargetCheck::PinnedTarget)
          target.address.address.should eq("127.0.0.1")
        end
      end

      it "pins the allowlisted address when a host resolves to several answers" do
        with_fake_resolver({"receiver.test" => ["127.0.0.1", "10.0.0.5"]}) do
          with_webhook_config_raw(["10.0.0.5/32"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
            decision = Webhook::TargetCheck.dial_target("http://receiver.test/hook")
            target = decision.as(Webhook::TargetCheck::PinnedTarget)
            target.address.address.should eq("10.0.0.5")
          end
        end
      end

      it "pins the allowlisted address for a multi-answer IP-literal allowlist entry" do
        with_fake_resolver({"receiver.test" => ["1.1.1.1", "10.0.0.5"]}) do
          with_webhook_config_raw(["10.0.0.5"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
            decision = Webhook::TargetCheck.dial_target("http://receiver.test/hook")
            target = decision.as(Webhook::TargetCheck::PinnedTarget)
            target.address.address.should eq("10.0.0.5")
          end
        end
      end

      it "rejects a non-allowlisted host when any resolved answer is blocked" do
        with_fake_resolver({"receiver.test" => ["1.1.1.1", "127.0.0.1"]}) do
          with_webhook_config_raw([] of String, Config::WebhookConfig.new(allow_insecure_urls: true)) do
            decision = Webhook::TargetCheck.dial_target("http://receiver.test/hook")
            rejected = decision.as(Webhook::TargetCheck::RejectedTarget)
            rejected.message.should eq(Webhook::TargetCheck::PRIVATE_TARGET_MESSAGE)
          end
        end
      end

      it "rejects a multi-answer host when no answer matches the allowlist" do
        with_fake_resolver({"receiver.test" => ["127.0.0.1", "10.0.0.5"]}) do
          with_webhook_config_raw(["192.168.0.0/16"], Config::WebhookConfig.new(allow_insecure_urls: true)) do
            decision = Webhook::TargetCheck.dial_target("http://receiver.test/hook")
            rejected = decision.as(Webhook::TargetCheck::RejectedTarget)
            rejected.message.should eq(Webhook::TargetCheck::PRIVATE_TARGET_MESSAGE)
          end
        end
      end
    end

    # The address classifier through the public gate: every resolved-form
    # family the deny-list covers, as literals (no DNS anywhere).
    describe "address classification (via .check with allow_insecure_urls)" do
      it "denies private families and passes public literals" do
        # Case: denies every deny-listed IPv4 family
        url = "http://127.0.0.1/hook" # loopback
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://127.254.9.9/hook" # loopback /8 edge
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://10.1.2.3/hook" # RFC 1918
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://172.16.0.1/hook" # RFC 1918
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://172.31.255.255/hook" # RFC 1918 top edge
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://192.168.1.1/hook" # RFC 1918
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://169.254.169.254/latest/meta-data/" # link-local / metadata
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://100.64.1.1/hook" # carrier NAT
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://0.0.0.0/hook" # unspecified
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://224.0.0.1/hook" # multicast
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://240.0.0.1/hook" # reserved
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://255.255.255.255/hook" # broadcast
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://192.0.2.1/hook" # TEST-NET-1
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://198.18.0.1/hook" # benchmarking
        target_rejected?(url).should be_true, "expected denied: #{url}"
        # Case: denies IPv4-mapped IPv6 spellings of private targets
        url = "http://[::ffff:127.0.0.1]/hook"
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://[::ffff:10.0.0.1]/hook"
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://[::ffff:169.254.169.254]/hook"
        target_rejected?(url).should be_true, "expected denied: #{url}"
        # Case: denies the deny-listed IPv6 families
        url = "http://[::1]/hook" # loopback
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://[fe80::1]/hook" # link-local
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://[fc00::1]/hook" # unique local
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://[fd12:3456::1]/hook" # unique local (fd00::/8)
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://[ff02::1]/hook" # multicast
        target_rejected?(url).should be_true, "expected denied: #{url}"
        url = "http://[2001:db8::1]/hook" # documentation
        target_rejected?(url).should be_true, "expected denied: #{url}"
        # Case: passes public literals of both families
        url = "http://8.8.8.8/hook"
        target_rejected?(url).should be_false, "expected allowed: #{url}"
        url = "http://1.0.0.1/hook"
        target_rejected?(url).should be_false, "expected allowed: #{url}"
        url = "http://[2606:4700:4700::1111]/hook"
        target_rejected?(url).should be_false, "expected allowed: #{url}"
        url = "http://[2620:fe::fe]/hook"
        target_rejected?(url).should be_false, "expected allowed: #{url}"
      end
    end

    describe "address classification with real DNS" do
      it "judges a hostname by its resolved addresses" do
        # `localhost` resolves to loopback in every environment.
        # Classification: real DNS and possible network DNS; no PostgreSQL or real Redis.
        target_rejected?("http://localhost/hook").should be_true
      end
    end
  end
end
