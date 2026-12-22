# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/domain"
require "../../src/doctype"
require "../../src/doctype/check"
require "../../src/document"
require "../../src/index/retry_cli"
require "../../src/rbac"
require "../../src/replication"
require "../../src/mutation/json_diff"
require "../replication/validator_spec" # brings this spec's describe blocks

# ── Helpers ─────────────────────────────────────────────────────────────────

private def draft_dispose_lock_waiting?(db : DB::Connection, app_name : String) : Bool
  db.query_one(
    "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() " \
    "AND application_name = $1 AND wait_event_type = 'Lock'",
    app_name, as: Int64) > 0
end

private def draft_dispose_lock_wait(
  db : DB::Connection,
  app_name : String,
  done : Channel(String),
  description : String,
) : Nil
  deadline = Time.utc + 10.seconds
  loop do
    return if draft_dispose_lock_waiting?(db, app_name)
    select
    when outcome = done.receive
      raise "#{description}: worker finished before its lock wait: #{outcome}"
    when timeout 10.milliseconds
    end
    raise "Timed out waiting for #{description}" if Time.utc >= deadline
  end
end

private def draft_dispose_lock_receive(done : Channel(String), description : String) : String
  select
  when outcome = done.receive
    outcome
  when timeout 20.seconds
    raise "Timed out waiting for #{description}"
  end
end

# Re-registers a seed doctype definition (`core.Domain`, `core.CollectionView`,
# …). The global TRUNCATE before each example wipes the seeded `core.DocType`
# projections, so any spec that exercises `Document::Update.call` on such a
# doctype must re-create the definition first.
def seed_core_doctype(db, name)
  defn_path = File.join(__DIR__, "..", "..", "data", "seeds", "core.#{name}", "definition.yml")
  yaml = YAML.parse(File.read(defn_path))
  json_any = Facet::Doctype::YamlHelper.to_json_any(yaml)
  defn = Facet::Doctype::DoctypeDefinition.from_json(json_any)
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: "core.#{name}",
    content: defn.to_json,
    actioner_id: "system",
  )
  Facet::Doctype::DefinitionStore.invalidate("core.#{name}")
end

def seed_core_domain_doctype(db)
  seed_core_doctype(db, "Domain")
end

# Creates a draft domain via the Draft module and returns its name.
def create_draft_domain(db, content = "{}")
  result = Facet::Domain::Draft.create(
    db, content,
    "system:test",
  )
  result.should be_a(Facet::Domain::Draft::Result)
  result.as(Facet::Domain::Draft::Result).projection.id
end

