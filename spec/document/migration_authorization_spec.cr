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

private def migration_auth_escape_script : String
  <<-LUA
    local export = {}
    function export.create(ctx) end
    function export.migrate_from_1(ctx)
      ctx.root.migrated = true
      ctx.root.owner_id = "bob"
    end
    return export
  LUA
end

private def migration_auth_define_doctype(db, doctype : String, version : Int32, script : String = migration_auth_script) : Nil
  fields = if version > 1
             %({"title": {"type": "string", "filters": ["equality"]}, "owner_id": {"type": "string"}, "migrated": {"type": "boolean"}})
           else
             %({"title": {"type": "string", "filters": ["equality"]}, "owner_id": {"type": "string"}})
           end
  migrations = version > 1 ? %("migrations": {"1": "migrate_from_1"},) : ""
  body = %({"doctype": "#{doctype}", "domain": "#{MIGRATION_AUTH_DOMAIN}", "schema_version": #{version}, #{migrations} "fields": #{fields}, "scopes": {"mine": {"where": {"owner_id": "$self"}}}, "script": #{script.to_json}})
  system = Facet::RBAC::AuthContext.system
  if version == 1
    ensure_domain(db, MIGRATION_AUTH_DOMAIN)
    expect_create_success(Facet::Document::Create.call(db, "core", "DocType", body, system))
  else
    Facet::Doctype::Update.call(db, "#{MIGRATION_AUTH_DOMAIN}.#{doctype}", body).should be_a(Facet::Doctype::Update::Result)
  end
end

private def migration_auth_stale_doc(script : String = migration_auth_script) : {String, String}
  doctype = "P#{unique_suffix}"
  with_db do |db|
    migration_auth_define_doctype(db, doctype, 1, script)
    created = expect_create_success(
      Facet::Document::Create.call(db, MIGRATION_AUTH_DOMAIN, doctype, %({"title": "secret", "owner_id": "alice"}), Facet::RBAC::AuthContext.system)
    )
    migration_auth_define_doctype(db, doctype, 2, script)
    {doctype, created.projection.id}
  end
end

private def migration_auth_stale_pair : {String, String, String}
  doctype = "P#{unique_suffix}"
  with_db do |db|
    migration_auth_define_doctype(db, doctype, 1)
    first = expect_create_success(
      Facet::Document::Create.call(db, MIGRATION_AUTH_DOMAIN, doctype, %({"title": "one", "owner_id": "alice"}), Facet::RBAC::AuthContext.system)
    ).projection.id
    second = expect_create_success(
      Facet::Document::Create.call(db, MIGRATION_AUTH_DOMAIN, doctype, %({"title": "two", "owner_id": "alice"}), Facet::RBAC::AuthContext.system)
    ).projection.id
    migration_auth_define_doctype(db, doctype, 2)
    {doctype, first, second}
  end
end

private def migration_auth_stale_child(
  db : DB::Connection,
  domain : String,
  root : String,
  child : String,
  grand : String,
) : {String, String}
  composition_define_trio(db, domain, root, child, grand)
  root_id = composition_create_root(db, domain, root)
  child_id = composition_create_child(db, domain, child, root_id)
  definition = %({
    "doctype": "#{child}", "domain": "#{domain}", "schema_version": 2,
    "aggregate_root": false, "member_of": "#{root}",
    "fields": {
      "label": {"type": "string"}, "owner_id": {"type": "string"},
      "migrated": {"type": "boolean"}
    },
    "scopes": {"mine": {"where": {"owner_id": "$self"}}},
    "children": {"notes": {"doctype": "#{grand}", "collection": true}},
    "migrations": {"1": "migrate_from_1"},
    "script": #{migration_auth_script.to_json}
  })
  Facet::Doctype::Update.call(db, "#{domain}.#{child}", definition)
    .should be_a(Facet::Doctype::Update::Result)
  {root_id, child_id}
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
    channel = Channel(T | Exception).new(1)
    spawn do
      outcome = begin
        block.call
      rescue ex
        ex
      end
      channel.send(outcome)
    end
    lock_wait = Channel(Exception?).new(1)
    spawn do
      error = begin
        with_db { |db| wait_for_document_lock(db, "the migration lock wait") }
        nil
      rescue ex
        ex
      end
      lock_wait.send(error)
    end
    select
    when worker_outcome = channel.receive
      locker.exec("ROLLBACK")
      raise "migration worker finished before the lock wait: #{worker_outcome.inspect}"
    when lock_error = lock_wait.receive
      raise lock_error if lock_error
    end
    locker.exec("COMMIT")
    outcome = select
    when value = channel.receive
      value
    when timeout 20.seconds
      raise "timed out waiting for the migration operation"
    end
    raise outcome if outcome.is_a?(Exception)
    outcome.as(T)
  ensure
    (locker.exec("ROLLBACK") rescue nil)
    locker.close
    locker_db.close
  end
end

describe "Migration authorization after row locking", tags: "db" do
  it "returns 404 for reads when the row or child parent leaves scope during the lock wait" do
    # returns 404 for a read when the row leaves scope while waiting for the migration lock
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

    # returns 404 when a live child gains a deleted parent while waiting for the migration lock
    domain = MIGRATION_AUTH_DOMAIN
    root = "P#{unique_suffix}"
    child = "#{root}Item"
    grand = "#{root}Note"
    root_id, child_id = with_db do |db|
      ensure_domain(db, domain)
      migration_auth_stale_child(db, domain, root, child, grand)
    end
    ctx = composition_ctx([
      rbac_perm("read", "#{domain}.#{root}"),
      rbac_perm("read", "#{domain}.#{child}"),
    ])
    lock_sql = <<-SQL
      WITH locked AS (
        SELECT id FROM projections WHERE id = $1 FOR UPDATE
      )
      UPDATE projections SET deleted_at = now()
      WHERE id = '#{root_id}' AND EXISTS (SELECT 1 FROM locked)
    SQL

    result = migration_auth_during_row_lock(child_id, lock_sql) do
      with_db { |db| Facet::Document::Read.call(db, domain, child, child_id, ctx) }
    end

    result.should be_a(Facet::ServiceError)
    result.as(Facet::ServiceError).status.should eq(404)
    stored = migration_auth_stored(child, child_id)
    stored.deleted_at.should be_nil
    stored.content["migrated"]?.should be_nil
    with_db do |db|
      Facet::Mutation::Client.fetch_projection(db, domain, root, root_id).deleted_at.should_not be_nil
    end
  end

  it "omits stale list rows and keeps metadata aligned during the lock wait" do
    # omits a list row that leaves scope while waiting for the migration lock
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
    list = result.as(Facet::Document::List::Result)
    list.items.should be_empty
    list.total.should eq(0_i64)
    list.more.should be_false
    list.has_next_page.should be_false

    stored = migration_auth_stored(doctype, id)
    stored.content["owner_id"].as_s.should eq("bob")
    stored.content["migrated"]?.should be_nil

    # keeps list metadata aligned when a stale row leaves scope while waiting for the migration lock
    doctype, first_id, second_id = migration_auth_stale_pair
    ctx = migration_auth_alice_ctx(doctype)

    result = migration_auth_during_row_lock(
      second_id,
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
    list = result.as(Facet::Document::List::Result)
    list.items.size.should eq(1)
    list.items.first.id.should eq(first_id)
    list.total.should eq(1_i64)
    list.more.should be_false
    list.has_next_page.should be_false

    migration_auth_stored(doctype, second_id).content["owner_id"].as_s.should eq("bob")
    migration_auth_stored(doctype, first_id).content["migrated"].as_bool.should be_true
  end

  it "returns 410 for reads deleted during the lock wait or migration recheck" do
    # returns 410 for a read deleted while waiting for the migration lock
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

    # omits a hidden label when a tombstone appears during the migration recheck
    doctype, id = migration_auth_stale_doc
    qualified = "#{MIGRATION_AUTH_DOMAIN}.#{doctype}"
    with_db do |db|
      db.exec(
        <<-SQL,
        UPDATE projections
        SET content = jsonb_set(
          jsonb_set(content, '{fields,salary}', '{"type":"string","tags":["payroll"]}'::jsonb),
          '{display_name}', '"{{ title }} {{ salary }}"'::jsonb
        )
        WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1
        SQL
        qualified,
      )
      db.exec(
        "UPDATE projections SET content = jsonb_set(content, '{salary}', '\"SecretSalary42\"'::jsonb), " \
        "display_name = $4 WHERE domain = $1 AND doc_type = $2 AND id = $3",
        MIGRATION_AUTH_DOMAIN, doctype, id, "secret SecretSalary42",
      )
      Facet::Doctype::DefinitionStore.invalidate(qualified)
    end
    ctx = migration_auth_alice_ctx(doctype)

    result = migration_auth_during_row_lock(
      id,
      "UPDATE projections SET deleted_at = now() WHERE id = $1",
    ) do
      with_db { |db| Facet::Document::Read.call(db, MIGRATION_AUTH_DOMAIN, doctype, id, ctx) }
    end

    result.should be_a(Facet::ServiceError)
    error = result.as(Facet::ServiceError)
    error.status.should eq(410)
    error.meta.not_nil!.has_key?("display_name").should be_false
    error.meta.not_nil!["deleted_at"].should_not be_empty
    migration_auth_stored(doctype, id).content["migrated"]?.should be_nil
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
    list = result.as(Facet::Document::List::Result)
    list.items.should be_empty
    list.total.should eq(0_i64)
    list.more.should be_false
    list.has_next_page.should be_false

    stored = migration_auth_stored(doctype, id)
    stored.deleted_at.should_not be_nil
    stored.content["migrated"]?.should be_nil
  end

  it "returns 404 and keeps the migration when the migrated row leaves scope" do
    doctype, id = migration_auth_stale_doc(migration_auth_escape_script)
    ctx = migration_auth_alice_ctx(doctype)

    result = with_db do |db|
      Facet::Document::Read.call(db, MIGRATION_AUTH_DOMAIN, doctype, id, ctx)
    end

    result.should be_a(Facet::ServiceError)
    result.as(Facet::ServiceError).status.should eq(404)

    stored = migration_auth_stored(doctype, id)
    stored.content["migrated"].as_bool.should be_true
    stored.content["owner_id"].as_s.should eq("bob")
  end

  it "omits a list row that the migration itself moves out of scope" do
    doctype, id = migration_auth_stale_doc(migration_auth_escape_script)
    ctx = migration_auth_alice_ctx(doctype)

    result = with_db do |db|
      Facet::Document::List.call(
        db, MIGRATION_AUTH_DOMAIN, doctype,
        filters: {} of String => JSON::Any,
        sort: ["id"],
        page: 1,
        items_per_page: 100,
        auth_context: ctx,
      )
    end

    result.should be_a(Facet::Document::List::Result)
    list = result.as(Facet::Document::List::Result)
    list.items.should be_empty
    list.total.should eq(0_i64)
    list.more.should be_false
    list.has_next_page.should be_false

    stored = migration_auth_stored(doctype, id)
    stored.content["migrated"].as_bool.should be_true
    stored.content["owner_id"].as_s.should eq("bob")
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

  it "keeps skip_authorization list semantics and omits stale filter rows during the lock wait" do
    # keeps skip_authorization semantics for list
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

    # omits a stale list row that leaves the filter while waiting for the migration lock when authorization is skipped
    doctype, id = migration_auth_stale_doc
    ctx = migration_auth_alice_ctx(doctype)

    result = migration_auth_during_row_lock(
      id,
      %(UPDATE projections SET content = jsonb_set(content, '{title}', '"changed"'::jsonb) WHERE id = $1),
    ) do
      with_db do |db|
        Facet::Document::List.call(
          db, MIGRATION_AUTH_DOMAIN, doctype,
          filters: {"title" => JSON::Any.new("secret")},
          sort: ["id"],
          page: 1,
          items_per_page: 100,
          auth_context: ctx,
          skip_authorization: true,
        )
      end
    end

    result.should be_a(Facet::Document::List::Result)
    list = result.as(Facet::Document::List::Result)
    list.items.should be_empty
    list.total.should eq(0_i64)
    list.more.should be_false
    list.has_next_page.should be_false

    stored = migration_auth_stored(doctype, id)
    stored.content["title"].as_s.should eq("changed")
    stored.content["migrated"]?.should be_nil
  end
end
