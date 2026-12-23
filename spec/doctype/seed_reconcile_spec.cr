# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"
require "../../src/mutation/client"
require "json"

# ─────────────────────────────────────────────────────────────────────────────
# Boot-time seed reconcile (`Doctype::Seed.seed`): the embedded corpus is the
# source of truth for system doctypes.
#
# Covers:
#   - a seeded database reconciles to a no-op (no false drift between the
#     stored rows and the corpus)
#   - a drifted definition is re-applied through `Doctype::Update`
#     (`Report#updated`, stored content back to the seed, `seed` cause)
#   - a stored definition ahead of the seed (version downgrade) fails loudly
#   - a seed `schema_version` bump applies as the automated system-doctype
#     migration (a database holding the pre-bump definition and stale role
#     documents upgrades; the stale documents lazily migrate on read)
#   - a deleted seed document stays deleted during the documents pass
#   - a busy reconcile lock skips the pass
# ─────────────────────────────────────────────────────────────────────────────

private def stored_definition(db : DB::Connection, doctype_id : String) : JSON::Any
  db.query_one(
    "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1",
    doctype_id,
    as: JSON::Any,
  )
end

private def latest_cause_kind(db : DB::Connection, doctype_id : String) : String?
  db.query_one?(
    "SELECT cause_kind FROM mutations WHERE domain = 'core' AND doc_type = 'DocType' AND doc_id = $1 ORDER BY idx DESC LIMIT 1",
    doctype_id,
    as: String,
  )
end

