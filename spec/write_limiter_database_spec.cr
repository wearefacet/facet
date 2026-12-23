# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./spec_helper"

# Integration of the write limiter with `Facet::Database` and
# `Facet::Mutation::Client` — the two choke points. A fake clock drives the
# GCRA bucket so no spec waits on wall time; the concurrency semaphore and
# the raise path are exercised directly.

# A fake clock shared by the bucket the limiter installs.
class LimiterClock
  property now : Float64 = 0.0

  def call : Float64
    @now
  end
end

private def insert_one(db : DB::Connection, domain : String, doctype : String) : String
  Facet::Mutation::Client.create(db, domain, doctype, content: %({"name": "x"}), actioner_id: "system:test")
end

private def with_limiter(
  rate : Float64,
  burst : Int32,
  clock : LimiterClock,
  max_wait_ms : Int32 = 2000,
  max_concurrency : Int32 = 0,
  bulk_rate : Float64 = 0.0,
  &block
)
  config = Facet::WriteLimiter::Config.new(
    rate: rate, burst: burst, max_wait_ms: max_wait_ms,
    max_concurrency: max_concurrency, bulk_rate: bulk_rate,
  )
  Facet::WriteLimiter.configure(config, -> { clock.call })
  begin
    block.call
  ensure
    Facet::WriteLimiter.reset
  end
end

# Creates a fresh domain (a write) *before* the limiter is installed, so
# the setup does not consume budget the example is about to measure.
private def fresh_domain(prefix : String) : String
  domain = "#{prefix}#{unique_suffix}"
  with_db { |db| ensure_domain(db, domain) }
  domain
end

describe "Write limiter at the database choke point", tags: "db" do
  it "does no throttling and installs no limiter when disabled" do
    Facet::WriteLimiter.reset
    domain = fresh_domain("limiteroff")
    doctype = "T#{unique_suffix}"
    with_db do |_db|
      # A burst of 1,000 mutations with no limiter must not sleep or raise.
      elapsed = Time.measure do
        Facet::Database.with_transaction do |txn|
          1_000.times { insert_one(txn, domain, doctype) }
        end
      end
      Facet::WriteLimiter.enabled?.should be_false
      elapsed.total_seconds.should be < 10.0
    end
  end

  it "never charges the system class, even with the bucket in debt" do
    clock = LimiterClock.new
    domain = fresh_domain("limitersys")
    doctype = "T#{unique_suffix}"
    with_limiter(rate: 1.0, burst: 1, clock: clock) do
      Facet::WriteLimiter.bucket_for(Facet::WriteClass::Interactive).not_nil!.charge(1000.0)
      Fiber.current.write_class = Facet::WriteClass::System
      begin
        # A system transaction opens at once despite the deep debt.
        Facet::Database.with_transaction { |txn| insert_one(txn, domain, doctype) }
      ensure
        Fiber.current.write_class = Facet::WriteClass::Interactive
      end
    end
  end

  it "raises WriteThrottled for an interactive request over its budget" do
    clock = LimiterClock.new
    domain = fresh_domain("limiterint")
    doctype = "T#{unique_suffix}"
    with_limiter(rate: 1.0, burst: 1, max_wait_ms: 0, clock: clock) do
      # First checkout pays the entry fee.
      Facet::Database.with_transaction { |txn| insert_one(txn, domain, doctype) }
      # The bucket now owes an interval; a zero max_wait refuses at once.
      expect_raises(Facet::WriteThrottled) do
        Facet::Database.with_transaction { |txn| insert_one(txn, domain, doctype) }
      end
    end
  end

  it "re-entrant checkouts pay no second fee and do not deadlock at cap 1" do
    clock = LimiterClock.new
    domain = fresh_domain("limiterreent")
    doctype = "T#{unique_suffix}"
    with_limiter(rate: 10.0, burst: 5, max_concurrency: 1, clock: clock) do
      # The nested transaction reuses the outer pin: no second fee, no
      # second semaphore slot — it would deadlock at cap 1 otherwise.
      Facet::Database.with_transaction do |outer|
        insert_one(outer, domain, doctype)
        Facet::Database.with_transaction do |inner|
          insert_one(inner, domain, doctype)
        end
      end
    end
  end

  it "settles a committed transaction by charging mutation_count - 1" do
    clock = LimiterClock.new
    domain = fresh_domain("limitersettle")
    doctype = "T#{unique_suffix}"
    with_limiter(rate: 10.0, burst: 5, clock: clock) do
      # 50 mutations commit; the entry fee covered one, 49 are charged.
      Facet::Database.with_transaction do |txn|
        50.times { insert_one(txn, domain, doctype) }
      end
      # The entry fee (one interval) plus the 49 charged tokens put the TAT
      # 5.0 s ahead; the burst tolerance covers 0.4 s, so the next reserve
      # waits about 4.6 s.
      bucket = Facet::WriteLimiter.bucket_for(Facet::WriteClass::Interactive).not_nil!
      bucket.reserve(1.0).should be_close(4.6, 0.05)
    end
  end

  it "charges only the entry fee on a rolled-back transaction" do
    clock = LimiterClock.new
    domain = fresh_domain("limiterrollback")
    doctype = "T#{unique_suffix}"
    with_limiter(rate: 10.0, burst: 5, clock: clock) do
      begin
        Facet::Database.with_transaction do |txn|
          100.times { insert_one(txn, domain, doctype) }
          raise "boom"
        end
      rescue
      end
      # No settle happened: the bucket only paid its entry fee, so a
      # second reserve fits within the burst tolerance.
      bucket = Facet::WriteLimiter.bucket_for(Facet::WriteClass::Interactive).not_nil!
      bucket.reserve(1.0).should eq(0.0)
    end
  end

  it "caps concurrent transactions and releases the slot on exception" do
    clock = LimiterClock.new
    domain = fresh_domain("limiterconc")
    doctype = "T#{unique_suffix}"
    with_limiter(rate: 1000.0, burst: 1000, max_concurrency: 1, clock: clock) do
      # A raising transaction must release its semaphore slot: the next
      # checkout acquires it (cap 1) without hanging.
      begin
        Facet::Database.with_transaction do |txn|
          insert_one(txn, domain, doctype)
          raise "boom"
        end
      rescue
      end
      Facet::Database.with_transaction { |txn| insert_one(txn, domain, doctype) }
      Facet::WriteLimiter.concurrency.not_nil!.available.should eq(1)
    end
  end

  it "does not charge a read routed to the primary a write-limiter slot" do
    clock = LimiterClock.new
    with_limiter(rate: 1.0, burst: 1, max_concurrency: 1, clock: clock) do
      semaphore = Facet::WriteLimiter.concurrency.not_nil!
      # A read-only checkout resolves to the primary pool (role "rw") in the
      # back-compat shape. It must not take the concurrency slot.
      Facet::Database.with_db(:read_only) { |db| db.query_one("SELECT 1", as: Int32) }
      semaphore.available.should eq(1)
    end
  end

  it "does not take a concurrency slot for a system write" do
    clock = LimiterClock.new
    domain = fresh_domain("limitersysconc")
    doctype = "T#{unique_suffix}"
    with_limiter(rate: 1000.0, burst: 1000, max_concurrency: 1, clock: clock) do
      semaphore = Facet::WriteLimiter.concurrency.not_nil!
      Fiber.current.write_class = Facet::WriteClass::System
      begin
        Facet::Database.with_transaction { |txn| insert_one(txn, domain, doctype) }
      ensure
        Fiber.current.write_class = Facet::WriteClass::Interactive
      end
      semaphore.available.should eq(1)
    end
  end
end
