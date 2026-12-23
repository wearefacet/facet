# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "yaml"
require "../../src/http/server"
require "../../src/doctype/yaml_helper"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/doctype_helper"
require "../support/iam_helper"
require "../../src/rbac"
require "../../src/iam"

# Initialize the HTTP handler chain once (idempotent across spec files).
HTTPTest.init

# ── Local helpers (private: file-scoped) ─────────────────────────────────

private def regression_seed_comment_doctype : Nil
  with_db do |db|
    ensure_domain(db, "core")
    dir = File.join(__DIR__, "..", "..", "data", "seeds", "core.Comment")
    content = regression_comment_seed_definition_with_script(dir)
    Facet::Doctype::DefinitionStore.cache.clear
    result = Facet::Document::Create.call(db, "core", "DocType", content, Facet::RBAC::AuthContext.system)
    raise "sidecar doctype seed failed: #{result}" unless result.is_a?(Facet::Document::Create::Result)
  end
end

private def regression_comment_seed_definition_with_script(dir : String) : String
  definition_path = File.join(dir, "definition.yml")
  yaml = YAML.parse(File.read(definition_path))
  parsed = Facet::Doctype::YamlHelper.to_json_any(yaml)

  script_path = File.join(dir, "script.lua")
  if File.exists?(script_path)
    parsed.as_h["script"] = JSON::Any.new(File.read(script_path))
  end
  parsed.to_json
end

private def regression_create_host_doctype_with_comments_sidecar!(host_domain : String, host_doctype : String) : Nil
  create_domain_http(host_domain)
  body = %({
    "doctype": "#{host_doctype}",
    "domain": "#{host_domain}",
    "aggregate_root": true, "search": "{{ display_name }}",
    "fields": {
      "name": { "type": "string" }
    },
    "sidecars": {
      "comments": { "doctype": "core.Comment", "column": "target" }
    }
  })
  resp = create_doctype_http(body)
  if resp.status_code != 201
    raise "host doctype create failed (#{resp.status_code}): #{resp.body}"
  end
end

private def regression_create_child_host_doctype_with_comments_sidecar!(
  host_domain : String,
  root_doctype : String,
  child_doctype : String,
) : Nil
  create_domain_http(host_domain)
  root_body = %({
    "doctype": "#{root_doctype}",
    "domain": "#{host_domain}",
    "aggregate_root": true, "search": "{{ display_name }}",
    "fields": {
      "name": { "type": "string" },
      "owner_id": { "type": "string" }
    },
    "scopes": {
      "mine": { "where": { "owner_id": "$self" } }
    },
    "children": {
      "employees": { "doctype": "#{child_doctype}", "collection": true }
    }
  })
  root_resp = create_doctype_http(root_body)
  if root_resp.status_code != 201
    raise "root host doctype create failed (#{root_resp.status_code}): #{root_resp.body}"
  end

  child_body = %({
    "doctype": "#{child_doctype}",
    "domain": "#{host_domain}",
    "aggregate_root": false, "member_of": "#{root_doctype}",
    "search": "{{ display_name }}",
    "fields": {
      "name": { "type": "string" }
    },
    "sidecars": {
      "comments": { "doctype": "core.Comment", "column": "target" }
    }
  })
  child_resp = create_doctype_http(child_body)
  if child_resp.status_code != 201
    raise "child host doctype create failed (#{child_resp.status_code}): #{child_resp.body}"
  end
end

