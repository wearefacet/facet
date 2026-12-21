# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"

alias TelemetrySpecMPSCIntChannel = MPSC::Channel(Int32)

describe "Facet telemetry MPSC patch" do
  it "keeps the default channel unbounded through the original send path" do
    channel = MPSC::Channel(Int32).new

    1100.times { |value| channel.send(value) }

    channel.capacity.should be_nil
    channel.size.should eq(1100)
    1100.times { |value| channel.receive?.should eq(value) }
  end

  it "rejects a producer without waiting when a bounded channel is full" do
    channel = MPSC::Channel(Int32).new(2)

    channel.try_send(1).should be_true
    channel.try_send(2).should be_true
    channel.try_send(3).should be_false
    channel.size.should eq(2)

    channel.receive?.should eq(1)
    channel.try_send(3).should be_true
    channel.receive?.should eq(2)
    channel.receive?.should eq(3)
  end

  it "hands a value to a waiting receiver on a bounded channel" do
    channel = MPSC::Channel(Int32).new(1)
    received = Channel(Int32).new(1)
    spawn { received.send(channel.receive) }

    channel.try_send(42).should be_true
    select
    when value = received.receive
      value.should eq(42)
    when timeout(1.second)
      fail "waiting receiver did not wake"
    end
  end

  it "raises FullError from send on a full bounded channel" do
    channel = TelemetrySpecMPSCIntChannel.new(1)
    channel.send(1)

    expect_raises(TelemetrySpecMPSCIntChannel::FullError, "Channel is full") do
      channel.send(2)
    end
    channel.size.should eq(1)
  end

  it "rejects a non-positive capacity" do
    expect_raises(ArgumentError, "Capacity must be positive") do
      MPSC::Channel(Int32).new(0)
    end
  end
end
