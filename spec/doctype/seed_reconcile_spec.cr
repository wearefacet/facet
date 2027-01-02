# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"
require "../../src/audit"
require "../../src/mutation/client"
require "../../src/util/canonical_json"
require "json"
require "yaml"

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
#   - the `core.DocumentView` seed documents reconcile against the corpus:
#     a seed change replaces the stored row (also a customized one); a
#     restart with the same seed keeps a user edit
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

# The seed corpus entry content of one `core.DocumentView` seed document.
private def seed_view_content(view_id : String) : JSON::Any
  raw = Facet::Doctype::Seed::SEED_FILES["core.DocumentView/documents.yml"]
  entries = Facet::Doctype::YamlHelper.to_json_any(YAML.parse(raw)).as_a
  entry = entries.find { |e| e["id"].as_s == view_id }
  entry.not_nil!["content"]
end

private def seed_view_hash(view_id : String) : String
  Facet::Util::CanonicalJson.sha256(seed_view_content(view_id))
end

private def canonical(value : JSON::Any) : String
  Facet::Util::CanonicalJson.encode(value)
end

# A stale template shape for a seed view — the current seed content plus a
# legacy section, like the pre-0.2.7 `iam.Roles.form` / `iam.Roles.view`
# templates (which carried an extra Visibility section). The stored old
# content is never validated; only its hash matters to the reconcile.
private def old_view_content(view_id : String) : JSON::Any
  copy = JSON.parse(seed_view_content(view_id).to_json)
  copy["template"]["children"].as_a << JSON.parse(
    %({"type": "section", "label": "Legacy", "children": [{"type": "field", "value": "$name"}]}),
  )
  copy
end

private def seed_view_row_content(db : DB::Connection, view_id : String) : JSON::Any
  db.query_one(
    "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' AND id = $1",
    view_id,
    as: JSON::Any,
  )
end

private def stage_view_content(db : DB::Connection, view_id : String, content : JSON::Any) : Nil
  db.exec(
    "UPDATE projections SET content = $1 WHERE domain = 'core' AND doc_type = 'DocumentView' AND id = $2",
    content.to_json, view_id,
  )
end

# Rewrites the content carried by the row's seed `create` mutation — the
# baseline of a row seeded from an older corpus.
private def stage_seed_create_content(db : DB::Connection, view_id : String, content : JSON::Any) : Nil
  db.exec(
    "UPDATE mutations SET arguments = jsonb_set(arguments, '{content}', $1::jsonb) " \
    "WHERE domain = 'core' AND doc_type = 'DocumentView' AND doc_id = $2 " \
    "AND action = 'create' AND cause_kind = 'seed'",
    content.to_json, view_id,
  )
end

private def drop_seed_create_mutation(db : DB::Connection, view_id : String) : Nil
  db.exec(
    "DELETE FROM mutations WHERE domain = 'core' AND doc_type = 'DocumentView' AND doc_id = $1 " \
    "AND action = 'create' AND cause_kind = 'seed'",
    view_id,
  )
end

private def drop_seed_ledger(db : DB::Connection, view_id : String) : Nil
  db.exec(
    "DELETE FROM seed_documents WHERE domain = 'core' AND doc_type = 'DocumentView' AND doc_id = $1",
    view_id,
  )
end

private def seed_ledger_hash(db : DB::Connection, view_id : String) : String?
  db.query_one?(
    "SELECT seed_hash FROM seed_documents WHERE domain = 'core' AND doc_type = 'DocumentView' AND doc_id = $1",
    view_id,
    as: String,
  )
end

