# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./spec_helper"

# A fake monotonic clock the GCRA specs advance by hand, so they run
# instantly and never depend on wall time.
class FakeClock
  property now : Float64 = 0.0

  def call : Float64
    @now
  end
end

describe Facet::WriteLimiter::Bucket do
  it "admits `burst` tokens immediately, then reports the wait" do
    clock = FakeClock.new
    bucket = Facet::WriteLimiter::Bucket.new(10.0, 5, -> { clock.call })

    5.times { bucket.reserve(1.0).should eq(0.0) }

    # The 6th token exceeds the burst tolerance: about one interval (0.1 s).
    wait = bucket.reserve(1.0)
    wait.should be_close(0.1, 0.001)
  end

  it "does not consume state when a reserve is refused" do
    clock = FakeClock.new
    bucket = Facet::WriteLimiter::Bucket.new(10.0, 5, -> { clock.call })

    5.times { bucket.reserve(1.0) }

    first = bucket.reserve(1.0)
    second = bucket.reserve(1.0)
    first.should eq(second)
  end

  it "delays the next reserve by the settled charge" do
    clock = FakeClock.new
    bucket = Facet::WriteLimiter::Bucket.new(10.0, 5, -> { clock.call })

    # A committed transaction of 50 mutations: charge 49 extra tokens.
    bucket.charge(49.0)

    # 49 tokens at 10/s is 4.9 s of TAT; the burst tolerance (4 intervals)
    # covers the first 0.4 s, so the next checkout waits about 4.5 s.
    bucket.reserve(1.0).should be_close(4.5, 0.01)
  end

  it "admits again after the debt elapses" do
    clock = FakeClock.new
    bucket = Facet::WriteLimiter::Bucket.new(10.0, 5, -> { clock.call })

    bucket.charge(49.0)
    clock.now = 5.0
    bucket.reserve(1.0).should eq(0.0)
  end
end

describe Facet::WriteLimiter::Config do
  it "is disabled when every rate is zero" do
    config = Facet::WriteLimiter::Config.new
    config.disabled?.should be_true
    config.describe.should eq("write_limiter: disabled")
  end

  it "defaults burst to max(1, rate * 2)" do
    config = Facet::WriteLimiter::Config.new(rate: 10.0)
    config.effective_burst.should eq(20)
  end

  it "shares the interactive bucket with bulk when bulk_rate is zero" do
    config = Facet::WriteLimiter::Config.new(rate: 10.0)
    config.bulk_shares_interactive?.should be_true
    config.effective_bulk_rate.should eq(10.0)
  end

  it "divides the rate across replicas" do
    config = Facet::WriteLimiter::Config.new(rate: 20.0, replicas: 4)
    config.effective_rate.should eq(5.0)
  end

  it "rejects a replica count below one" do
    expect_raises(Exception) do
      Facet::WriteLimiter::Config.new(rate: 1.0, replicas: 0).validate!
    end
  end
end

describe Facet::WriteLimiter do
  after_each { Facet::WriteLimiter.reset }

  it "installs nothing when disabled" do
    Facet::WriteLimiter.configure(Facet::WriteLimiter::Config.new)
    Facet::WriteLimiter.enabled?.should be_false
    Facet::WriteLimiter.bucket_for(Facet::WriteClass::Interactive).should be_nil
    Facet::WriteLimiter.concurrency.should be_nil
  end

  it "never returns a bucket for the system class" do
    Facet::WriteLimiter.configure(Facet::WriteLimiter::Config.new(rate: 10.0))
    Facet::WriteLimiter.bucket_for(Facet::WriteClass::System).should be_nil
    Facet::WriteLimiter.bucket_for(Facet::WriteClass::Interactive).should_not be_nil
  end
end
