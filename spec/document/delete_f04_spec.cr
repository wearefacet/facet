# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"
require "../support/doctype_helper"
require "../support/rbac_helper"

# F04 cascade delete: owned children use the same composition model as a
# direct nested delete (complete live chain, ancestor read and row scope,
# per-level delete grants, and per-level app-grant ceiling).

private def f04d_system : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.system
end

private def f04d_define_trio(db, domain : String, root : String, child : String, grand : String) : Nil
  root_defn = %({
    "doctype": "#{root}",
    "domain": "#{domain}",
    "aggregate_root": true,
    "search": "{{ display_name }}",
    "fields": {"name": {"type": "string"}, "owner_id": {"type": "string"}},
    "scopes": {"mine": {"where": {"owner_id": "$self"}}},
    "children": {"items": {"doctype": "#{child}", "collection": true}}
  })
  child_defn = %({
    "doctype": "#{child}",
    "domain": "#{domain}",
    "aggregate_root": false,
    "member_of": "#{root}",
    "fields": {"label": {"type": "string"}, "owner_id": {"type": "string"}},
    "scopes": {"mine": {"where": {"owner_id": "$self"}}},
    "children": {"notes": {"doctype": "#{grand}", "collection": true}}
  })
  grand_defn = %({
    "doctype": "#{grand}",
    "domain": "#{domain}",
    "aggregate_root": false,
    "member_of": "#{child}",
    "fields": {"body": {"type": "string"}}
  })

  Facet::Doctype::DefinitionStore.invalidate("#{domain}.#{root}")
  Facet::Doctype::DefinitionStore.invalidate("#{domain}.#{child}")
  Facet::Doctype::DefinitionStore.invalidate("#{domain}.#{grand}")
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", root_defn, f04d_system))
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", child_defn, f04d_system))
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", grand_defn, f04d_system))
end

private def f04d_create_root(db, domain : String, root : String, owner : String = "alice") : String
  result = Facet::Document::Create.call(
    db, domain, root, %({"name": "Root", "owner_id": "#{owner}"}), f04d_system,
  )
  expect_create_success(result).projection.id
end

private def f04d_create_child(db, domain : String, child : String, parent_id : String, owner : String = "alice") : String
  result = Facet::Document::Create.call(
    db, domain, child, %({"label": "Child", "owner_id": "#{owner}"}), f04d_system,
    meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
  )
  expect_create_success(result).projection.id
end

private def f04d_create_grand(db, domain : String, grand : String, parent_id : String) : String
  result = Facet::Document::Create.call(
    db, domain, grand, %({"body": "Note"}), f04d_system,
    meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
  )
  expect_create_success(result).projection.id
end

private def f04d_ctx(perms : Array(Facet::RBAC::Permission), account_id : String = "alice") : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role(perms, "f04d_role"))
end

