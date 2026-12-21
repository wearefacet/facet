# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"

# F18: lazy migration must re-check row authorization on the current row
# after acquiring the row lock. A row that leaves scope (or is deleted)
# while the read/list waits for the lock must not leak old content or get
# migrated.

private F18_DOMAIN = "postlock"

private def f18_script : String
  <<-LUA
    local export = {}
    function export.create(ctx) end
    function export.migrate_from_1(ctx)
      ctx.root.migrated = true
    end
    return export
  LUA
end

private def f18_define_doctype(db, doctype : String, version : Int32) : Nil
  fields = if version > 1
             %({"title": {"type": "string"}, "owner_id": {"type": "string"}, "migrated": {"type": "boolean"}})
           else
             %({"title": {"type": "string"}, "owner_id": {"type": "string"}})
           end
  migrations = version > 1 ? %("migrations": {"1": "migrate_from_1"},) : ""
  body = %({"doctype": "#{doctype}", "domain": "#{F18_DOMAIN}", "schema_version": #{version}, #{migrations} "fields": #{fields}, "scopes": {"mine": {"where": {"owner_id": "$self"}}}, "script": #{f18_script.to_json}})
  system = Facet::RBAC::AuthContext.system
  if version == 1
    ensure_domain(db, F18_DOMAIN)
    expect_create_success(Facet::Document::Create.call(db, "core", "DocType", body, system))
  else
    Facet::Doctype::Update.call(db, "#{F18_DOMAIN}.#{doctype}", body).should be_a(Facet::Doctype::Update::Result)
  end
end

# Builds a stale v1 document owned by alice and bumps the doctype to v2.
private def f18_stale_doc : {String, String}
  doctype = "P#{unique_suffix}"
  with_db do |db|
    f18_define_doctype(db, doctype, 1)
    created = expect_create_success(
      Facet::Document::Create.call(db, F18_DOMAIN, doctype, %({"title": "secret", "owner_id": "alice"}), Facet::RBAC::AuthContext.system)
    )
    f18_define_doctype(db, doctype, 2)
    {doctype, created.projection.id}
  end
end

private def f18_alice_ctx(doctype : String) : Facet::RBAC::AuthContext
  role = rbac_role([rbac_perm("read", "#{F18_DOMAIN}.#{doctype}", ["$mine"])], "f18_reader")
  Facet::RBAC::AuthContext.authenticated("alice", role)
end

private def f18_stored(doctype : String, id : String) : Facet::Mutation::Client::Projection
  with_db { |db| Facet::Mutation::Client.fetch_projection(db, F18_DOMAIN, doctype, id) }
end

# Waits until another backend is blocked waiting on a lock, proving the
# spawned read/list reached the migration row lock.
private def f18_wait_for_lock_wait(db : DB::Connection) : Nil
  deadline = Time.utc + 5.seconds
  loop do
    waiting = db.query_one(
      "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'",
      as: Int64
    )
    return if waiting > 0
    raise "timed out waiting for the migration lock wait" if Time.utc > deadline
    sleep 10.milliseconds
  end
end

# Holds a row lock after `lock_sql` on a standalone connection while the
# spawned block runs the read/list, then commits the blocking update.
private def f18_during_row_lock(id : String, lock_sql : String, &block : -> T) : T forall T
  locker_db = db_open
  locker = locker_db.checkout
  begin
    locker.exec("BEGIN")
    locker.exec(lock_sql, id)
    channel = Channel(T).new(1)
    spawn { channel.send(block.call) }
    with_db { |db| f18_wait_for_lock_wait(db) }
    locker.exec("COMMIT")
    channel.receive
  ensure
    (locker.exec("ROLLBACK") rescue nil)
    locker.close
    locker_db.close
  end
end

describe "Post-lock authorization during lazy migration" do
  it "returns 404 for a read when the row leaves scope while waiting for the migration lock" do
    doctype, id = f18_stale_doc
    ctx = f18_alice_ctx(doctype)

    result = f18_during_row_lock(
      id,
      %(UPDATE projections SET content = jsonb_set(content, '{owner_id}', '"bob"'::jsonb) WHERE id = $1),
    ) do
      with_db { |db| Facet::Document::Read.call(db, F18_DOMAIN, doctype, id, ctx) }
    end

    result.should be_a(Facet::ServiceError)
    result.as(Facet::ServiceError).status.should eq(404)

    stored = f18_stored(doctype, id)
    stored.content["owner_id"].as_s.should eq("bob")
    stored.content["migrated"]?.should be_nil
  end

  it "omits a list row that leaves scope while waiting for the migration lock" do
    doctype, id = f18_stale_doc
    ctx = f18_alice_ctx(doctype)

    result = f18_during_row_lock(
      id,
      %(UPDATE projections SET content = jsonb_set(content, '{owner_id}', '"bob"'::jsonb) WHERE id = $1),
    ) do
      with_db do |db|
        Facet::Document::List.call(
          db, F18_DOMAIN, doctype,
          filters: {} of String => JSON::Any,
          sort: ["id"],
          page: 1,
          items_per_page: 100,
          auth_context: ctx,
        )
      end
    end

    result.should be_a(Facet::Document::List::Result)
    result.as(Facet::Document::List::Result).items.should be_empty

    stored = f18_stored(doctype, id)
    stored.content["owner_id"].as_s.should eq("bob")
    stored.content["migrated"]?.should be_nil
  end

  it "returns 410 for a read deleted while waiting for the migration lock" do
    doctype, id = f18_stale_doc
    ctx = f18_alice_ctx(doctype)

    result = f18_during_row_lock(
      id,
      "UPDATE projections SET deleted_at = now() WHERE id = $1",
    ) do
      with_db { |db| Facet::Document::Read.call(db, F18_DOMAIN, doctype, id, ctx) }
    end

    result.should be_a(Facet::ServiceError)
    result.as(Facet::ServiceError).status.should eq(410)
    f18_stored(doctype, id).deleted_at.should_not be_nil
  end

  it "returns 404 for a read deleted and moved out of scope while waiting for the migration lock" do
    doctype, id = f18_stale_doc
    ctx = f18_alice_ctx(doctype)

    result = f18_during_row_lock(
      id,
      %(UPDATE projections SET deleted_at = now(), content = jsonb_set(content, '{owner_id}', '"bob"'::jsonb) WHERE id = $1),
    ) do
      with_db { |db| Facet::Document::Read.call(db, F18_DOMAIN, doctype, id, ctx) }
    end

    result.should be_a(Facet::ServiceError)
    result.as(Facet::ServiceError).status.should eq(404)
    stored = f18_stored(doctype, id)
    stored.deleted_at.should_not be_nil
    stored.content["owner_id"].as_s.should eq("bob")
    stored.content["migrated"]?.should be_nil
  end

  it "omits a list row deleted while waiting for the migration lock" do
    doctype, id = f18_stale_doc
    ctx = f18_alice_ctx(doctype)

    result = f18_during_row_lock(
      id,
      "UPDATE projections SET deleted_at = now() WHERE id = $1",
    ) do
      with_db do |db|
        Facet::Document::List.call(
          db, F18_DOMAIN, doctype,
          filters: {} of String => JSON::Any,
          sort: ["id"],
          page: 1,
          items_per_page: 100,
          auth_context: ctx,
        )
      end
    end

    result.should be_a(Facet::Document::List::Result)
    result.as(Facet::Document::List::Result).items.should be_empty

    stored = f18_stored(doctype, id)
    stored.deleted_at.should_not be_nil
    stored.content["migrated"]?.should be_nil
  end

  it "keeps skip_authorization semantics for read" do
    doctype, id = f18_stale_doc
    with_db do |db|
      db.exec(%(UPDATE projections SET content = jsonb_set(content, '{owner_id}', '"bob"'::jsonb) WHERE id = $1), id)
    end
    ctx = f18_alice_ctx(doctype)

    result = with_db do |db|
      Facet::Document::Read.call(db, F18_DOMAIN, doctype, id, ctx, skip_authorization: true)
    end

    result.should be_a(Facet::Document::Read::Result)
    result.as(Facet::Document::Read::Result).projection.content["migrated"].as_bool.should be_true
  end

  it "keeps skip_authorization semantics for list" do
    doctype, id = f18_stale_doc
    with_db do |db|
      db.exec(%(UPDATE projections SET content = jsonb_set(content, '{owner_id}', '"bob"'::jsonb) WHERE id = $1), id)
    end
    ctx = f18_alice_ctx(doctype)

    result = with_db do |db|
      Facet::Document::List.call(
        db, F18_DOMAIN, doctype,
        filters: {} of String => JSON::Any,
        sort: ["id"],
        page: 1,
        items_per_page: 100,
        auth_context: ctx,
        skip_authorization: true,
      )
    end

    result.should be_a(Facet::Document::List::Result)
    items = result.as(Facet::Document::List::Result).items
    items.size.should eq(1)
    items.first.content["migrated"].as_bool.should be_true
  end
end
