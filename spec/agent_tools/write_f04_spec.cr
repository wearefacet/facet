# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/iam"
require "../../src/document"
require "../../src/rbac/auth_context"
require "../../src/agent_tools"
require "../support/doctype_helper"
require "../support/agent_tools_helper"

# F04 child creation through the real MCP tools (`create_document` and
# `batch`): the shared relation resolver owns the complete parent chain.

private def f04w_system : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.system
end

private def f04w_define_trio(db, domain : String, root : String, child : String, grand : String) : Nil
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
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", root_defn, f04w_system))
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", child_defn, f04w_system))
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", grand_defn, f04w_system))
end

private def f04w_create_root(db, domain : String, root : String, owner : String = "alice") : String
  result = Facet::Document::Create.call(
    db, domain, root, %({"name": "Root", "owner_id": "#{owner}"}), f04w_system,
  )
  expect_create_success(result).projection.id
end

private def f04w_create_child(db, domain : String, child : String, parent_id : String, owner : String = "alice") : String
  result = Facet::Document::Create.call(
    db, domain, child, %({"label": "Child", "owner_id": "#{owner}"}), f04w_system,
    meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
  )
  expect_create_success(result).projection.id
end

private def f04w_ctx(perms : Array(Facet::RBAC::Permission), account_id : String = "alice") : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role(perms, "f04w_role"))
end

