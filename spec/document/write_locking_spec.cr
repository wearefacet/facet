# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"
require "../support/composition_helper"

private WRITE_LOCK_DOMAIN = "writelock"

private def write_lock_define_version(db, doctype, version) : Nil
  script = <<-LUA
    local export = {}
    function export.create(ctx) end
    function export.migrate_from_1(ctx) ctx.root.priority = "normal" end
    function export.boost(ctx, args) ctx.root.status = args.status end
    return export
  LUA
  migrations = version > 1 ? %("migrations": {"1": "migrate_from_1"},) : ""
  actions = %("actions": {"boost": {"args": {"status": {"type": "string", "required": true}}}},)
  body = %({"doctype": "#{doctype}", "domain": "#{WRITE_LOCK_DOMAIN}", "schema_version": #{version}, #{migrations} #{actions} "fields": {"title": {"type": "string"}, "priority": {"type": "string"}, "status": {"type": "string"}}, "script": #{script.to_json}})
  system = Facet::RBAC::AuthContext.system
  if version == 1
    ensure_domain(db, WRITE_LOCK_DOMAIN)
    Facet::Doctype::Create.call(db, "core", "DocType", body, system).should be_a(Facet::Doctype::Create::Result)
  else
    Facet::Doctype::Update.call(db, "#{WRITE_LOCK_DOMAIN}.#{doctype}", body, system).should be_a(Facet::Doctype::Update::Result)
  end
end

private def write_lock_stale_document : {String, String}
  doctype = "T#{unique_suffix}"
  with_db do |db|
    write_lock_define_version(db, doctype, 1)
    created = Facet::Document::Create.call(
      db, WRITE_LOCK_DOMAIN, doctype, %({"title": "original"}), Facet::RBAC::AuthContext.system,
    )
    created.should be_a(Facet::Document::Create::Result)
    id = created.as(Facet::Document::Create::Result).projection.id
    write_lock_define_version(db, doctype, 2)
    {doctype, id}
  end
end

private def write_lock_during_slow_migration(
  doctype : String,
  id : String,
  &block : DB::Connection -> T
) : {String, T} forall T
  with_db do |admin|
    admin.exec("CREATE OR REPLACE FUNCTION spec_write_lock_slow_migration() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN PERFORM pg_sleep(0.6); RETURN NEW; END $f$")
    admin.exec("CREATE TRIGGER aaa_spec_write_lock_slow_migration BEFORE INSERT ON mutations FOR EACH ROW WHEN (NEW.cause_kind = 'migration') EXECUTE FUNCTION spec_write_lock_slow_migration()")
    begin
      migrated = Channel(String).new(1)
      spawn do
        state = begin
          Facet::Database.with_db(:read_write) do |db|
            result = Facet::Document::Read.call(db, WRITE_LOCK_DOMAIN, doctype, id, Facet::RBAC::AuthContext.system)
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
      admin.exec("DROP TRIGGER IF EXISTS aaa_spec_write_lock_slow_migration ON mutations")
    end
  end
end

describe "Document write locking" do
  it "completes a direct delete while lazy migration runs" do
    doctype, id = write_lock_stale_document
    migration_state, result = write_lock_during_slow_migration(doctype, id) do |db|
      Facet::Document::Delete.call(db, WRITE_LOCK_DOMAIN, doctype, id, Facet::RBAC::AuthContext.system)
    end

    migration_state.should eq("ok")
    result.should be_a(Facet::Document::Delete::Result)
    with_db do |db|
      proj = Facet::Mutation::Client.fetch_projection(db, WRITE_LOCK_DOMAIN, doctype, id)
      proj.deleted_at.should_not be_nil
      proj.content["priority"].as_s.should eq("normal")
    end
  end

  it "completes a direct action while lazy migration runs" do
    doctype, id = write_lock_stale_document
    migration_state, result = write_lock_during_slow_migration(doctype, id) do |db|
      Facet::Document::Action.call(
        db, WRITE_LOCK_DOMAIN, doctype, id, "boost",
        %({"status": "boosted"}), Facet::RBAC::AuthContext.system,
      )
    end

    migration_state.should eq("ok")
    result.should be_a(Facet::Document::Action::Result)
    proj = result.as(Facet::Document::Action::Result).projection
    proj.content["priority"].as_s.should eq("normal")
    proj.content["status"].as_s.should eq("boosted")
  end

  it "joins an outer transaction for action and delete" do
    doctype, id = write_lock_stale_document
    with_db do |db|
      Facet::Database.with_transaction(db) do |txn|
        acted = Facet::Document::Action.call(
          txn, WRITE_LOCK_DOMAIN, doctype, id, "boost",
          %({"status": "outer"}), Facet::RBAC::AuthContext.system,
        )
        acted.should be_a(Facet::Document::Action::Result)

        deleted = Facet::Document::Delete.call(
          txn, WRITE_LOCK_DOMAIN, doctype, id, Facet::RBAC::AuthContext.system,
        )
        deleted.should be_a(Facet::Document::Delete::Result)
      end

      proj = Facet::Mutation::Client.fetch_projection(db, WRITE_LOCK_DOMAIN, doctype, id)
      proj.deleted_at.should_not be_nil
    end
  end

  it "locks the root ancestor before the immediate parent during child create" do
    with_temp_doctype("lock") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      composition_define_trio(db, domain, root, child, grand)

      root_id = composition_create_root(db, domain, root)
      child_id = composition_create_child(db, domain, child, root_id)

      locker_db = db_open
      locker = locker_db.checkout
      outcome_ch = Channel(Facet::Document::Create::Result | Facet::ServiceError).new(1)
      begin
        locker.exec("BEGIN")
        locker.exec("SELECT 1 FROM projections WHERE id = $1 FOR UPDATE", child_id)

        spawn do
          outcome = with_db do |conn|
            composition_create_grand(conn, domain, grand, child_id)
          end
          outcome_ch.send(outcome)
        end

        with_db do |conn|
          wait_for_document_lock(conn, "the create lock wait")
          expect_raises(PQ::PQError) do
            conn.query_one("SELECT 1 FROM projections WHERE id = $1 FOR UPDATE NOWAIT", root_id, as: Int32)
          end
        end

        locker.exec("COMMIT")
        outcome = outcome_ch.receive
        expect_create_success(outcome)
      ensure
        (locker.exec("ROLLBACK") rescue nil)
        locker.close
        locker_db.close
      end
    end
  end
end
