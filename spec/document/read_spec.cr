# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"
require "../support/composition_helper"

private def create_read_tombstone(db : DB::Connection, domain : String, doctype : String, owner_id : String) : String
  ensure_domain(db, domain)
  create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"title": {"type": "string"}, "owner_id": {"type": "string"}}, "scopes": {"mine": {"where": {"owner_id": "$self"}}}})
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

  created = expect_create_success(Facet::Document::Create.call(
    db, domain, doctype,
    %({"title": "Owned", "owner_id": "#{owner_id}"}),
    Facet::RBAC::AuthContext.system
  ))
  doc_id = created.projection.id
  Facet::Document::Delete.call(
    db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system
  ).should be_a(Facet::Document::Delete::Result)
  doc_id
end

describe Facet::Document::Read, tags: "db" do
  it "reads an existing document" do
    with_temp_doctype("readtest") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"title": {"type": "string", "required": true}}})
      result = Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system)
      expect_create_success(result)

      doc_body = %({"title": "Readable"})
      doc_res = Facet::Document::Create.call(db, domain, doctype, doc_body, Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id

      result = Facet::Document::Read.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::Document::Read::Result)
      read = result.as(Facet::Document::Read::Result)
      read.projection.content["title"].as_s.should eq("Readable")
      read.migrated.should be_false
    end
  end

  it "returns 404 for a non-existent document" do
    with_temp_doctype("readnf") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"title": {"type": "string"}}})
      result = Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system)
      expect_create_success(result)

      result = Facet::Document::Read.call(db, domain, doctype, "nonexistent", Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(404)
      err.message.should contain("not found")
    end
  end

  it "returns 410 for a deleted document" do
    with_temp_doctype("readdel") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"title": {"type": "string"}}})
      result = Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system)
      expect_create_success(result)

      doc_body = %({"title": "DeleteMe"})
      doc_res = Facet::Document::Create.call(db, domain, doctype, doc_body, Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id

      Facet::Document::Delete.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)

      result = Facet::Document::Read.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(410)
      err.message.should contain("was deleted")
    end
  end

  it "returns 410 for a scoped owner read of a visible tombstone" do
    with_temp_doctype("readtombscope") do |db, domain, doctype|
      doc_id = create_read_tombstone(db, domain, doctype, "alice")
      role = rbac_role([
        rbac_perm("read", "#{domain}.#{doctype}", ["$mine"]),
      ])
      auth = Facet::RBAC::AuthContext.authenticated("alice", role)

      result = Facet::Document::Read.call(db, domain, doctype, doc_id, auth)

      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(410)
      err.message.should contain("was deleted")
    end
  end

  it "returns 404 for an out-of-scope read of a tombstone" do
    with_temp_doctype("readtombscope") do |db, domain, doctype|
      doc_id = create_read_tombstone(db, domain, doctype, "alice")
      role = rbac_role([
        rbac_perm("read", "#{domain}.#{doctype}", ["$mine"]),
      ])
      auth = Facet::RBAC::AuthContext.authenticated("bob", role)

      result = Facet::Document::Read.call(db, domain, doctype, doc_id, auth)

      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(404)
      err.message.should contain("not found")
    end
  end

  it "returns 404 for an unknown doctype" do
    with_db do |db|
      result = Facet::Document::Read.call(db, "nonexistent", "Unknown", "some-id", Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(404)
      err.message.should contain("Unknown doctype")
    end
  end

  it "applies lazy schema migration when schema_version is behind" do
    with_temp_doctype("readmig") do |db, domain, doctype|
      ensure_domain(db, domain)

      # Create v1 doctype
      script_v1 = <<-LUA
        local export = {}
        function export.create(ctx) end
        return export
      LUA
      defn_v1 = %({"doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1, "fields": {"title": {"type": "string"}}, "script": #{script_v1.to_json}})
      result = Facet::Document::Create.call(db, "core", "DocType", defn_v1, Facet::RBAC::AuthContext.system)
      expect_create_success(result)

      # Create a document at v1
      doc_res = Facet::Document::Create.call(db, domain, doctype, %({"title": "Old"}), Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id

      # Update doctype to v2 with a migration script
      script_v2 = <<-LUA
        local export = {}
        function export.create(ctx) end
        function export.migrate_from_1(ctx)
          ctx.root.migrated = true
        end
        return export
      LUA
      defn_v2 = %({"doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 2, "fields": {"title": {"type": "string"}, "migrated": {"type": "boolean"}}, "migrations": {"1": "migrate_from_1"}, "script": #{script_v2.to_json}})
      update_result = Facet::Doctype::Update.call(db, "#{domain}.#{doctype}", defn_v2)
      update_result.should be_a(Facet::Doctype::Update::Result)

      # Read should trigger lazy migration
      result = Facet::Document::Read.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::Document::Read::Result)
      read = result.as(Facet::Document::Read::Result)
      read.migrated.should be_true
      read.projection.content["migrated"].as_bool.should be_true
    end
  end

  it "returns migrated=false when schema_version is current" do
    with_temp_doctype("readcur") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"title": {"type": "string"}}})
      result = Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system)
      expect_create_success(result)

      doc_res = Facet::Document::Create.call(db, domain, doctype, %({"title": "Current"}), Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id

      result = Facet::Document::Read.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::Document::Read::Result)
      read = result.as(Facet::Document::Read::Result)
      read.migrated.should be_false
    end
  end

  it "returns 404 for a live child under a deleted parent" do
    with_temp_doctype("readliveparent") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      composition_define_trio(db, domain, root, child, grand)
      root_id = composition_create_root(db, domain, root)
      child_id = composition_create_child(db, domain, child, root_id)
      db.exec(
        "UPDATE projections SET deleted_at = now() WHERE domain = $1 AND doc_type = $2 AND id = $3",
        domain, root, root_id,
      )
      ctx = composition_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("read", "#{domain}.#{child}"),
      ])

      result = Facet::Document::Read.call(db, domain, child, child_id, ctx)

      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(404)
    end
  end

  it "omits a tombstone label derived from an invisible field" do
    with_temp_doctype("readlabel") do |db, domain, doctype|
      ensure_domain(db, domain)
      qualified = "#{domain}.#{doctype}"
      definition = %({
        "doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1,
        "aggregate_root": true, "display_name": "{{ name }} {{ salary }}",
        "search": "{{ name }} {{ salary }}",
        "fields": {
          "name": {"type": "string"},
          "salary": {"type": "string", "tags": ["payroll"]}
        }
      })
      Facet::Mutation::Client.create(
        db, "core", "DocType", doc_id: qualified, content: definition,
        meta: %({"parent_id": "#{domain}"}), actioner_id: "system:test",
      )
      Facet::Doctype::DefinitionStore.invalidate(qualified)
      created = expect_create_success(Facet::Document::Create.call(
        db, domain, doctype, %({"name": "Alice", "salary": "SecretSalary42"}),
        Facet::RBAC::AuthContext.system,
      ))
      doc_id = created.projection.id
      Facet::Document::Delete.call(
        db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system
      ).should be_a(Facet::Document::Delete::Result)
      role = Facet::RBAC::ActiveRole.new(
        role_id: "read_label_limited",
        visible_tags: Set{"default"},
        permissions: [Facet::RBAC::Permission.new(action: "read", domain: domain, path: [doctype])],
      )
      auth = Facet::RBAC::AuthContext.authenticated("alice", role)

      result = Facet::Document::Read.call(db, domain, doctype, doc_id, auth)

      result.should be_a(Facet::ServiceError)
      error = result.as(Facet::ServiceError)
      error.status.should eq(410)
      error.meta.not_nil!.has_key?("display_name").should be_false
      error.meta.not_nil!["deleted_at"].should_not be_empty
    end
  end

  it "omits a stored tombstone label computed under an older template" do
    with_temp_doctype("readlabel") do |db, domain, doctype|
      ensure_domain(db, domain)
      qualified = "#{domain}.#{doctype}"
      definition = %({
        "doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1,
        "aggregate_root": true, "display_name": "{{ name }} {{ salary }}",
        "fields": {
          "name": {"type": "string"},
          "salary": {"type": "string", "tags": ["payroll"]}
        }
      })
      Facet::Mutation::Client.create(
        db, "core", "DocType", doc_id: qualified, content: definition,
        meta: %({"parent_id": "#{domain}"}), actioner_id: "system:test",
      )
      Facet::Doctype::DefinitionStore.invalidate(qualified)
      created = expect_create_success(Facet::Document::Create.call(
        db, domain, doctype, %({"name": "Alice", "salary": "SecretSalary42"}),
        Facet::RBAC::AuthContext.system,
      ))
      doc_id = created.projection.id
      Facet::Document::Delete.call(
        db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system
      ).should be_a(Facet::Document::Delete::Result)

      # The current template no longer references the hidden field, but the
      # stored label was computed under the old one.
      updated = %({
        "doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1,
        "aggregate_root": true, "display_name": "{{ name }}",
        "fields": {
          "name": {"type": "string"},
          "salary": {"type": "string", "tags": ["payroll"]}
        }
      })
      db.exec(
        "UPDATE projections SET content = $1::jsonb WHERE domain = 'core' AND doc_type = 'DocType' AND id = $2",
        updated, qualified,
      )
      Facet::Doctype::DefinitionStore.invalidate(qualified)

      auth = Facet::RBAC::AuthContext.authenticated("alice", rbac_role([
        rbac_perm("read", "#{domain}.#{doctype}"),
      ]))
      result = Facet::Document::Read.call(db, domain, doctype, doc_id, auth)

      result.should be_a(Facet::ServiceError)
      error = result.as(Facet::ServiceError)
      error.status.should eq(410)
      error.meta.not_nil!.has_key?("display_name").should be_false
    end
  end

  it "keeps a verified tombstone label for a restricted caller" do
    with_temp_doctype("readlabel") do |db, domain, doctype|
      ensure_domain(db, domain)
      definition = %({
        "doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1,
        "aggregate_root": true, "display_name": "{{ name }}",
        "fields": {"name": {"type": "string"}, "salary": {"type": "string", "tags": ["payroll"]}}
      })
      expect_create_success(Facet::Document::Create.call(
        db, "core", "DocType", definition, Facet::RBAC::AuthContext.system,
      ))
      created = expect_create_success(Facet::Document::Create.call(
        db, domain, doctype, %({"name": "Alice", "salary": "SecretSalary42"}),
        Facet::RBAC::AuthContext.system,
      ))
      doc_id = created.projection.id
      Facet::Document::Delete.call(
        db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system
      ).should be_a(Facet::Document::Delete::Result)

      auth = Facet::RBAC::AuthContext.authenticated("alice", rbac_role([
        rbac_perm("read", "#{domain}.#{doctype}"),
      ]))
      result = Facet::Document::Read.call(db, domain, doctype, doc_id, auth)

      result.should be_a(Facet::ServiceError)
      error = result.as(Facet::ServiceError)
      error.status.should eq(410)
      error.meta.not_nil!["display_name"].should eq("Alice")
    end
  end

  it "omits a tombstone label once the payload is pruned" do
    with_temp_doctype("readlabel") do |db, domain, doctype|
      ensure_domain(db, domain)
      definition = %({
        "doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1,
        "aggregate_root": true, "display_name": "{{ name }}",
        "fields": {"name": {"type": "string"}}
      })
      expect_create_success(Facet::Document::Create.call(
        db, "core", "DocType", definition, Facet::RBAC::AuthContext.system,
      ))
      created = expect_create_success(Facet::Document::Create.call(
        db, domain, doctype, %({"name": "Alice"}), Facet::RBAC::AuthContext.system,
      ))
      doc_id = created.projection.id
      Facet::Document::Delete.call(
        db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system
      ).should be_a(Facet::Document::Delete::Result)
      db.exec(
        "UPDATE projections SET content = '{}'::jsonb, links = '[]'::jsonb, search = NULL " \
        "WHERE domain = $1 AND doc_type = $2 AND id = $3",
        domain, doctype, doc_id,
      )

      auth = Facet::RBAC::AuthContext.authenticated("alice", rbac_role([
        rbac_perm("read", "#{domain}.#{doctype}"),
      ]))
      result = Facet::Document::Read.call(db, domain, doctype, doc_id, auth)

      result.should be_a(Facet::ServiceError)
      error = result.as(Facet::ServiceError)
      error.status.should eq(410)
      error.meta.not_nil!.has_key?("display_name").should be_false
    end
  end

  it "returns the definition row's state as the ETag's second component" do
    with_temp_doctype("readdefstate") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"title": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      doc_res = Facet::Document::Create.call(db, domain, doctype, %({"title": "Stateful"}), Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id

      read = Facet::Document::Read.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system).as(Facet::Document::Read::Result)
      stored = Facet::Doctype::DefinitionStore.fetch_state(db, "#{domain}.#{doctype}")
      read.definition_state.should eq(stored)
      read.definition_state.should_not be_nil
    end
  end
end