private def f04d_app_ctx(role : Facet::RBAC::ActiveRole, grants_json : String) : Facet::RBAC::AuthContext
  content = JSON.parse(%({"grants": #{grants_json}}))
  app = Facet::RBAC::AppScope.from_content("app_f04d", content)
  effective = Facet::RBAC::GrantResolver.resolve(app, role)
  Facet::RBAC::AuthContext.app_scoped("alice", role, effective, "app_f04d")
end

private def f04d_live?(db, domain : String, doc_type : String, doc_id : String) : Bool
  db.query_one(
    "SELECT deleted_at IS NULL FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3",
    domain, doc_type, doc_id,
    as: Bool,
  )
end

describe "F04 cascade delete composition" do
  it "tombstones a three-level tree when every ancestor is readable and every delete level is allowed" do
    with_temp_doctype("f04cascok") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Child"
      grand = "#{root}Note"
      f04d_define_trio(db, domain, root, child, grand)

      root_id = f04d_create_root(db, domain, root)
      child_id = f04d_create_child(db, domain, child, root_id)
      grand_id = f04d_create_grand(db, domain, grand, child_id)

      ctx = f04d_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("delete", "#{domain}.#{root}"),
        rbac_perm("delete", "#{domain}.#{child}"),
        rbac_perm("delete", "#{domain}.#{grand}"),
      ])
      result = Facet::Document::Delete.call(db, domain, root, root_id, ctx)
      result.should be_a(Facet::Document::Delete::Result)

      f04d_live?(db, domain, root, root_id).should be_false
      f04d_live?(db, domain, child, child_id).should be_false
      f04d_live?(db, domain, grand, grand_id).should be_false
    end
  end

  it "aborts the cascade before any write when an ancestor lacks read access" do
    with_temp_doctype("f04cascnoread") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Child"
      grand = "#{root}Note"
      f04d_define_trio(db, domain, root, child, grand)

      root_id = f04d_create_root(db, domain, root)
      child_id = f04d_create_child(db, domain, child, root_id)
      grand_id = f04d_create_grand(db, domain, grand, child_id)

      ctx = f04d_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("delete", "#{domain}.#{root}"),
        rbac_perm("delete", "#{domain}.#{child}"),
        rbac_perm("delete", "#{domain}.#{grand}"),
      ])
      result = Facet::Document::Delete.call(db, domain, root, root_id, ctx)
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(404)

      f04d_live?(db, domain, root, root_id).should be_true
      f04d_live?(db, domain, child, child_id).should be_true
      f04d_live?(db, domain, grand, grand_id).should be_true
    end
  end

  it "aborts the cascade before any write when an ancestor row is out of scope" do
    with_temp_doctype("f04cascscope") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Child"
      grand = "#{root}Note"
      f04d_define_trio(db, domain, root, child, grand)

      root_id = f04d_create_root(db, domain, root)
      child_id = f04d_create_child(db, domain, child, root_id, owner: "bob")
      grand_id = f04d_create_grand(db, domain, grand, child_id)

      ctx = f04d_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("read", "#{domain}.#{child}", ["$mine"]),
        rbac_perm("delete", "#{domain}.#{root}"),
        rbac_perm("delete", "#{domain}.#{child}"),
        rbac_perm("delete", "#{domain}.#{grand}"),
      ])
      result = Facet::Document::Delete.call(db, domain, root, root_id, ctx)
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(404)

      f04d_live?(db, domain, root, root_id).should be_true
      f04d_live?(db, domain, child, child_id).should be_true
      f04d_live?(db, domain, grand, grand_id).should be_true
    end
  end

  it "applies the per-level app-grant ceiling to a cascade child" do
    with_temp_doctype("f04cascapp") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Child"
      grand = "#{root}Note"
      f04d_define_trio(db, domain, root, child, grand)

      root_id = f04d_create_root(db, domain, root)
      child_id = f04d_create_child(db, domain, child, root_id)
      grand_id = f04d_create_grand(db, domain, grand, child_id)

      role = rbac_role([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("delete", "#{domain}.#{root}"),
        rbac_perm("delete", "#{domain}.#{child}"),
        rbac_perm("delete", "#{domain}.#{grand}"),
      ], "f04d_app_role")
      ctx = f04d_app_ctx(role, %([
        {"target": "#{domain}.#{root}", "actions": [{"name": "read", "required": true}, {"name": "delete", "required": true}]},
        {"target": "#{domain}.#{child}", "actions": [{"name": "read", "required": true}, {"name": "delete", "required": true}]},
        {"target": "#{domain}.#{grand}", "actions": [{"name": "read", "required": true}]}
      ]))

      result = Facet::Document::Delete.call(db, domain, root, root_id, ctx)
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(403)

      f04d_live?(db, domain, root, root_id).should be_true
      f04d_live?(db, domain, child, child_id).should be_true
      f04d_live?(db, domain, grand, grand_id).should be_true
    end
  end
end
