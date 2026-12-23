# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./spec_helper"

# The `database.cluster` route table and pools (the segregation design,
# §4.1–§4.5): route resolution, read-only enforcement, and back-compat.
#
# A spec-scoped cluster points both the primary and the replica pool at the
# worker database URL — one physical database is enough, the enforcement
# hook (not the host) refuses writes on the ro pool (§5.3).
def build_test_cluster(url : String) : Facet::Database::ClusterConfig
  Facet::Database::ClusterConfig.new(
    databases: [
      Facet::Database::ClusterDatabase.new(
        name: "spec_main",
        url: url,
        resources: ["*"],
      ),
    ],
  )
end

# A replica URL that refuses connections at once (a closed loopback port),
# so a checkout fails fast without waiting on a TCP timeout.
def unreachable_replica_url(url : String) : String
  uri = URI.parse(url)
  uri.port = 1
  uri.to_s
end

# A replica URL that differs from the primary URL as a string (so the entry
# builds a watermark) but reaches the same database — the pool is real, only
# the `application_name` label differs.
def distinct_replica_url(url : String) : String
  uri = URI.parse(url)
  params = URI::Params.parse(uri.query || "")
  params["application_name"] = "facet_replica_spec"
  uri.query = params.to_s
  uri.to_s
end

# Spec only. A dead replica cannot pass a health poll. This method gives the
# checkout spec a healthy route without changing the production API.
class Facet::Database::ReplicaWatermark
  def force_healthy_for_checkout_spec : Nil
    @open.set(false)
    @last_ok_ms.set(now_ms)
  end
end

private def build_independent_recovery_cluster(url : String, replica_url : String) : Facet::Database::ClusterConfig
  Facet::Database::ClusterConfig.new(
    databases: [
      Facet::Database::ClusterDatabase.new(
        name: "recovery_main",
        url: url,
        resources: ["*"],
        replica: Facet::Database::ClusterReplica.new(
          url: replica_url,
          initial_pool_size: 0,
          max_pool_size: 1,
          checkout_timeout_s: 0.05,
        ),
      ),
      Facet::Database::ClusterDatabase.new(
        name: "recovery_outer",
        url: url,
        resources: ["outer"],
      ),
    ],
  )
end

