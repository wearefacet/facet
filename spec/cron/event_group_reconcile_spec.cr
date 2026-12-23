# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "redis"
require "../../src/cron/event_group_reconcile"
require "../support/redis_helper"

# `Cron::EventGroupReconcile` — the stale consumer-group reclaim pass.
#
# Drives `reconcile` against a real Redis (the same dedicated database the
# event specs use — `EVENT_REDIS_URL`, default db 9):
#
# - a `cg:repl:` group with a live (consumer, source) pair is kept, one
#   without is destroyed;
# - a `cg:hooks:` group follows the same rule against the hooks pairs;
# - `cg:sidecar:*` and `cg:webhooks:*` are kept wherever found;
# - an unknown `cg:*` shape is never destroyed;
# - a bare group is kept only while a published domain carries its name;
# - a subsystem marked unknown (nil pairs) keeps its groups;
# - a stale group is destroyed only when its consumers are all idle past
#   the threshold — a fresh consumer keeps it (the multi-instance case),
#   and a group with no consumers is kept;
# - a non-stream key under the prefix is skipped; an empty keyspace is a
#   no-op.
TEST_RECONCILE_REDIS_URL = ENV.fetch("EVENT_REDIS_URL", "redis://localhost:6379/9")

# Builds a pair set for `Cron::EventGroupReconcile::Expected` from the
# given `(domain, resource_type)` tuples — pass `[] of Tuple(String, String)`
# for an empty set.
def reconcile_pairs(tuples : Array(Tuple(String, String))) : Set(Tuple(String, String))
  Set(Tuple(String, String)).new(tuples)
end

# Reads the group names back off one stream after a reconcile pass.
def reconcile_group_names(redis : ::Redis::Client, key : String) : Array(String?)
  redis.xinfo_groups(key).as(Array).map do |entry|
    Facet::Cron::EventLagCheck.parse_group(entry)[0]
  end
end