# Persists a doctype definition under the given draft domain by writing
# directly to core.DocType — bypasses Doctype::Create's domain-name regex
# (which rejects the `_` prefix) the same way Domain::Copy does.
#
# `extra` is an optional raw JSON fragment merged into the definition root
# (e.g. `%("children": {...})` or `%("member_of": "Parent")`).
def create_doctype_in_domain(db, domain, doctype, fields = nil, extra = nil)
  content = if fields
              %({"doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1, "search": "{{ display_name }}", "fields": #{fields}#{extra ? ", " + extra : ""}})
            else
              %({"doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1, "search": "{{ display_name }}", "fields": {}#{extra ? ", " + extra : ""}})
            end
  doc_id = "#{domain}.#{doctype}"
  mut = Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: doc_id,
    content: content,
    actioner_id: "system:test",
  )
  {mut, doc_id}
end

# Creates a document under the (draft) domain + doctype.
def create_doc(db, domain, doctype, content = "{}")
  doc_id = Facet::Util::ScriptHelpers.ulid
  Facet::Mutation::Client.create(
    db, domain, doctype,
    doc_id: doc_id,
    content: content,
    actioner_id: "system:test",
  )
  doc_id
end

# Creates a `core.DocumentView` child of the qualified doctype id
# (e.g. `"_draftX.Widget"`). The parent link lives on `meta.parent_id`;
# `content.parent_doctype` mirrors it.
def create_document_view(db, doctype_id, kind = "table")
  Facet::Mutation::Client.create(
    db, "core", "DocumentView",
    content: %({"parent_doctype": "#{doctype_id}", "kind": "#{kind}", "template": {}}),
    meta: %({"parent_id": "#{doctype_id}"}),
    actioner_id: "system:test",
  )
end

# Creates a `core.DocumentView` child of the qualified doctype id with a
# caller-supplied `template` (raw JSON). Used to prove that publish relinks
# the `doctype` a `relation` node names inside the template.
def create_document_view_with_template(db, doctype_id, kind, template_json)
  Facet::Mutation::Client.create(
    db, "core", "DocumentView",
    content: %({"parent_doctype": "#{doctype_id}", "kind": "#{kind}", "template": #{template_json}}),
    meta: %({"parent_id": "#{doctype_id}"}),
    actioner_id: "system:test",
  )
end

# Returns the live `core.DocumentView` rows of the qualified doctype id,
# keyed by `kind` → parsed template.
def fetch_document_views_by_kind(db, doctype_id)
  db.query_all(
    "SELECT content->>'kind', content->'template' FROM projections " \
    "WHERE domain = 'core' AND doc_type = 'DocumentView' " \
    "AND meta->>'parent_id' = $1 AND deleted_at IS NULL",
    doctype_id,
  ) do |rs|
    {rs.read(String), rs.read(JSON::Any)}
  end.to_h
end

# Creates a `core.CollectionView` child of the qualified doctype id and
# returns its projection id. `owner_id` omitted → general (shared) view; set
# → personal view. `config` is the optional raw `config` JSON fragment.
def create_collection_view(db, doctype_id, owner_id = nil, config = nil)
  body = {"name" => JSON::Any.new("v-#{unique_suffix}"), "surface" => JSON::Any.new("table")}
  body["owner_id"] = JSON::Any.new(owner_id) if owner_id
  body["config"] = JSON.parse(config) if config
  Facet::Mutation::Client.create(
    db, "core", "CollectionView",
    content: JSON::Any.new(body).to_json,
    meta: %({"parent_id": "#{doctype_id}"}),
    actioner_id: "system:test",
  )
  # `Mutation::Client.create` returns the mutation ULID, not the document id —
  # read the freshly created row back.
  db.query_one(
    "SELECT id FROM projections WHERE domain = 'core' AND doc_type = 'CollectionView' " \
    "AND meta->>'parent_id' = $1 AND deleted_at IS NULL ORDER BY id DESC LIMIT 1",
    doctype_id,
    as: String,
  )
end

# Seeds one `doctype_indexes` tracking row for the domain and returns the
# number of tracking rows for the domain afterwards.
def seed_doctype_index_row(db, domain)
  db.exec(
    "INSERT INTO doctype_indexes (domain, doc_type, field_name, index_type, index_name) VALUES ($1, 'Widget', 'name', 'btree', 'idx-#{unique_suffix}')",
    domain,
  )
end

# Seeds a live domain (with one doctype + one document) and a draft derived
# from it via `Draft.create_from`, then overwrites the draft's doctype
# definition with the caller's shape. Returns the draft name.
#
# `live_fields` is the live doctype's fields. `draft_fields` / `draft_version` /
# `draft_migrations` / `draft_script` shape the draft's doctype definition
# relative to the live one (defaults: same fields, same version, no migrations).
def seed_live_and_draft(
  db,
  live_fields = %({"name": {"type": "string"}}),
  draft_fields = nil,
  draft_version = 1,
  draft_migrations = nil,
  draft_script = nil,
)
  draft_fields = draft_fields || live_fields

  ensure_domain(db, "orders")
  create_doctype_in_domain(db, "orders", "Widget", live_fields)
  create_doc(db, "orders", "Widget", %({"name": "alice"}))

  draft_result = Facet::Domain::Draft.create_from(db, "orders", "user-1")
  draft_result.should be_a(Facet::Domain::Draft::Result)
  draft = draft_result.as(Facet::Domain::Draft::Result).projection.id

  # Overwrite the draft's Widget definition with the caller's shape.
  content = JSON.build do |j|
    j.object do
      j.field "doctype", "Widget"
      j.field "domain", draft
      j.field "schema_version", draft_version
      j.field "search", "{{ display_name }}"
      j.field "fields", JSON.parse(draft_fields)
      if draft_migrations
        j.field "migrations", JSON.parse(draft_migrations)
      end
      if draft_script
        j.field "script", draft_script
      end
    end
  end
  Facet::Mutation::Client.update(
    db, "core", "DocType", "#{draft}.Widget",
    diff_json: Facet::Mutation::JsonDiff.diff(
      Facet::Mutation::Client.fetch_content(db, "core", "DocType", "#{draft}.Widget"),
      JSON.parse(content),
    ).to_json,
    actioner_id: "system:test",
  )
  Facet::Doctype::DefinitionStore.invalidate("#{draft}.Widget")
  draft
end

# Builds `core.Domain` content carrying one event hook. Every caller sets
# the hook's source domain to the publish target, so the grant-ticket scan
# sees a same-domain edge and files nothing.
private def domain_hooks_content(source_domain : String, hook_id = "notify-credit") : String
  %({"hooks": [{"id": "#{hook_id}", "kind": "event", "script": "local export = {}\\nfunction export.on_event(ctx) end\\nreturn export", "source": {"domain": "#{source_domain}"}}]})
end

module Facet::Domain
  describe Draft do
    describe ".create" do
      it "creates a draft core.Domain document with draft=true and a _ prefixed name" do
        with_db do |db|
          result = Draft.create(db, %({"description": "test draft"}), "user-1")

          result.should be_a(Draft::Result)
          res = result.as(Draft::Result)

          res.projection.id.should start_with("_")
          res.projection.content["draft"].raw.should be_true
          res.projection.content["description"].as_s.should eq("test draft")
        end
      end

      it "overwrites any draft field on the input body and forces draft=true" do
        with_db do |db|
          # Caller tries to escape draft mode by passing draft: false —
          # the system must force it to true.
          result = Draft.create(db, %({"draft": false}), "user-1")
          res = result.as(Draft::Result)
          res.projection.content["draft"].raw.should be_true
        end
      end

      it "overwrites any id/domain field on the input body" do
        with_db do |db|
          # Caller tries to pick their own name — must be ignored.
          result = Draft.create(db, %({"id": "evil", "domain": "evil"}), "user-1")
          res = result.as(Draft::Result)
          res.projection.id.should start_with("_")
          res.projection.id.should_not eq("evil")
        end
      end

      it "rejects an invalid JSON body" do
        with_db do |db|
          result = Draft.create(db, "not json", "user-1")
          result.should be_a(Facet::ServiceError)
          (result.as(Facet::ServiceError)).status.should eq(422)
        end
      end

      # B-307: the draft door writes through `Mutation::Client` directly,
      # so the `name` content field must be checked here — a value the
      # update door would reject must not land on the draft.
      it "rejects a name that fails the core.Domain pattern (B-307)" do
        with_db do |db|
          seed_core_domain_doctype(db)

          result = Draft.create(db, %({"name": "Bad Name!"}), "user-1")
          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          details = err.details.not_nil!
          details.any? { |e| e.field == "name" && e.code == "invalid_format" }.should be_true
        end
      end

      it "rejects a name that is not a string (B-307)" do
        with_db do |db|
          seed_core_domain_doctype(db)

          result = Draft.create(db, %({"name": 42}), "user-1")
          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.details.not_nil!.any? { |e| e.field == "name" }.should be_true
        end
      end

      it "accepts a name that satisfies the core.Domain pattern (B-307)" do
        with_db do |db|
          seed_core_domain_doctype(db)

          result = Draft.create(db, %({"name": "orders-2"}), "user-1")
          result.should be_a(Draft::Result)
          result.as(Draft::Result).projection.content["name"].as_s.should eq("orders-2")
        end
      end

      it "accepts a label next to the name (B-307)" do
        with_db do |db|
          seed_core_domain_doctype(db)

          result = Draft.create(db, %({"name": "orders-2", "label": "Orders"}), "user-1")
          result.should be_a(Draft::Result)
          res = result.as(Draft::Result)
          res.projection.content["name"].as_s.should eq("orders-2")
          res.projection.content["label"].as_s.should eq("Orders")
        end
      end

      it "rejects a label that is not a string (B-307)" do
        with_db do |db|
          seed_core_domain_doctype(db)

          result = Draft.create(db, %({"label": 42}), "user-1")
          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.details.not_nil!.any? { |e| e.field == "label" }.should be_true
        end
      end

      it "rejects a label longer than the definition's max (B-307)" do
        with_db do |db|
          seed_core_domain_doctype(db)

          result = Draft.create(db, %({"label": "#{"x" * 65}"}), "user-1")
          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.details.not_nil!.any? { |e| e.field == "label" }.should be_true
        end
      end
    end

    describe ".create_from" do
      it "copies a live domain's structure into a new draft with source_domain provenance" do
        with_db do |_db|
          Facet::Database.with_transaction do |txn|
            # Source live domain with a doctype + document data.
            ensure_domain(txn, "hr")
            create_doctype_in_domain(txn, "hr", "Employee", %({"name": {"type": "string"}}))
            create_doc(txn, "hr", "Employee", %({"name": "alice"}))

            result = Draft.create_from(txn, "hr", "user-1")

            result.should be_a(Draft::Result)
            res = result.as(Draft::Result)

            # New draft has a _-prefixed name, draft=true, source_domain provenance.
            res.projection.id.should start_with("_")
            res.projection.content["draft"].raw.should be_true
            res.projection.content["source_domain"].as_s.should eq("hr")
          end
        end
      end

      it "copies the doctype definitions but not the document data" do
        draft_name = uninitialized String
        with_db do |db|
          Facet::Database.with_transaction do |txn|
            ensure_domain(txn, "hr")
            create_doctype_in_domain(txn, "hr", "Employee", %({"name": {"type": "string"}}))
            create_doc(txn, "hr", "Employee", %({"name": "alice"}))
            create_doc(txn, "hr", "Employee", %({"name": "bob"}))

            result = Draft.create_from(txn, "hr", "user-1").as(Draft::Result)
            draft_name = result.projection.id
          end

          # Doctype definition copied under the draft domain.
          draft_def = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "#{draft_name}.Employee")
          draft_def.content["domain"].as_s.should eq(draft_name)
          draft_def.content["doctype"].as_s.should eq("Employee")

          # No document data copied — zero Employee documents under the draft.
          count = db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = $1 AND doc_type = 'Employee'",
            draft_name, as: Int64)
          count.should eq(0)
        end
      end

      it "copies the doctype's DocumentView children into the draft" do
        draft_name = uninitialized String
        with_db do |db|
          # Re-seed core doctypes (core.DocType, core.DocumentView, core.Domain)
          # so DefinitionStore can resolve core.DocType's children → DocumentView.
          restore_seeded_baseline(db)
          Facet::Doctype::DefinitionStore.cache.clear

          Facet::Database.with_transaction do |txn|
            ensure_domain(txn, "hr")
            create_doctype_in_domain(txn, "hr", "Employee", %({"name": {"type": "string"}}))

            # Create two DocumentViews under hr.Employee.
            ["view", "form"].each do |kind|
              body = %({"parent_doctype": "hr.Employee", "kind": "#{kind}"})
              meta = %({"parent_id": "hr.Employee"})
              Facet::Mutation::Client.create(
                txn, "core", "DocumentView",
                content: body, meta: meta, actioner_id: "system:test",
              )
            end

            result = Draft.create_from(txn, "hr", "user-1").as(Draft::Result)
            draft_name = result.projection.id
          end

          # Doctype definition copied.
          draft_def = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "#{draft_name}.Employee")
          draft_def.content["domain"].as_s.should eq(draft_name)

          # Two DocumentViews copied, parent_doctype rewritten to the draft.
          views = db.query_all(
            "SELECT content->>'parent_doctype', content->>'kind' FROM projections " \
            "WHERE domain = 'core' AND doc_type = 'DocumentView' AND meta->>'parent_id' = $1 AND deleted_at IS NULL",
            "#{draft_name}.Employee",
          ) do |rs|
            {rs.read(String), rs.read(String)}
          end
          views.size.should eq(2)
          kinds = views.map(&.[1]).sort!
          kinds.should eq(["form", "view"])
          views.each { |(pd, _)| pd.should eq("#{draft_name}.Employee") }
        end
      end

      it "preserves the source live domain untouched" do
        with_db do |db|
          Facet::Database.with_transaction do |txn|
            ensure_domain(txn, "hr")
            create_doctype_in_domain(txn, "hr", "Employee", %({"name": {"type": "string"}}))
            create_doc(txn, "hr", "Employee", %({"name": "alice"}))

            Draft.create_from(txn, "hr", "user-1").as(Draft::Result)
          end

          # Source domain document still live, no draft flag, no source_domain.
          hr = Facet::Mutation::Client.fetch_projection(db, "core", "Domain", "hr")
          hr.content["draft"]?.should be_nil
          hr.content["source_domain"]?.should be_nil

          # Source doctype + data intact.
          count = db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'hr' AND doc_type = 'Employee'",
            as: Int64,
          )
          count.should eq(1)
        end
      end

      it "rejects with 409 if a draft already exists for the source domain" do
        with_db do |_db|
          Facet::Database.with_transaction do |txn|
            ensure_domain(txn, "hr")
            create_doctype_in_domain(txn, "hr", "Employee", %({"name": {"type": "string"}}))

            Draft.create_from(txn, "hr", "user-1").should be_a(Draft::Result)

            second = Draft.create_from(txn, "hr", "user-1")
            second.should be_a(Facet::ServiceError)
            err = second.as(Facet::ServiceError)
            err.status.should eq(409)
            err.message.should contain("already exists")
          end
        end
      end

      it "rejects with 422 if the source does not exist" do
        with_db do |db|
          result = Draft.create_from(db, "_ghost", "user-1")
          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.message.should contain("not found")
        end
      end

      it "rejects with 422 if the source is itself a draft" do
        with_db do |_db|
          Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn)
            create_doctype_in_domain(txn, draft, "Widget", %({"name": {"type": "string"}}))

            result = Draft.create_from(txn, draft, "user-1")
            result.should be_a(Facet::ServiceError)
            err = result.as(Facet::ServiceError)
            err.status.should eq(422)
            err.message.should contain("Cannot draft from a draft")
          end
        end
      end

      it "allows drafts from different source domains simultaneously" do
        with_db do |_db|
          Facet::Database.with_transaction do |txn|
            ensure_domain(txn, "hr")
            ensure_domain(txn, "crm")
            create_doctype_in_domain(txn, "hr", "Employee", %({"name": {"type": "string"}}))
            create_doctype_in_domain(txn, "crm", "Company", %({"name": {"type": "string"}}))

            r1 = Draft.create_from(txn, "hr", "user-1").as(Draft::Result)
            r2 = Draft.create_from(txn, "crm", "user-1").as(Draft::Result)

            r1.projection.content["source_domain"].as_s.should eq("hr")
            r2.projection.content["source_domain"].as_s.should eq("crm")
            r1.projection.id.should_not eq(r2.projection.id)
          end
        end
      end
    end
  end

  describe Scratch do
    describe ".drop" do
      it "soft-deletes a draft domain's projections and preserves the mutation log" do
        with_db do |db|
          draft = create_draft_domain(db)

          # Seed a doctype definition + a document under the draft.
          create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))
          create_doc(db, draft, "Widget", %({"name": "w"}))

          # Sanity: rows exist before drop.
          db.query_one("SELECT COUNT(*) FROM projections WHERE domain = $1", draft, as: Int64).should eq(1)
          Facet::Database.with_transaction do |txn|
            # core.DocType + core.Domain rows live under core, not the draft name.
            txn.query_one(
              "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND content->>'domain' = $1",
              draft, as: Int64).should eq(1)
          end

          Scratch.drop(db, draft)

          # Draft's own projections soft-deleted (deleted_at set).
          db.query_one("SELECT COUNT(*) FROM projections WHERE domain = $1 AND deleted_at IS NULL", draft, as: Int64).should eq(0)
          db.query_one("SELECT COUNT(*) FROM projections WHERE domain = $1 AND deleted_at IS NOT NULL", draft, as: Int64).should eq(1)

          # Mutation log is preserved — the append-only contract is intact.
          db.query_one("SELECT COUNT(*) FROM mutations WHERE domain = $1", draft, as: Int64).should_not eq(0)

          # Draft's core.DocType definition rows soft-deleted.
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND content->>'domain' = $1 AND deleted_at IS NULL",
            draft, as: Int64).should eq(0)

          # Draft's own core.Domain document soft-deleted.
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = $1 AND deleted_at IS NULL",
            draft, as: Int64).should eq(0)
        end
      end

      it "tombstones the draft's view rows (orphaned-view leak fix)" do
        with_db do |db|
          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))
          create_document_view(db, "#{draft}.Widget")
          create_collection_view(db, "#{draft}.Widget")
          create_collection_view(db, "#{draft}.Widget", owner_id: "user-1")

          # Sanity: three live view rows under core before the drop.
          db.query_one(
            <<-SQL, draft, as: Int64
              SELECT COUNT(*) FROM projections
              WHERE domain = 'core'
                AND doc_type IN ('DocumentView', 'CollectionView')
                AND deleted_at IS NULL
                AND split_part(meta->>'parent_id', '.', 1) = $1
            SQL
          ).should eq(3)

          Scratch.drop(db, draft)

          # Every view row of the draft's doctypes is tombstoned —
          # DocumentView, general CollectionView, and personal
          # CollectionView alike (the draft is disposed wholesale).
          db.query_one(
            <<-SQL, draft, as: Int64
              SELECT COUNT(*) FROM projections
              WHERE domain = 'core'
                AND doc_type IN ('DocumentView', 'CollectionView')
                AND deleted_at IS NULL
                AND split_part(meta->>'parent_id', '.', 1) = $1
            SQL
          ).should eq(0)
        end
      end

      it "refuses to drop a non-draft domain (fail-closed)" do
        with_db do |db|
          # `hr` is a live domain (no draft flag, or draft != true).
          ensure_domain(db, "hr")

          expect_raises(Scratch::Error, /not a draft/) do
            Scratch.drop(db, "hr")
          end

          # Live domain's projection must still exist.
          exists = db.query_one?(
            "SELECT 1 FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = 'hr'",
            as: Int32,
          )
          exists.should_not be_nil
        end
      end

      it "refuses to drop a missing domain" do
        with_db do |db|
          expect_raises(Scratch::Error, /not a draft/) do
            Scratch.drop(db, "_nonexistent")
          end
        end
      end

      it "cleans artifact provenance for the domain but leaves artifacts rows" do
        with_db do |db|
          draft = create_draft_domain(db)

          # Seed an artifact + owner + reference row scoped to the draft.
          artifact_id = "art-drop-#{unique_suffix}"
          db.exec(
            "INSERT INTO artifacts (id, filename, mime_type, size, signature_sha256, path) VALUES ($1, 'a.txt', 'text/plain', 4, 'sha', 'sha/#{artifact_id}')",
            artifact_id,
          )
          db.exec(
            "INSERT INTO artifact_owners (id, artifact_id, domain, doc_type, doc_id, field_path, created_by) VALUES ($1, $2, $3, 'Asset', 'doc-1', 'file', 'sys')",
            "owner-#{artifact_id}", artifact_id, draft,
          )
          db.exec(
            "INSERT INTO artifact_references (artifact_id, domain, resource_id, resource_field) VALUES ($1, $2, 'doc-1', 'file')",
            artifact_id, draft,
          )

          Scratch.drop(db, draft)

          # Provenance rows for the domain are gone; artifacts rows remain
          # (they fall out on the next prune, which is join-derived).
          db.query_one("SELECT COUNT(*) FROM artifact_owners WHERE domain = $1", draft, as: Int64).should eq(0)
          db.query_one("SELECT COUNT(*) FROM artifact_references WHERE domain = $1", draft, as: Int64).should eq(0)
          db.query_one("SELECT COUNT(*) FROM artifacts WHERE id = $1", artifact_id, as: Int64).should eq(1)
        end
      end
    end

    describe ".dispose_definitions!" do
      it "removes the definition surface and keeps data rows, personal views, and provenance" do
        with_db do |db|
          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))
          create_doc(db, draft, "Widget", %({"name": "w"}))
          create_document_view(db, "#{draft}.Widget")
          create_collection_view(db, "#{draft}.Widget")
          create_collection_view(db, "#{draft}.Widget", owner_id: "user-1")
          seed_doctype_index_row(db, draft)

          # Seed a provenance row scoped to the domain.
          artifact_id = "art-disp-#{unique_suffix}"
          db.exec(
            "INSERT INTO artifacts (id, filename, mime_type, size, signature_sha256, path) VALUES ($1, 'a.txt', 'text/plain', 4, 'sha', 'sha/#{artifact_id}')",
            artifact_id,
          )
          db.exec(
            "INSERT INTO artifact_owners (id, artifact_id, domain, doc_type, doc_id, field_path, created_by) VALUES ($1, $2, $3, 'Asset', 'doc-1', 'file', 'sys')",
            "owner-#{artifact_id}", artifact_id, draft,
          )

          Scratch.dispose_definitions!(db, draft)

          # core.DocType definition rows tombstoned.
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND content->>'domain' = $1 AND deleted_at IS NULL",
            draft, as: Int64).should eq(0)

          # core.Domain row tombstoned.
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = $1 AND deleted_at IS NULL",
            draft, as: Int64).should eq(0)

          # DocumentView + general CollectionView tombstoned.
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' AND deleted_at IS NULL",
            as: Int64,
          ).should eq(0)
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'CollectionView' AND deleted_at IS NULL AND content->>'owner_id' IS NULL",
            as: Int64,
          ).should eq(0)

          # Personal (owner-bound) CollectionView kept — user data.
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'CollectionView' AND content->>'owner_id' = 'user-1' AND deleted_at IS NULL",
            as: Int64,
          ).should eq(1)

          # Data rows kept live.
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = $1 AND deleted_at IS NULL",
            draft, as: Int64).should eq(1)

          # doctype_indexes tracking rows hard-deleted.
          db.query_one(
            "SELECT COUNT(*) FROM doctype_indexes WHERE domain = $1",
            draft, as: Int64).should eq(0)

          # Artifact provenance kept.
          db.query_one(
            "SELECT COUNT(*) FROM artifact_owners WHERE domain = $1",
            draft, as: Int64).should eq(1)
        end
      end

      # The managed indexes are partial indexes on the shared `projections`
      # table, so deleting the `doctype_indexes` tracking rows alone leaves
      # the real indexes (and their field statistics objects) behind. Nothing
      # would ever drop them again — every write and query plan would keep
      # paying for a domain that no longer exists. This asserts the physical
      # DDL goes with the domain.
      it "drops the domain's physical indexes and statistics objects" do
        with_db do |db|
          draft = create_draft_domain(db)

          # A field with an equality capability plans to a btree index (plus
          # a statistics object), so `sync` creates real DDL on `projections`.
          defn = Facet::Doctype::DoctypeDefinition.new(
            doctype: "Widget", domain: draft,
            fields: {"code" => Facet::Doctype::FieldDefinition.new(
              type: Facet::Doctype::FieldType.parse("string"),
              filters: [Facet::Doctype::FilterCapability::Equality],
            )},
          )
          Facet::Index::Manager.sync(db, defn)

          index_name = Facet::Index::Naming.index_name(draft, "Widget", "code", "btree")
          stats_name = Facet::Index::Naming.statistics_name(draft, "Widget", "code")

          # Both the index and the statistics object exist before disposal.
          db.query_one(
            "SELECT COUNT(*) FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'projections' AND indexname = $1",
            index_name, as: Int64).should eq(1)
          db.query_one(
            "SELECT COUNT(*) FROM pg_statistic_ext WHERE stxname = $1",
            stats_name, as: Int64).should eq(1)

          Scratch.dispose_definitions!(db, draft)

          # Tracking rows, physical index, and statistics object all gone.
          db.query_one(
            "SELECT COUNT(*) FROM doctype_indexes WHERE domain = $1",
            draft, as: Int64).should eq(0)
          db.query_one(
            "SELECT COUNT(*) FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'projections' AND indexname = $1",
            index_name, as: Int64).should eq(0)
          db.query_one(
            "SELECT COUNT(*) FROM pg_statistic_ext WHERE stxname = $1",
            stats_name, as: Int64).should eq(0)
        end
      end

      # A failed deferred drop keeps a tracking row in error status. The
      # failed DDL unit rolls back to its savepoint, so the caller's
      # transaction stays usable (`25P02` protection).
      #
      # A second connection holds `ACCESS EXCLUSIVE` on `projections`, so the
      # `DROP INDEX` unit times out instead of waiting.
      it "records a failed deferred drop and keeps the caller's transaction usable" do
        with_db do |db|
          draft = create_draft_domain(db)
          defn = Facet::Doctype::DoctypeDefinition.new(
            doctype: "Widget", domain: draft,
            fields: {"code" => Facet::Doctype::FieldDefinition.new(
              type: Facet::Doctype::FieldType.parse("string"),
              filters: [Facet::Doctype::FilterCapability::Equality],
            )},
          )
          Facet::Index::Manager.sync(db, defn)

          blocker = db_open
          begin
            blocker.exec("BEGIN")
            blocker.exec("LOCK TABLE projections IN ACCESS EXCLUSIVE MODE")

            Facet::Database.with_transaction(db) do |txn|
              txn.exec("SET LOCAL statement_timeout = '100ms'")
              rows = Facet::Index::Manager.claim_domain_disposal(txn, draft)
              rows.size.should eq(1)
              Facet::Index::Manager.dispose_claimed_indexes(txn, rows, concurrent: false)

              # The transaction is still live: a follow-up statement answers
              # instead of raising `25P02`.
              txn.query_one("SELECT 1", as: Int32).should eq(1)
            end
          ensure
            blocker.exec("ROLLBACK")
            blocker.close
          end

          status = db.query_one(
            "SELECT status FROM doctype_indexes WHERE domain = $1 AND doc_type = 'Widget' AND field_name = 'code'",
            draft, as: String)
          status.should eq("error")
        end
      end

      # Teardown locks the Domain row first, then every DocType row, then
      # updates the views. View PATCH/DELETE lock the definition first, so
      # this order keeps the two paths in one lock order.
      it "locks the DocType definitions before it updates their views" do
        with_db do |db|
          draft = create_draft_domain(db)
          _, doctype_id = create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))
          create_document_view(db, doctype_id)
          view_id = db.query_one(
            "SELECT id FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' AND meta->>'parent_id' = $1",
            doctype_id, as: String)

          blocker_pool = db_open
          blocker = blocker_pool.checkout
          probe_pool = db_open
          probe = probe_pool.checkout
          done = Channel(String).new(1)
          app_name = "draft-dispose-#{unique_suffix(6)}"
          begin
            blocker.exec("BEGIN")
            blocker.query_one(
              "SELECT 1 FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1 FOR UPDATE",
              doctype_id, as: Int32).should eq(1)

            spawn do
              outcome = begin
                Facet::Database.with_db(:read_write) do |conn|
                  conn.exec("SELECT set_config('application_name', $1, false)", app_name)
                  Facet::Domain::Scratch.dispose_definitions!(conn, draft)
                end
                "ok"
              rescue ex
                "error #{ex.class}: #{ex.message}"
              end
              done.send(outcome)
            end
            draft_dispose_lock_wait(db, app_name, done, "the definition lock wait")

            # The view row is still free: teardown has not reached step 1
            # because the definition is held by another transaction.
            probe.exec("BEGIN")
            view_locked = begin
              probe.query_one(
                "SELECT 1 FROM projections WHERE id = $1 FOR UPDATE NOWAIT",
                view_id, as: Int32)
              false
            rescue PQ::PQError
              true
            end
            probe.exec("ROLLBACK")
            view_locked.should be_false

            blocker.exec("COMMIT")
            draft_dispose_lock_receive(done, "the teardown result").should eq("ok")
            db.query_one(
              "SELECT deleted_at IS NOT NULL FROM projections WHERE id = $1",
              view_id, as: Bool).should be_true
          ensure
            (blocker.exec("ROLLBACK") rescue nil)
            blocker.close
            blocker_pool.close
            (probe.exec("ROLLBACK") rescue nil)
            probe.close
            probe_pool.close
          end
        end
      end

      # The physical drops wait for the disposal transaction to commit, so
      # no Domain or DocType row lock is held while `DROP INDEX` waits for
      # `projections`.
      it "defers the physical index drop until the disposal transaction commits" do
        with_db do |db|
          draft = create_draft_domain(db)
          defn = Facet::Doctype::DoctypeDefinition.new(
            doctype: "Widget", domain: draft,
            fields: {"code" => Facet::Doctype::FieldDefinition.new(
              type: Facet::Doctype::FieldType.parse("string"),
              filters: [Facet::Doctype::FilterCapability::Equality],
            )},
          )
          Facet::Index::Manager.sync(db, defn)
          index_name = Facet::Index::Naming.index_name(draft, "Widget", "code", "btree")

          inside_present = 0_i64
          inside_status = ""
          Facet::Database.with_transaction(db) do |txn|
            Facet::Domain::Scratch.dispose_definitions!(txn, draft)
            inside_present = txn.query_one(
              "SELECT COUNT(*) FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'projections' AND indexname = $1",
              index_name, as: Int64)
            inside_status = txn.query_one(
              "SELECT status FROM doctype_indexes WHERE domain = $1",
              draft, as: String)
          end

          inside_present.should eq(1)
          inside_status.should eq("dropped")
          db.query_one(
            "SELECT COUNT(*) FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'projections' AND indexname = $1",
            index_name, as: Int64).should eq(0)
          db.query_one(
            "SELECT COUNT(*) FROM doctype_indexes WHERE domain = $1",
            draft, as: Int64).should eq(0)
        end
      end

      # A process crash or a failed deferred drop leaves a tracking row with
      # `disposal_pending` and the physical index still on disk. The retry
      # command finishes the drop and removes the tracking row.
      it "finishes a pending domain disposal through index:retry" do
        with_db do |db|
          draft = create_draft_domain(db)
          defn = Facet::Doctype::DoctypeDefinition.new(
            doctype: "Widget", domain: draft,
            fields: {"code" => Facet::Doctype::FieldDefinition.new(
              type: Facet::Doctype::FieldType.parse("string"),
              filters: [Facet::Doctype::FilterCapability::Equality],
            )},
          )
          Facet::Index::Manager.sync(db, defn)
          index_name = Facet::Index::Naming.index_name(draft, "Widget", "code", "btree")
          db.exec("DELETE FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1", "#{draft}.Widget")
          Facet::Doctype::DefinitionStore.invalidate("#{draft}.Widget")
          db.exec(
            "UPDATE doctype_indexes SET status = 'dropped', disposal_pending = true WHERE domain = $1",
            draft,
          )

          Facet::Index::RetryCLI.retry_all(db)

          db.query_one(
            "SELECT COUNT(*) FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'projections' AND indexname = $1",
            index_name, as: Int64).should eq(0)
          db.query_one(
            "SELECT COUNT(*) FROM doctype_indexes WHERE domain = $1",
            draft, as: Int64).should eq(0)
        end
      end

      # The dev watcher disposes and re-imports the same domain in one
      # transaction. The new definition owns the index key, so the deferred
      # disposal must keep the re-created tracking row and its physical index.
      it "keeps a definition re-created in the same transaction" do
        with_db do |db|
          draft = create_draft_domain(db)
          defn = Facet::Doctype::DoctypeDefinition.new(
            doctype: "Widget", domain: draft,
            fields: {"code" => Facet::Doctype::FieldDefinition.new(
              type: Facet::Doctype::FieldType.parse("string"),
              filters: [Facet::Doctype::FilterCapability::Equality],
            )},
          )
          Facet::Index::Manager.sync(db, defn)
          index_name = Facet::Index::Naming.index_name(draft, "Widget", "code", "btree")

          Facet::Database.with_transaction(db) do |txn|
            Facet::Domain::Scratch.dispose_definitions!(txn, draft)
            Facet::Index::Manager.sync(txn, defn)
          end

          db.query_one(
            "SELECT COUNT(*) FROM doctype_indexes WHERE domain = $1 AND status = 'active'",
            draft, as: Int64).should eq(1)
          db.query_one(
            "SELECT COUNT(*) FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'projections' AND indexname = $1",
            index_name, as: Int64).should eq(1)
        end
      end

      it "leaves view rows of other domains untouched" do
        with_db do |db|
          draft_a = create_draft_domain(db)
          draft_b = create_draft_domain(db)
          create_doctype_in_domain(db, draft_a, "Widget", %({"name": {"type": "string"}}))
          create_doctype_in_domain(db, draft_b, "Widget", %({"name": {"type": "string"}}))
          create_document_view(db, "#{draft_b}.Widget")

          Scratch.dispose_definitions!(db, draft_a)

          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' AND deleted_at IS NULL",
            as: Int64,
          ).should eq(1)
        end
      end
    end

    describe ".dispose!" do
      it "removes definitions, all views (incl. personal), data rows, and provenance" do
        with_db do |db|
          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))
          create_doc(db, draft, "Widget", %({"name": "w"}))
          create_document_view(db, "#{draft}.Widget")
          create_collection_view(db, "#{draft}.Widget")
          create_collection_view(db, "#{draft}.Widget", owner_id: "user-1")
          seed_doctype_index_row(db, draft)

          artifact_id = "art-full-#{unique_suffix}"
          db.exec(
            "INSERT INTO artifacts (id, filename, mime_type, size, signature_sha256, path) VALUES ($1, 'a.txt', 'text/plain', 4, 'sha', 'sha/#{artifact_id}')",
            artifact_id,
          )
          db.exec(
            "INSERT INTO artifact_owners (id, artifact_id, domain, doc_type, doc_id, field_path, created_by) VALUES ($1, $2, $3, 'Asset', 'doc-1', 'file', 'sys')",
            "owner-#{artifact_id}", artifact_id, draft,
          )
          db.exec(
            "INSERT INTO artifact_references (artifact_id, domain, resource_id, resource_field) VALUES ($1, $2, 'doc-1', 'file')",
            artifact_id, draft,
          )

          Scratch.dispose!(db, draft)

          # Definition surface gone.
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND content->>'domain' = $1 AND deleted_at IS NULL",
            draft, as: Int64).should eq(0)

          # Every view row gone — personal included.
          db.query_one(
            <<-SQL, draft, as: Int64
              SELECT COUNT(*) FROM projections
              WHERE domain = 'core'
                AND doc_type IN ('DocumentView', 'CollectionView')
                AND deleted_at IS NULL
                AND split_part(meta->>'parent_id', '.', 1) = $1
            SQL
          ).should eq(0)

          # Data rows tombstoned.
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = $1 AND deleted_at IS NULL",
            draft, as: Int64).should eq(0)

          # Provenance gone; artifacts row remains.
          db.query_one("SELECT COUNT(*) FROM artifact_owners WHERE domain = $1", draft, as: Int64).should eq(0)
          db.query_one("SELECT COUNT(*) FROM artifact_references WHERE domain = $1", draft, as: Int64).should eq(0)
          db.query_one("SELECT COUNT(*) FROM artifacts WHERE id = $1", artifact_id, as: Int64).should eq(1)
        end
      end

      it "marks swept tombstones with the unpruned payload marker" do
        with_db do |db|
          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))
          doc_id = create_doc(db, draft, "Widget", %({"name": "w"}))

          Scratch.dispose!(db, draft)

          marker = db.query_one(
            "SELECT meta->>'payload_pruned' FROM projections " \
            "WHERE domain = $1 AND doc_type = 'Widget' AND id = $2",
            draft, doc_id, as: String?)
          marker.should eq("false")
        end
      end

      it "locks the data rows before it tombstones the definitions" do
        with_db do |db|
          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))
          doc_id = create_doc(db, draft, "Widget", %({"name": "w"}))
          doctype_id = "#{draft}.Widget"

          blocker_pool = db_open
          blocker = blocker_pool.checkout
          probe_pool = db_open
          probe = probe_pool.checkout
          done = Channel(String).new(1)
          app_name = "draft-dispose-data-#{unique_suffix(6)}"
          begin
            blocker.exec("BEGIN")
            blocker.query_one(
              "SELECT 1 FROM projections WHERE id = $1 FOR UPDATE",
              doc_id, as: Int32).should eq(1)

            spawn do
              outcome = begin
                Facet::Database.with_db(:read_write) do |conn|
                  conn.exec("SELECT set_config('application_name', $1, false)", app_name)
                  Facet::Domain::Scratch.dispose!(conn, draft)
                end
                "ok"
              rescue ex
                "error #{ex.class}: #{ex.message}"
              end
              done.send(outcome)
            end
            draft_dispose_lock_wait(db, app_name, done, "the data lock wait")

            # Definitions are still live and free: the disposal lock set has
            # not reached them while the data row is held.
            probe.exec("BEGIN")
            doctype_locked = begin
              probe.query_one(
                "SELECT 1 FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1 FOR UPDATE NOWAIT",
                doctype_id, as: Int32)
              false
            rescue PQ::PQError
              true
            end
            probe.exec("ROLLBACK")
            doctype_locked.should be_false
            db.query_one(
              "SELECT deleted_at IS NOT NULL FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1",
              doctype_id, as: Bool).should be_false

            blocker.exec("COMMIT")
            draft_dispose_lock_receive(done, "the full disposal result").should eq("ok")
            db.query_one("SELECT deleted_at IS NOT NULL FROM projections WHERE id = $1", doc_id, as: Bool).should be_true
            db.query_one(
              "SELECT deleted_at IS NOT NULL FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1",
              doctype_id, as: Bool).should be_true
          ensure
            (blocker.exec("ROLLBACK") rescue nil)
            blocker.close
            blocker_pool.close
            (probe.exec("ROLLBACK") rescue nil)
            probe.close
            probe_pool.close
          end
        end
      end

      it "locks a draft root before its child during full disposal" do
        with_db do |db|
          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))
          create_doctype_in_domain(
            db, draft, "WidgetItem", %({"name": {"type": "string"}}),
            %("aggregate_root": false, "member_of": "Widget"),
          )
          root_id = create_doc(db, draft, "Widget", %({"name": "root"}))
          child_id = Facet::Util::ScriptHelpers.ulid
          Facet::Mutation::Client.create(
            db, draft, "WidgetItem",
            doc_id: child_id,
            content: %({"name": "child"}),
            meta: %({"parent_id": #{root_id.to_json}}),
            actioner_id: "system:test",
          )

          blocker_pool = db_open
          blocker = blocker_pool.checkout
          probe_pool = db_open
          probe = probe_pool.checkout
          done = Channel(String).new(1)
          app_name = "draft-dispose-order-#{unique_suffix(6)}"
          begin
            blocker.exec("BEGIN")
            blocker.query_one(
              "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = 'Widget' AND id = $2 FOR UPDATE",
              draft, root_id, as: Int32).should eq(1)

            spawn do
              outcome = begin
                Facet::Database.with_db(:read_write) do |conn|
                  conn.exec("SELECT set_config('application_name', $1, false)", app_name)
                  Facet::Domain::Scratch.dispose!(conn, draft)
                end
                "ok"
              rescue ex
                "error #{ex.class}: #{ex.message}"
              end
              done.send(outcome)
            end
            draft_dispose_lock_wait(db, app_name, done, "the root lock wait")

            # Root-first order: the child row stays free while the root is held.
            probe.exec("BEGIN")
            child_locked = begin
              probe.query_one(
                "SELECT 1 FROM projections WHERE id = $1 FOR UPDATE NOWAIT",
                child_id, as: Int32)
              false
            rescue PQ::PQError
              true
            end
            probe.exec("ROLLBACK")
            child_locked.should be_false

            blocker.exec("COMMIT")
            draft_dispose_lock_receive(done, "the full disposal result").should eq("ok")
            db.query_one(
              "SELECT deleted_at IS NOT NULL FROM projections WHERE id = $1",
              child_id, as: Bool).should be_true
          ensure
            (blocker.exec("ROLLBACK") rescue nil)
            blocker.close
            blocker_pool.close
            (probe.exec("ROLLBACK") rescue nil)
            probe.close
            probe_pool.close
          end
        end
      end

      it "locks core.Domain rows before draft data rows in one lock set" do
        with_db do |db|
          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))
          doc_id = create_doc(db, draft, "Widget", %({"name": "w"}))
          ensure_domain(db, "orders")

          holder_pool = db_open
          holder = holder_pool.checkout
          probe_pool = db_open
          probe = probe_pool.checkout
          done = Channel(String).new(1)
          app_name = "draft-domain-order-#{unique_suffix(6)}"
          begin
            holder.exec("BEGIN")
            holder.query_one(
              "SELECT 1 FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = 'orders' FOR UPDATE",
              as: Int32).should eq(1)

            spawn do
              outcome = begin
                Facet::Database.with_db(:read_write) do |conn|
                  conn.exec("SELECT set_config('application_name', $1, false)", app_name)
                  result = Facet::Document::RowAccess.lock_chains(conn, [
                    {draft, "Widget", doc_id},
                    {"core", "Domain", "orders"},
                  ])
                  result.is_a?(Facet::ServiceError) ? "error: #{result.message}" : "ok"
                end
              rescue ex
                "error #{ex.class}: #{ex.message}"
              end
              done.send(outcome)
            end
            draft_dispose_lock_wait(db, app_name, done, "the Domain lock wait")

            # The Domain row leads: the draft data row stays free while the
            # batch waits for its Domain row.
            probe.exec("BEGIN")
            data_locked = begin
              probe.query_one(
                "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = 'Widget' AND id = $2 FOR UPDATE NOWAIT",
                draft, doc_id, as: Int32)
              false
            rescue PQ::PQError
              true
            end
            probe.exec("ROLLBACK")
            data_locked.should be_false

            holder.exec("COMMIT")
            draft_dispose_lock_receive(done, "the Domain-first lock result").should eq("ok")
          ensure
            (holder.exec("ROLLBACK") rescue nil)
            holder.close
            holder_pool.close
            (probe.exec("ROLLBACK") rescue nil)
            probe.close
            probe_pool.close
          end
        end
      end

      it "locks and tombstones many documents in one disposal set" do
        with_db do |db|
          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))
          create_doctype_in_domain(
            db, draft, "WidgetItem", %({"name": {"type": "string"}}),
            %("aggregate_root": false, "member_of": "Widget"),
          )
          root_ids = [] of String
          25.times do |i|
            root_ids << create_doc(db, draft, "Widget", %({"name": "root-#{i}"}))
          end
          10.times do |i|
            parent_id = root_ids[i % root_ids.size]
            doc_id = Facet::Util::ScriptHelpers.ulid
            Facet::Mutation::Client.create(
              db, draft, "WidgetItem",
              doc_id: doc_id,
              content: %({"name": "child-#{i}"}),
              meta: %({"parent_id": #{parent_id.to_json}}),
              actioner_id: "system:test",
            )
          end
          create_document_view(db, "#{draft}.Widget")

          Scratch.dispose!(db, draft)

          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = $1 AND deleted_at IS NULL",
            draft, as: Int64).should eq(0)
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
            "AND content->>'domain' = $1 AND deleted_at IS NULL",
            draft, as: Int64).should eq(0)
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' " \
            "AND meta->>'parent_id' = $1 AND deleted_at IS NULL",
            "#{draft}.Widget", as: Int64).should eq(0)
        end
      end
    end
  end

  describe Copy do
    describe ".structure" do
      it "copies the core.Domain document and doctype definitions to the target name" do
        with_db do |db|
          Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn, %({"description": "draft"}))

            # Seed doctype definitions under the draft.
            create_doctype_in_domain(txn, draft, "Widget", %({"name": {"type": "string"}}))
            create_doctype_in_domain(txn, draft, "Gadget", %({"title": {"type": "string"}}))

            # Copy structure to a real-named target.
            Copy.structure(txn, from: draft, to: "orders", draft: false)
          end

          # Target domain document exists with draft=false, description preserved.
          target = Facet::Mutation::Client.fetch_projection(db, "core", "Domain", "orders")
          target.content["draft"].raw.should be_false
          target.content["description"].as_s.should eq("draft")

          # Both doctypes were re-created under the new domain string.
          orders_widget = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "orders.Widget")
          orders_widget.content["domain"].as_s.should eq("orders")
          orders_widget.content["doctype"].as_s.should eq("Widget")

          orders_gadget = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "orders.Gadget")
          orders_gadget.content["domain"].as_s.should eq("orders")
        end
      end

      it "relinks the doctype a DocumentView relation node names when copying structure into a draft" do
        with_db do |db|
          # Restore the seeded core doctypes so DefinitionStore resolves
          # core.DocType's `document_view` children (copy_children_of needs it).
          restore_seeded_baseline(db)
          Facet::Doctype::DefinitionStore.cache.clear

          Facet::Database.with_transaction do |txn|
            ensure_domain(txn, "source")
            create_doctype_in_domain(txn, "source", "Member", %({"name": {"type": "string"}}), %("member_of": "Project"))
            create_doctype_in_domain(
              txn, "source", "Project",
              %({"name": {"type": "string"}}),
              %("children": {"members": {"doctype": "Member"}}),
            )
            create_document_view_with_template(
              txn, "source.Project", "form",
              %({"type": "col", "children": [{"type": "relation", "source": {"rel": "members", "kind": "children"}, "doctype": "source.Member", "editable": true}]}),
            )

            Copy.structure(
              txn,
              from: "source",
              to: "_draftview",
              draft: true,
              extra_content: {"source_domain" => JSON::Any.new("source")},
            )
          end

          views = fetch_document_views_by_kind(db, "_draftview.Project")
          views["form"]["children"][0]["doctype"].as_s.should eq("_draftview.Member")
        end
      end

      it "does NOT copy draft document data (structure-only copy)" do
        with_db do |db|
          Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn)
            create_doctype_in_domain(txn, draft, "Widget", %({"name": {"type": "string"}}))
            create_doc(txn, draft, "Widget", %({"name": "w1"}))
            create_doc(txn, draft, "Widget", %({"name": "w2"}))

            Copy.structure(txn, from: draft, to: "orders", draft: false)
          end

          # Target domain has zero documents of its doctype (data not copied).
          count = db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'orders' AND doc_type = 'Widget'",
            as: Int64,
          )
          count.should eq(0)
        end
      end

      it "sets draft=false on the copied core.Domain document" do
        with_db do |db|
          Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn)
            create_doctype_in_domain(txn, draft, "W", %({"n": {"type": "string"}}))
            Copy.structure(txn, from: draft, to: "livecopy", draft: false)
          end

          proj = Facet::Mutation::Client.fetch_projection(db, "core", "Domain", "livecopy")
          proj.content["draft"].raw.should be_false
        end
      end

      it "raises if the source domain does not exist" do
        with_db do |_db|
          expect_raises(Exception, /not found/) do
            Facet::Database.with_transaction do |txn|
              Copy.structure(txn, from: "_ghost", to: "orders", draft: false)
            end
          end
        end
      end

      it "merges extra_content fields onto the target domain document" do
        with_db do |db|
          Facet::Database.with_transaction do |txn|
            ensure_domain(txn, "source")
            create_doctype_in_domain(txn, "source", "Widget", %({"name": {"type": "string"}}))

            Copy.structure(
              txn,
              from: "source",
              to: "_draft1",
              draft: true,
              extra_content: {"source_domain" => JSON::Any.new("source")},
            )
          end

          target = Facet::Mutation::Client.fetch_projection(db, "core", "Domain", "_draft1")
          target.content["draft"].raw.should be_true
          target.content["source_domain"].as_s.should eq("source")
          target.content["id"].as_s.should eq("_draft1")
        end
      end

      it "lets id and draft always win over extra_content" do
        with_db do |db|
          Facet::Database.with_transaction do |txn|
            ensure_domain(txn, "source")
            create_doctype_in_domain(txn, "source", "Widget", %({"name": {"type": "string"}}))

            Copy.structure(
              txn,
              from: "source",
              to: "_draft2",
              draft: true,
              extra_content: {
                "id"            => JSON::Any.new("evil"),
                "draft"         => JSON::Any.new(false),
                "source_domain" => JSON::Any.new("source"),
              },
            )
          end

          target = Facet::Mutation::Client.fetch_projection(db, "core", "Domain", "_draft2")
          target.id.should eq("_draft2")
          target.content["id"].as_s.should eq("_draft2")
          target.content["draft"].raw.should be_true
          target.content["source_domain"].as_s.should eq("source")
        end
      end
    end
  end

  describe Publish do
    describe ".call" do
      it "publishes a draft into a fresh real-named domain and drops the draft" do
        with_db do |db|
          result = Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn, %({"description": "scratch"}))

            create_doctype_in_domain(txn, draft, "Widget", %({"name": {"type": "string"}}))
            create_doc(txn, draft, "Widget", %({"name": "scratch-data"}))

            Publish.call(txn, draft, "orders", actioner_id: "user-1")
          end

          result.should be_a(Publish::Result)
          res = result.as(Publish::Result)
          res.target_domain.should eq("orders")

          # Target domain document exists and is NOT a draft.
          target = Facet::Mutation::Client.fetch_projection(db, "core", "Domain", "orders")
          target.content["draft"].raw.should be_false
          target.content["description"].as_s.should eq("scratch")

          # Target doctype definition exists under the new domain.
          orders_widget = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "orders.Widget")
          orders_widget.content["domain"].as_s.should eq("orders")

          # The draft's data is gone (no documents, no doctype defs).
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = $1",
            res.target_domain.not_nil!.split('_').first, # safety; unused
            as: Int64)                                   # no-op sanity — the real check is below.

          # Draft's own doctype data is soft-deleted.
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
            "AND content->>'domain' LIKE '\\_%' AND deleted_at IS NULL", # drafts always start with _
            as: Int64).should eq(0)

          # Target doctype data absent (structure-only publish, data dropped).
          db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'orders' AND doc_type = 'Widget'",
            as: Int64,
          ).should eq(0)
        end
      end

      it "rejects a target name already owned by a live domain" do
        with_db do |db|
          # Pre-create a live domain with the target name.
          ensure_domain(db, "orders")

          result = Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn)
            create_doctype_in_domain(txn, draft, "W", %({"n": {"type": "string"}}))
            Publish.call(txn, draft, "orders")
          end

          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(409)
          err.message.should contain("already in use")
          err.message.should contain("overwrite:true")
        end
      end

      it "rejects a target name starting with _" do
        with_db do |_db|
          result = Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn)
            Publish.call(txn, draft, "_evil")
          end

          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.message.should contain("must not start with '_'")
        end
      end

      it "rejects when the source is not draft=true" do
        with_db do |db|
          ensure_domain(db, "hr")

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, "hr", "produced")
          end

          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.message.should contain("not a draft")
        end
      end

      it "rejects an invalid target name" do
        with_db do |_db|
          result = Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn)
            Publish.call(txn, draft, "BadName") # uppercase
          end

          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.message.should contain("invalid")
        end
      end

      it "rollback leaves the draft intact when the transaction aborts" do
        with_db do |db|
          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "W", %({"n": {"type": "string"}}))

          # Force an abort mid-transaction: pre-create the target so the
          # publish's target_name_taken? check fails inside the txn.
          ensure_domain(db, "orders")

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders")
          end
          result.should be_a(Facet::ServiceError)

          # Draft domain document should still exist.
          draft_doc = Facet::Mutation::Client.fetch_projection(db, "core", "Domain", draft)
          draft_doc.content["draft"].raw.should be_true

          # Draft's doctype definition should still exist.
          draft_dt = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "#{draft}.W")
          draft_dt.content["domain"].as_s.should eq(draft)
        end
      end

      it "enqueues core.Domain created and core.DocType registered events on publish" do
        with_db do |_db|
          # Capture the in-process event manager so we can inspect events.
          manager = Facet::Event::Publisher.manager.as(Facet::Event::InProcessManager)
          manager.clear!

          result = Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn, %({"description": "scratch"}))
            create_doctype_in_domain(txn, draft, "Widget", %({"name": {"type": "string"}}))
            create_doctype_in_domain(txn, draft, "Gadget", %({"title": {"type": "string"}}))
            Publish.call(txn, draft, "orders", actioner_id: "user-1")
          end
          result.should be_a(Publish::Result)
          Facet::Event::Publisher.flush

          # core.Domain created event for the new target.
          domain_events = manager.events_for("FACET:RESOURCE:core:Domain")
          domain_events.any? { |e| e.headers["event"]?.try(&.as_s) == "created" }.should be_true
          domain_events.any? do |e|
            e.headers["event"]?.try(&.as_s) == "created" &&
              e.content["id"]?.try(&.as_s) == "orders"
          end.should be_true

          # core.DocType registered events for each published doctype.
          doctype_events = manager.events_for("FACET:RESOURCE:core:DocType")
          doctype_events.any? do |e|
            e.headers["event"]?.try(&.as_s) == "registered" &&
              e.content["id"]?.try(&.as_s) == "orders.Widget"
          end.should be_true
          doctype_events.any? do |e|
            e.headers["event"]?.try(&.as_s) == "registered" &&
              e.content["id"]?.try(&.as_s) == "orders.Gadget"
          end.should be_true
        end
      end

      it "relinks same-domain reference targets to the target domain on fresh publish" do
        with_db do |db|
          result = Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn)

            create_doctype_in_domain(txn, draft, "Brand", %({"name": {"type": "string"}}))
            create_doctype_in_domain(
              txn, draft, "Machine",
              %({
                   "brand": {"type": "reference", "doctype": "#{draft}.Brand"},
                   "owner_id": {"type": "reference", "doctype": "iam.Account"},
                   "tags": {"type": "array", "items": {"type": "reference", "doctype": "#{draft}.Brand"}},
                   "meta": {"type": "object", "properties": {"alt": {"type": "reference", "doctype": "#{draft}.Brand"}}},
                   "attrs": {"type": "dictionary", "values": {"type": "reference", "doctype": "#{draft}.Brand"}}
                 }),
            )

            Publish.call(txn, draft, "orders", actioner_id: "user-1")
          end
          result.should be_a(Publish::Result)

          machine = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "orders.Machine")
          fields = machine.content["fields"]

          # Same-domain targets follow the identity change...
          fields["brand"]["doctype"].as_s.should eq("orders.Brand")
          fields["tags"]["items"]["doctype"].as_s.should eq("orders.Brand")
          fields["meta"]["properties"]["alt"]["doctype"].as_s.should eq("orders.Brand")
          fields["attrs"]["values"]["doctype"].as_s.should eq("orders.Brand")

          # ...cross-domain targets are untouched.
          fields["owner_id"]["doctype"].as_s.should eq("iam.Account")
        end
      end

      it "relinks the doctype a DocumentView relation node names to the target domain on fresh publish" do
        with_db do |db|
          restore_seeded_baseline(db)
          Facet::Doctype::DefinitionStore.cache.clear

          result = Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn)

            create_doctype_in_domain(txn, draft, "Member", %({"name": {"type": "string"}}), %("member_of": "Project"))
            create_doctype_in_domain(
              txn, draft, "Project",
              %({"name": {"type": "string"}, "owner_id": {"type": "reference", "doctype": "iam.Account"}}),
              %("children": {"members": {"doctype": "Member"}}),
            )

            # A form view whose relation names the draft-qualified child
            # doctype, plus a view with a relation nested inside a `tabs`
            # node and a cross-domain relation that must stay untouched.
            create_document_view_with_template(
              txn, "#{draft}.Project", "form",
              %({"type": "col", "children": [{"type": "relation", "label": "Members", "source": {"rel": "members", "kind": "children"}, "doctype": "#{draft}.Member", "editable": true}]}),
            )
            create_document_view_with_template(
              txn, "#{draft}.Project", "view",
              %({"type": "col", "children": [{"type": "tabs", "tabs": [{"type": "tab", "label": "Members", "children": [{"type": "relation", "source": {"rel": "members", "kind": "children"}, "doctype": "#{draft}.Member"}]}]}, {"type": "relation", "source": {"kind": "filter", "field": "owner_id"}, "doctype": "iam.Account"}]}),
            )

            Publish.call(txn, draft, "projects", actioner_id: "user-1")
          end
          result.should be_a(Publish::Result)

          views = fetch_document_views_by_kind(db, "projects.Project")

          # The form relation follows the identity change...
          form_relation = views["form"]["children"][0]
          form_relation["doctype"].as_s.should eq("projects.Member")

          # ...including a relation nested inside `tabs`.
          nested_relation = views["view"]["children"][0]["tabs"][0]["children"][0]
          nested_relation["doctype"].as_s.should eq("projects.Member")

          # ...while cross-domain targets are untouched.
          cross_relation = views["view"]["children"][1]
          cross_relation["doctype"].as_s.should eq("iam.Account")
        end
      end

      it "relinks live same-domain reference targets to the draft domain on create_from" do
        with_db do |db|
          ensure_domain(db, "orders")
          create_doctype_in_domain(db, "orders", "Brand", %({"name": {"type": "string"}}))
          create_doctype_in_domain(
            db, "orders", "Machine",
            %({"brand": {"type": "reference", "doctype": "orders.Brand"}}),
          )

          draft_result = Facet::Domain::Draft.create_from(db, "orders", "user-1")
          draft_result.should be_a(Facet::Domain::Draft::Result)
          draft = draft_result.as(Facet::Domain::Draft::Result).projection.id

          machine = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "#{draft}.Machine")
          machine.content["fields"]["brand"]["doctype"].as_s.should eq("#{draft}.Brand")
        end
      end

      it "carries the draft's hooks into the target domain document on fresh publish" do
        with_db do |db|
          draft = create_draft_domain(db, domain_hooks_content("freshorders"))

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "freshorders", actioner_id: "user-1")
          end
          result.should be_a(Publish::Result)
          result.as(Publish::Result).warnings.should be_empty

          # Fresh publish copies the whole core.Domain content — hooks ride
          # along, and the hooks registry picks them up on the next rebuild.
          target = Facet::Mutation::Client.fetch_projection(db, "core", "Domain", "freshorders")
          hooks = target.content["hooks"].as_a
          hooks.size.should eq(1)
          hooks.first["id"].as_s.should eq("notify-credit")
        end
      end
    end

    describe "overwrite publish" do
      it "treats a domain-relinked draft as structurally identical (no version bump)" do
        with_db do |db|
          # Live orders.Machine references orders.Brand; the draft derived
          # from it carries the same schema pointing at the draft identity.
          # The only difference is the reference-target relink, which is not
          # a structural change — the gate must not demand a version bump.
          ensure_domain(db, "orders")
          create_doctype_in_domain(db, "orders", "Brand", %({"name": {"type": "string"}}))
          create_doctype_in_domain(
            db, "orders", "Machine",
            %({"brand": {"type": "reference", "doctype": "orders.Brand"}}),
          )

          draft_result = Facet::Domain::Draft.create_from(db, "orders", "user-1")
          draft_result.should be_a(Facet::Domain::Draft::Result)
          draft = draft_result.as(Facet::Domain::Draft::Result).projection.id

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Publish::Result)

          live = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "orders.Machine")
          live.content["schema_version"].as_i.should eq(1)
          live.content["fields"]["brand"]["doctype"].as_s.should eq("orders.Brand")
        end
      end

      it "prunes a live general CollectionView of the columns a republish dropped" do
        with_db do |db|
          # The reported scenario: the live domain's Widget carries a
          # `telephone` field and a general table view columns it. The draft
          # drops `telephone` for `mobile` / `company` (a structural change:
          # version bump + migration). After the overwrite publish, the live
          # view must no longer name `telephone` and must save cleanly.
          draft = seed_live_and_draft(
            db,
            live_fields: %({"name": {"type": "string"}, "telephone": {"type": "string"}}),
            draft_fields: %({"name": {"type": "string"}, "mobile": {"type": "string"}, "company": {"type": "string"}}),
            draft_version: 2,
            draft_migrations: %({"1": "migrate_from_1"}),
            draft_script: "local export = {}; function export.migrate_from_1(ctx) end; return export",
          )

          view_id = create_collection_view(
            db, "orders.Widget",
            config: %({"columns": [{"key": "name"}, {"key": "telephone"}]}),
          )

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Publish::Result)

          content = Facet::Mutation::Client.fetch_content(db, "core", "CollectionView", view_id)
          keys = content["config"]["columns"].as_a.map(&.["key"].as_s)
          keys.should_not contain("telephone")
          keys.should eq(["name"])

          # The view saves cleanly after the republish: adding a new column
          # re-validates the whole config and no longer trips on a dead key.
          seed_core_doctype(db, "CollectionView")
          saved = Facet::Document::Update.call(
            db, "core", "CollectionView", view_id,
            %({"config": {"columns": [{"key": "name"}, {"key": "mobile"}, {"key": "company"}]}}),
            Facet::RBAC::AuthContext.system,
          )
          case saved
          when Facet::Document::Update::Result
            saved.projection.content["config"]["columns"].as_a.map(&.["key"].as_s).should eq(["name", "mobile", "company"])
          else
            fail "expected the view save to succeed: #{saved}"
          end
        end
      end

      it "clears a live general CollectionView config whose every column was dropped" do
        with_db do |db|
          draft = seed_live_and_draft(
            db,
            live_fields: %({"telephone": {"type": "string"}}),
            draft_fields: %({"name": {"type": "string"}}),
            draft_version: 2,
            draft_migrations: %({"1": "migrate_from_1"}),
            draft_script: "local export = {}; function export.migrate_from_1(ctx) end; return export",
          )

          view_id = create_collection_view(
            db, "orders.Widget",
            config: %({"columns": [{"key": "telephone"}]}),
          )

          Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end.should be_a(Publish::Result)

          # An empty column list would render an empty table — the key is
          # cleared so the renderer's fallback lists the doctype's fields.
          content = Facet::Mutation::Client.fetch_content(db, "core", "CollectionView", view_id)
          content["config"]["columns"]?.should be_nil
        end
      end

      it "leaves a personal CollectionView untouched on overwrite publish" do
        with_db do |db|
          draft = seed_live_and_draft(
            db,
            live_fields: %({"name": {"type": "string"}, "telephone": {"type": "string"}}),
            draft_fields: %({"name": {"type": "string"}}),
            draft_version: 2,
            draft_migrations: %({"1": "migrate_from_1"}),
            draft_script: "local export = {}; function export.migrate_from_1(ctx) end; return export",
          )

          view_id = create_collection_view(
            db, "orders.Widget", owner_id: "acc_alice",
            config: %({"columns": [{"key": "telephone"}]}),
          )

          Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end.should be_a(Publish::Result)

          content = Facet::Mutation::Client.fetch_content(db, "core", "CollectionView", view_id)
          content["config"]["columns"].as_a.map(&.["key"].as_s).should eq(["telephone"])
        end
      end

      it "allows publishing over an existing domain when structure is identical" do
        with_db do |db|
          draft = seed_live_and_draft(db)

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Publish::Result)

          # Live definition replaced (same version, same structure).
          live = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "orders.Widget")
          live.content["domain"].as_s.should eq("orders")
          live.content["schema_version"].as_i.should eq(1)

          # Live document still present, still at version 1.
          count = db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'orders' AND doc_type = 'Widget' AND deleted_at IS NULL",
            as: Int64)
          count.should eq(1)
        end
      end

      it "requires schema_version = live + 1 and a migration entry when structure changed" do
        with_db do |db|
          draft = seed_live_and_draft(
            db,
            live_fields: %({"name": {"type": "string"}}),
            draft_fields: %({"name": {"type": "string"}, "age": {"type": "integer"}}),
            draft_version: 2,
            draft_migrations: %({"1": "migrate_from_1"}),
            draft_script: "local export = {}; function export.migrate_from_1(ctx) end; return export",
          )

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Publish::Result)

          # Live definition replaced at v2.
          live = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "orders.Widget")
          live.content["schema_version"].as_i.should eq(2)
          live.content["fields"]["age"].should_not be_nil

          # Live document still there; lazy migration will run on read.
          count = db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'orders' AND doc_type = 'Widget' AND deleted_at IS NULL",
            as: Int64)
          count.should eq(1)
        end
      end

      it "rejects with 422 when structure changed but version is not live + 1" do
        with_db do |db|
          draft = seed_live_and_draft(
            db,
            draft_fields: %({"name": {"type": "string"}, "age": {"type": "integer"}}),
            draft_version: 1, # same as live — must be 2
          )

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.message.should contain("schema_version must be 2")
        end
      end

      it "rejects with 422 when structure changed and the migration entry is missing" do
        with_db do |db|
          draft = seed_live_and_draft(
            db,
            draft_fields: %({"name": {"type": "string"}, "age": {"type": "integer"}}),
            draft_version: 2,
            # no migrations, no script
          )

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.message.should contain("Migration from v1 to v2 is missing")
        end
      end

      it "rejects with 422 when structure changed and the version skipped ahead" do
        with_db do |db|
          draft = seed_live_and_draft(
            db,
            draft_fields: %({"name": {"type": "string"}, "age": {"type": "integer"}}),
            draft_version: 3, # skips v2
          )

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.message.should contain("schema_version must be 2")
        end
      end

      it "rejects with 409 when overwrite is false and the target exists" do
        with_db do |db|
          ensure_domain(db, "orders")
          draft = create_draft_domain(db)

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders")
          end
          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(409)
          err.message.should contain("already in use")
          err.message.should contain("overwrite:true")
        end
      end

      it "adds a new doctype when the draft defines one the target lacks" do
        with_db do |db|
          ensure_domain(db, "orders")
          create_doctype_in_domain(db, "orders", "Widget", %({"name": {"type": "string"}}))

          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Gadget", %({"title": {"type": "string"}}))

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Publish::Result)

          # New doctype registered under the target; existing doctype untouched.
          gadget = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "orders.Gadget")
          gadget.content["domain"].as_s.should eq("orders")
          widget = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "orders.Widget")
          widget.content["schema_version"].as_i.should eq(1)
        end
      end

      it "reconciles DocumentViews per kind on overwrite" do
        with_db do |db|
          restore_seeded_baseline(db)
          Facet::Doctype::DefinitionStore.cache.clear

          ensure_domain(db, "orders")
          create_doctype_in_domain(db, "orders", "Widget", %({"name": {"type": "string"}}))

          # Live views: quickView (template A) + view (to be removed in draft).
          # Valid template trees — the publish reconcile writes them through
          # the gated document pipeline.
          [
            %({"parent_doctype": "orders.Widget", "kind": "quickView", "template": {"type": "section", "label": "A", "children": []}}),
            %({"parent_doctype": "orders.Widget", "kind": "view", "template": {"type": "section", "label": "A", "children": []}}),
          ].each do |body|
            Facet::Mutation::Client.create(
              db, "core", "DocumentView",
              content: body, meta: %({"parent_id": "orders.Widget"}),
              actioner_id: "system:test",
            )
          end

          # Draft: quickView (template B) + form (new kind).
          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))
          [
            %({"parent_doctype": "#{draft}.Widget", "kind": "quickView", "template": {"type": "section", "label": "B", "children": []}}),
            %({"parent_doctype": "#{draft}.Widget", "kind": "form"}),
          ].each do |body|
            Facet::Mutation::Client.create(
              db, "core", "DocumentView",
              content: body, meta: %({"parent_id": "#{draft}.Widget"}),
              actioner_id: "system:test",
            )
          end

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Publish::Result)

          views = db.query_all(
            "SELECT content->>'kind', content->'template' FROM projections " \
            "WHERE domain = 'core' AND doc_type = 'DocumentView' AND meta->>'parent_id' = $1 AND deleted_at IS NULL",
            "orders.Widget",
          ) do |rs|
            {rs.read(String), rs.read(JSON::Any?)}
          end
          kinds = views.map(&.[0]).sort!
          kinds.should eq(["form", "quickView"])
          quick = views.find! { |v| v[0] == "quickView" }
          quick[1].not_nil!["label"].as_s.should eq("B") # template updated in place
        end
      end

      it "locks the target Domain before overwriting definitions and reconciling views" do
        with_db do |db|
          restore_seeded_baseline(db)
          Facet::Doctype::DefinitionStore.cache.clear

          ensure_domain(db, "orders")
          create_doctype_in_domain(db, "orders", "Widget", %({"name": {"type": "string"}}))
          Facet::Mutation::Client.create(
            db, "core", "DocumentView",
            content: %({"parent_doctype": "orders.Widget", "kind": "quickView", "template": {"type": "section", "label": "A", "children": []}}),
            meta: %({"parent_id": "orders.Widget"}),
            actioner_id: "system:test",
          )

          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))
          Facet::Mutation::Client.create(
            db, "core", "DocumentView",
            content: %({"parent_doctype": "#{draft}.Widget", "kind": "quickView", "template": {"type": "section", "label": "B", "children": []}}),
            meta: %({"parent_id": "#{draft}.Widget"}),
            actioner_id: "system:test",
          )

          blocker_pool = db_open
          blocker = blocker_pool.checkout
          probe_pool = db_open
          probe = probe_pool.checkout
          done = Channel(String).new(1)
          app_name = "publish-lock-#{unique_suffix(6)}"
          begin
            blocker.exec("BEGIN")
            blocker.query_one(
              "SELECT 1 FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = 'orders' FOR UPDATE",
              as: Int32).should eq(1)

            spawn do
              outcome = begin
                Facet::Database.with_db(:read_write) do |conn|
                  conn.exec("SELECT set_config('application_name', $1, false)", app_name)
                  result = Facet::Database.with_transaction(conn) do |txn|
                    Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
                  end
                  result.is_a?(Facet::ServiceError) ? "error: #{result.message}" : "ok"
                end
              rescue ex
                "exception: #{ex.class}: #{ex.message}"
              end
              done.send(outcome)
            end
            draft_dispose_lock_wait(db, app_name, done, "the publish domain lock wait")

            # The DocType row is still free: publish did not write definitions
            # before it owned the target Domain lock.
            probe.exec("BEGIN")
            doc_type_locked = begin
              probe.query_one(
                "SELECT 1 FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = 'orders.Widget' FOR UPDATE NOWAIT",
                as: Int32)
              false
            rescue PQ::PQError
              true
            end
            probe.exec("ROLLBACK")
            doc_type_locked.should be_false

            blocker.exec("COMMIT")
            draft_dispose_lock_receive(done, "the publish result").should eq("ok")
          ensure
            (blocker.exec("ROLLBACK") rescue nil)
            (blocker.close rescue nil)
            (blocker_pool.close rescue nil)
            (probe.exec("ROLLBACK") rescue nil)
            (probe.close rescue nil)
            (probe_pool.close rescue nil)
          end
        end
      end

      it "rechecks the document selection after it takes the target Domain lock" do
        with_db do |db|
          restore_seeded_baseline(db)
          Facet::Doctype::DefinitionStore.cache.clear

          ensure_domain(db, "orders")
          create_doctype_in_domain(db, "orders", "Widget", %({"name": {"type": "string"}}))

          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Status", %({"name": {"type": "string"}}))
          create_doc(db, draft, "Status", %({"name": "open"}))
          selection = Facet::Domain::PublishDocuments::Selection.new(["Status"])

          blocker_pool = db_open
          blocker = blocker_pool.checkout
          done = Channel(String).new(1)
          app_name = "publish-selection-#{unique_suffix(6)}"
          begin
            blocker.exec("BEGIN")
            blocker.query_one(
              "SELECT 1 FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = 'orders' FOR UPDATE",
              as: Int32).should eq(1)

            spawn do
              outcome = begin
                Facet::Database.with_db(:read_write) do |conn|
                  conn.exec("SELECT set_config('application_name', $1, false)", app_name)
                  result = Facet::Database.with_transaction(conn) do |txn|
                    Publish.call(
                      txn, draft, "orders",
                      actioner_id: "user-1", overwrite: true, documents: selection,
                    )
                  end
                  result.is_a?(Facet::ServiceError) ? "error: #{result.message}" : "ok"
                end
              rescue ex
                "exception: #{ex.class}: #{ex.message}"
              end
              done.send(outcome)
            end
            draft_dispose_lock_wait(db, app_name, done, "the publish domain lock wait")

            # The target gains the selected doctype while publish waits.
            create_doctype_in_domain(db, "orders", "Status", %({"name": {"type": "string"}}))

            blocker.exec("COMMIT")
            outcome = draft_dispose_lock_receive(done, "the publish result")
            outcome.starts_with?("error:").should be_true
            outcome.should contain("already exists on the target domain")
            db.query_one(
              "SELECT COUNT(*) FROM projections WHERE domain = 'orders' AND doc_type = 'Status' AND deleted_at IS NULL",
              as: Int64).should eq(0)
          ensure
            (blocker.exec("ROLLBACK") rescue nil)
            blocker.close
            blocker_pool.close
          end
        end
      end

      it "keeps CollectionViews untouched on overwrite" do
        with_db do |db|
          restore_seeded_baseline(db)
          Facet::Doctype::DefinitionStore.cache.clear

          ensure_domain(db, "orders")
          create_doctype_in_domain(db, "orders", "Widget", %({"name": {"type": "string"}}))

          # A live CollectionView tab.
          Facet::Mutation::Client.create(
            db, "core", "CollectionView",
            content: %({"name": "All", "surface": "table", "config": {"columns": []}}),
            meta: %({"parent_id": "orders.Widget"}),
            actioner_id: "system:test",
          )

          draft = create_draft_domain(db)
          create_doctype_in_domain(db, draft, "Widget", %({"name": {"type": "string"}}))

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Publish::Result)

          # The live CollectionView survives untouched.
          count = db.query_one(
            "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'CollectionView' " \
            "AND meta->>'parent_id' = $1 AND deleted_at IS NULL",
            "orders.Widget",
            as: Int64,
          )
          count.should eq(1)
        end
      end

      it "keeps live documents and defers migration to lazy read-time migration" do
        with_db do |db|
          draft = seed_live_and_draft(
            db,
            live_fields: %({"name": {"type": "string"}}),
            draft_fields: %({"name": {"type": "string"}, "age": {"type": "integer"}}),
            draft_version: 2,
            draft_migrations: %({"1": "migrate_from_1"}),
            draft_script: "local export = {}; function export.migrate_from_1(ctx) ctx.root.age = 30; end; return export",
          )

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Publish::Result)

          # The live document is still present, still at v1 in storage.
          doc_id = db.query_one(
            "SELECT id FROM projections WHERE domain = 'orders' AND doc_type = 'Widget' AND deleted_at IS NULL",
            as: String)
          proj = Facet::Mutation::Client.fetch_projection(db, "orders", "Widget", doc_id)
          proj.content["name"].as_s.should eq("alice")

          # Lazy migration on read: definition is now v2, doc is v1.
          defn = Facet::Doctype::DefinitionStore.fetch(db, "orders.Widget")
          migrated = Facet::Document::Migrate.call(db, defn.not_nil!, proj)
          migrated.should be_a(Facet::Document::Migrate::Result)
          migrated_proj = migrated.as(Facet::Document::Migrate::Result).projection
          migrated_proj.content["age"].as_i.should eq(30)
        end
      end

      it "publishes over a live domain at the same schema_version when only non-structural attributes changed (operators, title)" do
        with_db do |db|
          draft = seed_live_and_draft(
            db,
            live_fields: %({"name": {"type": "string"}}),
            draft_fields: %({"name": {"type": "string", "title": "Name", "filters": ["comparison"]}}),
            draft_version: 1, # same as live — no bump required for non-structural edits
          )

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Publish::Result)

          # Live definition replaced at v1, now carrying the title + operators.
          live = Facet::Mutation::Client.fetch_projection(db, "core", "DocType", "orders.Widget")
          live.content["schema_version"].as_i.should eq(1)
          live.content["fields"]["name"]["title"]?.try(&.as_s).should eq("Name")
          live.content["fields"]["name"]["filters"]?.try(&.as_a.map(&.as_s)).should eq(["comparison"])
        end
      end

      it "warns when the draft declares hooks the live domain lacks (B-352)" do
        with_db do |db|
          ensure_domain(db, "orders")
          draft = create_draft_domain(db, domain_hooks_content("orders"))

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Publish::Result)
          res = result.as(Publish::Result)

          # The response names the hooks the publish did not carry.
          res.warnings.size.should eq(1)
          res.warnings.first.should contain("does not copy hooks")
          res.warnings.first.should contain("'notify-credit'")
          res.warnings.first.should contain("'orders'")

          # The live domain document is unchanged — the draft's hooks did
          # not land on it. The workaround is a patch of its `hooks` field.
          live = Facet::Mutation::Client.fetch_projection(db, "core", "Domain", "orders")
          live.content["hooks"]?.should be_nil
        end
      end

      it "does not warn when the draft declares no hooks" do
        with_db do |db|
          ensure_domain(db, "orders")
          draft = create_draft_domain(db)

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Publish::Result)
          result.as(Publish::Result).warnings.should be_empty
        end
      end

      it "does not warn when the live domain already carries the draft's hooks" do
        with_db do |db|
          Facet::Mutation::Client.create(
            db, "core", "Domain",
            doc_id: "orders",
            content: domain_hooks_content("orders"),
            actioner_id: "system:test",
          )
          draft = create_draft_domain(db, domain_hooks_content("orders"))

          result = Facet::Database.with_transaction do |txn|
            Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
          end
          result.should be_a(Publish::Result)
          result.as(Publish::Result).warnings.should be_empty
        end
      end
    end
  end