describe "Facet::Database cluster", tags: "db" do
  after_each do
    # Restore the suite setup — configured timeout + session tuning — for
    # every example that follows.
    init_suite_database_pool
  end

  describe "route resolution" do
    it "resolves every resource through the entry carrying '*'" do
      Facet::Database.init(build_test_cluster(ENV.fetch("DATABASE_URL")))

      Facet::Database.with_db(:read_only, "anything") do |db|
        db.query_one("SELECT 1", as: Int32).should eq(1)
      end
      Facet::Database.with_db(:read_write, "hr") do |db|
        db.query_one("SELECT 1", as: Int32).should eq(1)
      end
    end

    it "resolves a listed resource to its own entry" do
      url = ENV.fetch("DATABASE_URL")
      cluster = Facet::Database::ClusterConfig.new(
        databases: [
          Facet::Database::ClusterDatabase.new(name: "main", url: url, resources: ["*"]),
          Facet::Database::ClusterDatabase.new(name: "secondary", url: url, resources: ["hr"]),
        ],
      )
      Facet::Database.init(cluster)

      # Both entries share the worker URL, so both connections speak to the
      # same database — but they are distinct pools (D1), each with its own
      # connection. Sequential frames: the first releases its pin, the
      # second checks out from the other pool. (Nested frames would reuse
      # the held pin — the resource label is consulted at checkout only.)
      pid_secondary = Facet::Database.with_db(:read_write, "hr") do |db|
        db.query_one("SELECT pg_backend_pid()", as: Int32)
      end
      pid_main = Facet::Database.with_db(:read_write, "core") do |db|
        db.query_one("SELECT pg_backend_pid()", as: Int32)
      end
      pid_secondary.should_not eq(pid_main)
    end

    it "reuses resource pins only for the same entry and a satisfying mode" do
      url = ENV.fetch("DATABASE_URL")
      Facet::Database.init(Facet::Database::ClusterConfig.new(
        databases: [
          Facet::Database::ClusterDatabase.new(name: "main", url: url, resources: ["*"]),
          Facet::Database::ClusterDatabase.new(name: "secondary", url: url, resources: ["hr"]),
        ],
      ))

      Facet::Database.with_db(:read_only, "hr") do |ro_db|
        ro_pid = ro_db.query_one("SELECT pg_backend_pid()", as: Int32)
        Facet::Database.with_resource_connection(:read_only, "hr") do |same_ro|
          same_ro.query_one("SELECT pg_backend_pid()", as: Int32).should eq(ro_pid)
        end
        Facet::Database.with_resource_connection(:read_only, "core") do |other_ro|
          other_ro.query_one("SELECT pg_backend_pid()", as: Int32).should_not eq(ro_pid)
        end
        Facet::Database.with_resource_connection(:read_write, "hr") do |rw_db|
          rw_db.query_one("SELECT pg_backend_pid()", as: Int32).should_not eq(ro_pid)
        end
        ro_db.query_one("SELECT pg_backend_pid()", as: Int32).should eq(ro_pid)
      end

      Facet::Database.with_db(:read_write, "hr") do |rw_db|
        rw_pid = rw_db.query_one("SELECT pg_backend_pid()", as: Int32)
        Facet::Database.with_resource_connection(:read_only, "hr") do |same_ro|
          same_ro.query_one("SELECT pg_backend_pid()", as: Int32).should eq(rw_pid)
        end
      end
    end

    it "keeps ro requests on the enforced ro pool of the same entry" do
      Facet::Database.init(build_test_cluster(ENV.fetch("DATABASE_URL")))

      Facet::Database.with_db(:read_only) do |ro_db|
        ro_db.query_one("SHOW transaction_read_only", as: String).should eq("on")
      end
      Facet::Database.with_db do |rw_db|
        rw_db.query_one("SHOW transaction_read_only", as: String).should eq("off")
      end
    end
  end

  describe "read-only enforcement" do
    it "refuses INSERT and SELECT … FOR UPDATE on the ro pool, serves SELECT" do
      Facet::Database.init(build_test_cluster(ENV.fetch("DATABASE_URL")))

      Facet::Database.with_db(:read_only) do |ro_db|
        ro_db.query_one("SELECT 1", as: Int32).should eq(1)
        expect_raises(PQ::PQError) do
          ro_db.exec("INSERT INTO mutations (domain, doc_type, doc_id, action, actioner_id, arguments, channel, cause_kind, cause_trace)
                      VALUES ($1, $2, $3, 'create', 'system', '{}'::jsonb, 'internal', 'request', $3)", "test", "Test", "ro-blocked")
        end
        expect_raises(PQ::PQError) do
          ro_db.exec("SELECT id FROM projections WHERE domain = 'x' FOR UPDATE")
        end
      end
    end

    it "writes normally on the rw pool of the same cluster" do
      Facet::Database.init(build_test_cluster(ENV.fetch("DATABASE_URL")))

      Facet::Database.with_db do |rw_db|
        rw_db.exec("INSERT INTO mutations (domain, doc_type, doc_id, action, actioner_id, arguments, channel, cause_kind, cause_trace)
                    VALUES ($1, $2, $3, 'create', 'system', '{}'::jsonb, 'internal', 'request', $3)", "test", "Test", "rw-allowed")
        count = rw_db.query_one("SELECT COUNT(*) FROM mutations WHERE doc_id = 'rw-allowed'", as: Int64)
        count.should eq(1)
      end
    end

    it "escalates a nested rw block out of a ro scope" do
      Facet::Database.init(build_test_cluster(ENV.fetch("DATABASE_URL")))

      Facet::Database.with_db(:read_only) do |ro_db|
        # The ro connection refuses the write...
        expect_raises(PQ::PQError) do
          ro_db.exec("INSERT INTO mutations (domain, doc_type, doc_id, action, actioner_id, arguments, channel, cause_kind, cause_trace)
                      VALUES ($1, $2, $3, 'create', 'system', '{}'::jsonb, 'internal', 'request', $3)", "test", "Test", "escalated")
        end
        # ...and the sanctioned escalation writes through its own rw
        # connection (§4.6.1). Not atomic with anything the ro scope does.
        Facet::Database.with_db(:read_write) do |rw_db|
          rw_db.exec("INSERT INTO mutations (domain, doc_type, doc_id, action, actioner_id, arguments, channel, cause_kind, cause_trace)
                      VALUES ($1, $2, $3, 'create', 'system', '{}'::jsonb, 'internal', 'request', $3)", "test", "Test", "escalated")
        end
        # The ro connection now sees the committed row — same database.
        count = ro_db.query_one("SELECT COUNT(*) FROM mutations WHERE doc_id = 'escalated'", as: Int64)
        count.should eq(1)
      end
    end
  end

  describe "back-compat (absent cluster)" do
    it "serves ro requests from the single un-enforced pool" do
      Facet::Database.init

      Facet::Database.with_db(:read_only) do |db|
        db.query_one("SHOW transaction_read_only", as: String).should eq("off")
      end
      Facet::Database.each_pool do |_database, role, _pool|
        role.should eq("rw")
      end
    end
  end

  describe "healthcheck pool enumeration" do
    it "exposes one descriptor per (database, role)" do
      Facet::Database.init(build_test_cluster(ENV.fetch("DATABASE_URL")))

      pools = [] of {String, String}
      Facet::Database.each_pool do |database, role, pool|
        pool.scalar("SELECT 1").to_s.should eq("1")
        pools << {database, role}
      end
      pools.should eq([{"spec_main", "rw"}, {"spec_main", "ro"}])
    end
  end

  describe "read-only fallback when the replica is down" do
    it "serves reads from the read-only fallback pool and trips the breaker" do
      url = ENV.fetch("DATABASE_URL")
      dead = unreachable_replica_url(url)
      cluster = Facet::Database::ClusterConfig.new(
        databases: [
          Facet::Database::ClusterDatabase.new(
            name: "spec_main",
            url: url,
            resources: ["*"],
            # A replica whose pool opens no connection up front, so the dead
            # host fails only when a request checks out — the scenario under
            # test. (The default `initial_pool_size` of 1 would refuse at
            # `init`.)
            replica: Facet::Database::ClusterReplica.new(url: dead, initial_pool_size: 0, max_pool_size: 2),
          ),
        ],
      )
      Facet::Database.init(cluster)

      # Trip the breaker as a failed checkout would — the fiber's first
      # routing decision runs before the checkout, so the spec drives the
      # transition explicitly instead of racing the pool.
      Facet::Database.each_replica_watermark do |_name, wm|
        wm.trip("checkout")
      end

      tripped = false
      Facet::Database.each_replica_watermark do |_name, wm|
        tripped = wm.tripped?
      end
      tripped.should be_true

      # With the breaker open, a read goes to the read-only fallback pool —
      # still read-only, so a write is refused.
      Facet::Database.with_db(:read_only) do |db|
        db.query_one("SELECT 1", as: Int32).should eq(1)
        db.query_one("SHOW transaction_read_only", as: String).should eq("on")
      end
    end
  end

  describe "independent read-only checkout recovery" do
    it "recovers a replica checkout failure and keeps the outer pin" do
      url = ENV.fetch("DATABASE_URL")
      Facet::Database.init(build_independent_recovery_cluster(url, unreachable_replica_url(url)))
      Facet::Database.each_replica_watermark do |_name, wm|
        wm.stop
        wm.force_healthy_for_checkout_spec
      end

      recovered = nil
      Facet::Database.with_db(:read_only, "outer") do |outer|
        outer_pin = Fiber.current.db_ro.not_nil!
        outer_pid = outer.query_one("SELECT pg_backend_pid()", as: Int32)

        expect_raises(Exception, "boom") do
          Facet::Database.with_resource_connection(:read_only, "core") do |db|
            recovered = db
            # The primary write pool answers after the replica checkout fails.
            db.query_one("SHOW transaction_read_only", as: String).should eq("off")
            Facet::Database.with_transaction(db) do
              db.query_one("SELECT 1", as: Int32).should eq(1)
              raise "boom"
            end
          end
        end

        # The common independent-connection epilogue closes a failed recovered
        # connection and removes its transaction state.
        recovered.not_nil!.closed?.should be_true
        if depths = Fiber.current.txn_depths
          depths.has_key?(recovered.not_nil!).should be_false
        end
        Fiber.current.db_ro.should eq(outer_pin)
        Fiber.current.db_rw.should be_nil
        outer.query_one("SELECT pg_backend_pid()", as: Int32).should eq(outer_pid)
      end

      Facet::Database.each_replica_watermark do |_name, wm|
        wm.tripped?.should be_true
      end
    end

    it "overflows a full fallback pool and releases the recovered primary connection" do
      url = ENV.fetch("DATABASE_URL")
      Facet::Database.init(build_independent_recovery_cluster(url, distinct_replica_url(url)))

      replica_pool = nil
      Facet::Database.each_pool do |database, role, pool|
        replica_pool = pool if database == "recovery_main" && role == "ro"
      end
      Facet::Database.each_replica_watermark do |_name, wm|
        wm.poll_once.should be_true
        wm.stop
        wm.trip("spec")
      end

      # Open the lazy fallback pool, then hold both of its connections.
      Facet::Database.with_db(:read_only, "core") do |db|
        db.query_one("SHOW transaction_read_only", as: String).should eq("on")
      end
      fallback = nil
      Facet::Database.each_pool do |database, role, pool|
        if database == "recovery_main" && role == "ro" && !pool.same?(replica_pool.not_nil!)
          fallback = pool
        end
      end
      held = [] of DB::Connection
      2.times { held << fallback.not_nil!.checkout }

      begin
        recovered = nil
        Facet::Database.with_db(:read_only, "outer") do |outer|
          outer_pin = Fiber.current.db_ro.not_nil!
          outer_pid = outer.query_one("SELECT pg_backend_pid()", as: Int32)

          Facet::Database.with_resource_connection(:read_only, "core") do |db|
            recovered = db
            # Fallback overflow uses the primary write pool, not another
            # read-only fallback connection.
            db.query_one("SHOW transaction_read_only", as: String).should eq("off")
            Facet::Database.with_transaction(db) do
              db.query_one("SELECT 1", as: Int32).should eq(1)
            end
          end

          # Success returns the recovered connection to its pool. The outer
          # pin and its backend stay unchanged.
          recovered.not_nil!.closed?.should be_false
          if depths = Fiber.current.txn_depths
            depths.has_key?(recovered.not_nil!).should be_false
          end
          Fiber.current.db_ro.should eq(outer_pin)
          Fiber.current.db_rw.should be_nil
          outer.query_one("SELECT pg_backend_pid()", as: Int32).should eq(outer_pid)
        end
      ensure
        held.each(&.release)
      end
    end
  end

  describe "read pool saturation" do
    it "does not trip the breaker on a DB::PoolTimeout from the read pool" do
      url = ENV.fetch("DATABASE_URL")
      cluster = Facet::Database::ClusterConfig.new(
        databases: [
          Facet::Database::ClusterDatabase.new(
            name: "spec_main",
            url: url,
            resources: ["*"],
            # A true replica (the URL string differs) with a one-connection
            # read pool and a short checkout timeout, so a held connection
            # makes the next checkout time out.
            replica: Facet::Database::ClusterReplica.new(
              url: distinct_replica_url(url),
              initial_pool_size: 1,
              max_pool_size: 1,
              checkout_timeout_s: 0.05,
            ),
          ),
        ],
      )
      Facet::Database.init(cluster)

      # A healthy watermark routes reads to the replica pool.
      Facet::Database.each_replica_watermark do |_name, wm|
        wm.poll_once
        wm.healthy?.should be_true
      end

      # Exhaust the read pool: hold its only connection, so the next checkout
      # waits and times out.
      ro_pool = nil
      Facet::Database.each_pool do |_database, role, pool|
        ro_pool = pool if role == "ro"
      end
      held = ro_pool.not_nil!.checkout
      begin
        expect_raises(DB::PoolTimeout) do
          Facet::Database.with_db(:read_only) { |db| db.query_one("SELECT 1", as: Int32) }
        end
        expect_raises(DB::PoolTimeout) do
          Facet::Database.with_independent_connection(:read_only) do |db|
            db.query_one("SELECT 1", as: Int32)
          end
        end
      ensure
        held.release
      end

      # A busy pool is not a dead replica: the breaker stays closed.
      Facet::Database.each_replica_watermark do |_name, wm|
        wm.tripped?.should be_false
      end
    end

    it "overflows a busy fallback pool to the primary instead of erroring" do
      url = ENV.fetch("DATABASE_URL")
      cluster = Facet::Database::ClusterConfig.new(
        databases: [
          Facet::Database::ClusterDatabase.new(
            name: "spec_main",
            url: url,
            resources: ["*"],
            replica: Facet::Database::ClusterReplica.new(
              url: distinct_replica_url(url),
              initial_pool_size: 1,
              max_pool_size: 1,
              checkout_timeout_s: 0.05,
            ),
          ),
        ],
      )
      Facet::Database.init(cluster)

      # The replica read pool exists before the trip; the fallback pool is
      # opened lazily on the first read after it.
      replica_pool = nil
      Facet::Database.each_pool { |_db, role, pool| replica_pool = pool if role == "ro" }
      Facet::Database.each_replica_watermark { |_name, wm| wm.trip("spec") }
      Facet::Database.with_db(:read_only) { |db| db.query_one("SELECT 1", as: Int32) }

      fallback = nil
      Facet::Database.each_pool do |_db, role, pool|
        fallback = pool if role == "ro" && !pool.same?(replica_pool)
      end
      fallback.should_not be_nil

      # Saturate the fallback pool: hold both of its connections.
      held = [] of DB::Connection
      2.times { held << fallback.not_nil!.checkout }
      begin
        # A third read waits out the short checkout timeout, then overflows to
        # the primary instead of raising — the fallback pool is small, so a
        # busy one must not fail reads.
        Facet::Database.with_db(:read_only) do |db|
          db.query_one("SELECT 1", as: Int32).should eq(1)
        end
      ensure
        held.each(&.release)
      end
    end
  end

  describe "read routing and the write limiter" do
    it "does not charge a read routed to the primary a write-limiter slot" do
      url = ENV.fetch("DATABASE_URL")
      cluster = Facet::Database::ClusterConfig.new(
        databases: [
          Facet::Database::ClusterDatabase.new(
            name: "spec_main",
            url: url,
            resources: ["*"],
            replica: Facet::Database::ClusterReplica.new(
              url: distinct_replica_url(url), initial_pool_size: 1, max_pool_size: 2,
            ),
          ),
        ],
      )
      Facet::Database.init(cluster)
      Facet::Database.each_replica_watermark { |_name, wm| wm.poll_once }

      Facet::WriteLimiter.configure(
        Facet::WriteLimiter::Config.new(rate: 1.0, burst: 1, max_concurrency: 1),
      )
      begin
        semaphore = Facet::WriteLimiter.concurrency.not_nil!
        # The request demands the primary: the read routes to the primary pool
        # (role "rw") and must not take the concurrency slot.
        fiber = Fiber.current
        fiber.require_primary!
        begin
          Facet::Database.with_db(:read_only) { |db| db.query_one("SELECT 1", as: Int32) }
        ensure
          fiber.primary_required = false
        end
        semaphore.available.should eq(1)
      ensure
        Facet::WriteLimiter.reset
      end
    end
  end
end
