# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "pg"
require "../../src/cron/tombstone_content_prune"
require "../../src/doctype"
require "../../src/document"
require "../../src/mutation/client"

# ── Helpers ──────────────────────────────────────────────────────────────

# Creates a live document with content, then deletes it through the normal
# soft-delete path, so the tombstone carries a pre-delete payload per the
# retention contract.
def seed_prune_tombstone(domain : String, doctype : String, name : String) : String
  with_db do |db|
    doc_id = Facet::Util::ScriptHelpers.ulid
    Facet::Mutation::Client.create(
      db, domain, doctype,
      doc_id: doc_id,
      content: %({"name": #{name.to_json}}),
      actioner_id: "system:prune-spec",
    )
    Facet::Mutation::Client.delete(db, domain, doctype, doc_id, "system:prune-spec")
    doc_id
  end
end

def tombstone_payload(db : DB::Connection, doc_id : String) : {JSON::Any, JSON::Any, String?, Time?}
  row = db.query_one?(
    "SELECT content, links, search, deleted_at FROM projections WHERE id = $1",
    doc_id,
    as: {JSON::Any, JSON::Any, String?, Time?},
  )
  raise "projection row not found: #{doc_id}" if row.nil?
  row
end

def age_tombstone(db : DB::Connection, doc_id : String, days : Int32) : Nil
  # Moves the tombstone marker back in time so the prune window boundary
  # can be exercised without waiting. `deleted_at` is tz-naive UTC, and
  # `now()` is pinned to UTC, so the interval math is deterministic.
  db.exec(
    "UPDATE projections SET deleted_at = now() - make_interval(days => $1) WHERE id = $2",
    days, doc_id,
  )
end

# ── Specs ────────────────────────────────────────────────────────────────

private def prune_reset_and_setup : Nil
  db_truncate_mutations
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
  Facet::SystemSettings.reset_cache!
  with_db do |db|
    ensure_domain(db, "prunetest")
    Facet::Doctype::DefinitionStore.cache.clear
    body = %({
      "doctype": "Widget",
      "domain": "prunetest",
      "aggregate_root": true, "search": "{{ display_name }}",
      "fields": {
        "name": { "type": "string" }
      }
    })
    result = Facet::Document::Create.call(db, "core", "DocType", body, Facet::RBAC::AuthContext.system)
    raise "prune spec doctype create failed: #{result}" unless result.is_a?(Facet::Document::Create::Result)
  end
end

describe Facet::Cron::TombstoneContentPrune, tags: "db" do
  it "resolves the retention window and prunes tombstones according to the window and key" do
    prune_reset_and_setup
    # resolves the retention window from the runtime settings on call
    with_db do |db|
      Facet::Doctype::Seed.ensure_doctype(db, "core", "SystemSettings")
      pin = Facet::Document::Update.call(
        db, "core", "SystemSettings", Facet::SystemSettings::DOC_ID,
        %({"tombstone": {"content_retention_days": 10}}),
        Facet::RBAC::AuthContext.system,
      )
      pin.should be_a(Facet::Document::Update::Result)
      # No Redis fanout runs in the unit suite — invalidate like the subscriber.
      Facet::SystemSettings.mark_stale

      doc_id = seed_prune_tombstone("prunetest", "Widget", "pinned-window")
      # 20 days old: inside the file default (30) but past the pinned
      # window (10) — only the settings-resolved pass may clear the payload.
      age_tombstone(db, doc_id, 20)

      Facet::Cron::TombstoneContentPrune.call
      content, _links, _search, _deleted_at = tombstone_payload(db, doc_id)
      content.should eq(JSON.parse("{}"))
    ensure
      Facet::SystemSettings.reset_cache!
    end

    # keeps every payload when the pinned window is 0 (keep forever)
    prune_reset_and_setup
    with_db do |db|
      Facet::Doctype::Seed.ensure_doctype(db, "core", "SystemSettings")
      pin = Facet::Document::Update.call(
        db, "core", "SystemSettings", Facet::SystemSettings::DOC_ID,
        %({"tombstone": {"content_retention_days": 0}}),
        Facet::RBAC::AuthContext.system,
      )
      pin.should be_a(Facet::Document::Update::Result)
      Facet::SystemSettings.mark_stale

      doc_id = seed_prune_tombstone("prunetest", "Widget", "keep-forever")
      age_tombstone(db, doc_id, 400) # far past every window

      Facet::Cron::TombstoneContentPrune.call
      content, _links, _search, _deleted_at = tombstone_payload(db, doc_id)
      content.should eq(JSON.parse(%({"name": "keep-forever"})))
      # The primitive honors the same contract for direct callers.
      Facet::Cron::TombstoneContentPrune.prune(db, retention_days: 0).should eq(0)
      content, _links, _search, _deleted_at = tombstone_payload(db, doc_id)
      content.should eq(JSON.parse(%({"name": "keep-forever"})))
    ensure
      Facet::SystemSettings.reset_cache!
    end

    # clears content/links/search on tombstones older than the retention window
    prune_reset_and_setup
    doc_id = seed_prune_tombstone("prunetest", "Widget", "expired")

    with_db do |db|
      age_tombstone(db, doc_id, 31)

      cleared = Facet::Cron::TombstoneContentPrune.prune(db, retention_days: 30)
      cleared.should eq(1)

      content, links, search, deleted_at = tombstone_payload(db, doc_id)
      content.should eq(JSON.parse("{}"))
      links.should eq(JSON.parse("[]"))
      search.should be_nil
      # The tombstone marker itself survives the prune — the row stays
      # deleted, only the payload is dropped.
      deleted_at.should_not be_nil

      # The prune records that the payload is gone so scope checks can fail
      # closed against an absent field.
      pruned = db.query_one(
        "SELECT meta->>'payload_pruned' FROM projections WHERE id = $1",
        doc_id, as: String?)
      pruned.should eq("true")
    end

    # prunes only the matching composite key and leaves a same-id row alone
    prune_reset_and_setup
    doc_id = Facet::Util::ScriptHelpers.ulid
    with_db do |db|
      Facet::Mutation::Client.create(
        db, "prunetest", "Widget",
        doc_id: doc_id,
        content: %({"name": "tombstone"}),
        actioner_id: "system:prune-spec",
      )
      Facet::Mutation::Client.delete(db, "prunetest", "Widget", doc_id, "system:prune-spec")
      Facet::Mutation::Client.create(
        db, "prunetest", "OtherWidget",
        doc_id: doc_id,
        content: %({"name": "live-twin"}),
        actioner_id: "system:prune-spec",
      )
      db.exec(
        "UPDATE projections SET deleted_at = now() - make_interval(days => 31) " \
        "WHERE domain = 'prunetest' AND doc_type = 'Widget' AND id = $1",
        doc_id,
      )

      cleared = Facet::Cron::TombstoneContentPrune.prune(db, retention_days: 30)
      cleared.should eq(1)

      tombstone = db.query_one(
        "SELECT content, meta->>'payload_pruned' FROM projections " \
        "WHERE domain = 'prunetest' AND doc_type = 'Widget' AND id = $1",
        doc_id, as: {JSON::Any, String?})
      tombstone[0].should eq(JSON.parse("{}"))
      tombstone[1].should eq("true")

      live = db.query_one(
        "SELECT content, meta->>'payload_pruned' FROM projections " \
        "WHERE domain = 'prunetest' AND doc_type = 'OtherWidget' AND id = $1",
        doc_id, as: {JSON::Any, String?})
      live[0].should eq(JSON.parse(%({"name": "live-twin"})))
      live[1].should be_nil
    end

    # keeps a tombstone lock-order index matching the prune keyset order
    prune_reset_and_setup
    with_db do |db|
      definition = db.query_one?(
        "SELECT indexdef FROM pg_indexes WHERE schemaname = 'public' " \
        "AND tablename = 'projections' AND indexname = 'idx_projections_tombstone_prune_order'",
        as: String?,
      )
      definition.to_s.should contain("COLLATE \"C\"")
      definition.to_s.should contain("deleted_at IS NOT NULL")
    end

    # keeps the payload on tombstones inside the retention window
    prune_reset_and_setup
    doc_id = seed_prune_tombstone("prunetest", "Widget", "fresh")

    with_db do |db|
      age_tombstone(db, doc_id, 10)

      cleared = Facet::Cron::TombstoneContentPrune.prune(db, retention_days: 30)
      cleared.should eq(0)

      content, _links, _search, _deleted_at = tombstone_payload(db, doc_id)
      content.should eq(JSON.parse(%({"name": "fresh"})))
    end

    # treats the retention boundary as exclusive (row exactly N days old is cleared)
    prune_reset_and_setup
    doc_id = seed_prune_tombstone("prunetest", "Widget", "boundary")

    with_db do |db|
      age_tombstone(db, doc_id, 30)

      cleared = Facet::Cron::TombstoneContentPrune.prune(db, retention_days: 30)
      cleared.should eq(1)
    end

    # never clears display_name (audit views label tombstones with it)
    prune_reset_and_setup
    doc_id = seed_prune_tombstone("prunetest", "Widget", "labelled")

    with_db do |db|
      # Stage a display_name so the prune's payload clear cannot touch it.
      db.exec(
        "UPDATE projections SET display_name = 'labelled' WHERE id = $1",
        doc_id,
      )
      age_tombstone(db, doc_id, 31)

      Facet::Cron::TombstoneContentPrune.prune(db, retention_days: 30)

      display_name = db.query_one(
        "SELECT display_name FROM projections WHERE id = $1",
        doc_id, as: String?)
      display_name.should eq("labelled")
    end

    # is idempotent: a second pass clears nothing
    prune_reset_and_setup
    doc_id = seed_prune_tombstone("prunetest", "Widget", "twice")

    with_db do |db|
      age_tombstone(db, doc_id, 31)

      Facet::Cron::TombstoneContentPrune.prune(db, retention_days: 30).should eq(1)
      Facet::Cron::TombstoneContentPrune.prune(db, retention_days: 30).should eq(0)
    end

    # does not touch live rows
    prune_reset_and_setup
    with_db do |db|
      doc_id = Facet::Util::ScriptHelpers.ulid
      Facet::Mutation::Client.create(
        db, "prunetest", "Widget",
        doc_id: doc_id,
        content: %({"name": "live"}),
        actioner_id: "system:prune-spec",
      )

      cleared = Facet::Cron::TombstoneContentPrune.prune(db, retention_days: 30)
      cleared.should eq(0)

      content, _links, _search, _deleted_at = tombstone_payload(db, doc_id)
      content.should eq(JSON.parse(%({"name": "live"})))
    end
  end
end
