# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/rbac"
require "../../src/doctype"
require "../../src/document/create"
require "../../src/document/action"
require "../../src/iam"

# F03-N2 — a named action that writes a field the caller cannot see is
# refused with `403` and leaves a `field_write_denied` `iam.LoginEvent`
# row. The refused write is not a mutation, so the audit surface
# (`mutations`) cannot record it; the security event is the trace.

# Registers a doctype with one visible and one invisible field, plus two
# actions: one writes the invisible field, one writes the visible field.
private def fwd_doctype(db, domain, doctype) : Nil
  ensure_domain(db, domain)
  script = <<-LUA
    local export = {}
    function export.create(ctx) end
    function export.touch_secret(ctx) ctx.root.salary = 42 end
    function export.touch_visible(ctx) ctx.root.name = 'renamed' end
    return export
  LUA
  fields = %({
    "name": {"type": "string"},
    "salary": {"type": "integer", "tags": ["confidential"]}
  })
  actions = %({"touch_secret": {"args": {}}, "touch_visible": {"args": {}}})
  defn = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": #{fields}, "actions": #{actions}, "script": #{script.to_json}})
  Facet::Document::Create.call(db, "core", "DocType", defn, Facet::RBAC::AuthContext.system)
    .should be_a(Facet::Document::Create::Result)
end

# A role that sees only the `default` tag and holds the create plus both
# action permissions.
private def fwd_role(domain, doctype) : Facet::RBAC::ActiveRole
  Facet::RBAC::ActiveRole.new(
    role_id: "fwd",
    visible_tags: Set{"default"},
    permissions: [
      Facet::RBAC::Permission.from_json(JSON.parse(%({"action": "create", "on": "#{domain}.#{doctype}"}))),
      Facet::RBAC::Permission.from_json(JSON.parse(%({"action": "touch_secret", "on": "#{domain}.#{doctype}"}))),
      Facet::RBAC::Permission.from_json(JSON.parse(%({"action": "touch_visible", "on": "#{domain}.#{doctype}"}))),
    ],
  )
end

# An app-scoped context whose grant permits the named action on the
# doctype, so the Layer-1 pre-check passes and the field-write guard is
# the refusing layer.
private def fwd_app_context(role, domain, doctype, app_id) : Facet::RBAC::AuthContext
  grants = %([{"target": "#{domain}.#{doctype}", "actions": [{"name": "touch_secret", "required": true}]}])
  content = JSON.parse(%({"grants": #{grants}}))
  grant = Facet::RBAC::GrantResolver.resolve(
    Facet::RBAC::AppScope.from_content(app_id, content), role)
  Facet::RBAC::AuthContext.app_scoped("alice", role, grant, app_id)
end

# The most recent `iam.LoginEvent` row for the given event name, or nil.
private def fwd_login_event(db, event : String) : JSON::Any?
  db.query_one?(
    "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'LoginEvent' " \
    "AND content->>'event' = $1 ORDER BY created_at DESC LIMIT 1",
    event, as: JSON::Any)
end

private def fwd_seed_login_event(db) : Nil
  Facet::Doctype::Seed.ensure_doctype(db, "iam", "LoginEvent")
  Facet::Doctype::DefinitionStore.cache.clear
end

private def fwd_create_document(db, domain, doctype) : String
  Facet::Document::Create.call(db, domain, doctype, %({"name": "a", "salary": 1}),
    Facet::RBAC::AuthContext.system)
    .as(Facet::Document::Create::Result).projection.id
end

describe "F03-N2 — refused action field write audit", tags: "db" do
  it "writes a field_write_denied LoginEvent for a browser-session refusal" do
    with_temp_doctype("fwdact") do |db, domain, doctype|
      fwd_seed_login_event(db)
      fwd_doctype(db, domain, doctype)

      role = fwd_role(domain, doctype)
      ctx = Facet::RBAC::AuthContext.authenticated("alice", role)
      doc_id = fwd_create_document(db, domain, doctype)

      denied = Facet::Document::Action.call(db, domain, doctype, doc_id, "touch_secret", "{}", ctx)
      denied.should be_a(Facet::ServiceError)
      denied.as(Facet::ServiceError).status.should eq(403)

      event = fwd_login_event(db, "field_write_denied").should_not be_nil
      content = event.not_nil!
      content["account_id"].as_s.should eq("alice")
      content["details"].as_s.should contain("touch_secret on #{domain}.#{doctype}")
      content["details"].as_s.should contain("salary")
      content["app"].as_s?.should be_nil
    end
  end

  it "carries the app id when an app-scoped caller is refused" do
    with_temp_doctype("fwdapp") do |db, domain, doctype|
      fwd_seed_login_event(db)
      fwd_doctype(db, domain, doctype)

      role = fwd_role(domain, doctype)
      ctx = fwd_app_context(role, domain, doctype, "fwd-app")
      doc_id = fwd_create_document(db, domain, doctype)

      denied = Facet::Document::Action.call(db, domain, doctype, doc_id, "touch_secret", "{}", ctx)
      denied.should be_a(Facet::ServiceError)
      denied.as(Facet::ServiceError).status.should eq(403)

      event = fwd_login_event(db, "field_write_denied").should_not be_nil
      event.not_nil!["app"].as_s.should eq("fwd-app")
    end
  end

  it "writes no field_write_denied LoginEvent when the action touches only visible fields" do
    with_temp_doctype("fwdok") do |db, domain, doctype|
      fwd_seed_login_event(db)
      fwd_doctype(db, domain, doctype)

      role = fwd_role(domain, doctype)
      ctx = Facet::RBAC::AuthContext.authenticated("alice", role)
      doc_id = fwd_create_document(db, domain, doctype)

      result = Facet::Document::Action.call(db, domain, doctype, doc_id, "touch_visible", "{}", ctx)
      result.should be_a(Facet::Document::Action::Result)

      fwd_login_event(db, "field_write_denied").should be_nil
    end
  end

  it "keeps the field_write_denied LoginEvent when the caller's transaction rolls back" do
    with_temp_doctype("fwdroll") do |db, domain, doctype|
      fwd_seed_login_event(db)
      fwd_doctype(db, domain, doctype)

      role = fwd_role(domain, doctype)
      ctx = Facet::RBAC::AuthContext.authenticated("alice", role)
      doc_id = fwd_create_document(db, domain, doctype)

      # The HTTP action route wraps the action in a transaction that rolls
      # back on the 403. The denial event must survive that rollback, so it
      # is written on an independent connection.
      denied = Facet::Database.with_transaction(db) do |txn|
        Facet::Document::Action.call(txn, domain, doctype, doc_id, "touch_secret", "{}", ctx)
      end
      denied.should be_a(Facet::ServiceError)
      denied.as(Facet::ServiceError).status.should eq(403)

      event = fwd_login_event(db, "field_write_denied").should_not be_nil
      event.not_nil!["account_id"].as_s.should eq("alice")
    end
  end
end
