# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/http/server"
require "../../src/document"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/doctype_helper"

HTTPTest.init

# Lazy migration must never change the lifecycle of a row, and must never
# overwrite a write that committed while the migration ran.

private LAZY_MIGRATION_DOMAIN = "lazymig"

private def define_version(db, doctype, version) : Nil
  script = "local e = {}\nfunction e.create(ctx) end\nfunction e.migrate_from_1(ctx) ctx.root.priority = 'normal' end\nreturn e"
  migrations = version > 1 ? %("migrations": {"1": "migrate_from_1"},) : ""
  body = %({"doctype": "#{doctype}", "domain": "#{LAZY_MIGRATION_DOMAIN}", "schema_version": #{version}, #{migrations} "fields": {"title": {"type": "string"}, "priority": {"type": "string"}}, "script": #{script.to_json}})
  system = Facet::RBAC::AuthContext.system
  if version == 1
    ensure_domain(db, LAZY_MIGRATION_DOMAIN)
    Facet::Doctype::Create.call(db, "core", "DocType", body, system).should be_a(Facet::Doctype::Create::Result)
  else
    Facet::Doctype::Update.call(db, "#{LAZY_MIGRATION_DOMAIN}.#{doctype}", body, system).should be_a(Facet::Doctype::Update::Result)
  end
end

# A document one schema version behind its definition. Returns {doctype, id}.
private def stale_document(*, deleted : Bool = false, pruned : Bool = false) : {String, String}
  doctype = "T#{unique_suffix}"
  with_db do |db|
    define_version(db, doctype, 1)
    id = create_doc_id_http(LAZY_MIGRATION_DOMAIN, doctype, %({"title": "original"}))
    delete_document_http(LAZY_MIGRATION_DOMAIN, doctype, id).status_code.should eq(204) if deleted
    db.exec("UPDATE projections SET content = '{}', links = '[]', search = NULL WHERE id = $1", id) if pruned
    define_version(db, doctype, 2)
    {doctype, id}
  end
end

private def stored(doctype, id) : Facet::Mutation::Client::Projection
  with_db { |db| Facet::Mutation::Client.fetch_projection(db, LAZY_MIGRATION_DOMAIN, doctype, id) }
end

private def request_lazy_migration(kind, doctype, id) : HTTP::Client::Response
  kind == "list" ? list_documents_http(LAZY_MIGRATION_DOMAIN, doctype) : get_document_http(LAZY_MIGRATION_DOMAIN, doctype, id)
end

# Advisory-lock key for holding the migration's snapshot insert open.
private LAZY_MIGRATION_LOCK_KEY = 918_273_641_i64

# Blocks until a lock of *locktype* is waiting in the current database, or
# raises after a bounded deadline (the old sleep-based fixture parked for a
# fixed time; a missing waiter now fails loudly instead of passing late).
#
# `transactionid` locks carry a null `database` in `pg_locks`, while advisory
# locks carry the database oid, so both shapes match. When *concurrent* is
# given, a failure or an early return of that fiber aborts the wait at once.
private def wait_for_blocked_lock(
  admin : DB::Connection,
  locktype : String,
  label : String,
  concurrent : Channel(Exception?)? = nil,
) : Nil
  deadline = Time.instant + 5.seconds
  loop do
    waiting = admin.query_one(
      "SELECT count(*) FROM pg_locks WHERE locktype = $1 AND NOT granted " \
      "AND (database = (SELECT oid FROM pg_database WHERE datname = current_database()) OR database IS NULL)",
      locktype, as: Int64)
    return if waiting > 0
    raise "timed out waiting for #{label}" if Time.instant >= deadline
    if channel = concurrent
      outcome = select
      when result = channel.receive
        result
      when timeout(2.milliseconds)
        :timeout
      end
      case outcome
      when :timeout
        # Keep polling.
      when Exception
        raise outcome
      else
        raise "the concurrent write returned before #{label}"
      end
    else
      sleep 2.milliseconds
    end
  end
end

# Holds the migration's snapshot insert open, so a concurrent request lands
# between the re-read of the row and the write. Yields while it is held.
#
# The trigger waits on an advisory lock this fiber holds instead of a fixed
# `pg_sleep(0.6)`: the migration already owns the row lock, so the concurrent
# write queues behind it (detected through `pg_locks`) and both proceed as
# soon as the lock is released. This keeps the same ordering without the
# 0.8 S of real sleeps each scenario paid.
private def during_lazy_migration(kind, doctype, id, &block : ->) : HTTP::Client::Response
  with_db do |admin|
    admin.exec("CREATE OR REPLACE FUNCTION spec_slow_migration() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN PERFORM pg_advisory_xact_lock(#{LAZY_MIGRATION_LOCK_KEY}); RETURN NEW; END $f$")
    admin.exec("CREATE TRIGGER aaa_spec_slow_migration BEFORE INSERT ON mutations FOR EACH ROW WHEN (NEW.cause_kind = 'migration') EXECUTE FUNCTION spec_slow_migration()")
    admin.exec("SELECT pg_advisory_lock(#{LAZY_MIGRATION_LOCK_KEY})")
    begin
      done = Channel(HTTP::Client::Response).new(1)
      spawn { done.send(request_lazy_migration(kind, doctype, id)) }
      wait_for_blocked_lock(admin, "advisory", "the lazy migration trigger")

      concurrent = Channel(Exception?).new(1)
      spawn do
        begin
          block.call
          concurrent.send(nil)
        rescue ex
          concurrent.send(ex)
        end
      end
      # The migration owns the row lock while its trigger waits, so the
      # concurrent write is queued on that transaction id.
      wait_for_blocked_lock(admin, "transactionid", "the concurrent write row lock", concurrent)

      admin.exec("SELECT pg_advisory_unlock(#{LAZY_MIGRATION_LOCK_KEY})")
      response = done.receive
      if ex = concurrent.receive
        raise ex
      end
      response
    ensure
      admin.exec("SELECT pg_advisory_unlock(#{LAZY_MIGRATION_LOCK_KEY})") rescue nil
      admin.exec("DROP TRIGGER IF EXISTS aaa_spec_slow_migration ON mutations")
    end
  end
end

describe "Lazy migration integrity", tags: "db" do
  it "preserves deleted rows and concurrent writes across list and read paths" do
    # leaves a tombstone deleted when the trash is listed
    doctype, id = stale_document(deleted: true)
    list_documents_http(LAZY_MIGRATION_DOMAIN, doctype, "deleted=true").status_code.should eq(200)
    stored(doctype, id).deleted_at.should_not be_nil

    # does not bring a pruned tombstone back as an empty live document
    reset_spec_state
    doctype, id = stale_document(deleted: true, pruned: true)
    list_documents_http(LAZY_MIGRATION_DOMAIN, doctype, "deleted=true").status_code.should eq(200)
    stored(doctype, id).deleted_at.should_not be_nil

    {"list", "read"}.each do |kind|
      # keeps an update that commits during a #{kind}
      reset_spec_state
      doctype, id = stale_document
      response = during_lazy_migration(kind, doctype, id) do
        patch_document_http(LAZY_MIGRATION_DOMAIN, doctype, id, %({"title": "edited"})).status_code.should eq(200)
      end
      response.status_code.should eq(200)
      stored(doctype, id).content["title"].as_s.should eq("edited")

      # keeps a delete that commits during a #{kind}
      reset_spec_state
      doctype, id = stale_document
      response = during_lazy_migration(kind, doctype, id) do
        delete_document_http(LAZY_MIGRATION_DOMAIN, doctype, id).status_code.should eq(204)
      end
      response.status_code.should eq(200)
      stored(doctype, id).deleted_at.should_not be_nil
    end
  end
end
