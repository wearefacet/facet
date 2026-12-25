# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./spec_helper"

# `Database.route_read` — one example per rule of the read-replica routing
# table (doc/backend/read-replica.md). The watermark is a fake, so no
# standby is needed.
class RoutingWatermark < Facet::Database::ReplicaWatermark
  property next_position : {Bool, String?} = {true, nil}

  def initialize(stale_after : Time::Span = 2.seconds)
    super(nil, 5.milliseconds, stale_after)
  end

  protected def fetch_position : {Bool, String?}
    @next_position
  end
end

describe "Facet::Database read routing" do
  it "routes to rw with no_replica when the entry has no watermark" do
    Facet::Database.route_read(Fiber.current, nil).should eq({:rw, :no_replica})
  end

  it "routes to rw with in_tx when the fiber holds a read-write connection", tags: "db" do
    wm = healthy_watermark
    Facet::Database.with_db(:read_write) do |_db|
      Facet::Database.route_read(Fiber.current, wm).should eq({:rw, :in_tx})
    end
  end

  it "routes to rw with primary_required when the request demands the primary" do
    wm = healthy_watermark
    fiber = Fiber.current
    fiber.require_primary!
    begin
      Facet::Database.route_read(fiber, wm).should eq({:rw, :primary_required})
    ensure
      fiber.primary_required = false
    end
  end

  it "routes to rw with unhealthy when the watermark is stale" do
    wm = RoutingWatermark.new
    Facet::Database.route_read(Fiber.current, wm).should eq({:rw, :unhealthy})
  end

  it "routes to rw with unhealthy when the breaker is tripped" do
    wm = healthy_watermark
    wm.trip("checkout")
    Facet::Database.route_read(Fiber.current, wm).should eq({:rw, :unhealthy})
  end

  it "routes to ro with no_min_lsn when the request carries no minimum" do
    wm = healthy_watermark
    Facet::Database.route_read(Fiber.current, wm).should eq({:ro, :no_min_lsn})
  end

  it "routes to ro with caught_up when the replica has replayed the minimum" do
    wm = healthy_watermark(replay: "10/0")
    with_min_lsn("5/0") do
      Facet::Database.route_read(Fiber.current, wm).should eq({:ro, :caught_up})
    end
  end

  it "routes to rw with timeout when the replica lags past the wait" do
    wm = healthy_watermark(replay: "1/0")
    with_min_lsn("FF/0") do
      Facet::Database.route_read(Fiber.current, wm).should eq({:rw, :timeout})
    end
  end
end

# A healthy fake watermark with the given replay position.
private def healthy_watermark(replay : String = "0/0") : RoutingWatermark
  wm = RoutingWatermark.new
  wm.next_position = {true, replay}
  wm.poll_once
  wm
end

private def with_min_lsn(text : String, &)
  fiber = Fiber.current
  previous = fiber.min_lsn
  begin
    fiber.min_lsn = Facet::LSN.parse?(text)
    yield
  ensure
    fiber.min_lsn = previous
  end
end
