# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./spec_helper"
require "../src/iam/redis"

module ResourceGuardAcceptanceProbe
  @@expected_name : String? = nil
  @@before_truncate_count = 0
  @@outside_db_pool : DB::Database? = nil
  @@outside_db_connection : DB::Connection? = nil
  @@outside_redis_client : Redis::Client? = nil
  @@contexts = [] of SpecResourceContext::Context

  def self.reset! : Nil
    @@expected_name = nil
    @@before_truncate_count = 0
  end

  def self.expected_name : String?
    @@expected_name
  end

  def self.expected_name=(name : String?) : Nil
    @@expected_name = name
  end

  def self.record_before_cleanup(count : Int32) : Nil
    @@before_truncate_count = count
  end

  def self.before_truncate_count : Int32
    @@before_truncate_count
  end

  def self.outside_db_pool=(pool : DB::Database?) : Nil
    @@outside_db_pool = pool
  end

  def self.outside_db_pool : DB::Database?
    @@outside_db_pool
  end

  def self.outside_db_connection=(connection : DB::Connection?) : Nil
    @@outside_db_connection = connection
  end

  def self.outside_db_connection : DB::Connection?
    @@outside_db_connection
  end

  def self.outside_redis_client=(client : Redis::Client?) : Nil
    @@outside_redis_client = client
  end

  def self.outside_redis_client : Redis::Client?
    @@outside_redis_client
  end

  def self.record_context(context : SpecResourceContext::Context) : Nil
    @@contexts << context
  end

  def self.close_outside_fixtures : Nil
    @@outside_db_connection.try(&.release)
    @@outside_db_pool.try(&.close)
    @@outside_redis_client.try(&.close)
    @@outside_db_connection = nil
    @@outside_db_pool = nil
    @@outside_redis_client = nil
  end

  def self.verify_contexts_restored : Nil
    current = SpecResourceContext.current
    @@contexts.each do |context|
      raise "resource context is still active: #{context.full_name}" if context.active?
      raise "resource context was not restored: #{context.full_name}" if current == context
    end
  end
end

private def resource_guard_db_url : String
  uri = URI.parse(ENV.fetch("DATABASE_URL"))
  params = URI::Params.parse(uri.query || "")
  params["initial_pool_size"] = "0"
  uri.query = params.to_s
  uri.to_s
end

private def resource_guard_redis_url : String
  "redis://127.0.0.1:1/0?initial_pool_size=0"
end

private def resource_guard_expected_error(tag : String, attempted : String, name : String) : String
  location = SpecResourceContext.current.as(SpecResourceContext::Context).location
  "Missing resource tag `#{tag}`.\n" \
  "Example: #{name}\n" \
  "Location: #{location}\n" \
  "Attempted: #{attempted}\n" \
  "Fix: add `tags: \"#{tag}\"` to the example or a parent describe."
end

private def resource_guard_after_hook(hook : String) : Bool
  expected = ResourceGuardAcceptanceProbe.expected_name
  return false unless expected

  context = SpecResourceContext.current
  valid = context && context.active? && context.full_name == expected
  raise "#{hook} lost the resource context for #{expected}" unless valid
  true
end

# Create resources outside every example under the explicit suite context.
Spec.before_suite do
  SpecResourceContext.suite do
    pool = DB.open(ENV.fetch("DATABASE_URL"))
    ResourceGuardAcceptanceProbe.outside_db_pool = pool
    ResourceGuardAcceptanceProbe.outside_db_connection = pool.checkout
    ResourceGuardAcceptanceProbe.outside_redis_client = Redis::Client.new(URI.parse(resource_guard_redis_url))
  end
end

Spec.after_each do
  if resource_guard_after_hook("global after_each")
    ResourceGuardAcceptanceProbe.record_context(SpecResourceContext.current.as(SpecResourceContext::Context))
    ResourceGuardAcceptanceProbe.expected_name = nil
  end
end

Spec.after_suite do
  SpecResourceContext.suite do
    ResourceGuardAcceptanceProbe.close_outside_fixtures
  end
  ResourceGuardAcceptanceProbe.verify_contexts_restored
end

at_exit do
  SpecResourceContext.suite do
    ResourceGuardAcceptanceProbe.close_outside_fixtures
  end
end

