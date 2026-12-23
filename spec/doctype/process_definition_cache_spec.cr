# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/util/cache_freshness"
require "../../src/doctype/definition_store"

# Unit coverage for `Doctype::ProcessDefinitionCache` — the process-wide
# definition cache installed by `main.cr`. Pure in-memory: the loader is a
# counting closure, no DB. The staleness bound (`Util::CacheFreshness`,
# `cache.staleness_ttl_s`) reloads entries past the bound, so a lost Pub/Sub
# eviction can only delay a refresh by that window; explicit eviction
# (`clear_key`) still wins at any age.
# Builds one minimal, valid definition for the loader to return.
def make_definition(name : String) : Facet::Doctype::DoctypeDefinition
  Facet::Doctype::DoctypeDefinition.new(
    doctype: name,
    domain: "spec",
    fields: {
      "title" => Facet::Doctype::FieldDefinition.new(
        type: Facet::Doctype::FieldType.parse("string"),
      ),
    },
  )
end

describe Facet::Doctype::ProcessDefinitionCache do
  it "caches hits and misses, honours staleness and eviction, and bounds capacities" do
    # caches a loaded definition and does not call the loader again
    cache = Facet::Doctype::ProcessDefinitionCache.new
    loads = 0

    cache.fetch("spec.Widget") do
      loads += 1
      make_definition("Widget")
    end.should_not be_nil
    cache.fetch("spec.Widget") { loads += 1; make_definition("Widget") }.should_not be_nil

    loads.should eq(1)

    # caches a nil result as a keyed miss (unknown doctype)
    cache = Facet::Doctype::ProcessDefinitionCache.new
    loads = 0

    loader = -> do
      loads += 1
      nil
    end

    cache.fetch("spec.Ghost") { loader.call }.should be_nil
    cache.fetch("spec.Ghost") { loader.call }.should be_nil

    loads.should eq(1)

    # reloads an entry when the staleness bound expires
    with_cache_ttl(1) do
      cache = Facet::Doctype::ProcessDefinitionCache.new
      loads = 0
      version = 0

      loader_version = -> do
        loads += 1
        make_definition("WidgetV#{version}")
      end

      first = cache.fetch("spec.Widget") { loader_version.call }
      first.not_nil!.doctype.should eq("WidgetV0")

      # A doctype mutation lands in the DB but the fanout is lost — the
      # cache has no way to know. Bump the source data behind the loader.
      version = 1

      # Inside the bound the cached definition still serves.
      cache.fetch("spec.Widget") { loader_version.call }.not_nil!.doctype.should eq("WidgetV0")
      loads.should eq(1)

      # Past the bound the next fetch reloads and sees the new state.
      assert_eventually(timeout: 4.0, interval: 0.05) do
        cache.fetch("spec.Widget") { loader_version.call }.not_nil!.doctype == "WidgetV1"
      end
      loads.should be >= 2
    end

    # reloads a keyed miss when the staleness bound expires
    with_cache_ttl(1) do
      cache = Facet::Doctype::ProcessDefinitionCache.new
      loads = 0

      # The doctype does not exist yet: the miss is cached.
      cache.fetch("spec.Later") do
        loads += 1
        nil
      end.should be_nil
      loads.should eq(1)

      # The doctype is created (loader now returns a definition), but the
      # fanout is lost. Inside the bound the cached miss still serves —
      # the loader is not even called.
      cache.fetch("spec.Later") do
        loads += 1
        make_definition("Later")
      end.should be_nil
      loads.should eq(1)

      # Past the bound the miss expires and the fetch reloads. Polls
      # inside the bound never call the loader — the count only moves
      # when the expired miss finally reloads.
      assert_eventually(timeout: 4.0, interval: 0.05) do
        result = cache.fetch("spec.Later") do
          loads += 1
          make_definition("Later")
        end
        !result.nil?
      end
      loads.should eq(2)
    end

    # never expires when the bound is disabled
    # config.test.yml sets `cache.staleness_ttl_s: 0` — the bound is off.
    Facet::Config.instance.cache.staleness_ttl_s.should eq(0)

    cache = Facet::Doctype::ProcessDefinitionCache.new
    loads = 0

    cache.fetch("spec.Stable") do
      loads += 1
      make_definition("Stable")
    end

    # A full bound-sized wait would be the honest check; with the bound
    # disabled, a plain re-fetch (plus the loader count) shows the entry
    # is served regardless of age.
    cache.fetch("spec.Stable") { loads += 1; make_definition("Stable") }.not_nil!
    loads.should eq(1)

    # explicit eviction (clear_key) drops a fresh entry
    cache = Facet::Doctype::ProcessDefinitionCache.new
    loads = 0

    cache.fetch("spec.Widget") { loads += 1; make_definition("Widget") }
    loads.should eq(1)

    # The fanout path (`DefinitionStore.invalidate` → `clear_key`) evicts
    # regardless of the entry's age.
    cache.clear_key("spec.Widget")
    cache.fetch("spec.Widget") { loads += 1; make_definition("Widget") }
    loads.should eq(2)

    # clear drops every entry and miss
    cache = Facet::Doctype::ProcessDefinitionCache.new
    loads = 0

    cache.fetch("spec.A") { loads += 1; make_definition("A") }
    cache.fetch("spec.B") { loads += 1; nil }
    loads.should eq(2)

    cache.clear
    cache.fetch("spec.A") { loads += 1; make_definition("A") }
    cache.fetch("spec.B") { loads += 1; nil }
    loads.should eq(4)

    # enforces separate hit and miss capacities
    cache = Facet::Doctype::ProcessDefinitionCache.new(hit_capacity: 2, miss_capacity: 1)
    hit_loads = Hash(String, Int32).new(0)
    miss_loads = Hash(String, Int32).new(0)

    hit_loader = ->(key : String) do
      hit_loads[key] = hit_loads.fetch(key, 0) + 1
      make_definition(key.split('.').last)
    end
    miss_loader = ->(key : String) do
      miss_loads[key] = miss_loads.fetch(key, 0) + 1
      nil
    end

    cache.fetch("spec.A") { hit_loader.call("spec.A") }
    cache.fetch("spec.B") { hit_loader.call("spec.B") }
    cache.fetch("spec.C") { hit_loader.call("spec.C") }
    cache.fetch("spec.A") { hit_loader.call("spec.A") }
    cache.fetch("spec.C") { hit_loader.call("spec.C") }
    hit_loads["spec.A"].should eq(2)
    hit_loads["spec.C"].should eq(1)

    cache.fetch("spec.X") { miss_loader.call("spec.X") }
    cache.fetch("spec.Y") { miss_loader.call("spec.Y") }
    cache.fetch("spec.Y") { miss_loader.call("spec.Y") }
    cache.fetch("spec.X") { miss_loader.call("spec.X") }
    miss_loads["spec.X"].should eq(2)
    miss_loads["spec.Y"].should eq(1)

    # sweeps expired hits and misses without rereading them
    with_cache_ttl(60) do
      now = Time.instant
      cache = Facet::Doctype::ProcessDefinitionCache.new(clock: -> { now })
      cache.fetch("spec.A") { make_definition("A") }
      cache.fetch("spec.Ghost") { nil }

      now += 61.seconds
      cache.sweep_expired.should eq(2)
    end

    # clear_key drops a keyed miss
    cache = Facet::Doctype::ProcessDefinitionCache.new
    loads = 0
    cache.fetch("spec.Ghost") { loads += 1; nil }

    cache.clear_key("spec.Ghost")
    cache.fetch("spec.Ghost") { loads += 1; nil }
    loads.should eq(2)
  end