private def regression_create_host_document!(host_domain : String, host_doctype : String, name : String) : String
  create_doc_id_http(host_domain, host_doctype, %({"name": #{name.to_json}}))
end

private def regression_role_ctx(db : DB::Connection, role_id : String, account_id : String) : Facet::RBAC::AuthContext
  role_content = Facet::IAM::Helpers.find_role_content(db, role_id).not_nil!
  role = Facet::RBAC::ActiveRole.from_projection_content(role_content)
  Facet::RBAC::AuthContext.authenticated(account_id, role)
end

# ── Tests ────────────────────────────────────────────────────────────────

private def regression_setup : Nil
  regression_seed_comment_doctype
  seed_test_roles(with_db { |db| db })
  Fiber.current.auth_context = Facet::RBAC::AuthContext.system
end

# Clean slate between inlined scenarios of a merged example.
private def regression_reset_scenario : Nil
  with_db do |db|
    db.exec(SeededBaseline::TRUNCATE_SQL)
  end
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
  regression_setup
end

describe "Sidecar access regression", tags: "db" do
  before_each do
    regression_setup
  end

  it "returns 404 for single read, list and ETag revalidation after the host is deleted" do
    # returns 404 for single read and list after the host is deleted, even with an unrestricted read grant
    regression_create_host_doctype_with_comments_sidecar!("hr", "Employee")
    host_id = regression_create_host_document!("hr", "Employee", "Alice")
    comment_id = create_child_doc_id_http("hr", "Employee", host_id, "comments", %({"body": "orphan text"}))

    deleted = delete_document_http("hr", "Employee", host_id)
    assert_http_status(deleted, 204)

    Fiber.current.auth_context = with_db { |db| regression_role_ctx(db, "iam.Roles.viewer", "01REGRESSIONVIEWER") }

    single = call_api(HTTP::Request.new("GET", "/Api/hr/Employee/#{host_id}/comments/#{comment_id}"))
    assert_http_status(single, 404)
    single.body.should_not contain("orphan text")

    list = call_api(HTTP::Request.new("GET", "/Api/hr/Employee/#{host_id}/comments"))
    assert_http_status(list, 404)
    list.body.should_not contain("orphan text")

    # The System principal also needs a live host row.
    Fiber.current.auth_context = Facet::RBAC::AuthContext.system
    system_single = call_api(HTTP::Request.new("GET", "/Api/hr/Employee/#{host_id}/comments/#{comment_id}"))
    assert_http_status(system_single, 404)
    system_list = call_api(HTTP::Request.new("GET", "/Api/hr/Employee/#{host_id}/comments"))
    assert_http_status(system_list, 404)

    # returns 404 instead of 304 for a matching sidecar list ETag after the host is deleted
    regression_reset_scenario
    regression_create_host_doctype_with_comments_sidecar!("hr", "Employee")
    host_id = regression_create_host_document!("hr", "Employee", "Alice")
    create_child_doc_id_http("hr", "Employee", host_id, "comments", %({"body": "cached"}))

    viewer = with_db { |db| regression_role_ctx(db, "iam.Roles.viewer", "01REGRESSIONETAG") }
    Fiber.current.auth_context = viewer
    path = "/Api/hr/Employee/#{host_id}/comments"
    first = call_api(HTTP::Request.new("GET", path))
    assert_http_status(first, 200)
    etag = first.headers["ETag"]
    etag.should_not be_empty

    Fiber.current.auth_context = Facet::RBAC::AuthContext.system
    deleted = delete_document_http("hr", "Employee", host_id)
    assert_http_status(deleted, 204)

    Fiber.current.auth_context = viewer
    revalidated = call_api(HTTP::Request.new("GET", path, HTTP::Headers{"If-None-Match" => etag}))
    assert_http_status(revalidated, 404)
    revalidated.body.should_not contain("cached")
  end

  it "returns 404 when the host's parent is deleted or an ancestor leaves the caller's scope" do
    # returns 404 when the host is live but its parent is deleted
    regression_create_child_host_doctype_with_comments_sidecar!("hr", "Department", "Employee")
    root_id = create_doc_id_http("hr", "Department", %({"name": "Root"}))
    host_id = create_child_doc_id_http("hr", "Department", root_id, "employees", %({"name": "Child"}))
    comment_id = create_child_doc_id_http("hr", "Employee", host_id, "comments", %({"body": "orphan under deleted root"}))

    deleted = delete_document_http("hr", "Department", root_id)
    assert_http_status(deleted, 204)

    Fiber.current.auth_context = with_db { |db| regression_role_ctx(db, "iam.Roles.viewer", "01REGRESSIONANCESTOR") }
    single = call_api(HTTP::Request.new("GET", "/Api/hr/Employee/#{host_id}/comments/#{comment_id}"))
    assert_http_status(single, 404)
    single.body.should_not contain("orphan under deleted root")
    list = call_api(HTTP::Request.new("GET", "/Api/hr/Employee/#{host_id}/comments"))
    assert_http_status(list, 404)
    list.body.should_not contain("orphan under deleted root")

    Fiber.current.auth_context = Facet::RBAC::AuthContext.system
    system_single = call_api(HTTP::Request.new("GET", "/Api/hr/Employee/#{host_id}/comments/#{comment_id}"))
    assert_http_status(system_single, 404)
    system_list = call_api(HTTP::Request.new("GET", "/Api/hr/Employee/#{host_id}/comments"))
    assert_http_status(system_list, 404)

    # returns 404 instead of 304 when an ancestor host leaves the caller's scope
    regression_reset_scenario
    regression_create_child_host_doctype_with_comments_sidecar!("hr", "Department", "Employee")
    root_id = create_doc_id_http("hr", "Department", %({"name": "Root", "owner_id": "alice"}))
    host_id = create_child_doc_id_http("hr", "Department", root_id, "employees", %({"name": "Child"}))
    create_child_doc_id_http("hr", "Employee", host_id, "comments", %({"body": "scoped"}))

    role = rbac_role([
      rbac_perm("read", "hr.Department", ["$mine"]),
      rbac_perm("read", "hr.Employee"),
    ])
    alice = Facet::RBAC::AuthContext.authenticated("alice", role)
    Fiber.current.auth_context = alice
    path = "/Api/hr/Employee/#{host_id}/comments"
    first = call_api(HTTP::Request.new("GET", path))
    assert_http_status(first, 200)
    etag = first.headers["ETag"]
    etag.should_not be_empty

    Fiber.current.auth_context = Facet::RBAC::AuthContext.system
    changed = patch_document_http("hr", "Department", root_id, %({"owner_id": "bob"}))
    assert_http_status(changed, 200)

    Fiber.current.auth_context = alice
    revalidated = call_api(HTTP::Request.new("GET", path, HTTP::Headers{"If-None-Match" => etag}))
    assert_http_status(revalidated, 404)
    revalidated.body.should_not contain("scoped")
  end
end
