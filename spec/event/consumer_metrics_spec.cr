# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "../../src/event/consumer_health"

private def mb53_reset_metrics : Nil
  Facet::Event::ConsumerHealth.reset
  Facet::Metrics.reset
end

describe "consumer metric cardinality" do
  before_each { mb53_reset_metrics }
  after_each { mb53_reset_metrics }

  it "deletes label sets, keeps shared series, bounds labels and covers every subsystem" do
    # deletes one label set from series and histogram stores
    name = "facet_spec_delete_total"
    a = {"kind" => "a"}
    b = {"kind" => "b"}
    Facet::Metrics.inc(name, a)
    Facet::Metrics.inc(name, b, by: 2)
    Facet::Metrics.histogram_observe(name, 0.1, a)
    Facet::Metrics.histogram_observe(name, 0.2, b)

    Facet::Metrics.delete(name, a)

    Facet::Metrics.value(name, a).should eq(0.0)
    Facet::Metrics.value(name, b).should eq(2.0)
    Facet::Metrics.histogram_count(name, a).should eq(0.0)
    Facet::Metrics.histogram_count(name, b).should eq(1.0)

    # removes consumer-owned series and returns to the registry baseline
    mb53_reset_metrics
    baseline = Facet::Metrics.render
    consumer_key = "cg:repl:mb53-one"
    Facet::Event::ConsumerHealth.register(consumer_key)
    consumer_label = Facet::Event::ConsumerHealth.metric_label(consumer_key)
    Facet::Metrics.inc("facet_messages_processed_total", {"consumer" => consumer_label})
    Facet::Metrics.set("facet_consumer_consecutive_failures", 2, {"name" => consumer_key})
    Facet::Metrics.set("facet_consumer_restarts_total", 3, {"name" => consumer_key})

    Facet::Event::ConsumerHealth.unregister(consumer_key)

    Facet::Metrics.render.should eq(baseline)

    # bounds active consumer labels and preserves shared series until the last owner leaves
    mb53_reset_metrics
    names = Array(String).new(100) { |i| "mb53-domain-#{i}" }
    names.each do |key|
      Facet::Event::ConsumerHealth.register(key)
      Facet::Metrics.inc(
        "facet_messages_processed_total",
        {"consumer" => Facet::Event::ConsumerHealth.metric_label(key)}
      )
    end

    samples = Facet::Metrics.render.lines.select(&.starts_with?("facet_messages_processed_total{"))
    samples.should eq(["facet_messages_processed_total{consumer=\"stream\"} 100"])

    Facet::Event::ConsumerHealth.unregister(names.first)
    Facet::Metrics.render.should contain("facet_messages_processed_total{consumer=\"stream\"} 100")

    names[1..].each { |key| Facet::Event::ConsumerHealth.unregister(key) }
    Facet::Metrics.render.should_not contain("facet_messages_processed_total{consumer=")

    # covers every fixed subsystem and unknown names with last-owner deletion
    mb53_reset_metrics
    owners = {
      "stream"      => ["hr-a", "cg:future:tenant-a"],
      "replication" => ["cg:repl:hr-a", "cg:repl:hr-b"],
      "hooks"       => ["cg:hooks:hr-a", "cg:hooks:hr-b"],
      "webhook"     => ["cg:webhooks:core-a", "cg:webhooks:core-b"],
      "sidecar"     => ["cg:sidecar:core-a", "cg:sidecar:core-b"],
    }

    owners.each do |label, keys|
      keys.each do |key|
        Facet::Event::ConsumerHealth.metric_label(key).should eq(label)
        Facet::Event::ConsumerHealth.register(key)
        Facet::Metrics.inc("facet_messages_processed_total", {"consumer" => label})
      end
    end

    samples = Facet::Metrics.render.lines.select(&.starts_with?("facet_messages_processed_total{"))
    expected = owners.keys.sort!.map { |label| "facet_messages_processed_total{consumer=\"#{label}\"} 2" }
    samples.sort.should eq(expected)

    owners.each do |label, keys|
      sample = "facet_messages_processed_total{consumer=\"#{label}\"}"
      Facet::Event::ConsumerHealth.unregister(keys.first)
      Facet::Metrics.render.should contain(sample)
      Facet::Event::ConsumerHealth.unregister(keys.last)
      Facet::Metrics.render.should_not contain(sample)
    end

    # keeps health series for remaining consumers
    mb53_reset_metrics
    first = "mb53-health-a"
    second = "mb53-health-b"
    Facet::Event::ConsumerHealth.register(first)
    Facet::Event::ConsumerHealth.register(second)
    Facet::Metrics.set("facet_consumer_restarts_total", 1, {"name" => first})
    Facet::Metrics.set("facet_consumer_restarts_total", 2, {"name" => second})

    Facet::Event::ConsumerHealth.unregister(first)

    rendered = Facet::Metrics.render
    rendered.should_not contain("facet_consumer_restarts_total{name=\"#{first}\"}")
    rendered.should contain("facet_consumer_restarts_total{name=\"#{second}\"} 2")
  end
end