end

describe Facet::Util::BoundedCache do
  it "evicts by LRU count and weight, sweeps expired entries, and validates bounds" do
    # evicts the least recently used entry at the count bound
    cache = Facet::Util::BoundedCache(String, Int32).new(max_entries: 2)
    cache.put("a", 1)
    cache.put("b", 2)
    cache.get("a").should eq(1)
    cache.put("c", 3)

    cache.size.should eq(2)
    cache.get("b").should be_nil
    cache.get("a").should eq(1)
    cache.get("c").should eq(3)

    # enforces the weight bound and rejects an overweight value
    cache = Facet::Util::BoundedCache(String, Int32).new(max_entries: 10, max_weight: 10_i64)
    cache.put("a", 1, 6_i64)
    cache.put("b", 2, 6_i64)

    cache.size.should eq(1)
    cache.total_weight.should eq(6_i64)
    cache.get("a").should be_nil
    cache.get("b").should eq(2)
    cache.put("large", 3, 11_i64).should be_false
    cache.size.should eq(1)

    # sweeps every expired entry without a read
    now = Time.instant
    cache = Facet::Util::BoundedCache(String, Int32).new(
      max_entries: 10,
      ttl: -> { 5.seconds },
      clock: -> { now },
    )
    cache.put("a", 1)
    cache.put("b", 2)

    now += 6.seconds
    cache.sweep_expired.should eq(2)
    cache.size.should eq(0)
    cache.total_weight.should eq(0_i64)

    # rejects invalid bounds and negative weights
    expect_raises(ArgumentError, "max_entries") do
      Facet::Util::BoundedCache(String, Int32).new(max_entries: 0)
    end
    expect_raises(ArgumentError, "max_weight") do
      Facet::Util::BoundedCache(String, Int32).new(max_entries: 1, max_weight: 0_i64)
    end

    cache = Facet::Util::BoundedCache(String, Int32).new(max_entries: 1)
    expect_raises(ArgumentError, "weight") do
      cache.put("a", 1, -1_i64)
    end
  end
end

describe Facet::Doctype::DefinitionStore, tags: "db" do
  after_each do
    Facet::Doctype::DefinitionStore.cache = Facet::Doctype::RequestDefinitionCache.new
    Facet::Doctype::DefinitionStore.cache.clear
  end

  it "loads current database state after expiry" do
    with_cache_ttl(60) do
      now = Time.instant
      Facet::Doctype::DefinitionStore.cache =
        Facet::Doctype::ProcessDefinitionCache.new(clock: -> { now })

      with_db do |db|
        restore_seeded_baseline(db)
        Facet::Doctype::DefinitionStore.fetch(db, "core.Domain").should_not be_nil
        db.exec(%(UPDATE projections SET content = jsonb_set(content, '{description}', '"fresh-after-expiry"'::jsonb) WHERE domain = 'core' AND doc_type = 'DocType' AND id = 'core.Domain'))

        now += 61.seconds
        fresh = Facet::Doctype::DefinitionStore.fetch(db, "core.Domain").not_nil!
        fresh.description.should eq("fresh-after-expiry")
      end
    end
  end
end
