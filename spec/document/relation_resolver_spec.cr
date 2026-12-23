# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"
require "../support/composition_helper"

private def relation_depth_define_chain(db, domain, root, depth) : Array(String)
  types = Array(String).new(depth + 1) do |level|
    level == 0 ? root : "#{root}L#{level}"
  end
  types.each_with_index do |doc_type, level|
    aggregation = if level == 0
                    %("aggregate_root": true, "search": "{{ name }}",)
                  else
                    %("member_of": "#{types[level - 1]}",)
                  end
    children = if level < depth
                 %("children": {"items": {"doctype": "#{types[level + 1]}", "collection": true}},)
               else
                 ""
               end
    body = %({"doctype": "#{doc_type}", "domain": "#{domain}", "schema_version": 1, #{aggregation} #{children} "fields": {"name": {"type": "string"}}})
    expect_create_success(Facet::Document::Create.call(db, "core", "DocType", body, composition_system))
  end
  types
end

private def relation_depth_create_row(db, domain, doc_type, parent_id : String? = nil) : String
  id = Facet::Util::ScriptHelpers.ulid
  meta = parent_id ? %({"parent_id": #{parent_id.to_json}}) : "{}"
  Facet::Mutation::Client.create(
    db, domain, doc_type,
    doc_id: id,
    content: %({"name": "deep"}),
    meta: meta,
    actioner_id: "system:test",
  )
  id
end

private def relation_depth_create_rows(db, domain, types, count) : Array(String)
  ids = [] of String
  count.times do |level|
    parent_id = level == 0 ? nil : ids[level - 1]
    ids << relation_depth_create_row(db, domain, types[level], parent_id)
  end
  ids
end

private def relation_depth_parents(types, ids, count) : Array(Facet::Document::RowAccess::ParentRef)
  (0...count).map do |level|
    Facet::Document::RowAccess::ParentRef.new(types[level], ids[level])
  end
end

private def relation_reset_between : Nil
  db_truncate_mutations
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
end

describe "Document child relation resolution", tags: "db" do
  it "verifies parent links, enforces read/create grants and ancestry scope, and applies the ancestor limit" do
    # verifies every actual parent link in a deep chain
    with_temp_doctype("link") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      composition_define_trio(db, domain, root, child, grand)

      root_a = composition_create_root(db, domain, root)
      root_b = composition_create_root(db, domain, root)
      child_b = composition_create_child(db, domain, child, root_b)

      expected_parents = [
        Facet::Document::RowAccess::ParentRef.new(root, root_a),
        Facet::Document::RowAccess::ParentRef.new(child, child_b),
      ]
      result = Facet::Document::Create.call(
        db, domain, grand, %({"body": "Broken"}), composition_system,
        meta_overrides: {"parent_id" => JSON::Any.new(child_b)},
        authorize_path: [root, child, grand],
        expected_parents: expected_parents,
      )
      err = expect_create_error(result, status: 404)
      err.message.should contain("Parent document")
      composition_count(db, domain, grand).should eq(0)
    end

    # refuses a tombstoned parent and a parent of the wrong doctype
    relation_reset_between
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

    # requires ancestor read access and row scope at every level
    relation_reset_between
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

    # requires the create grant at every level
    relation_reset_between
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

    # applies the app-grant ceiling to every required leg
    relation_reset_between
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

    # requires a live parent for trusted definition-child creates
    relation_reset_between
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

    # canonicalizes qualified parent ids before proof and persistence
    relation_reset_between
    with_temp_doctype("qualified") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      composition_define_trio(db, domain, root, child, grand)
      root_id = composition_create_root(db, domain, root)
      child_id = composition_create_child(db, domain, child, root_id)
      qualified_root = "#{domain}.#{root}.#{root_id}"
      qualified_child = "#{domain}.#{child}.#{child_id}"
      expected = [
        Facet::Document::RowAccess::ParentRef.new(root, qualified_root),
        Facet::Document::RowAccess::ParentRef.new(child, qualified_child),
      ]

      result = Facet::Document::Create.call(
        db, domain, grand, %({"body": "Note"}), composition_system,
        meta_overrides: {"parent_id" => JSON::Any.new(qualified_child)},
        expected_parents: expected,
      )

      projection = expect_create_success(result).projection
      projection.meta["parent_id"].as_s.should eq(child_id)
    end

    # prefers an exact qualified stored id over its stripped form
    relation_reset_between
    with_temp_doctype("exactid") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      composition_define_trio(db, domain, root, child, grand)
      qualified_id = "#{domain}.#{root}.shared"
      Facet::Mutation::Client.create(
        db, domain, root, doc_id: qualified_id,
        content: %({"name": "Qualified"}), actioner_id: "system:test",
      )
      Facet::Mutation::Client.create(
        db, domain, root, doc_id: "shared",
        content: %({"name": "Bare"}), actioner_id: "system:test",
      )

      Facet::Document::RowAccess.canonical_doc_id(db, domain, root, qualified_id).should eq(qualified_id)
    end

    # counts eight ancestors separately from the target during nested writes
    relation_reset_between
    with_temp_doctype("depth") do |db, domain, root|
      ensure_domain(db, domain)
      types = relation_depth_define_chain(db, domain, root, 9)
      ids = relation_depth_create_rows(db, domain, types, 10)
      update_id = relation_depth_create_row(db, domain, types[8], ids[7])
      delete_id = relation_depth_create_row(db, domain, types[8], ids[7])

      Facet::Database.with_transaction(db) do |txn|
        locked = Facet::Document::RowAccess.lock_chain(txn, domain, types[8], update_id)
        locked.should be_a(Facet::Document::RowAccess::Chain)
        chain = locked.as(Facet::Document::RowAccess::Chain)
        chain.complete.should be_true
        chain.ancestors.size.should eq(8)

        too_deep = Facet::Document::RowAccess.lock_chain(txn, domain, types[9], ids[9])
        too_deep.should be_a(Facet::Document::RowAccess::Chain)
        deep_chain = too_deep.as(Facet::Document::RowAccess::Chain)
        deep_chain.complete.should be_false
        deep_chain.ancestors.size.should eq(8)
        nil
      end

      parents = relation_depth_parents(types, ids, 8)
      path = types[0...9]
      Facet::Document::Update.call(
        db, domain, types[8], update_id, %({"name": "updated"}), composition_system,
        authorize_path: path, expected_parents: parents,
      ).should be_a(Facet::Document::Update::Result)
      Facet::Document::Delete.call(
        db, domain, types[8], delete_id, composition_system,
        authorize_path: path, expected_parents: parents,
      ).should be_a(Facet::Document::Delete::Result)

      deep_parents = relation_depth_parents(types, ids, 9)
      deep_path = types[0...10]
      update = Facet::Document::Update.call(
        db, domain, types[9], ids[9], %({"name": "updated"}), composition_system,
        authorize_path: deep_path, expected_parents: deep_parents,
      )
      update.should be_a(Facet::ServiceError)
      update.as(Facet::ServiceError).status.should eq(404)
      delete = Facet::Document::Delete.call(
        db, domain, types[9], ids[9], composition_system,
        authorize_path: deep_path, expected_parents: deep_parents,
      )
      delete.should be_a(Facet::ServiceError)
      delete.as(Facet::ServiceError).status.should eq(404)
    end

    # applies the same eight-ancestor limit before child insert
    relation_reset_between
    with_temp_doctype("createdepth") do |db, domain, root|
      ensure_domain(db, domain)
      types = relation_depth_define_chain(db, domain, root, 9)
      ids = relation_depth_create_rows(db, domain, types, 10)

      created = Facet::Document::Create.call(
        db, domain, types[8], %({"name": "eight"}), composition_system,
        meta_overrides: {"parent_id" => JSON::Any.new(ids[7])},
        authorize_path: types[0...9],
        expected_parents: relation_depth_parents(types, ids, 8),
      )
      expect_create_success(created)

      count = composition_count(db, domain, types[9])
      too_deep_create = Facet::Document::Create.call(
        db, domain, types[9], %({"name": "nine"}), composition_system,
        meta_overrides: {"parent_id" => JSON::Any.new(ids[8])},
        authorize_path: types[0...10],
        expected_parents: relation_depth_parents(types, ids, 9),
      )
      expect_create_error(too_deep_create, status: 404)
      composition_count(db, domain, types[9]).should eq(count)
    end
  end
end