end

module Facet::Doctype
  describe Update do
    describe "draft-mode capability switch" do
      it "allows a destructive same-version edit on a draft doctype (would be rejected live)" do
        with_db do |_db|
          Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn)

            # Create v1 with two fields.
            create_doctype_in_domain(txn, draft, "W",
              %({"name": {"type": "string"}, "age": {"type": "integer"}}))

            # Same-version edit that removes `age` and changes `name`'s
            # type — both rejected in live mode without $force.
            new_def = %({
              "doctype": "W",
              "domain": "#{draft}",
              "schema_version": 1,
              "fields": {
                "name": {"type": "integer"}
              }
            })

            result = Update.call(txn, "#{draft}.W", new_def, Facet::RBAC::AuthContext.system)
            result.should be_a(Update::Result)
          end
        end
      end

      it "allows a version decrease on a draft doctype" do
        with_db do |_db|
          Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn)

            # Start at v2 with a migration function (would normally be
            # required to create from scratch, but drafts bypass all that —
            # insert directly).
            create_doctype_in_domain(txn, draft, "W",
              %({"name": {"type": "string"}}))

            # Force v2 via direct insert (drafts allow skipping versions
            # upward, so first set v2).
            v2_body = %({
              "doctype": "W",
              "domain": "#{draft}",
              "schema_version": 2,
              "fields": {"name": {"type": "string"}}
            })
            result = Update.call(txn, "#{draft}.W", v2_body, Facet::RBAC::AuthContext.system)
            result.should be_a(Update::Result)

            # Now decrease back to v1 — would be 422 in live mode.
            v1_body = %({
              "doctype": "W",
              "domain": "#{draft}",
              "schema_version": 1,
              "fields": {"name": {"type": "string"}}
            })
            result = Update.call(txn, "#{draft}.W", v1_body, Facet::RBAC::AuthContext.system)
            result.should be_a(Update::Result)

            # Sanity: stored version is 1.
            proj = Facet::Mutation::Client.fetch_projection(txn, "core", "DocType", "#{draft}.W")
            proj.content["schema_version"].as_i.should eq(1)
          end
        end
      end

      it "still enforces version constraints on a live domain" do
        with_db do |db|
          ensure_domain(db, "live")

          create_doctype_in_domain(db, "live", "W",
            %({"name": {"type": "string"}, "age": {"type": "integer"}}))

          # Same-version destructive edit — must be rejected without $force.
          new_def = %({
            "doctype": "W",
            "domain": "live",
            "schema_version": 1,
            "fields": {"name": {"type": "integer"}}
          })

          result = Facet::Database.with_transaction do |txn|
            Update.call(txn, "live.W", new_def, Facet::RBAC::AuthContext.system)
          end

          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          # Either the field-removal message or the type-change message
          # satisfies this — both are destructive same-version edits rejected
          # in live mode.
          err.message.should contain("cannot")
        end
      end
    end
  end

  describe Create do
    describe "cross-doctype resolution is no longer enforced" do
      it "creates a live doctype with a replicate field whose source doctype does not yet exist" do
        with_db do |db|
          # Live consumer domain. Source doctype identity.Person is
          # deliberately not registered — the create succeeds and the broken
          # edge is inert at runtime, surfacable via `Doctype::Check`.
          ensure_domain(db, "hr")

          defn = Facet::Doctype::DoctypeDefinition.from_json(%({
            "doctype": "Employee",
            "domain": "hr",
            "schema_version": 1,
            "search": "{{ person_full_name }}",
            "fields": {
              "person": {"type": "reference", "doctype": "identity.Person"},
              "person_full_name": {
                "type": "string",
                "replicate": {"via": "person", "field": "full_name"}
              }
            }
          }))

          result = Facet::Document::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system)
          result.should be_a(Facet::Document::Create::Result)

          # /check now surfaces the missing source/grant as diagnostics.
          check_result = Facet::Doctype::Check.call(db, "hr.Employee")
          check_result.should be_a(Facet::Doctype::Check::Result)
          issues = check_result.as(Facet::Doctype::Check::Result).issues
          issues.any? { |i| i.category == :replication && i.message.includes?("identity.Person") }.should be_true
        end
      end
    end
  end
