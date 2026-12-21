# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"
require "../../src/rbac"

HTTPTest.init

# F04 child create over HTTP: single depth, deep path, and compound bodies
# use the same composition resolver.

private F04H_DOMAIN = "f04http"
private F04H_ROOT   = "F04Customer"
private F04H_CHILD  = "F04Contact"
private F04H_GRAND  = "F04Note"

private def f04h_system : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.system
end

private def f04h_request(
  method : String,
  path : String,
  body : String?,
  ctx : Facet::RBAC::AuthContext,
) : HTTP::Client::Response
  request = body ? HTTP::Request.new(method, path, body: body) : HTTP::Request.new(method, path)
  call_api_as(request, ctx)
end

private def f04h_setup_definitions! : Nil
  assert_http_status(
    f04h_request("POST", "/Api/core/Domain", %({"id": "#{F04H_DOMAIN}"}), f04h_system),
    201,
  )
  root_defn = %({
    "doctype": "#{F04H_ROOT}",
    "domain": "#{F04H_DOMAIN}",
    "aggregate_root": true,
    "search": "{{ display_name }}",
    "fields": {"name": {"type": "string"}, "owner_id": {"type": "string"}},
    "scopes": {"mine": {"where": {"owner_id": "$self"}}},
    "children": {"contacts": {"doctype": "#{F04H_CHILD}", "collection": true}}
  })
  child_defn = %({
    "doctype": "#{F04H_CHILD}",
    "domain": "#{F04H_DOMAIN}",
    "aggregate_root": false,
    "member_of": "#{F04H_ROOT}",
    "fields": {"label": {"type": "string"}, "owner_id": {"type": "string"}},
    "scopes": {"mine": {"where": {"owner_id": "$self"}}},
    "children": {"notes": {"doctype": "#{F04H_GRAND}", "collection": true}}
  })
  grand_defn = %({
    "doctype": "#{F04H_GRAND}",
    "domain": "#{F04H_DOMAIN}",
    "aggregate_root": false,
    "member_of": "#{F04H_CHILD}",
    "fields": {"body": {"type": "string"}}
  })
  [root_defn, child_defn, grand_defn].each do |body|
    assert_http_status(
      f04h_request("POST", "/Api/core/DocType", body, f04h_system),
      201,
    )
  end
end

private def f04h_create(doctype : String, body : String, ctx : Facet::RBAC::AuthContext = f04h_system) : HTTP::Client::Response
  f04h_request("POST", "/Api/#{F04H_DOMAIN}/#{doctype}", body, ctx)
end

private def f04h_create_id(doctype : String, body : String, ctx : Facet::RBAC::AuthContext = f04h_system) : String
  resp = f04h_create(doctype, body, ctx)
  assert_http_status(resp, 201)
  parse_body(resp)["meta"]["id"].as_s
end

private def f04h_post_child(
  root : String,
  root_id : String,
  rel : String,
  body : String,
  ctx : Facet::RBAC::AuthContext = f04h_system,
) : HTTP::Client::Response
  f04h_request("POST", "/Api/#{F04H_DOMAIN}/#{root}/#{root_id}/#{rel}", body, ctx)
end

private def f04h_post_suffix(
  suffix : String,
  body : String,
  ctx : Facet::RBAC::AuthContext = f04h_system,
) : HTTP::Client::Response
  f04h_request("POST", "/Api/#{F04H_DOMAIN}/#{suffix}", body, ctx)
end

private def f04h_count(doctype : String) : Int64
  with_db do |db|
    db.query_one(
      "SELECT count(*) FROM projections WHERE domain = $1 AND doc_type = $2 AND deleted_at IS NULL",
      F04H_DOMAIN, doctype,
      as: Int64,
    )
  end
end

private def f04h_ctx(perms : Array(Facet::RBAC::Permission), account_id : String = "alice") : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role(perms, "f04h_role"))
end

