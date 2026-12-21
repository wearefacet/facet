# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"
require "../support/composition_helper"

private MIGRATION_AUTH_DOMAIN = "migauth"

private def migration_auth_script : String
  <<-LUA
    local export = {}
    function export.create(ctx) end
    function export.migrate_from_1(ctx)
      ctx.root.migrated = true
    end
    return export
  LUA
end

private def migration_auth_define_doctype(db, doctype : String, version : Int32) : Nil
  fields = if version > 1
             %({"title": {"type": "string"}, "owner_id": {"type": "string"}, "migrated": {"type": "boolean"}})
           else
             %({"title": {"type": "string"}, "owner_id": {"type": "string"}})
           end
  migrations = version > 1 ? %("migrations": {"1": "migrate_from_1"},) : ""
  body = %({"doctype": "#{doctype}", "domain": "#{MIGRATION_AUTH_DOMAIN}", "schema_version": #{version}, #{migrations} "fields": #{fields}, "scopes": {"mine": {"where": {"owner_id": "$self"}}}, "script": #{migration_auth_script.to_json}})
  system = Facet::RBAC::AuthContext.system
  if version == 1
    ensure_domain(db, MIGRATION_AUTH_DOMAIN)
    expect_create_success(Facet::Document::Create.call(db, "core", "DocType", body, system))
  else
    Facet::Doctype::Update.call(db, "#{MIGRATION_AUTH_DOMAIN}.#{doctype}", body).should be_a(Facet::Doctype::Update::Result)
  end
end

private def migration_auth_stale_doc : {String, String}
  doctype = "P#{unique_suffix}"
  with_db do |db|
    migration_auth_define_doctype(db, doctype, 1)
    created = expect_create_success(
      Facet::Document::Create.call(db, MIGRATION_AUTH_DOMAIN, doctype, %({"title": "secret", "owner_id": "alice"}), Facet::RBAC::AuthContext.system)
    )
    migration_auth_define_doctype(db, doctype, 2)
    {doctype, created.projection.id}
  end
end

private def migration_auth_alice_ctx(doctype : String) : Facet::RBAC::AuthContext
  role = rbac_role([rbac_perm("read", "#{MIGRATION_AUTH_DOMAIN}.#{doctype}", ["$mine"])], "migration_reader")
  Facet::RBAC::AuthContext.authenticated("alice", role)
end

private def migration_auth_stored(doctype : String, id : String) : Facet::Mutation::Client::Projection
  with_db { |db| Facet::Mutation::Client.fetch_projection(db, MIGRATION_AUTH_DOMAIN, doctype, id) }
end

private def migration_auth_during_row_lock(id : String, lock_sql : String, &block : -> T) : T forall T
  locker_db = db_open
  locker = locker_db.checkout
  begin
    locker.exec("BEGIN")
    locker.exec(lock_sql, id)
    channel = Channel(T).new(1)
    spawn { channel.send(block.call) }
    with_db { |db| wait_for_document_lock(db, "the migration lock wait") }
    locker.exec("COMMIT")
    channel.receive
  ensure
    (locker.exec("ROLLBACK") rescue nil)
    locker.close
    locker_db.close
  end
end

describe "Migration authorization after row locking" do
  it "returns 404 for a read when the row leaves scope while waiting for the migration lock" do
    doctype, id = migration_auth_stale_doc
    ctx = migration_auth_alice_ctx(doctype)

    result = migration_auth_during_row_lock(
      id,
      %(UPDATE projections SET content = jsonb_set(content, '{owner_id}', '"bob"'::jsonb) WHERE id = $1),
    ) do
      with_db { |db| Facet::Document::Read.call(db, MIGRATION_AUTH_DOMAIN, doctype, id, ctx) }
    end

    result.should be_a(Facet::ServiceError)
    result.as(Facet::ServiceError).status.should eq(404)

    stored = migration_auth_stored(doctype, id)
    stored.content["owner_id"].as_s.should eq("bob")
    stored.content["migrated"]?.should be_nil
  end

  it "omits a list row that leaves scope while waiting for the migration lock" do
    doctype, id = migration_auth_stale_doc
    ctx = migration_auth_alice_ctx(doctype)

    result = migration_auth_during_row_lock(
      id,
      %(UPDATE projections SET content = jsonb_set(content, '{owner_id}', '"bob"'::jsonb) WHERE id = $1),
    ) do
      with_db do |db|
        Facet::Document::List.call(
          db, MIGRATION_AUTH_DOMAIN, doctype,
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

    stored = migration_auth_stored(doctype, id)
    stored.content["owner_id"].as_s.should eq("bob")
    stored.content["migrated"]?.should be_nil
  end

  it "returns 410 for a read deleted while waiting for the migration lock" do
    doctype, id = migration_auth_stale_doc
    ctx = migration_auth_alice_ctx(doctype)

    result = migration_auth_during_row_lock(
      id,
      "UPDATE projections SET deleted_at = now() WHERE id = $1",
    ) do
      with_db { |db| Facet::Document::Read.call(db, MIGRATION_AUTH_DOMAIN, doctype, id, ctx) }
    end

    result.should be_a(Facet::ServiceError)
    result.as(Facet::ServiceError).status.should eq(410)
    migration_auth_stored(doctype, id).deleted_at.should_not be_nil
  end

  it "returns 404 for a read deleted and moved out of scope while waiting for the migration lock" do
    doctype, id = migration_auth_stale_doc
    ctx = migration_auth_alice_ctx(doctype)

    result = migration_auth_during_row_lock(
      id,
      %(UPDATE projections SET deleted_at = now(), content = jsonb_set(content, '{owner_id}', '"bob"'::jsonb) WHERE id = $1),
    ) do
      with_db { |db| Facet::Document::Read.call(db, MIGRATION_AUTH_DOMAIN, doctype, id, ctx) }
    end

    result.should be_a(Facet::ServiceError)
    result.as(Facet::ServiceError).status.should eq(404)
    stored = migration_auth_stored(doctype, id)
    stored.deleted_at.should_not be_nil
    stored.content["owner_id"].as_s.should eq("bob")
    stored.content["migrated"]?.should be_nil
  end

  it "omits a list row deleted while waiting for the migration lock" do
    doctype, id = migration_auth_stale_doc
    ctx = migration_auth_alice_ctx(doctype)

    result = migration_auth_during_row_lock(
      id,
      "UPDATE projections SET deleted_at = now() WHERE id = $1",
    ) do
      with_db do |db|
        Facet::Document::List.call(
          db, MIGRATION_AUTH_DOMAIN, doctype,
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

    stored = migration_auth_stored(doctype, id)
    stored.deleted_at.should_not be_nil
    stored.content["migrated"]?.should be_nil
  end

  it "keeps skip_authorization semantics for read" do
    doctype, id = migration_auth_stale_doc
    with_db do |db|
      db.exec(%(UPDATE projections SET content = jsonb_set(content, '{owner_id}', '"bob"'::jsonb) WHERE id = $1), id)
    end
    ctx = migration_auth_alice_ctx(doctype)

    result = with_db do |db|
      Facet::Document::Read.call(db, MIGRATION_AUTH_DOMAIN, doctype, id, ctx, skip_authorization: true)
    end

    result.should be_a(Facet::Document::Read::Result)
    result.as(Facet::Document::Read::Result).projection.content["migrated"].as_bool.should be_true
  end

  it "keeps skip_authorization semantics for list" do
    doctype, id = migration_auth_stale_doc
    with_db do |db|
      db.exec(%(UPDATE projections SET content = jsonb_set(content, '{owner_id}', '"bob"'::jsonb) WHERE id = $1), id)
    end
    ctx = migration_auth_alice_ctx(doctype)

    result = with_db do |db|
      Facet::Document::List.call(
        db, MIGRATION_AUTH_DOMAIN, doctype,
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