end

module Facet::Document
  describe Update do
    describe "draft field state-machine guard" do
      it "rejects a patch including 'draft' on a draft core.Domain document" do
        with_db do |db|
          seed_core_domain_doctype(db)
          draft = create_draft_domain(db)

          result = Facet::Database.with_transaction do |txn|
            Update.call(
              txn,
              "core", "Domain", draft,
              %({"draft": false}),
              Facet::RBAC::AuthContext.system,
            )
          end

          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.message.should contain("'draft' field cannot be modified")
        end
      end

      it "rejects a patch including 'draft' on a live core.Domain document" do
        with_db do |db|
          seed_core_domain_doctype(db)
          ensure_domain(db, "hr")

          result = Facet::Database.with_transaction do |txn|
            Update.call(
              txn,
              "core", "Domain", "hr",
              %({"draft": true}),
              Facet::RBAC::AuthContext.system,
            )
          end

          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.message.should contain("'draft' field cannot be modified")
        end
      end

      it "allows a normal description update on a draft core.Domain" do
        with_db do |db|
          seed_core_domain_doctype(db)
          draft = create_draft_domain(db, %({"description": "old"}))

          result = Facet::Database.with_transaction do |txn|
            Update.call(
              txn,
              "core", "Domain", draft,
              %({"description": "new"}),
              Facet::RBAC::AuthContext.system,
            )
          end

          result.should be_a(Update::Result)
          proj = result.as(Update::Result).projection
          proj.content["description"].as_s.should eq("new")
          proj.content["draft"].raw.should be_true
        end
      end

      it "rejects a draft core.Domain 'name' (display name) that breaks the live-name contract" do
        with_db do |db|
          seed_core_domain_doctype(db)
          draft = create_draft_domain(db)

          result = Facet::Database.with_transaction do |txn|
            Update.call(
              txn,
              "core", "Domain", draft,
              %({"name": "Orders System!"}),
              Facet::RBAC::AuthContext.system,
            )
          end

          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          # The pattern error rides in `details` (an Array(ValidationError)),
          # not the top-level message (which is the generic "Document validation
          # failed").
          details = err.details.not_nil!
          details.any? { |e| e.field == "name" && e.message.includes?("does not match pattern") }.should be_true
        end
      end

      it "accepts a draft core.Domain 'name' that matches the live-name contract" do
        with_db do |db|
          seed_core_domain_doctype(db)
          draft = create_draft_domain(db)

          result = Facet::Database.with_transaction do |txn|
            Update.call(
              txn,
              "core", "Domain", draft,
              %({"name": "hr-ops"}),
              Facet::RBAC::AuthContext.system,
            )
          end

          result.should be_a(Update::Result)
          proj = result.as(Update::Result).projection
          proj.content["name"].as_s.should eq("hr-ops")
        end
      end
    end
  end