private def f04w_app_ctx(
  role : Facet::RBAC::ActiveRole,
  grants_json : String,
  account_id : String = "alice",
) : Facet::RBAC::AuthContext
  content = JSON.parse(%({"grants": #{grants_json}}))
  app = Facet::RBAC::AppScope.from_content("app_f04w", content)
  effective = Facet::RBAC::GrantResolver.resolve(app, role)
  Facet::RBAC::AuthContext.app_scoped(account_id, role, effective, "app_f04w")
end

private def f04w_count(db, domain : String, doc_type : String) : Int64
  db.query_one(
    "SELECT count(*) FROM projections WHERE domain = $1 AND doc_type = $2 AND deleted_at IS NULL",
    domain, doc_type,
    as: Int64,
  )
end

private def f04w_child_args(domain : String, doctype : String, parent_id : String) : String
  %({"domain": "#{domain}", "doctype": "#{doctype}", "content": {"label": "C"}, "parent_id": "#{parent_id}"})
end

private def f04w_grand_args(domain : String, doctype : String, parent_id : String) : String
  %({"domain": "#{domain}", "doctype": "#{doctype}", "content": {"body": "N"}, "parent_id": "#{parent_id}"})
end

describe "F04 MCP child create" do
  before_each do
    with_db do |db|
      seed_iam_doctypes(db)
    end
  end

  describe "single create_document" do
    it "creates a grandchild when the full chain is readable and every level is allowed" do
      with_db do |db|
        domain = "f04mcp"
        ensure_domain(db, domain)
        suffix = unique_suffix
        root = "R#{suffix}"
        child = "C#{suffix}"
        grand = "G#{suffix}"
        f04w_define_trio(db, domain, root, child, grand)

        root_id = f04w_create_root(db, domain, root)
        child_id = f04w_create_child(db, domain, child, root_id)

        ctx = f04w_ctx([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("read", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{grand}"),
        ])
        result = call_tool(ctx, "create_document", f04w_grand_args(domain, grand, child_id))
        result.as_h["meta"].as_h["parent_id"].as_s.should eq(child_id)
      end
    end

    it "rejects a grandchild when an ancestor has no read grant" do
      with_db do |db|
        domain = "f04mcp"
        ensure_domain(db, domain)
        suffix = unique_suffix
        root = "R#{suffix}"
        child = "C#{suffix}"
        grand = "G#{suffix}"
        f04w_define_trio(db, domain, root, child, grand)

        root_id = f04w_create_root(db, domain, root)
        child_id = f04w_create_child(db, domain, child, root_id)

        ctx = f04w_ctx([
          rbac_perm("read", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{grand}"),
        ])
        expect_raises(Facet::AgentTools::RbacDenied) do
          call_tool(ctx, "create_document", f04w_grand_args(domain, grand, child_id))
        end
        f04w_count(db, domain, grand).should eq(0)
      end
    end

    it "rejects a grandchild when an ancestor row is out of scope" do
      with_db do |db|
        domain = "f04mcp"
        ensure_domain(db, domain)
        suffix = unique_suffix
        root = "R#{suffix}"
        child = "C#{suffix}"
        grand = "G#{suffix}"
        f04w_define_trio(db, domain, root, child, grand)

        root_id = f04w_create_root(db, domain, root, owner: "bob")
        child_id = f04w_create_child(db, domain, child, root_id, owner: "bob")

        ctx = f04w_ctx([
          rbac_perm("read", "#{domain}.#{root}", ["$mine"]),
          rbac_perm("read", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{grand}"),
        ])
        expect_raises(Facet::AgentTools::NotFound) do
          call_tool(ctx, "create_document", f04w_grand_args(domain, grand, child_id))
        end
        f04w_count(db, domain, grand).should eq(0)
      end
    end

    it "rejects a wrong parent link and a wrong parent doctype with NotFound" do
      with_db do |db|
        domain = "f04mcp"
        ensure_domain(db, domain)
        suffix = unique_suffix
        root = "R#{suffix}"
        child = "C#{suffix}"
        grand = "G#{suffix}"
        f04w_define_trio(db, domain, root, child, grand)

        root_id = f04w_create_root(db, domain, root)
        child_id = f04w_create_child(db, domain, child, root_id)
        ctx = f04w_ctx([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("read", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{grand}"),
        ])

        expect_raises(Facet::AgentTools::NotFound) do
          call_tool(ctx, "create_document", f04w_grand_args(domain, grand, root_id))
        end

        # Break the stored child link: the deep composition must verify the
        # actual meta parent_id, not trust the member_of chain alone.
        db.exec(
          "UPDATE projections SET meta = jsonb_set(meta, '{parent_id}', '\"ghost-root\"'::jsonb) WHERE id = $1",
          child_id,
        )
        expect_raises(Facet::AgentTools::NotFound) do
          call_tool(ctx, "create_document", f04w_grand_args(domain, grand, child_id))
        end
        f04w_count(db, domain, grand).should eq(0)
      end
    end

    it "requires the create grant at every level" do
      with_db do |db|
        domain = "f04mcp"
        ensure_domain(db, domain)
        suffix = unique_suffix
        root = "R#{suffix}"
        child = "C#{suffix}"
        grand = "G#{suffix}"
        f04w_define_trio(db, domain, root, child, grand)

        root_id = f04w_create_root(db, domain, root)
        child_id = f04w_create_child(db, domain, child, root_id)

        no_ancestor_create = f04w_ctx([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("read", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{grand}"),
        ])
        expect_raises(Facet::AgentTools::RbacDenied) do
          call_tool(no_ancestor_create, "create_document", f04w_grand_args(domain, grand, child_id))
        end

        no_leaf_create = f04w_ctx([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("read", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{child}"),
        ])
        expect_raises(Facet::AgentTools::RbacDenied) do
          call_tool(no_leaf_create, "create_document", f04w_grand_args(domain, grand, child_id))
        end
        f04w_count(db, domain, grand).should eq(0)
      end
    end

    it "applies the app-grant ceiling to every required leg" do
      with_db do |db|
        domain = "f04mcp"
        ensure_domain(db, domain)
        suffix = unique_suffix
        root = "R#{suffix}"
        child = "C#{suffix}"
        grand = "G#{suffix}"
        f04w_define_trio(db, domain, root, child, grand)

        root_id = f04w_create_root(db, domain, root)
        child_id = f04w_create_child(db, domain, child, root_id)

        role = rbac_role([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("read", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{grand}"),
        ], "f04w_app_role")

        no_root_create = f04w_app_ctx(role, %([
          {"target": "#{domain}.#{root}", "actions": [{"name": "read", "required": true}]},
          {"target": "#{domain}.#{child}", "actions": [{"name": "read", "required": true}, {"name": "create", "required": true}]},
          {"target": "#{domain}.#{grand}", "actions": [{"name": "create", "required": true}]}
        ]))
        expect_raises(Facet::AgentTools::RbacDenied) do
          call_tool(no_root_create, "create_document", f04w_grand_args(domain, grand, child_id))
        end

        no_child_read = f04w_app_ctx(role, %([
          {"target": "#{domain}.#{root}", "actions": [{"name": "read", "required": true}, {"name": "create", "required": true}]},
          {"target": "#{domain}.#{child}", "actions": [{"name": "create", "required": true}]},
          {"target": "#{domain}.#{grand}", "actions": [{"name": "create", "required": true}]}
        ]))
        expect_raises(Facet::AgentTools::RbacDenied) do
          call_tool(no_child_read, "create_document", f04w_grand_args(domain, grand, child_id))
        end
        f04w_count(db, domain, grand).should eq(0)
      end
    end
  end

  describe "batch" do
    it "creates a child through the batch tool when every level is allowed" do
      with_db do |db|
        domain = "f04mcp"
        ensure_domain(db, domain)
        suffix = unique_suffix
        root = "R#{suffix}"
        child = "C#{suffix}"
        grand = "G#{suffix}"
        f04w_define_trio(db, domain, root, child, grand)

        root_id = f04w_create_root(db, domain, root)
        ctx = f04w_ctx([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{child}"),
        ])
        result = call_tool(ctx, "batch", %({
          "ops": [
            {"op": "create", "domain": "#{domain}", "doctype": "#{child}",
             "content": {"label": "C"}, "parent_id": "#{root_id}"}
          ]
        }))
        items = result.as_h["data"].as_a
        items.size.should eq(1)
        items[0].as_h["meta"].as_h["parent_id"].as_s.should eq(root_id)
      end
    end

    it "rolls the batch back when a child op misses ancestor read access" do
      with_db do |db|
        domain = "f04mcp"
        ensure_domain(db, domain)
        suffix = unique_suffix
        root = "R#{suffix}"
        child = "C#{suffix}"
        grand = "G#{suffix}"
        f04w_define_trio(db, domain, root, child, grand)

        root_id = f04w_create_root(db, domain, root)
        child_id = f04w_create_child(db, domain, child, root_id)

        ctx = f04w_ctx([
          rbac_perm("read", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{grand}"),
        ])
        before = f04w_count(db, domain, root)
        ex = expect_raises(Facet::AgentTools::InvalidParams, /op 1/) do
          call_tool(ctx, "batch", %({
            "ops": [
              {"op": "create", "domain": "#{domain}", "doctype": "#{root}", "content": {"name": "Extra", "owner_id": "alice"}},
              {"op": "create", "domain": "#{domain}", "doctype": "#{grand}",
               "content": {"body": "N"}, "parent_id": "#{child_id}"}
            ]
          }))
        end
        ex.data.not_nil!.as_h["op_index"].as_i64.should eq(1)
        f04w_count(db, domain, root).should eq(before)
        f04w_count(db, domain, grand).should eq(0)
      end
    end

    it "rolls the batch back when a child op has a wrong parent link" do
      with_db do |db|
        domain = "f04mcp"
        ensure_domain(db, domain)
        suffix = unique_suffix
        root = "R#{suffix}"
        child = "C#{suffix}"
        grand = "G#{suffix}"
        f04w_define_trio(db, domain, root, child, grand)

        root_id = f04w_create_root(db, domain, root)
        ctx = f04w_ctx([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{grand}"),
        ])
        before = f04w_count(db, domain, root)
        ex = expect_raises(Facet::AgentTools::InvalidParams, /op 1/) do
          call_tool(ctx, "batch", %({
            "ops": [
              {"op": "create", "domain": "#{domain}", "doctype": "#{root}", "content": {"name": "Extra", "owner_id": "alice"}},
              {"op": "create", "domain": "#{domain}", "doctype": "#{grand}",
               "content": {"body": "N"}, "parent_id": "#{root_id}"}
            ]
          }))
        end
        ex.data.not_nil!.as_h["op_index"].as_i64.should eq(1)
        f04w_count(db, domain, root).should eq(before)
        f04w_count(db, domain, grand).should eq(0)
      end
    end
  end
end