describe "Doctype::Seed reconcile", tags: "db" do
  it "is a no-op on a database that already matches the corpus" do
    with_db do |db|
      restore_seeded_baseline(db)
      report = Facet::Doctype::Seed.seed(db)
      report.empty?.should be_true, "drift: created=#{report.created.join(", ")} updated=#{report.updated.join(", ")}"
      report.created.should eq([] of String)
      report.updated.should eq([] of String)
    end
  end

  it "re-applies a drifted definition through Doctype::Update" do
    with_db do |db|
      restore_seeded_baseline(db)

      seed_color = stored_definition(db, "core.Domain")["color"].as_s
      drift = Facet::Document::Update.call(
        db, "core", "DocType", "core.Domain",
        %({"color": "#FF0000"}),
        Facet::RBAC::AuthContext.system,
      )
      drift.should be_a(Facet::Document::Update::Result)
      stored_definition(db, "core.Domain")["color"].as_s.should eq("#FF0000")

      report = Facet::Doctype::Seed.seed(db)

      report.updated.should eq(["core.Domain"])
      stored_definition(db, "core.Domain")["color"].as_s.should eq(seed_color)
      latest_cause_kind(db, "core.Domain").should eq("seed")
    end
  end

  it "fails loudly when the stored definition is ahead of the seed" do
    with_db do |db|
      restore_seeded_baseline(db)

      # The generic document pipeline validates a core.DocType row on
      # update (a version bump requires a migration map), so stage the
      # ahead state with direct SQL — this spec targets the seed's
      # downgrade guard, not the drift mechanism.
      db.exec(
        "UPDATE projections SET content = jsonb_set(content, '{schema_version}', '2') " \
        "WHERE domain = 'core' AND doc_type = 'DocType' AND id = 'core.Domain'",
      )

      expect_raises(Exception, "Seed update for core.Domain failed") do
        Facet::Doctype::Seed.seed(db)
      end
    end
  end

  it "applies a seed schema_version bump as the automated system-doctype migration" do
    with_db do |db|
      restore_seeded_baseline(db)

      # Stage the pre-bump database: the roles definition back on v1 with
      # the legacy array `visible_tags`, and one role document still on the
      # array form at meta v1 — the shape a database upgraded from before
      # the definition bump holds.
      legacy = stored_definition(db, "iam.Roles").as_h
      legacy["schema_version"] = JSON::Any.new(1)
      legacy.delete("migrations")
      legacy["fields"].as_h["visible_tags"] = JSON.parse(
        %({"type": "array", "title": "Visible Tags", "items": {"type": "string"}}),
      )
      db.exec(
        "UPDATE projections SET content = $1 " \
        "WHERE domain = 'core' AND doc_type = 'DocType' AND id = 'iam.Roles'",
        legacy.to_json,
      )
      db.exec(
        "UPDATE projections SET content = jsonb_set(content, '{visible_tags}', '[\"default\"]'), " \
        "meta = jsonb_set(meta, '{schema_version}', '1') " \
        "WHERE domain = 'iam' AND doc_type = 'Roles' AND id = 'iam.Roles.editor'",
      )

      report = Facet::Doctype::Seed.seed(db)

      # The definition lands on v2 through the real pipeline: no exception,
      # the migration map persisted, the `seed` cause on the mutation.
      report.updated.should eq(["iam.Roles"])
      stored = stored_definition(db, "iam.Roles")
      stored["schema_version"].as_i.should eq(2)
      stored["migrations"]["1"].as_s.should eq("migrate_from_1")
      stored["fields"]["visible_tags"]["type"].as_s.should eq("dictionary")
      latest_cause_kind(db, "iam.Roles").should eq("seed")

      # The stale role document lazily migrates on read: the legacy array
      # becomes the wildcard entry, and the second read is a no-op.
      result = Facet::Document::Read.call(db, "iam", "Roles", "iam.Roles.editor", Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::Document::Read::Result)
      read = result.as(Facet::Document::Read::Result)
      read.migrated.should be_true
      read.projection.meta["schema_version"].as_i.should eq(2)
      tags = read.projection.content["visible_tags"].as_h
      tags.keys.should eq(["*.*"])
      tags["*.*"].as_a.map(&.as_s).should eq(["default"])

      second = Facet::Document::Read.call(db, "iam", "Roles", "iam.Roles.editor", Facet::RBAC::AuthContext.system)
      second.should be_a(Facet::Document::Read::Result)
      second.as(Facet::Document::Read::Result).migrated.should be_false
    end
  end

  it "keeps a deleted seed document deleted during the documents pass" do
    with_db do |db|
      restore_seeded_baseline(db)

      view_id = db.query_one(
        "SELECT id FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' AND deleted_at IS NULL LIMIT 1",
        as: String,
      )
      deleted = Facet::Document::Delete.call(db, "core", "DocumentView", view_id, Facet::RBAC::AuthContext.system)
      deleted.should be_a(Facet::Document::Delete::Result)
      content_before = db.query_one(
        "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' AND id = $1",
        view_id, as: JSON::Any)

      report = Facet::Doctype::Seed.seed(db)

      report.empty?.should be_true
      Facet::Util::Projections.exists?(db, "core", "DocumentView", view_id).should be_false
      Facet::Util::Projections.row_exists?(db, "core", "DocumentView", view_id).should be_true
      db.query_one(
        "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' AND id = $1",
        view_id, as: JSON::Any).should eq(content_before)
    end
  end

  it "fills missing documents without restoring tombstones when the definition exists" do
    with_db do |db|
      restore_seeded_baseline(db)
      view_ids = db.query_all(
        "SELECT id FROM projections
         WHERE domain = 'core' AND doc_type = 'DocumentView' AND deleted_at IS NULL
         ORDER BY id LIMIT 2",
        as: String,
      )
      view_ids.size.should eq(2)
      missing_id = view_ids[0]
      tombstone_id = view_ids[1]

      deleted = Facet::Document::Delete.call(db, "core", "DocumentView", tombstone_id, Facet::RBAC::AuthContext.system)
      deleted.should be_a(Facet::Document::Delete::Result)
      content_before = db.query_one(
        "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' AND id = $1",
        tombstone_id, as: JSON::Any)
      db.exec(
        "DELETE FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' AND id = $1",
        missing_id,
      )

      created = Facet::Doctype::Seed.ensure_doctype(db, "core", "DocumentView")

      created.should be_false
      Facet::Util::Projections.exists?(db, "core", "DocumentView", missing_id).should be_true
      Facet::Util::Projections.exists?(db, "core", "DocumentView", tombstone_id).should be_false
      Facet::Util::Projections.row_exists?(db, "core", "DocumentView", tombstone_id).should be_true
      db.query_one(
        "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' AND id = $1",
        tombstone_id, as: JSON::Any).should eq(content_before)
    end
  end

  it "skips the pass when another boot holds the reconcile lock" do
    Facet::Doctype::Seed.reconcile_lock_timeout = 200.milliseconds
    begin
      with_db do |db|
        restore_seeded_baseline(db)
        db.exec("SELECT pg_advisory_lock($1)", Facet::Doctype::Seed::RECONCILE_LOCK_KEY)
        begin
          report = Facet::Doctype::Seed.seed(db)
          report.empty?.should be_true
        ensure
          db.exec("SELECT pg_advisory_unlock($1)", Facet::Doctype::Seed::RECONCILE_LOCK_KEY)
        end
      end
    ensure
      Facet::Doctype::Seed.reconcile_lock_timeout = 30.seconds
    end
  end
end