end

module Facet::Replication
  describe Registry do
    describe "draft isolation" do
      it "excludes draft-domain doctypes from the binding map" do
        with_db do |db|
          Facet::Database.with_transaction do |txn|
            # Set up a draft domain with a doctype that has a replicate field
            # pointing at an existing live source.
            upsert_domain_with_grants(txn, "identity", %([
              {"to": "_d", "doctype": "Person", "fields": ["full_name"]}
            ]))

            # Source doctype: identity.Person
            person_defn = Facet::Doctype::DoctypeDefinition.from_json(%({
              "doctype": "Person",
              "domain": "identity",
              "schema_version": 1,
              "aggregate_root": false,
              "fields": {
                "full_name": {"type": "string", "required": true}
              }
            }))
            Facet::Mutation::Client.create(
              txn, "core", "DocType",
              doc_id: "identity.Person",
              content: person_defn.to_json,
              actioner_id: "system",
            )

            # Consumer doctype in a draft domain with a replicate field.
            draft = create_draft_domain(txn)
            consumer_defn_json = %({
              "doctype": "Consumer",
              "domain": "#{draft}",
              "schema_version": 1,
              "aggregate_root": true, "search": "{{ display_name }}",
              "fields": {
                "person": {"type": "reference", "doctype": "identity.Person", "required": true},
                "person_full_name": {
                  "type": "string",
                  "replicate": {"via": "person", "field": "full_name"},
                  "on_source_delete": "keep"
                }
              }
            })
            consumer_defn = Facet::Doctype::DoctypeDefinition.from_json(consumer_defn_json)
            Facet::Mutation::Client.create(
              txn, "core", "DocType",
              doc_id: "#{draft}.Consumer",
              content: consumer_defn.to_json,
              actioner_id: "system",
            )
          end

          # Build the registry — the draft consumer must not appear.
          registry = Registry.new(domain_enabled: ->(_d : String) { true })
          registry.build(db)

          # The draft's Consumer should NOT contribute any binding.
          # (The identity.Person source has no live consumers, so
          # bindings_for should be empty.)
          registry.bindings_for("identity.Person").should be_empty
          registry.source_doctypes.should be_empty
          registry.consumer_domains.should be_empty
        end
      end
    end
  end

  describe Validator do
    describe "draft source isolation" do
      it "rejects a live consumer replicating from a draft source" do
        with_db do |_db|
          Facet::Database.with_transaction do |txn|
            draft = create_draft_domain(txn)

            # Draft source doctype.
            draft_person_defn = Facet::Doctype::DoctypeDefinition.from_json(%({
              "doctype": "Person",
              "domain": "#{draft}",
              "schema_version": 1,
              "aggregate_root": false,
              "fields": {
                "full_name": {"type": "string", "required": true}
              }
            }))
            Facet::Mutation::Client.create(
              txn, "core", "DocType",
              doc_id: "#{draft}.Person",
              content: draft_person_defn.to_json,
              actioner_id: "system",
            )

            # Live consumer doctype referencing the draft source.
            ensure_domain(txn, "live")
            consumer_defn = Facet::Doctype::DoctypeDefinition.from_json(%({
              "doctype": "Consumer",
              "domain": "live",
              "schema_version": 1,
              "aggregate_root": true, "search": "{{ display_name }}",
              "fields": {
                "person": {"type": "reference", "doctype": "#{draft}.Person", "required": true},
                "person_full_name": {
                  "type": "string",
                  "replicate": {"via": "person", "field": "full_name"},
                  "on_source_delete": "keep"
                }
              }
            }))

            errors = Validator.validate(consumer_defn, txn)
            errors.any? { |e| e.includes?("live domains cannot replicate from draft domains") }.should be_true
          end
        end
      end
    end
  end
end