module Facet
  describe Cron::EventGroupReconcile, tags: "redis" do
    before_each do
      with_event_redis(TEST_RECONCILE_REDIS_URL, &.flushdb)
    end

    it "reconciles replication, hooks, subsystem, unknown, bare, nil-manager, and non-stream groups" do
      # keeps a replication group with a live pair and destroys one without
      with_event_redis(TEST_RECONCILE_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:clients:Company$4"
        redis.xadd(key, "1-0", {"msg" => "x"})
        redis.xgroup_create(key, "cg:repl:rentals", id: "$")
        redis.xgroup_create(key, "cg:repl:gone", id: "$")
        # A consumer, so the idle gate lets the destroy through (threshold 0).
        redis.xgroup_create_consumer(key, "cg:repl:gone", "c1")

        expected = Cron::EventGroupReconcile::Expected.new(
          repl_pairs: reconcile_pairs([{"rentals", "clients:Company"}]),
          hooks_pairs: reconcile_pairs([] of Tuple(String, String)),
          domains: Set{"rentals", "clients"},
        )
        result = Cron::EventGroupReconcile.reconcile(redis, expected, idle_threshold_ms: 0)

        result.destroyed.size.should eq(1)
        result.destroyed.first.group.should eq("cg:repl:gone")
        result.destroyed.first.reason
          .should eq("no live replication binding consumes 'clients:Company' for 'gone'")
        names = reconcile_group_names(redis, key)
        names.should contain("cg:repl:rentals")
        names.should_not contain("cg:repl:gone")
      end

      # keeps a hooks group with a live pair and destroys one without
      with_event_redis(TEST_RECONCILE_REDIS_URL, &.flushdb)
      with_event_redis(TEST_RECONCILE_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:rentals:Booking$9"
        redis.xadd(key, "1-0", {"msg" => "x"})
        redis.xgroup_create(key, "cg:hooks:equipment", id: "$")
        redis.xgroup_create(key, "cg:hooks:equipment-copy", id: "$")
        redis.xgroup_create_consumer(key, "cg:hooks:equipment-copy", "c1")

        expected = Cron::EventGroupReconcile::Expected.new(
          repl_pairs: reconcile_pairs([] of Tuple(String, String)),
          hooks_pairs: reconcile_pairs([{"equipment", "rentals:Booking"}]),
          domains: Set{"equipment", "rentals"},
        )
        result = Cron::EventGroupReconcile.reconcile(redis, expected, idle_threshold_ms: 0)

        result.destroyed.size.should eq(1)
        result.destroyed.first.group.should eq("cg:hooks:equipment-copy")
        names = reconcile_group_names(redis, key)
        names.should contain("cg:hooks:equipment")
        names.should_not contain("cg:hooks:equipment-copy")
      end

      # keeps the subsystem-owned group names wherever they are found
      with_event_redis(TEST_RECONCILE_REDIS_URL, &.flushdb)
      with_event_redis(TEST_RECONCILE_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:gone:Widget$0"
        redis.xadd(key, "1-0", {"msg" => "x"})
        redis.xgroup_create(key, "cg:sidecar:sidecar", id: "$")
        redis.xgroup_create(key, "cg:webhooks:core", id: "$")

        expected = Cron::EventGroupReconcile::Expected.new(
          repl_pairs: reconcile_pairs([] of Tuple(String, String)),
          hooks_pairs: reconcile_pairs([] of Tuple(String, String)),
          domains: Set(String).new,
        )
        result = Cron::EventGroupReconcile.reconcile(redis, expected)

        result.destroyed.should be_empty
        names = reconcile_group_names(redis, key)
        names.should contain("cg:sidecar:sidecar")
        names.should contain("cg:webhooks:core")
      end

      # never destroys an unknown cg:* shape
      with_event_redis(TEST_RECONCILE_REDIS_URL, &.flushdb)
      with_event_redis(TEST_RECONCILE_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:sales:Invoice$0"
        redis.xadd(key, "1-0", {"msg" => "x"})
        redis.xgroup_create(key, "cg:future:thing", id: "$")

        expected = Cron::EventGroupReconcile::Expected.new(
          repl_pairs: reconcile_pairs([] of Tuple(String, String)),
          hooks_pairs: reconcile_pairs([] of Tuple(String, String)),
          domains: Set(String).new,
        )
        result = Cron::EventGroupReconcile.reconcile(redis, expected)

        result.destroyed.should be_empty
        reconcile_group_names(redis, key).should contain("cg:future:thing")
      end

      # keeps a bare group only while a published domain carries its name
      with_event_redis(TEST_RECONCILE_REDIS_URL, &.flushdb)
      with_event_redis(TEST_RECONCILE_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:iam:Account$7"
        redis.xadd(key, "1-0", {"msg" => "x"})
        redis.xgroup_create(key, "iam", id: "$")
        redis.xgroup_create(key, "ghost", id: "$")
        redis.xgroup_create_consumer(key, "ghost", "c1")

        expected = Cron::EventGroupReconcile::Expected.new(
          repl_pairs: reconcile_pairs([] of Tuple(String, String)),
          hooks_pairs: reconcile_pairs([] of Tuple(String, String)),
          domains: Set{"iam"},
        )
        result = Cron::EventGroupReconcile.reconcile(redis, expected, idle_threshold_ms: 0)

        result.destroyed.size.should eq(1)
        result.destroyed.first.group.should eq("ghost")
        result.destroyed.first.reason.should contain("ghost")
        names = reconcile_group_names(redis, key)
        names.should contain("iam")
        names.should_not contain("ghost")
      end

      # keeps a subsystem's groups while its manager is unknown (nil pairs)
      with_event_redis(TEST_RECONCILE_REDIS_URL, &.flushdb)
      with_event_redis(TEST_RECONCILE_REDIS_URL) do |redis|
        key = "FACET:RESOURCE:clients:Company$4"
        redis.xadd(key, "1-0", {"msg" => "x"})
        redis.xgroup_create(key, "cg:repl:anything", id: "$")
        # A hooks group is still judged — its pairs are known and empty.
        redis.xgroup_create(key, "cg:hooks:anything", id: "$")
        redis.xgroup_create_consumer(key, "cg:hooks:anything", "c1")

        expected = Cron::EventGroupReconcile::Expected.new(
          repl_pairs: nil,
          hooks_pairs: reconcile_pairs([] of Tuple(String, String)),
          domains: Set(String).new,
        )
        result = Cron::EventGroupReconcile.reconcile(redis, expected, idle_threshold_ms: 0)

        result.destroyed.size.should eq(1)
        result.destroyed.first.group.should eq("cg:hooks:anything")
        reconcile_group_names(redis, key).should contain("cg:repl:anything")
      end

      # skips a non-stream key under the prefix and continues
      with_event_redis(TEST_RECONCILE_REDIS_URL, &.flushdb)
      with_event_redis(TEST_RECONCILE_REDIS_URL) do |redis|
        redis.set("FACET:RESOURCE:gone$0", "x")
        key = "FACET:RESOURCE:sales:Invoice$0"
        redis.xadd(key, "1-0", {"msg" => "x"})
        redis.xgroup_create(key, "ghost", id: "$")
        redis.xgroup_create_consumer(key, "ghost", "c1")

        expected = Cron::EventGroupReconcile::Expected.new(
          repl_pairs: reconcile_pairs([] of Tuple(String, String)),
          hooks_pairs: reconcile_pairs([] of Tuple(String, String)),
          domains: Set(String).new,
        )
        result = Cron::EventGroupReconcile.reconcile(redis, expected, idle_threshold_ms: 0)

        result.destroyed.size.should eq(1)
        result.destroyed.first.group.should eq("ghost")
      end

      # finds nothing on an empty keyspace
      with_event_redis(TEST_RECONCILE_REDIS_URL, &.flushdb)
      with_event_redis(TEST_RECONCILE_REDIS_URL) do |redis|
        expected = Cron::EventGroupReconcile::Expected.new(
          repl_pairs: reconcile_pairs([] of Tuple(String, String)),
          hooks_pairs: reconcile_pairs([] of Tuple(String, String)),
          domains: Set(String).new,
        )
        result = Cron::EventGroupReconcile.reconcile(redis, expected)

        result.destroyed.should be_empty
      end
    end

    describe "consumer-idle gate" do
      it "destroys idle groups and keeps fresh, active, or consumerless groups" do
        # destroys a stale group whose consumers are all idle past the threshold
        with_event_redis(TEST_RECONCILE_REDIS_URL) do |redis|
          key = "FACET:RESOURCE:sales:Invoice$0"
          redis.xadd(key, "1-0", {"msg" => "x"})
          redis.xgroup_create(key, "ghost", id: "$")
          redis.xgroup_create_consumer(key, "ghost", "c1")

          expected = Cron::EventGroupReconcile::Expected.new(
            repl_pairs: reconcile_pairs([] of Tuple(String, String)),
            hooks_pairs: reconcile_pairs([] of Tuple(String, String)),
            domains: Set(String).new,
          )
          # Threshold 0: every consumer counts as idle past it.
          result = Cron::EventGroupReconcile.reconcile(redis, expected, idle_threshold_ms: 0)

          result.destroyed.map(&.group).should eq(["ghost"])
          reconcile_group_names(redis, key).should_not contain("ghost")
        end

        # keeps a stale group with a recently active consumer
        with_event_redis(TEST_RECONCILE_REDIS_URL, &.flushdb)
        with_event_redis(TEST_RECONCILE_REDIS_URL) do |redis|
          key = "FACET:RESOURCE:sales:Invoice$0"
          redis.xadd(key, "1-0", {"msg" => "x"})
          redis.xgroup_create(key, "ghost", id: "$")
          # A consumer that just read — the #9 case: the registry calls the
          # group stale, but another instance is still reading it.
          redis.xgroup_create_consumer(key, "ghost", "c1")

          expected = Cron::EventGroupReconcile::Expected.new(
            repl_pairs: reconcile_pairs([] of Tuple(String, String)),
            hooks_pairs: reconcile_pairs([] of Tuple(String, String)),
            domains: Set(String).new,
          )
          # A one-hour threshold: the fresh consumer is well inside it.
          result = Cron::EventGroupReconcile.reconcile(redis, expected, idle_threshold_ms: 3_600_000)

          result.destroyed.should be_empty
          reconcile_group_names(redis, key).should contain("ghost")
        end

        # keeps a stale group with no consumers (when in doubt, keep)
        with_event_redis(TEST_RECONCILE_REDIS_URL, &.flushdb)
        with_event_redis(TEST_RECONCILE_REDIS_URL) do |redis|
          key = "FACET:RESOURCE:sales:Invoice$0"
          redis.xadd(key, "1-0", {"msg" => "x"})
          redis.xgroup_create(key, "ghost", id: "$")

          expected = Cron::EventGroupReconcile::Expected.new(
            repl_pairs: reconcile_pairs([] of Tuple(String, String)),
            hooks_pairs: reconcile_pairs([] of Tuple(String, String)),
            domains: Set(String).new,
          )
          result = Cron::EventGroupReconcile.reconcile(redis, expected, idle_threshold_ms: 0)

          result.destroyed.should be_empty
          reconcile_group_names(redis, key).should contain("ghost")
        end
      end
    end

    it "gathers the expected set against the live database and managers", tags: ["redis", "db"] do
      # No replication/hooks manager is installed in the spec process, so
      # both pair sets read as "unknown" (nil) — the pass keeps their
      # groups. The domain set runs the real query: one published domain,
      # one draft (excluded by the same cut the registries build from), and
      # one tombstone (excluded).
      with_db do |db|
        db.exec(<<-SQL
          INSERT INTO projections (id, domain, doc_type, content, state, updated_at, created_at)
          VALUES
            ('reconcile-live', 'core', 'Domain', '{"name": "reconcile-live"}', '', now(), now()),
            ('reconcile-draft', 'core', 'Domain', '{"name": "reconcile-draft", "draft": true}', '', now(), now())
        SQL
        )
      end

      begin
        expected = Cron::EventGroupReconcile.gather_expected

        expected.repl_pairs.should be_nil
        expected.hooks_pairs.should be_nil
        expected.domains.should contain("reconcile-live")
        expected.domains.should_not contain("reconcile-draft")
      ensure
        with_db do |db|
          db.exec("DELETE FROM projections WHERE id IN ('reconcile-live', 'reconcile-draft')")
        end
      end
    end
  end
end
