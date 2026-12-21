# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"
require "../support/composition_helper"

describe "Document child relation resolution" do
  it "verifies every actual parent link in a deep chain" do
    with_temp_doctype("link") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      composition_define_trio(db, domain, root, child, grand)

      root_a = composition_create_root(db, domain, root)
      root_b = composition_create_root(db, domain, root)
      child_b = composition_create_child(db, domain, child, root_b)

      request = Facet::Document::RelationResolver::Request.new(
        domain: domain,
        doc_type: grand,
        parent_id: child_b,
        auth_context: composition_system,
        authorize_path: [root, child, grand],
        expected_parents: [
          Facet::Document::RelationResolver::ParentRef.new(root, root_a),
          Facet::Document::RelationResolver::ParentRef.new(child, child_b),
        ],
      )
      result = Facet::Document::Create.call(
        db, domain, grand, %({"body": "Broken"}), composition_system,
        meta_overrides: {"parent_id" => JSON::Any.new(child_b)},
        authorize_path: [root, child, grand],
        access_request: request,
      )
      err = expect_create_error(result, status: 404)
      err.message.should contain("Parent document")
      composition_count(db, domain, grand).should eq(0)
    end
  end

  it "refuses a tombstoned parent and a parent of the wrong doctype" do
    with_temp_doctype("live") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      composition_define_trio(db, domain, root, child, grand)

      root_id = composition_create_root(db, domain, root)
      child_id = composition_create_child(db, domain, child, root_id)

      deleted = Facet::Document::Delete.call(db, domain, child, child_id, composition_system)
      deleted.should be_a(Facet::Document::Delete::Result)

      tombstoned = composition_create_grand(db, domain, grand, child_id)
      expect_create_error(tombstoned, status: 404).message.should contain("Parent document")

      wrong_type = composition_create_grand(db, domain, grand, root_id)
      expect_create_error(wrong_type, status: 404).message.should contain("Parent document")
      composition_count(db, domain, grand).should eq(0)
    end
  end

  it "requires ancestor read access and row scope at every level" do
    with_temp_doctype("read") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      composition_define_trio(db, domain, root, child, grand)

      root_id = composition_create_root(db, domain, root, owner: "bob")
      child_id = composition_create_child(db, domain, child, root_id, owner: "bob")

      no_root_read = composition_ctx([
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{grand}"),
      ])
      result = composition_create_grand(db, domain, grand, child_id, no_root_read, [root, child, grand])
      expect_create_error(result, status: 403)

      scoped_root = composition_ctx([
        rbac_perm("read", "#{domain}.#{root}", ["$mine"]),
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{grand}"),
      ])
      scoped_result = composition_create_grand(db, domain, grand, child_id, scoped_root, [root, child, grand])
      hidden_error = expect_create_error(scoped_result, status: 404)
      hidden_error.message.should_not contain(root_id)

      no_child_read = composition_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{grand}"),
      ])
      child_result = composition_create_grand(db, domain, grand, child_id, no_child_read, [root, child, grand])
      expect_create_error(child_result, status: 403)
      composition_count(db, domain, grand).should eq(0)
    end
  end

  it "requires the create grant at every level" do
    with_temp_doctype("grant") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      composition_define_trio(db, domain, root, child, grand)

      root_id = composition_create_root(db, domain, root)
      child_id = composition_create_child(db, domain, child, root_id)

      no_leaf_create = composition_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
      ])
      result = composition_create_grand(db, domain, grand, child_id, no_leaf_create, [root, child, grand])
      expect_create_error(result, status: 403)

      leaf_only = composition_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{grand}"),
      ])
      leaf_result = composition_create_grand(db, domain, grand, child_id, leaf_only, [root, child, grand])
      expect_create_error(leaf_result, status: 403)
      composition_count(db, domain, grand).should eq(0)
    end
  end

  it "applies the app-grant ceiling to every required leg" do
    with_temp_doctype("app") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      composition_define_trio(db, domain, root, child, grand)

      root_id = composition_create_root(db, domain, root)
      child_id = composition_create_child(db, domain, child, root_id)

      role = rbac_role([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{grand}"),
      ], "composition_app_role")

      no_root_create = composition_app_ctx(role, %([
        {"target": "#{domain}.#{root}", "actions": [{"name": "read", "required": true}]},
        {"target": "#{domain}.#{child}", "actions": [{"name": "read", "required": true}, {"name": "create", "required": true}]},
        {"target": "#{domain}.#{grand}", "actions": [{"name": "create", "required": true}]}
      ]))
      missing_create = composition_create_grand(db, domain, grand, child_id, no_root_create, [root, child, grand])
      expect_create_error(missing_create, status: 403)

      no_root_read = composition_app_ctx(role, %([
        {"target": "#{domain}.#{root}", "actions": [{"name": "create", "required": true}]},
        {"target": "#{domain}.#{child}", "actions": [{"name": "read", "required": true}, {"name": "create", "required": true}]},
        {"target": "#{domain}.#{grand}", "actions": [{"name": "create", "required": true}]}
      ]))
      missing_read = composition_create_grand(db, domain, grand, child_id, no_root_read, [root, child, grand])
      expect_create_error(missing_read, status: 403)

      full = composition_app_ctx(role, %([
        {"target": "#{domain}.#{root}", "actions": [{"name": "read", "required": true}, {"name": "create", "required": true}]},
        {"target": "#{domain}.#{child}", "actions": [{"name": "read", "required": true}, {"name": "create", "required": true}]},
        {"target": "#{domain}.#{grand}", "actions": [{"name": "create", "required": true}]}
      ]))
      success = composition_create_grand(db, domain, grand, child_id, full, [root, child, grand])
      expect_create_success(success)
    end
  end

  it "requires a live parent for trusted definition-child creates" do
    with_db do |db|
      restore_seeded_baseline(db)
      [true, false].each do |skip|
        result = Facet::Document::Create.call(
          db, "core", "CollectionView",
          %({"name": "probe", "label": "Probe", "kind": "grid", "view": "grid", "config": {}}),
          composition_system,
          meta_overrides: {"parent_id" => JSON::Any.new("missing.Ghost")},
          skip_authorization: skip,
        )
        expect_create_error(result, status: 404)
      end

      count = db.query_one(
        "SELECT count(*) FROM projections WHERE domain = 'core' AND doc_type = 'CollectionView' AND meta->>'parent_id' = $1",
        "missing.Ghost", as: Int64
      )
      count.should eq(0)
    end
  end
end