private def set_seed_ledger_hash(db : DB::Connection, view_id : String, hash : String) : Nil
  db.exec(
    "INSERT INTO seed_documents (domain, doc_type, doc_id, seed_hash) VALUES ('core', 'DocumentView', $1, $2) " \
    "ON CONFLICT (domain, doc_type, doc_id) DO UPDATE SET seed_hash = EXCLUDED.seed_hash",
    view_id, hash,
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

  it "keeps a customized view when the seed did not change" do
    with_db do |db|
      restore_seeded_baseline(db)
      view_id = "iam.Account.form"
      customized = old_view_content(view_id)
      stage_view_content(db, view_id, customized)
      drop_seed_ledger(db, view_id)

      report = Facet::Doctype::Seed.seed(db)

      canonical(seed_view_row_content(db, view_id)).should eq(canonical(customized))
      seed_ledger_hash(db, view_id).should eq(seed_view_hash(view_id))
      report.documents_updated.should be_empty
      report.documents_kept.should be_empty
    end
  end

  it "replaces a view when the seed changed since its baseline" do
    with_db do |db|
      restore_seeded_baseline(db)
      view_id = "iam.Account.quickView"
      old = old_view_content(view_id)
      stage_view_content(db, view_id, old)
      stage_seed_create_content(db, view_id, old)
      drop_seed_ledger(db, view_id)

      report = Facet::Doctype::Seed.seed(db)

      canonical(seed_view_row_content(db, view_id)).should eq(canonical(seed_view_content(view_id)))
      seed_ledger_hash(db, view_id).should eq(seed_view_hash(view_id))
      report.documents_updated.should eq(["core.DocumentView##{view_id}"])
    end
  end

  it "repairs the pre-0.2.7 iam.Roles form and view templates" do
    with_db do |db|
      restore_seeded_baseline(db)
      ids = ["iam.Roles.form", "iam.Roles.view"]
      ids.each do |view_id|
        old = old_view_content(view_id)
        stage_view_content(db, view_id, old)
        stage_seed_create_content(db, view_id, old)
        drop_seed_ledger(db, view_id)
      end

      report = Facet::Doctype::Seed.seed(db)

      ids.each do |view_id|
        canonical(seed_view_row_content(db, view_id)).should eq(canonical(seed_view_content(view_id)))
        seed_ledger_hash(db, view_id).should eq(seed_view_hash(view_id))
        report.documents_updated.should contain("core.DocumentView##{view_id}")
      end
    end
  end

  it "keeps a user edit when the ledger records the current seed" do
    with_db do |db|
      restore_seeded_baseline(db)
      view_id = "iam.Account.view"
      customized = old_view_content(view_id)
      stage_view_content(db, view_id, customized)

      report = Facet::Doctype::Seed.seed(db)

      canonical(seed_view_row_content(db, view_id)).should eq(canonical(customized))
      report.empty?.should be_true
    end
  end

  it "keeps and reports once a row with no ledger and no seed create mutation, then replaces it after a seed change" do
    with_db do |db|
      restore_seeded_baseline(db)
      view_id = "iam.Account.form"
      old = old_view_content(view_id)
      stage_view_content(db, view_id, old)
      drop_seed_ledger(db, view_id)
      drop_seed_create_mutation(db, view_id)

      first = Facet::Doctype::Seed.seed(db)
      canonical(seed_view_row_content(db, view_id)).should eq(canonical(old))
      seed_ledger_hash(db, view_id).should eq(seed_view_hash(view_id))
      first.documents_kept.should eq(["core.DocumentView##{view_id}"])
      first.documents_updated.should be_empty

      # The adopted baseline makes the next reconcile a no-op.
      second = Facet::Doctype::Seed.seed(db)
      second.empty?.should be_true

      # A later release changes the seed: the adopted baseline no longer
      # matches, so the row is replaced.
      set_seed_ledger_hash(db, view_id, Facet::Util::CanonicalJson.sha256(old))
      third = Facet::Doctype::Seed.seed(db)
      canonical(seed_view_row_content(db, view_id)).should eq(canonical(seed_view_content(view_id)))
      seed_ledger_hash(db, view_id).should eq(seed_view_hash(view_id))
      third.documents_updated.should eq(["core.DocumentView##{view_id}"])
    end
  end

  it "records an unledgered row with no seed create mutation when its content already equals the seed" do
    with_db do |db|
      restore_seeded_baseline(db)
      view_id = "iam.Account.form"
      drop_seed_ledger(db, view_id)
      drop_seed_create_mutation(db, view_id)

      report = Facet::Doctype::Seed.seed(db)

      report.empty?.should be_true
      seed_ledger_hash(db, view_id).should eq(seed_view_hash(view_id))
    end
  end

  it "isolates a failing replace and retries it on the next run" do
    with_db do |db|
      restore_seeded_baseline(db)
      failing_id = "iam.Account.view"
      repaired_id = "iam.Account.form"
      old_failing = old_view_content(failing_id)
      old_repaired = old_view_content(repaired_id)

      [failing_id, repaired_id].each do |view_id|
        old = view_id == failing_id ? old_failing : old_repaired
        stage_view_content(db, view_id, old)
        stage_seed_create_content(db, view_id, old)
        drop_seed_ledger(db, view_id)
      end
      set_seed_ledger_hash(db, repaired_id, Facet::Util::CanonicalJson.sha256(old_repaired))

      # An out-of-band view with the same parent and kind makes the DocumentView
      # update hook refuse the replace of `iam.Account.view` only.
      db.exec(
        "INSERT INTO projections (domain, doc_type, id, content, meta, state, updated_at, created_at) " \
        "VALUES ('core', 'DocumentView', 'zzz.duplicate', $1::jsonb, '{}'::jsonb, 'zzz.duplicate', now(), now())",
        %({"parent_doctype":"iam.Account","kind":"view","template":{"type":"col","children":[]}}),
      )

      first = Facet::Doctype::Seed.seed(db)

      first.documents_failed.should eq(["core.DocumentView##{failing_id}"])
      first.documents_updated.should eq(["core.DocumentView##{repaired_id}"])
      canonical(seed_view_row_content(db, failing_id)).should eq(canonical(old_failing))
      seed_ledger_hash(db, failing_id).should be_nil
      canonical(seed_view_row_content(db, repaired_id)).should eq(canonical(seed_view_content(repaired_id)))

      # The retry succeeds once the obstacle is gone.
      db.exec("DELETE FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' AND id = 'zzz.duplicate'")
      second = Facet::Doctype::Seed.seed(db)
      second.documents_updated.should eq(["core.DocumentView##{failing_id}"])
      canonical(seed_view_row_content(db, failing_id)).should eq(canonical(seed_view_content(failing_id)))
      seed_ledger_hash(db, failing_id).should eq(seed_view_hash(failing_id))
    end
  end

  it "reconciles a restored tombstone on the next boot" do
    with_db do |db|
      restore_seeded_baseline(db)
      view_id = "iam.Account.view"
      old = old_view_content(view_id)
      # Stage the old content through the pipeline so the update mutation is
      # the pre-delete state the delete rollback replays.
      staged = Facet::Document::Update.call(
        db, "core", "DocumentView", view_id, old.to_json, Facet::RBAC::AuthContext.system,
      )
      staged.should be_a(Facet::Document::Update::Result)
      set_seed_ledger_hash(db, view_id, Facet::Util::CanonicalJson.sha256(old))

      deleted = Facet::Document::Delete.call(db, "core", "DocumentView", view_id, Facet::RBAC::AuthContext.system)
      deleted.should be_a(Facet::Document::Delete::Result)
      delete_mutation_id = deleted.as(Facet::Document::Delete::Result).mutation_id

      # While tombstoned the reconcile leaves the row and the ledger alone.
      while_deleted = Facet::Doctype::Seed.seed(db)
      while_deleted.empty?.should be_true
      Facet::Util::Projections.exists?(db, "core", "DocumentView", view_id).should be_false
      seed_ledger_hash(db, view_id).should eq(Facet::Util::CanonicalJson.sha256(old))

      # The rollback restores the row; the next reconcile replaces it.
      rolled = Facet::Audit::Rollback.call(db, delete_mutation_id, Facet::RBAC::AuthContext.system)
      rolled.should be_a(Facet::Audit::Rollback::Result)

      report = Facet::Doctype::Seed.seed(db)
      canonical(seed_view_row_content(db, view_id)).should eq(canonical(seed_view_content(view_id)))
      seed_ledger_hash(db, view_id).should eq(seed_view_hash(view_id))
      report.documents_updated.should eq(["core.DocumentView##{view_id}"])
    end
  end

  it "repairs a stale row when its directory is opted in later" do
    with_db do |db|
      restore_seeded_baseline(db)
      view_id = "iam.Account.form"
      old = old_view_content(view_id)
      stage_view_content(db, view_id, old)
      stage_seed_create_content(db, view_id, old)
      drop_seed_ledger(db, view_id)

      previous = Facet::Doctype::Seed.replace_seed_documents
      Facet::Doctype::Seed.replace_seed_documents = [] of String
      begin
        not_opted = Facet::Doctype::Seed.seed(db)
        canonical(seed_view_row_content(db, view_id)).should eq(canonical(old))
        seed_ledger_hash(db, view_id).should be_nil
        not_opted.documents_updated.should be_empty
      ensure
        Facet::Doctype::Seed.replace_seed_documents = previous
      end

      report = Facet::Doctype::Seed.seed(db)
      canonical(seed_view_row_content(db, view_id)).should eq(canonical(seed_view_content(view_id)))
      seed_ledger_hash(db, view_id).should eq(seed_view_hash(view_id))
      report.documents_updated.should eq(["core.DocumentView##{view_id}"])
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
