# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../../src/document"
require "../../src/rbac"

def composition_system : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.system
end

def composition_define_trio(db : DB::Connection, domain : String, root : String, child : String, grand : String) : Nil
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

  {
    {root_defn, root},
    {child_defn, child},
    {grand_defn, grand},
  }.each do |definition, doctype|
    Facet::Doctype::DefinitionStore.invalidate("#{domain}.#{doctype}")
    expect_create_success(Facet::Document::Create.call(db, "core", "DocType", definition, composition_system))
  end
end

def composition_create_root(db : DB::Connection, domain : String, root : String, owner : String = "alice") : String
  result = Facet::Document::Create.call(
    db, domain, root, %({"name": "Root", "owner_id": "#{owner}"}), composition_system,
  )
  expect_create_success(result).projection.id
end

def composition_create_child(
  db : DB::Connection,
  domain : String,
  child : String,
  parent_id : String,
  owner : String = "alice",
) : String
  result = Facet::Document::Create.call(
    db, domain, child, %({"label": "Child", "owner_id": "#{owner}"}), composition_system,
    meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
  )
  expect_create_success(result).projection.id
end

def composition_create_grand(
  db : DB::Connection,
  domain : String,
  grand : String,
  parent_id : String,
  auth_context : Facet::RBAC::AuthContext = composition_system,
  authorize_path : Array(String)? = nil,
) : Facet::Document::Create::Result | Facet::ServiceError
  Facet::Document::Create.call(
    db, domain, grand, %({"body": "Note"}), auth_context,
    meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
    authorize_path: authorize_path,
  )
end

def composition_create_grand_id(db : DB::Connection, domain : String, grand : String, parent_id : String) : String
  expect_create_success(composition_create_grand(db, domain, grand, parent_id)).projection.id
end

def composition_ctx(
  perms : Array(Facet::RBAC::Permission),
  account_id : String = "alice",
) : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role(perms, "composition_role"))
end

def composition_app_ctx(
  role : Facet::RBAC::ActiveRole,
  grants_json : String,
  account_id : String = "alice",
) : Facet::RBAC::AuthContext
  content = JSON.parse(%({"grants": #{grants_json}}))
  app = Facet::RBAC::AppScope.from_content("app_composition", content)
  effective = Facet::RBAC::GrantResolver.resolve(app, role)
  Facet::RBAC::AuthContext.app_scoped(account_id, role, effective, "app_composition")
end

def composition_count(db : DB::Connection, domain : String, doc_type : String) : Int64
  db.query_one(
    "SELECT count(*) FROM projections WHERE domain = $1 AND doc_type = $2",
    domain, doc_type, as: Int64)
end

def composition_live?(db : DB::Connection, domain : String, doc_type : String, doc_id : String) : Bool
  db.query_one(
    "SELECT deleted_at IS NULL FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3",
    domain, doc_type, doc_id, as: Bool)
end

def wait_for_document_lock(db : DB::Connection, description : String) : Nil
  deadline = Time.utc + 5.seconds
  loop do
    waiting = db.query_one(
      "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'",
      as: Int64,
    )
    return if waiting > 0
    raise "timed out waiting for #{description}" if Time.utc > deadline
    sleep 10.milliseconds
  end
end
