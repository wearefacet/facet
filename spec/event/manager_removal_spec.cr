# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"

MB57_REDIS_URL = ENV.fetch("EVENT_REDIS_URL", "redis://localhost:6379/9")

private def mb57_manager : Facet::Event::Manager
  config = Facet::Event::Config.new(
    url: MB57_REDIS_URL,
    partitions: 2,
    stream: Facet::Event::Config::StreamConfig.new(
      max_block_time: 0.1,
      min_block_time: 0.01,
      block_time_delta: 0.5,
      max_messages_count: 10
    )
  )
  Facet::Event::Manager.new(config: config, service_id: "mb57-#{unique_suffix}")
end

private def mb57_message(channel : String) : Facet::Event::Message
  Facet::Event::Message.new(
    content: JSON::Any.new({"mb57" => JSON::Any.new(true)}),
    channel: channel
  )
end

describe "event subscriber removal", tags: "redis" do
  before_each do
    with_event_redis(MB57_REDIS_URL, &.flushdb)
    Facet::Event::ConsumerHealth.reset
    Facet::Metrics.reset
  end

  it "removes one domain, preserves the other, re-adds fresh, and stops idempotently" do
    manager = mb57_manager
    received = [] of String
    begin
      manager.subscribe_resource_stream("hr", "source:One") { |_msg| received << "hr-old" }
      manager.subscribe_resource_stream("finance", "source:Two") { |_msg| received << "finance" }
      manager.start
      old_hr = manager.stream_subscribers["hr"]
      finance = manager.stream_subscribers["finance"]

      manager.remove_stream_subscriber("hr")

      old_hr.drained?.should be_true
      finance.drained?.should be_false
      manager.stream_subscribers.keys.should eq(["finance"])
      manager.subscriptions.map(&.domain).should eq(["finance"])
      manager.remove_stream_subscriber("hr")

      manager.register_stream_subscription("hr", "source:One") { |_msg| received << "hr-new" }
      provider = -> { ["FACET:RESOURCE:source:One"] }
      on_added = ->(added : Array(String)) do
        added.each do |channel|
          manager.register_stream_subscription("hr", channel.sub("FACET:RESOURCE:", "")) { |_msg| received << "hr-new" }
        end
      end
      manager.ensure_stream_subscriber("hr", provider.call, provider, on_added)
      fresh_hr = manager.stream_subscribers["hr"]
      fresh_hr.should_not be(old_hr)
      fresh_hr.drained?.should be_false

      manager.dispatch_subscriptions("FACET:RESOURCE:source:One", mb57_message("FACET:RESOURCE:source:One"), domain: "hr")
      manager.dispatch_subscriptions("FACET:RESOURCE:source:Two", mb57_message("FACET:RESOURCE:source:Two"), domain: "finance")
      received.should eq(["hr-new", "finance"])

      manager.stop
      fresh_hr.drained?.should be_true
      finance.drained?.should be_true
      manager.stream_subscribers.should be_empty
      fresh_hr.stop
      finance.stop
      manager.stop
    ensure
      manager.stop
    end
  end

  it "removes channel dispatch wiring and restores one registration on re-add" do
    manager = mb57_manager
    channel_a = "FACET:RESOURCE:source:A"
    channel_b = "FACET:RESOURCE:source:B"
    desired = [channel_a, channel_b]
    received = [] of String
    begin
      manager.subscribe_resource_stream("hr", "source:A") { |_msg| received << "a" }
      manager.subscribe_resource_stream("hr", "source:B") { |_msg| received << "b" }
      manager.start
      subscriber = manager.stream_subscribers["hr"]
      manager.set_channel_provider("hr", -> { desired })
      on_added = ->(added : Array(String)) do
        added.each do |channel|
          manager.register_stream_subscription("hr", channel.sub("FACET:RESOURCE:", "")) do |_msg|
            received << (channel == channel_a ? "a" : "b")
          end
        end
      end
      manager.set_channel_add_callback("hr", on_added)

      desired = [channel_a]
      assert_eventually do
        subscriber.channels.map(&.[0]) == [channel_a] &&
          manager.subscriptions.map(&.channel) == [channel_a]
      end

      manager.dispatch_subscriptions(channel_a, mb57_message(channel_a), domain: "hr")
      manager.dispatch_subscriptions(channel_b, mb57_message(channel_b), domain: "hr")
      received.should eq(["a"])

      desired = [channel_a, channel_b]
      assert_eventually do
        subscriber.channels.map(&.[0]).sort! == [channel_a, channel_b].sort &&
          manager.subscriptions.map(&.channel).sort! == [channel_a, channel_b].sort
      end
      manager.dispatch_subscriptions(channel_b, mb57_message(channel_b), domain: "hr")
      received.should eq(["a", "b"])
    ensure
      manager.stop
    end
  end
end
