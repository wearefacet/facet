# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"

describe Facet::Event::Config do
  describe "defaults" do
    it "creates with default values" do
      config = Facet::Event::Config.new
      config.url.should eq("redis://localhost:6379/0")
      config.partitions.should eq(16)
      config.maxlen.should eq(1_000_000)
      config.retention_seconds.should eq(600)
      config.generic_streams.empty?.should be_true
      config.lag_check_cron.should eq("*/10 * * * *")
      config.trim_cron.should eq("* * * * *")
      config.lag_warn_entries.should eq(100_000)
      config.stream.max_block_time.should eq(2.0)
      config.stream.min_block_time.should eq(0.1)
      config.stream.block_time_delta.should eq(0.7)
      config.stream.max_messages_count.should eq(10)
    end

    it "loads identical generic registrations in independent configs" do
      raw = YAML.parse(<<-YAML
        generic_streams:
          - channel: "facet:spec:orders"
            retention_seconds: 120
          - channel: "facet:spec:payments"
            retention_seconds: 600
        YAML
      )

      first_load = Facet::Event::Config.from_yaml(raw)
      restarted_load = Facet::Event::Config.from_yaml(raw)
      expected = [{"facet:spec:orders", 120_i64}, {"facet:spec:payments", 600_i64}]

      first_load.generic_streams.map { |stream| {stream.channel, stream.retention_seconds} }.should eq(expected)
      restarted_load.generic_streams.map { |stream| {stream.channel, stream.retention_seconds} }.should eq(expected)
    end

    it "accepts custom values" do
      config = Facet::Event::Config.new(
        url: "redis://localhost:6380/1",
        partitions: 32,
        maxlen: 500_000_i64,
        retention_seconds: 120_i64,
        trim_cron: "*/2 * * * *",
        stream: Facet::Event::Config::StreamConfig.new(
          max_block_time: 5.0,
          min_block_time: 0.5,
          block_time_delta: 0.8,
          max_messages_count: 100
        )
      )
      config.url.should eq("redis://localhost:6380/1")
      config.partitions.should eq(32)
      config.maxlen.should eq(500_000)
      config.retention_seconds.should eq(120)
      config.trim_cron.should eq("*/2 * * * *")
      config.stream.max_block_time.should eq(5.0)
      config.stream.min_block_time.should eq(0.5)
      config.stream.block_time_delta.should eq(0.8)
      config.stream.max_messages_count.should eq(100)
    end
  end

  describe ".from_yaml" do
    it "reads the retention knobs and falls back to defaults" do
      raw = YAML.parse(%(url: "redis://localhost:6379/0"))
      config = Facet::Event::Config.from_yaml(raw)
      config.retention_seconds.should eq(600)
      config.trim_cron.should eq("* * * * *")
      config.generic_streams.should be_empty

      raw = YAML.parse(%(url: "redis://localhost:6379/0"\nretention_seconds: 0\ntrim_cron: "*/5 * * * *"))
      config = Facet::Event::Config.from_yaml(raw)
      config.retention_seconds.should eq(0)
      config.trim_cron.should eq("*/5 * * * *")
    end

    it "does not allow runtime changes to loaded generic registrations" do
      raw = YAML.parse(%(generic_streams:\n  - channel: "facet:spec:orders"\n    retention_seconds: 600))
      config = Facet::Event::Config.from_yaml(raw)

      config.generic_streams.clear

      config.generic_stream_retention("facet:spec:orders").should eq(600_i64)
      config.generic_streams.size.should eq(1)
    end

    it "requires a channel and an explicit retention period" do
      expect_raises(ArgumentError, "event.generic_streams channel is required") do
        Facet::Event::Config.from_yaml(YAML.parse(%(generic_streams:\n  - retention_seconds: 600)))
      end

      expect_raises(ArgumentError, "event.generic_streams retention_seconds is required") do
        Facet::Event::Config.from_yaml(YAML.parse(%(generic_streams:\n  - channel: "facet:spec:orders")))
      end
    end

    it "rejects blank channels and non-positive retention periods" do
      expect_raises(ArgumentError, "event.generic_streams channel must not be blank") do
        Facet::Event::Config.from_yaml(YAML.parse(%(generic_streams:\n  - channel: " "\n    retention_seconds: 600)))
      end

      [0, -1].each do |retention_seconds|
        raw = YAML.parse(%(generic_streams:\n  - channel: "facet:spec:orders"\n    retention_seconds: #{retention_seconds}))
        expect_raises(ArgumentError, "event.generic_streams retention_seconds must be greater than zero") do
          Facet::Event::Config.from_yaml(raw)
        end
      end
    end

    it "rejects duplicate generic channels" do
      raw = YAML.parse(<<-YAML
        generic_streams:
          - channel: "facet:spec:orders"
            retention_seconds: 120
          - channel: "facet:spec:orders"
            retention_seconds: 600
        YAML
      )

      expect_raises(ArgumentError, "duplicate event.generic_streams channel 'facet:spec:orders'") do
        Facet::Event::Config.from_yaml(raw)
      end
    end
  end

  describe "StreamConfig" do
    it "provides sensible block time delta validation" do
      config = Facet::Event::Config::StreamConfig.new
      config.block_time_delta.should be > 0
      config.block_time_delta.should be <= 1
    end
  end
end