private def f04h_app_ctx(role : Facet::RBAC::ActiveRole, grants_json : String) : Facet::RBAC::AuthContext
  content = JSON.parse(%({"grants": #{grants_json}}))
  app = Facet::RBAC::AppScope.from_content("app_f04h", content)
  effective = Facet::RBAC::GrantResolver.resolve(app, role)
  Facet::RBAC::AuthContext.app_scoped("alice", role, effective, "app_f04h")
end

describe "F04 HTTP child create" do
  before_each do
    Fiber.current.auth_context = f04h_system
    f04h_setup_definitions!
  end

  describe "single depth" do
    it "creates a child when ancestor read and per-level create grants pass" do
      root_id = f04h_create_id(F04H_ROOT, %({"name": "Root", "owner_id": "bob"}))
      ctx = f04h_ctx([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
      ])

      resp = f04h_post_child(F04H_ROOT, root_id, "contacts", %({"label": "Child", "owner_id": "bob"}), ctx)
      assert_http_status(resp, 201)
      parse_body(resp)["meta"]["parent_id"].as_s.should eq(root_id)
    end

    it "rejects a missing parent row and a parent of the wrong doctype with 404" do
      resp = f04h_post_child(F04H_ROOT, "absent", "contacts", %({"label": "Child"}))
      assert_http_status(resp, 404)
      f04h_count(F04H_CHILD).should eq(0)

      root_id = f04h_create_id(F04H_ROOT, %({"name": "Root", "owner_id": "alice"}))
      contact_id = parse_body(f04h_post_child(F04H_ROOT, root_id, "contacts", %({"label": "Real"})))["meta"]["id"].as_s

      wrong_type = f04h_post_child(F04H_ROOT, contact_id, "contacts", %({"label": "Wrong"}))
      assert_http_status(wrong_type, 404)
      f04h_count(F04H_CHILD).should eq(1)
    end

    it "rejects an unreadable ancestor class and an out-of-scope ancestor row" do
      root_id = f04h_create_id(F04H_ROOT, %({"name": "Root", "owner_id": "bob"}))

      no_read = f04h_ctx([
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
      ])
      class_denied = f04h_post_child(F04H_ROOT, root_id, "contacts", %({"label": "Denied"}), no_read)
      assert_http_status(class_denied, 403)

      scoped = f04h_ctx([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}", ["$mine"]),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
      ])
      row_denied = f04h_post_child(F04H_ROOT, root_id, "contacts", %({"label": "Hidden"}), scoped)
      assert_http_status(row_denied, 404)
      f04h_count(F04H_CHILD).should eq(0)
    end

    it "requires the create grant at every level and applies the app ceiling to every leg" do
      root_id = f04h_create_id(F04H_ROOT, %({"name": "Root", "owner_id": "alice"}))

      no_parent_create = f04h_ctx([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
      ])
      assert_http_status(f04h_post_child(F04H_ROOT, root_id, "contacts", %({"label": "A"}), no_parent_create), 403)

      no_leaf_create = f04h_ctx([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
      ])
      assert_http_status(f04h_post_child(F04H_ROOT, root_id, "contacts", %({"label": "B"}), no_leaf_create), 403)

      role = rbac_role([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
      ], "f04h_app_role")

      no_root_create = f04h_app_ctx(role, %([
        {"target": "#{F04H_DOMAIN}.#{F04H_ROOT}", "actions": [{"name": "read", "required": true}]},
        {"target": "#{F04H_DOMAIN}.#{F04H_CHILD}", "actions": [{"name": "create", "required": true}]}
      ]))
      assert_http_status(f04h_post_child(F04H_ROOT, root_id, "contacts", %({"label": "C"}), no_root_create), 403)

      no_root_read = f04h_app_ctx(role, %([
        {"target": "#{F04H_DOMAIN}.#{F04H_ROOT}", "actions": [{"name": "create", "required": true}]},
        {"target": "#{F04H_DOMAIN}.#{F04H_CHILD}", "actions": [{"name": "create", "required": true}]}
      ]))
      assert_http_status(f04h_post_child(F04H_ROOT, root_id, "contacts", %({"label": "D"}), no_root_read), 403)
      f04h_count(F04H_CHILD).should eq(0)
    end
  end

  describe "deep child create" do
    it "rejects a parent link that does not match the URL chain" do
      root_a = f04h_create_id(F04H_ROOT, %({"name": "Root A", "owner_id": "alice"}))
      root_b = f04h_create_id(F04H_ROOT, %({"name": "Root B", "owner_id": "alice"}))
      f04h_post_child(F04H_ROOT, root_a, "contacts", %({"label": "A", "owner_id": "alice"}))
      contact_b = parse_body(f04h_post_child(F04H_ROOT, root_b, "contacts", %({"label": "B", "owner_id": "alice"})))["meta"]["id"].as_s

      resp = f04h_post_suffix(
        "#{F04H_ROOT}/#{root_a}/contacts/#{contact_b}/notes",
        %({"body": "Wrong chain"}),
      )
      assert_http_status(resp, 404)
      f04h_count(F04H_GRAND).should eq(0)
    end

    it "rejects a tombstoned hop" do
      root_id = f04h_create_id(F04H_ROOT, %({"name": "Root", "owner_id": "alice"}))
      contact_id = parse_body(f04h_post_child(F04H_ROOT, root_id, "contacts", %({"label": "C", "owner_id": "alice"})))["meta"]["id"].as_s

      deleted = f04h_request("DELETE", "/Api/#{F04H_DOMAIN}/#{F04H_CHILD}/#{contact_id}", nil, f04h_system)
      assert_http_status(deleted, 204)

      resp = f04h_post_suffix(
        "#{F04H_ROOT}/#{root_id}/contacts/#{contact_id}/notes",
        %({"body": "After delete"}),
      )
      assert_http_status(resp, 404)
      f04h_count(F04H_GRAND).should eq(0)
    end

    it "requires ancestor read access and row scope at every depth" do
      root_id = f04h_create_id(F04H_ROOT, %({"name": "Root", "owner_id": "bob"}))
      contact_id = parse_body(f04h_post_child(F04H_ROOT, root_id, "contacts", %({"label": "C", "owner_id": "bob"})))["meta"]["id"].as_s
      path = "#{F04H_ROOT}/#{root_id}/contacts/#{contact_id}/notes"

      out_of_scope = f04h_ctx([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}", ["$mine"]),
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_GRAND}"),
      ])
      assert_http_status(f04h_post_suffix(path, %({"body": "Hidden"}), out_of_scope), 404)

      no_contact_read = f04h_ctx([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_GRAND}"),
      ])
      assert_http_status(f04h_post_suffix(path, %({"body": "No hop read"}), no_contact_read), 403)
      f04h_count(F04H_GRAND).should eq(0)
    end

    it "requires the create grant at every level of a deep path" do
      root_id = f04h_create_id(F04H_ROOT, %({"name": "Root", "owner_id": "alice"}))
      contact_id = parse_body(f04h_post_child(F04H_ROOT, root_id, "contacts", %({"label": "C", "owner_id": "alice"})))["meta"]["id"].as_s
      path = "#{F04H_ROOT}/#{root_id}/contacts/#{contact_id}/notes"

      no_note_create = f04h_ctx([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
      ])
      assert_http_status(f04h_post_suffix(path, %({"body": "No leaf"}), no_note_create), 403)

      note_only = f04h_ctx([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_GRAND}"),
      ])
      assert_http_status(f04h_post_suffix(path, %({"body": "Leaf only"}), note_only), 403)
      f04h_count(F04H_GRAND).should eq(0)
    end

    it "creates a deep child when the full chain passes" do
      root_id = f04h_create_id(F04H_ROOT, %({"name": "Root", "owner_id": "alice"}))
      contact_id = parse_body(f04h_post_child(F04H_ROOT, root_id, "contacts", %({"label": "C", "owner_id": "alice"})))["meta"]["id"].as_s
      ctx = f04h_ctx([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_GRAND}"),
      ])

      resp = f04h_post_suffix(
        "#{F04H_ROOT}/#{root_id}/contacts/#{contact_id}/notes",
        %({"body": "Allowed"}),
        ctx,
      )
      assert_http_status(resp, 201)
      parse_body(resp)["meta"]["parent_id"].as_s.should eq(contact_id)
    end
  end

  describe "compound create" do
    it "rejects an out-of-scope new parent after insert and rolls back parent and child" do
      ctx = f04h_ctx([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}", ["$mine"]),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
      ])
      body = %({
        "$content": {"name": "P", "owner_id": "bob"},
        "$children": {"contacts": [{"label": "C", "owner_id": "alice"}]}
      })
      resp = f04h_create(F04H_ROOT, body, ctx)
      assert_http_status(resp, 404)
      f04h_count(F04H_ROOT).should eq(0)
      f04h_count(F04H_CHILD).should eq(0)
    end

    it "rejects a new parent with no read grant and rolls back parent and child" do
      ctx = f04h_ctx([
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
      ])
      body = %({
        "$content": {"name": "P", "owner_id": "alice"},
        "$children": {"contacts": [{"label": "C", "owner_id": "alice"}]}
      })
      resp = f04h_create(F04H_ROOT, body, ctx)
      assert_http_status(resp, 403)
      f04h_count(F04H_ROOT).should eq(0)
      f04h_count(F04H_CHILD).should eq(0)
    end

    it "creates a nested compound body when every new parent is readable and allowed" do
      ctx = f04h_ctx([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_GRAND}"),
      ])
      body = %({
        "$content": {"name": "P", "owner_id": "alice"},
        "$children": {
          "contacts": [
            {
              "$content": {"label": "C", "owner_id": "alice"},
              "$children": {"notes": [{"body": "N"}]}
            }
          ]
        }
      })
      resp = f04h_create(F04H_ROOT, body, ctx)
      assert_http_status(resp, 201)
      f04h_count(F04H_ROOT).should eq(1)
      f04h_count(F04H_CHILD).should eq(1)
      f04h_count(F04H_GRAND).should eq(1)
    end

    it "rolls back a nested compound when a new nested parent is unreadable" do
      ctx = f04h_ctx([
        rbac_perm("read", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_ROOT}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_CHILD}"),
        rbac_perm("create", "#{F04H_DOMAIN}.#{F04H_GRAND}"),
      ])
      body = %({
        "$content": {"name": "P", "owner_id": "alice"},
        "$children": {
          "contacts": [
            {
              "$content": {"label": "C", "owner_id": "alice"},
              "$children": {"notes": [{"body": "N"}]}
            }
          ]
        }
      })
      resp = f04h_create(F04H_ROOT, body, ctx)
      assert_http_status(resp, 403)
      f04h_count(F04H_ROOT).should eq(0)
      f04h_count(F04H_CHILD).should eq(0)
      f04h_count(F04H_GRAND).should eq(0)
    end
  end
end