describe "Resource guard acceptance" do
  around_each do |procsy|
    SpecResourceCleanupProbe.reset!
    ResourceGuardAcceptanceProbe.reset!
    procsy.run
  end

  before_each do
    context = SpecResourceContext.current.as(SpecResourceContext::Context)
    ResourceGuardAcceptanceProbe.expected_name = context.full_name
    ResourceGuardAcceptanceProbe.record_before_cleanup(SpecResourceCleanupProbe.truncate_count)
  end

  after_each do
    resource_guard_after_hook("local after_each")
  end

  it "skips database cleanup for a pure untagged example" do
    SpecResourceCleanupProbe.truncate_count.should eq 0
    SpecResourceCleanupProbe.index_reset_count.should eq 0
  end

  it "runs database cleanup once before local before_each", tags: "db" do
    ResourceGuardAcceptanceProbe.before_truncate_count.should eq 1
    SpecResourceCleanupProbe.truncate_count.should eq 1
    SpecResourceCleanupProbe.index_reset_count.should eq 1
  end

  # Stateful fixture: resource_guard_acceptance_scratch temporary table.
  it "allows db_no_cleanup without automatic cleanup", tags: "db_no_cleanup" do
    db = DB.open(ENV.fetch("DATABASE_URL"))
    begin
      db.using_connection do |connection|
        connection.exec("CREATE TEMP TABLE resource_guard_acceptance_scratch (id INT)")
        connection.exec("INSERT INTO resource_guard_acceptance_scratch VALUES (1)")
        connection.query_one("SELECT count(*) FROM resource_guard_acceptance_scratch", as: Int64).should eq 1_i64
      end
      SpecResourceCleanupProbe.truncate_count.should eq 0
      SpecResourceCleanupProbe.index_reset_count.should eq 0
    ensure
      db.close
    end
  end

  it "reports the full PostgreSQL error before network" do
    error = expect_raises(SpecResourceTagError) do
      DB.open("postgres://127.0.0.1:1/facet")
    end
    error.message.as(String).should eq resource_guard_expected_error(
      "db",
      "PostgreSQL connection",
      "Resource guard acceptance reports the full PostgreSQL error before network",
    )
  end

  it "reports the full Redis error before network" do
    error = expect_raises(SpecResourceTagError) do
      Redis::Client.new(URI.parse("redis://127.0.0.1:1/0"))
    end
    error.message.as(String).should eq resource_guard_expected_error(
      "redis",
      "Real Redis connection",
      "Resource guard acceptance reports the full Redis error before network",
    )
  end

  it "denies Redis when only db is tagged", tags: "db" do
    error = expect_raises(SpecResourceTagError) do
      Facet::Redis.with_client { |_client| nil }
    end
    (error.message || "").should contain("Missing resource tag `redis`.")
    (error.message || "").should contain("Attempted: Real Redis connection")
  end

  it "denies PostgreSQL when only redis is tagged", tags: "redis" do
    error = expect_raises(SpecResourceTagError) do
      db_open
    end
    (error.message || "").should contain("Missing resource tag `db`.")
    (error.message || "").should contain("Attempted: PostgreSQL connection")
    SpecResourceCleanupProbe.truncate_count.should eq 0
  end

  it "allows db and redis together", tags: ["db", "redis"] do
    db = DB.open(resource_guard_db_url)
    client = Redis::Client.new(URI.parse(resource_guard_redis_url))
    begin
      SpecResourceContext.guard_database!
      SpecResourceContext.guard_redis!
      Facet::Redis.with_client(resource_guard_redis_url) { |_client| nil }
      ResourceGuardAcceptanceProbe.before_truncate_count.should eq 1
    ensure
      client.close
      db.close
    end
  end

  describe "inherited database tag", tags: "db" do
    it "reaches child examples" do
      SpecResourceContext.current.as(SpecResourceContext::Context).all_tags.includes?("db").should be_true
      SpecResourceCleanupProbe.truncate_count.should eq 1
    end
  end

  it "grants no resource for an unrelated tag", tags: "reentrancy" do
    expect_raises(SpecResourceTagError) do
      DB.open("postgres://127.0.0.1:1/facet")
    end
    SpecResourceCleanupProbe.truncate_count.should eq 0
  end

  it "keeps context active through after_each hooks" do
    context = SpecResourceContext.current.as(SpecResourceContext::Context)
    context.active?.should be_true
    context.full_name.should eq "Resource guard acceptance keeps context active through after_each hooks"
  end

  it "runs suite setup under an explicit suite context" do
    SpecResourceCleanupProbe.suite_setup_count.should eq 1
    SpecResourceCleanupProbe.suite_setup_active?.should be_true
    SpecResourceContext.current.as(SpecResourceContext::Context).suite?.should be_false
  end

  it "denies fresh checkouts, outside connections, fiber pins, direct Redis and event managers" do
    # denies a fresh Facet database checkout
    previous_rw = Fiber.current.db_rw
    previous_ro = Fiber.current.db_ro
    Fiber.current.db_rw = nil
    Fiber.current.db_ro = nil
    begin
      expect_raises(SpecResourceTagError) do
        Facet::Database.with_db do |db|
          db.query_one("SELECT 1", as: Int32)
        end
      end
    ensure
      Fiber.current.db_rw = previous_rw
      Fiber.current.db_ro = previous_ro
    end

    # denies an independent database connection
    expect_raises(SpecResourceTagError) do
      Facet::Database.with_independent_connection do |db|
        db.query_one("SELECT 1", as: Int32)
      end
    end

    # denies raw checkout and using_connection on an old pool
    pool = ResourceGuardAcceptanceProbe.outside_db_pool.as(DB::Database)
    expect_raises(SpecResourceTagError) { pool.checkout }
    expect_raises(SpecResourceTagError) { pool.pool.checkout }
    expect_raises(SpecResourceTagError) do
      pool.using_connection do |connection|
        connection.query_one("SELECT 1", as: Int32)
      end
    end

    # denies later use of a connection created outside the example
    connection = ResourceGuardAcceptanceProbe.outside_db_connection.as(DB::Connection)
    expect_raises(SpecResourceTagError) do
      connection.query_one("SELECT 1", as: Int32)
    end

    # denies a reused fiber database pin
    connection = ResourceGuardAcceptanceProbe.outside_db_connection.as(DB::Connection)
    previous_pin = Fiber.current.db_rw
    Fiber.current.db_rw = Facet::Database::Pin.new(connection, "main", "rw")
    begin
      expect_raises(SpecResourceTagError) do
        Facet::Database.with_db do |db|
          db.query_one("SELECT 1", as: Int32)
        end
      end
    ensure
      Fiber.current.db_rw = previous_pin
    end

    # denies a direct Redis connection
    error = expect_raises(SpecResourceTagError) do
      Redis::Connection.new(URI.parse("redis://127.0.0.1:1/0"))
    end
    (error.message || "").should contain("Attempted: Real Redis connection")

    # checks later Redis commands and Pub/Sub against the current context
    client = ResourceGuardAcceptanceProbe.outside_redis_client.as(Redis::Client)
    expect_raises(SpecResourceTagError) { client.ping }
    expect_raises(SpecResourceTagError) do
      client.subscribe("resource_guard") do |_subscription, _connection|
      end
    end

    # denies a real Redis Event::Manager
    config = Facet::Event::Config.new(url: resource_guard_redis_url)
    expect_raises(SpecResourceTagError) do
      Facet::Event::Manager.new(config: config)
    end
  end

  it "allows a lazy real Redis Event::Manager with redis tag", tags: "redis" do
    config = Facet::Event::Config.new(url: resource_guard_redis_url)
    manager = Facet::Event::Manager.new(config: config)
    manager.stop

    # allows InProcessManager without a redis tag
    manager = Facet::Event::InProcessManager.new
    payload = {} of String => JSON::Any
    manager.publish_resource_event(
      "core",
      "core.Document",
      "doc-1",
      "created",
      payload,
      fanout_channels: [] of String,
    )
    manager.events_for("FACET:RESOURCE:core.Document").size.should eq 1
    manager.redis_health[:status].should eq "in_process"
  end

  it "keeps the example context in a background fiber" do
    done = Channel(String).new(1)
    spawn do
      begin
        DB.open("postgres://127.0.0.1:1/facet")
        done.send("no error")
      rescue ex
        done.send("#{ex.class}: #{ex.message}")
      end
    end
    result = done.receive
    result.should contain("SpecResourceTagError")
    result.should contain("Example: Resource guard acceptance keeps the example context in a background fiber")
  end

  it "allows a tagged background fiber", tags: "db" do
    done = Channel(Bool).new(1)
    spawn do
      begin
        db = DB.open(resource_guard_db_url)
        db.close
        done.send(true)
      rescue
        done.send(false)
      end
    end
    done.receive.should be_true
  end
end
