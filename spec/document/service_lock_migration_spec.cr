# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"

# F17: `Document::Delete` and `Document::Action` self-lock the target row
# before authorization, hooks/script, and persistence. Without that lock,
# a direct service call races a lazy migration: the migration holds the
# projection row lock while inserting its snapshot mutation, and the
# service inserts its own mutation first, so the two transactions wait on
# each other's row and mutation index locks.

private F17_DOMAIN = "f17mig"

private def f17_define_version(db, doctype, version) : Nil
  script = <<-LUA
    local export = {}
    function export.create(ctx) end
    function export.migrate_from_1(ctx) ctx.root.priority = "normal" end
    function export.boost(ctx, args) ctx.root.status = args.status end
    return export
  LUA
  migrations = version > 1 ? %("migrations": {"1": "migrate_from_1"},) : ""
  actions = %("actions": {"boost": {"args": {"status": {"type": "string", "required": true}}}},)
  body = %({"doctype": "#{doctype}", "domain": "#{F17_DOMAIN}", "schema_version": #{version}, #{migrations} #{actions} "fields": {"title": {"type": "string"}, "priority": {"type": "string"}, "status": {"type": "string"}}, "script": #{script.to_json}})
  system = Facet::RBAC::AuthContext.system
  if version == 1
    ensure_domain(db, F17_DOMAIN)
    Facet::Doctype::Create.call(db, "core", "DocType", body, system).should be_a(Facet::Doctype::Create::Result)
  else
    Facet::Doctype::Update.call(db, "#{F17_DOMAIN}.#{doctype}", body, system).should be_a(Facet::Doctype::Update::Result)
  end
end

# Creates a doctype at v1, a document under it, then bumps the definition
# to v2 so the stored document is one schema version behind.
private def f17_stale_document : {String, String}
  doctype = "T#{unique_suffix}"
  with_db do |db|
    f17_define_version(db, doctype, 1)
    created = Facet::Document::Create.call(
      db, F17_DOMAIN, doctype, %({"title": "original"}), Facet::RBAC::AuthContext.system,
    )
    created.should be_a(Facet::Document::Create::Result)
    id = created.as(Facet::Document::Create::Result).projection.id
    f17_define_version(db, doctype, 2)
    {doctype, id}
  end
end

# Holds the migration snapshot insert open with a slow trigger while the
# block runs a direct service call on the same row. Returns the migration
# outcome string and the block's result.
private def f17_during_slow_migration(
  doctype : String,
  id : String,
  &block : DB::Connection -> T
) : {String, T} forall T
  with_db do |admin|
    admin.exec("CREATE OR REPLACE FUNCTION spec_f17_slow_migration() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN PERFORM pg_sleep(0.6); RETURN NEW; END $f$")
    admin.exec("CREATE TRIGGER aaa_spec_f17_slow_migration BEFORE INSERT ON mutations FOR EACH ROW WHEN (NEW.cause_kind = 'migration') EXECUTE FUNCTION spec_f17_slow_migration()")
    begin
      migrated = Channel(String).new(1)
      spawn do
        state = begin
          Facet::Database.with_db(:read_write) do |db|
            result = Facet::Document::Read.call(db, F17_DOMAIN, doctype, id, Facet::RBAC::AuthContext.system)
            result.is_a?(Facet::ServiceError) ? "error: #{result.message}" : "ok"
          end
        rescue ex
          "exception: #{ex.class}: #{ex.message}"
        end
        migrated.send(state)
      end
      sleep 200.milliseconds
      main_result = block.call(admin)
      {migrated.receive, main_result}
    ensure
      admin.exec("DROP TRIGGER IF EXISTS aaa_spec_f17_slow_migration ON mutations")
    end
  end
end

describe "Document delete and action self-locking" do
  it "completes a direct delete while lazy migration runs" do
    doctype, id = f17_stale_document
    migration_state, result = f17_during_slow_migration(doctype, id) do |db|
      Facet::Document::Delete.call(db, F17_DOMAIN, doctype, id, Facet::RBAC::AuthContext.system)
    end

    migration_state.should eq("ok")
    result.should be_a(Facet::Document::Delete::Result)
    with_db do |db|
      proj = Facet::Mutation::Client.fetch_projection(db, F17_DOMAIN, doctype, id)
      proj.deleted_at.should_not be_nil
      proj.content["priority"].as_s.should eq("normal")
    end
  end

  it "completes a direct action while lazy migration runs" do
    doctype, id = f17_stale_document
    migration_state, result = f17_during_slow_migration(doctype, id) do |db|
      Facet::Document::Action.call(
        db, F17_DOMAIN, doctype, id, "boost",
        %({"status": "boosted"}), Facet::RBAC::AuthContext.system,
      )
    end

    migration_state.should eq("ok")
    result.should be_a(Facet::Document::Action::Result)
    proj = result.as(Facet::Document::Action::Result).projection
    proj.content["priority"].as_s.should eq("normal")
    proj.content["status"].as_s.should eq("boosted")
  end

  it "returns 410 for an already-tombstoned document" do
    doctype, id = f17_stale_document
    with_db do |db|
      Facet::Document::Delete.call(
        db, F17_DOMAIN, doctype, id, Facet::RBAC::AuthContext.system,
      ).should be_a(Facet::Document::Delete::Result)

      second = Facet::Document::Delete.call(
        db, F17_DOMAIN, doctype, id, Facet::RBAC::AuthContext.system,
      )
      second.should be_a(Facet::ServiceError)
      err = second.as(Facet::ServiceError)
      err.status.should eq(410)
      err.message.should contain("was already deleted")
    end
  end

  it "returns 404 for a missing document on delete and action" do
    doctype, _id = f17_stale_document
    with_db do |db|
      missing = "missing-#{unique_suffix}"

      deleted = Facet::Document::Delete.call(
        db, F17_DOMAIN, doctype, missing, Facet::RBAC::AuthContext.system,
      )
      deleted.should be_a(Facet::ServiceError)
      deleted.as(Facet::ServiceError).status.should eq(404)

      acted = Facet::Document::Action.call(
        db, F17_DOMAIN, doctype, missing, "boost",
        %({"status": "x"}), Facet::RBAC::AuthContext.system,
      )
      acted.should be_a(Facet::ServiceError)
      acted.as(Facet::ServiceError).status.should eq(404)
    end
  end

  it "returns 410 for an action on a tombstoned document" do
    doctype, id = f17_stale_document
    with_db do |db|
      Facet::Document::Delete.call(
        db, F17_DOMAIN, doctype, id, Facet::RBAC::AuthContext.system,
      ).should be_a(Facet::Document::Delete::Result)

      acted = Facet::Document::Action.call(
        db, F17_DOMAIN, doctype, id, "boost",
        %({"status": "x"}), Facet::RBAC::AuthContext.system,
      )
      acted.should be_a(Facet::ServiceError)
      acted.as(Facet::ServiceError).status.should eq(410)
    end
  end

  it "joins an outer transaction for action and delete" do
    doctype, id = f17_stale_document
    with_db do |db|
      Facet::Database.with_transaction(db) do |txn|
        acted = Facet::Document::Action.call(
          txn, F17_DOMAIN, doctype, id, "boost",
          %({"status": "outer"}), Facet::RBAC::AuthContext.system,
        )
        acted.should be_a(Facet::Document::Action::Result)

        deleted = Facet::Document::Delete.call(
          txn, F17_DOMAIN, doctype, id, Facet::RBAC::AuthContext.system,
        )
        deleted.should be_a(Facet::Document::Delete::Result)
      end

      proj = Facet::Mutation::Client.fetch_projection(db, F17_DOMAIN, doctype, id)
      proj.deleted_at.should_not be_nil
    end
  end
end
