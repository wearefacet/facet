# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"

# Initialize the HTTP handler chain once (idempotent across spec files)
HTTPTest.init

# F10 — restore authorization order. The restore route must authorize the
# any-state target before it reads mutation history. Denied live, tombstoned,
# and missing targets answer the same non-disclosing status.
RESTORE_ORDER_DOMAIN = "restoreorder"

private def ro_create_doctype(db, doctype : String, scopes_json = "{}") : Nil
  ensure_domain(db, RESTORE_ORDER_DOMAIN)
  defn_json = %({
    "doctype": "#{doctype}",
    "domain": "#{RESTORE_ORDER_DOMAIN}",
    "schema_version": 1,
    "aggregate_root": true,
    "search": "{{ display_name }}",
    "fields": {
      "name": {"type": "string"},
      "department": {"type": "string"}
    },
    "scopes": #{scopes_json}
  })
  result = Facet::Document::Create.call(db, "core", "DocType", defn_json, Facet::RBAC::AuthContext.system)
  result.should be_a(Facet::Document::Create::Result)
end

private def ro_role(db, role_id : String, permissions_json : String) : Facet::RBAC::AuthContext
  content = %({"name": "#{role_id}", "visible_tags": ["default"], "permissions": [#{permissions_json}]})
  Facet::Mutation::Client.create(db, "iam", "Role", doc_id: role_id, content: content, actioner_id: "system")
  role = Facet::RBAC::ActiveRole.from_projection_content(
    Facet::Mutation::Client.fetch_content(db, "iam", "Role", role_id)
  )
  Facet::RBAC::AuthContext.authenticated(role_id, role)
end

private def ro_post_restore(
  domain : String,
  doctype : String,
  doc_id : String,
  auth_context : Facet::RBAC::AuthContext? = nil,
) : HTTP::Client::Response
  request = HTTP::Request.new("POST", "/Api/#{domain}/#{doctype}/#{doc_id}/restore")
  if auth_context
    call_api_as(request, auth_context)
  else
    call_api(request)
  end
end

private def ro_create_doc(domain : String, doctype : String, department : String) : String
  create_doc_id_http(domain, doctype, %({"name": "doc", "department": "#{department}"}))
end

private def ro_create_parent_child_doctypes(db) : Nil
  restore_seeded_baseline(db)
  ensure_domain(db, RESTORE_ORDER_DOMAIN)

  parent_defn = %({
    "doctype": "RoParent",
    "domain": "#{RESTORE_ORDER_DOMAIN}",
    "schema_version": 1,
    "aggregate_root": true,
    "search": "{{ display_name }}",
    "fields": {
      "name": {"type": "string"},
      "department": {"type": "string"}
    },
    "children": {"items": {"doctype": "RoChild", "collection": true}}
  })
  parent_res = Facet::Document::Create.call(db, "core", "DocType", parent_defn, Facet::RBAC::AuthContext.system)
  parent_res.should be_a(Facet::Document::Create::Result)

  child_defn = %({
    "doctype": "RoChild",
    "domain": "#{RESTORE_ORDER_DOMAIN}",
    "schema_version": 1,
    "member_of": "RoParent",
    "fields": {
      "name": {"type": "string"},
      "department": {"type": "string"}
    }
  })
  child_res = Facet::Document::Create.call(db, "core", "DocType", child_defn, Facet::RBAC::AuthContext.system)
  child_res.should be_a(Facet::Document::Create::Result)
end

describe "Restore authorization ordering (F10)" do
  before_each do
    with_db do |db|
      ro_create_doctype(db, "Task", %({"eng": {"where": {"department": "eng"}}}))
    end
  end

  it "answers 403 for live, tombstoned, and missing targets when the caller has no update permission" do
    auth = nil
    with_db do |db|
      auth = ro_role(db, "ro_no_update", %({"action": "read", "on": "#{RESTORE_ORDER_DOMAIN}.Task"}))
    end

    live_id = ro_create_doc(RESTORE_ORDER_DOMAIN, "Task", "eng")
    tomb_id = ro_create_doc(RESTORE_ORDER_DOMAIN, "Task", "eng")
    delete_document_http(RESTORE_ORDER_DOMAIN, "Task", tomb_id)
    missing_id = "01NOSUCHRESTORETARGET000"

    [live_id, tomb_id, missing_id].each do |id|
      resp = ro_post_restore(RESTORE_ORDER_DOMAIN, "Task", id, auth)
      assert_http_status(resp, 403)
    end
  end

  it "answers the same non-disclosing 404 for out-of-scope live, tombstoned, and missing targets" do
    auth = nil
    with_db do |db|
      auth = ro_role(db, "ro_scoped_update",
        %({"action": "update", "on": "#{RESTORE_ORDER_DOMAIN}.Task", "scope": "$eng"}))
    end

    live_id = ro_create_doc(RESTORE_ORDER_DOMAIN, "Task", "sales")
    tomb_id = ro_create_doc(RESTORE_ORDER_DOMAIN, "Task", "sales")
    delete_document_http(RESTORE_ORDER_DOMAIN, "Task", tomb_id)
    missing_id = "01NOSUCHRESTORETARGET001"

    responses = [live_id, tomb_id, missing_id].map do |id|
      ro_post_restore(RESTORE_ORDER_DOMAIN, "Task", id, auth)
    end
    responses.each { |resp| assert_http_status(resp, 404) }
    responses.map(&.body).uniq!.size.should eq 1

    # The denied restore did not resurrect the tombstone.
    with_db do |db|
      still_tombstoned = db.query_one?(
        "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NOT NULL",
        RESTORE_ORDER_DOMAIN, "Task", tomb_id,
        as: Int32,
      )
      still_tombstoned.should_not be_nil
    end
  end

  it "gives an authorized caller 409 on a live target, 200 on a tombstone, and 404 on a missing target" do
    auth = nil
    with_db do |db|
      auth = ro_role(db, "ro_in_scope_update",
        %({"action": "update", "on": "#{RESTORE_ORDER_DOMAIN}.Task", "scope": "$eng"}))
    end

    live_id = ro_create_doc(RESTORE_ORDER_DOMAIN, "Task", "eng")
    tomb_id = ro_create_doc(RESTORE_ORDER_DOMAIN, "Task", "eng")
    delete_document_http(RESTORE_ORDER_DOMAIN, "Task", tomb_id)
    missing_id = "01NOSUCHRESTORETARGET002"

    live_resp = ro_post_restore(RESTORE_ORDER_DOMAIN, "Task", live_id, auth)
    assert_http_status(live_resp, 409)
    JSON.parse(live_resp.body)["error"].as_s.should eq "Document is not deleted"

    restore_resp = ro_post_restore(RESTORE_ORDER_DOMAIN, "Task", tomb_id, auth)
    assert_http_status(restore_resp, 200)
    JSON.parse(restore_resp.body)["meta"]["id"].as_s.should eq tomb_id

    missing_resp = ro_post_restore(RESTORE_ORDER_DOMAIN, "Task", missing_id, auth)
    assert_http_status(missing_resp, 404)
  end

  it "canonicalizes a qualified document id before the restore" do
    doc_id = ro_create_doc(RESTORE_ORDER_DOMAIN, "Task", "eng")
    delete_document_http(RESTORE_ORDER_DOMAIN, "Task", doc_id)

    qualified = "#{RESTORE_ORDER_DOMAIN}.Task.#{doc_id}"
    resp = ro_post_restore(RESTORE_ORDER_DOMAIN, "Task", qualified)
    assert_http_status(resp, 200)
    JSON.parse(resp.body)["meta"]["id"].as_s.should eq doc_id
  end

  it "answers 404 on ancestor denial and on a wrong parent relation" do
    child_id = ""
    with_db do |db|
      ro_create_parent_child_doctypes(db)
      parent_res = Facet::Document::Create.call(db, RESTORE_ORDER_DOMAIN, "RoParent",
        %({"name": "P", "department": "eng"}), Facet::RBAC::AuthContext.system)
      parent_res.should be_a(Facet::Document::Create::Result)
      parent_id = parent_res.as(Facet::Document::Create::Result).projection.id
      child_res = Facet::Document::Create.call(db, RESTORE_ORDER_DOMAIN, "RoChild",
        %({"name": "C", "department": "eng"}), Facet::RBAC::AuthContext.system,
        meta_overrides: {"parent_id" => JSON::Any.new(parent_id)})
      child_res.should be_a(Facet::Document::Create::Result)
      child_id = child_res.as(Facet::Document::Create::Result).projection.id
    end

    ancestor_denied = nil
    with_db do |db|
      ancestor_denied = ro_role(db, "ro_child_no_parent",
        %({"action": "update", "on": "#{RESTORE_ORDER_DOMAIN}.RoChild"}))
    end
    resp = ro_post_restore(RESTORE_ORDER_DOMAIN, "RoChild", child_id, ancestor_denied)
    assert_http_status(resp, 404)

    with_db do |db|
      db.exec(
        "UPDATE projections SET meta = jsonb_set(meta, '{parent_id}', to_jsonb('missing-parent'::text)) WHERE domain = $1 AND doc_type = $2 AND id = $3",
        RESTORE_ORDER_DOMAIN, "RoChild", child_id,
      )
    end
    parent_reader = nil
    with_db do |db|
      parent_reader = ro_role(db, "ro_child_parent_read",
        %({"action": "update", "on": "#{RESTORE_ORDER_DOMAIN}.RoChild"}, {"action": "read", "on": "#{RESTORE_ORDER_DOMAIN}.RoParent"}))
    end
    resp = ro_post_restore(RESTORE_ORDER_DOMAIN, "RoChild", child_id, parent_reader)
    assert_http_status(resp, 404)
  end
end
