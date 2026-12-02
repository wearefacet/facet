# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./spec_helper"

# `Facet::Database::ReplicaWatermark` — the replica replay-position tracker
# that gates a min-LSN read. The poll source is overridden, so these specs
# need no standby.
class FakeReplicaWatermark < Facet::Database::ReplicaWatermark
  property next_position : {Bool, String?} = {true, nil}

  def initialize(stale_after : Time::Span = 2.seconds)
    super(nil, 5.milliseconds, stale_after)
  end

  protected def fetch_position : {Bool, String?}
    @next_position
  end
end

# A fake that also reports a primary WAL position, so the lag sample can be
# driven without a real primary.
class LaggingReplicaWatermark < Facet::Database::ReplicaWatermark
  property next_position : {Bool, String?} = {true, nil}
  property primary_lsn : String? = nil

  def initialize
    super(nil, 5.milliseconds, 2.seconds, nil)
  end

  protected def fetch_position : {Bool, String?}
    @next_position
  end

  protected def primary_configured? : Bool
    true
  end

  protected def fetch_primary_lsn : String?
    @primary_lsn
  end
end

describe Facet::Database::ReplicaWatermark do
  it "reports not caught up before any poll" do
    wm = FakeReplicaWatermark.new
    wm.caught_up?(Facet::LSN.parse?("1/0").not_nil!).should be_false
    wm.healthy?.should be_false
  end

  it "records the replay position on a successful poll" do
    wm = FakeReplicaWatermark.new
    wm.next_position = {true, "5/0"}
    wm.poll_once.should be_true
    wm.caught_up?(Facet::LSN.parse?("5/0").not_nil!).should be_true
    wm.caught_up?(Facet::LSN.parse?("6/0").not_nil!).should be_false
    wm.healthy?.should be_true
  end

  it "measures lag as primary minus replay, in bytes" do
    wm = LaggingReplicaWatermark.new
    wm.next_position = {true, "10/0"}
    wm.primary_lsn = "16/0"
    wm.poll_once.should be_true
    # (0x16 - 0x10) << 32 = 6 * 2^32
    wm.lag_bytes.should eq(6_u64 << 32)
  end

  it "clamps lag at zero when the replica is ahead of the sampled primary" do
    wm = LaggingReplicaWatermark.new
    wm.next_position = {true, "20/0"}
    wm.primary_lsn = "10/0"
    wm.poll_once.should be_true
    wm.lag_bytes.should eq(0_u64)
  end

  it "leaves lag at zero when the replica is a promoted primary" do
    wm = LaggingReplicaWatermark.new
    wm.next_position = {false, nil}
    wm.primary_lsn = "10/0"
    wm.poll_once.should be_true
    wm.lag_bytes.should eq(0_u64)
  end

  it "treats a promoted (non-recovering) node as infinitely caught up" do
    wm = FakeReplicaWatermark.new
    wm.next_position = {false, nil}
    wm.poll_once.should be_true
    wm.caught_up?(Facet::LSN.parse?("FFFFFFFF/FFFFFFFF").not_nil!).should be_true
  end

  it "wait_for returns true immediately when already caught up" do
    wm = FakeReplicaWatermark.new
    wm.next_position = {true, "10/0"}
    wm.poll_once
    wm.wait_for(Facet::LSN.parse?("5/0").not_nil!, 10.milliseconds).should be_true
  end

  it "wait_for returns false after the timeout when the replica lags" do
    wm = FakeReplicaWatermark.new
    wm.next_position = {true, "1/0"}
    wm.poll_once
    started = Time.instant
    result = wm.wait_for(Facet::LSN.parse?("FF/0").not_nil!, 20.milliseconds)
    result.should be_false
    (Time.instant - started).should be >= 20.milliseconds
  end

  it "releases a waiter as soon as a poll reaches its minimum" do
    wm = FakeReplicaWatermark.new
    wm.next_position = {true, "1/0"}
    wm.poll_once

    result = Channel(Bool).new(1)
    spawn do
      result.send(wm.wait_for(Facet::LSN.parse?("2/0").not_nil!, 2.seconds))
    end
    sleep 10.milliseconds # let the waiter register
    wm.next_position = {true, "2/0"}
    wm.poll_once

    select
    when value = result.receive
      value.should be_true
    when timeout(1.second)
      fail "waiter was not released by the poll"
    end
  end

  it "mark_unhealthy makes healthy? false until the next successful poll" do
    wm = FakeReplicaWatermark.new
    wm.next_position = {true, "1/0"}
    wm.poll_once
    wm.healthy?.should be_true
    wm.mark_unhealthy
    wm.healthy?.should be_false
    wm.poll_once
    wm.healthy?.should be_true
  end

  it "a failed poll keeps the watermark unhealthy" do
    wm = FakeReplicaWatermark.new
    wm.next_position = {true, "1/0"}
    wm.poll_once

    failing = FailingReplicaWatermark.new
    failing.poll_once.should be_false
    failing.healthy?.should be_false
  end
end

class FailingReplicaWatermark < Facet::Database::ReplicaWatermark
  def initialize
    super(nil, 5.milliseconds, 2.seconds)
  end

  protected def fetch_position : {Bool, String?}
    raise "replica unreachable"
  end
end
