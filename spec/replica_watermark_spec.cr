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

# A fake whose poll outcome a spec flips between success and failure, and
# which records its breaker transitions. Drives the circuit breaker without
# a real standby.
class BreakerReplicaWatermark < Facet::Database::ReplicaWatermark
  property next_position : {Bool, String?} = {true, "1/0"}
  property? failing : Bool = false
  property trips : Int32 = 0
  property recoveries : Int32 = 0

  def initialize(trip_after : Int32 = 2, recover_after : Int32 = 3)
    super(nil, 5.milliseconds, 2.seconds, nil, 10.seconds, trip_after, recover_after,
      nil, nil, 0.milliseconds,
      Proc(Nil).new { @trips += 1 },
      Proc(Nil).new { @recoveries += 1 })
  end

  protected def fetch_position : {Bool, String?}
    raise "replica unreachable" if @failing
    @next_position
  end
end

# A fake that measures lag against a primary position, with a small recover
# ceiling and a higher trip ceiling so a spec can drive the lag trip and the
# catch-up recovery.
class LagBreakerWatermark < Facet::Database::ReplicaWatermark
  TRIP_CEILING    = 3_u64 << 32
  RECOVER_CEILING = 1_u64 << 32

  property next_position : {Bool, String?} = {true, "10/0"}
  property primary_lsn : String? = "10/0"

  def initialize(sustained : Time::Span = 10.milliseconds)
    super(nil, 5.milliseconds, 2.seconds, nil, 10.seconds, 2, 3,
      TRIP_CEILING, RECOVER_CEILING, sustained)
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

  it "does not trip on a single poll above the lag ceiling" do
    wm = LagBreakerWatermark.new(sustained: 200.milliseconds)
    wm.next_position = {true, "10/0"}
    wm.primary_lsn = "14/0" # 4 * 2^32 bytes, above the trip ceiling
    wm.poll_once.should be_true
    wm.tripped?.should be_false
    wm.healthy?.should be_true
  end

  it "trips after the lag stays above the trip ceiling for the sustain window" do
    wm = LagBreakerWatermark.new(sustained: 10.milliseconds)
    wm.next_position = {true, "10/0"}
    wm.primary_lsn = "14/0"
    wm.poll_once.should be_true
    wm.tripped?.should be_false
    sleep 20.milliseconds
    wm.poll_once.should be_true
    wm.tripped?.should be_true
    wm.healthy?.should be_false
  end

  it "resets the lag trip timer when a poll falls under the trip ceiling" do
    wm = LagBreakerWatermark.new(sustained: 200.milliseconds)
    wm.next_position = {true, "10/0"}
    wm.primary_lsn = "14/0"
    wm.poll_once
    sleep 50.milliseconds
    wm.primary_lsn = "10/0" # lag 0, under both ceilings
    wm.poll_once
    wm.primary_lsn = "14/0"
    wm.poll_once
    sleep 50.milliseconds
    wm.poll_once
    wm.tripped?.should be_false
  end

  it "stays tripped while the lag stays between the recover and trip ceilings" do
    wm = LagBreakerWatermark.new(sustained: 10.milliseconds)
    wm.next_position = {true, "10/0"}
    wm.primary_lsn = "14/0"
    wm.poll_once
    sleep 20.milliseconds
    wm.poll_once
    wm.tripped?.should be_true

    # Lag drops to 2 * 2^32 bytes: above the recover ceiling, under the trip ceiling.
    wm.primary_lsn = "12/0"
    3.times { wm.poll_once }
    wm.tripped?.should be_true

    # Lag at or under the recover ceiling: recovers after three polls.
    wm.primary_lsn = "11/0"
    3.times { wm.poll_once }
    wm.tripped?.should be_false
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

  describe "circuit breaker" do
    it "stays closed below the trip threshold" do
      wm = BreakerReplicaWatermark.new(trip_after: 2)
      wm.next_position = {true, "1/0"}
      wm.poll_once.should be_true
      wm.failing = true
      wm.poll_once.should be_false
      wm.tripped?.should be_false
      wm.healthy?.should be_true
      wm.trips.should eq(0)
    end

    it "trips after trip_after failed polls in a row and runs on_trip once" do
      wm = BreakerReplicaWatermark.new(trip_after: 2)
      wm.next_position = {true, "1/0"}
      wm.poll_once
      wm.failing = true
      wm.poll_once.should be_false
      wm.tripped?.should be_false
      wm.poll_once.should be_false
      wm.tripped?.should be_true
      wm.healthy?.should be_false
      wm.poll_once.should be_false
      wm.trips.should eq(1)
    end

    it "a successful poll between failures resets the failure count" do
      wm = BreakerReplicaWatermark.new(trip_after: 2)
      wm.next_position = {true, "1/0"}
      wm.poll_once
      wm.failing = true
      wm.poll_once
      wm.failing = false
      wm.poll_once
      wm.failing = true
      wm.poll_once
      wm.tripped?.should be_false
    end

    it "trip() opens the breaker at once, idempotently" do
      wm = BreakerReplicaWatermark.new
      wm.next_position = {true, "1/0"}
      wm.poll_once
      wm.trip("checkout")
      wm.tripped?.should be_true
      wm.trip("checkout")
      wm.trips.should eq(1)
    end

    it "recovers only after recover_after healthy polls in a row" do
      wm = BreakerReplicaWatermark.new(trip_after: 1, recover_after: 3)
      wm.next_position = {true, "1/0"}
      wm.failing = true
      wm.poll_once
      wm.tripped?.should be_true

      wm.failing = false
      wm.poll_once
      wm.poll_once
      wm.tripped?.should be_true
      wm.recoveries.should eq(0)

      wm.poll_once
      wm.tripped?.should be_false
      wm.healthy?.should be_true
      wm.recoveries.should eq(1)
    end

    it "a failed poll during recovery resets the healthy run" do
      wm = BreakerReplicaWatermark.new(trip_after: 1, recover_after: 2)
      wm.next_position = {true, "1/0"}
      wm.failing = true
      wm.poll_once

      wm.failing = false
      wm.poll_once
      wm.failing = true
      wm.poll_once
      wm.failing = false
      wm.poll_once
      wm.tripped?.should be_true
    end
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
