# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"

# F04 child creation: shared composition resolver, compound create read gate,
# and parent-first lock order.

private def f04c_system : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.system
end

private def f04c_define_trio(db, domain : String, root : String, child : String, grand : String) : Nil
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

  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", root_defn, f04c_system))
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", child_defn, f04c_system))
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", grand_defn, f04c_system))
end

private def f04c_create_root(db, domain : String, root : String, owner : String = "alice") : String
  result = Facet::Document::Create.call(
    db, domain, root, %({"name": "Root", "owner_id": "#{owner}"}), f04c_system,
  )
  expect_create_success(result).projection.id
end

private def f04c_create_child(db, domain : String, child : String, parent_id : String, owner : String = "alice") : String
  result = Facet::Document::Create.call(
    db, domain, child, %({"label": "Child", "owner_id": "#{owner}"}), f04c_system,
    meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
  )
  expect_create_success(result).projection.id
end

private def f04c_create_grand(db, domain : String, grand : String, parent_id : String) : Facet::Document::Create::Result | Facet::ServiceError
  Facet::Document::Create.call(
    db, domain, grand, %({"body": "Note"}), f04c_system,
    meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
  )
end

private def f04c_ctx(perms : Array(Facet::RBAC::Permission), account_id : String = "alice") : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role(perms, "f04c_role"))
end

private def f04c_app_ctx(
  role : Facet::RBAC::ActiveRole,
  grants_json : String,
  account_id : String = "alice",
) : Facet::RBAC::AuthContext
  content = JSON.parse(%({"grants": #{grants_json}}))
  app = Facet::RBAC::AppScope.from_content("app_f04c", content)
  effective = Facet::RBAC::GrantResolver.resolve(app, role)
  Facet::RBAC::AuthContext.app_scoped(account_id, role, effective, "app_f04c")
end

private def f04c_count(db, domain : String, doc_type : String) : Int64
  db.query_one(
    "SELECT count(*) FROM projections WHERE domain = $1 AND doc_type = $2",
    domain, doc_type,
    as: Int64,
  )
end

private def f04c_wait_for_lock_wait(db : DB::Connection) : Nil
  deadline = Time.utc + 5.seconds
  loop do
    waiting = db.query_one(
      "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'",
      as: Int64,
    )
    return if waiting > 0
    raise "timed out waiting for the create lock wait" if Time.utc > deadline
    sleep 10.milliseconds
  end
end

describe "F04 child composition resolver" do
  it "verifies every actual parent link in a deep chain" do
    with_temp_doctype("f04link") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      f04c_define_trio(db, domain, root, child, grand)

      root_a = f04c_create_root(db, domain, root)
      root_b = f04c_create_root(db, domain, root)
      child_b = f04c_create_child(db, domain, child, root_b)

      request = Facet::Document::RelationResolver::Request.new(
        domain: domain,
        doc_type: grand,
        parent_id: child_b,
        auth_context: f04c_system,
        authorize_path: [root, child, grand],
        expected_parents: [
          Facet::Document::RelationResolver::ParentRef.new(root, root_a),
          Facet::Document::RelationResolver::ParentRef.new(child, child_b),
        ],
      )
      result = Facet::Document::Create.call(
        db, domain, grand, %({"body": "Broken"}), f04c_system,
        meta_overrides: {"parent_id" => JSON::Any.new(child_b)},
        authorize_path: [root, child, grand],
        access_request: request,
      )
      err = expect_create_error(result, status: 404)
      err.message.should contain("Parent document")
      f04c_count(db, domain, grand).should eq(0)
    end
  end

  it "refuses a tombstoned parent and a parent of the wrong doctype" do
    with_temp_doctype("f04live") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      f04c_define_trio(db, domain, root, child, grand)

      root_id = f04c_create_root(db, domain, root)
      child_id = f04c_create_child(db, domain, child, root_id)

      deleted = Facet::Document::Delete.call(db, domain, child, child_id, f04c_system)
      deleted.should be_a(Facet::Document::Delete::Result)

      tombstoned = f04c_create_grand(db, domain, grand, child_id)
      expect_create_error(tombstoned, status: 404).message.should contain("Parent document")

      wrong_type = Facet::Document::Create.call(
        db, domain, grand, %({"body": "Wrong"}),
        f04c_system, meta_overrides: {"parent_id" => JSON::Any.new(root_id)})
      expect_create_error(wrong_type, status: 404).message.should contain("Parent document")
      f04c_count(db, domain, grand).should eq(0)
    end
  end

  it "requires ancestor read access and row scope at every level" do
    with_temp_doctype("f04read") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      f04c_define_trio(db, domain, root, child, grand)

      root_id = f04c_create_root(db, domain, root, owner: "bob")
      child_id = f04c_create_child(db, domain, child, root_id, owner: "bob")

      no_root_read = f04c_ctx([
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{grand}"),
      ])
      result = Facet::Document::Create.call(
        db, domain, grand, %({"body": "Denied"}), no_root_read,
        meta_overrides: {"parent_id" => JSON::Any.new(child_id)},
        authorize_path: [root, child, grand],
      )
      expect_create_error(result, status: 403)

      scoped_root = f04c_ctx([
        rbac_perm("read", "#{domain}.#{root}", ["$mine"]),
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{grand}"),
      ])
      scoped_result = Facet::Document::Create.call(
        db, domain, grand, %({"body": "Out of scope"}), scoped_root,
        meta_overrides: {"parent_id" => JSON::Any.new(child_id)},
        authorize_path: [root, child, grand],
      )
      hidden_error = expect_create_error(scoped_result, status: 404)
      hidden_error.message.should_not contain(root_id)

      no_child_read = f04c_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{grand}"),
      ])
      child_result = Facet::Document::Create.call(
        db, domain, grand, %({"body": "No child read"}), no_child_read,
        meta_overrides: {"parent_id" => JSON::Any.new(child_id)},
        authorize_path: [root, child, grand],
      )
      expect_create_error(child_result, status: 403)
      f04c_count(db, domain, grand).should eq(0)
    end
  end

  it "requires the create grant at every level" do
    with_temp_doctype("f04grant") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      f04c_define_trio(db, domain, root, child, grand)

      root_id = f04c_create_root(db, domain, root)
      child_id = f04c_create_child(db, domain, child, root_id)

      no_leaf_create = f04c_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
      ])
      result = Facet::Document::Create.call(
        db, domain, grand, %({"body": "Denied"}), no_leaf_create,
        meta_overrides: {"parent_id" => JSON::Any.new(child_id)},
        authorize_path: [root, child, grand],
      )
      expect_create_error(result, status: 403)

      leaf_only = f04c_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{grand}"),
      ])
      leaf_result = Facet::Document::Create.call(
        db, domain, grand, %({"body": "Denied"}), leaf_only,
        meta_overrides: {"parent_id" => JSON::Any.new(child_id)},
        authorize_path: [root, child, grand],
      )
      expect_create_error(leaf_result, status: 403)
      f04c_count(db, domain, grand).should eq(0)
    end
  end

  it "applies the app-grant ceiling to every required leg" do
    with_temp_doctype("f04app") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      f04c_define_trio(db, domain, root, child, grand)

      root_id = f04c_create_root(db, domain, root)
      child_id = f04c_create_child(db, domain, child, root_id)

      role = rbac_role([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{grand}"),
      ], "f04c_app_role")

      no_root_create = f04c_app_ctx(role, %([
        {"target": "#{domain}.#{root}", "actions": [{"name": "read", "required": true}]},
        {"target": "#{domain}.#{child}", "actions": [{"name": "read", "required": true}, {"name": "create", "required": true}]},
        {"target": "#{domain}.#{grand}", "actions": [{"name": "create", "required": true}]}
      ]))
      missing_create = Facet::Document::Create.call(
        db, domain, grand, %({"body": "No root create"}), no_root_create,
        meta_overrides: {"parent_id" => JSON::Any.new(child_id)},
        authorize_path: [root, child, grand],
      )
      expect_create_error(missing_create, status: 403)

      no_root_read = f04c_app_ctx(role, %([
        {"target": "#{domain}.#{root}", "actions": [{"name": "create", "required": true}]},
        {"target": "#{domain}.#{child}", "actions": [{"name": "read", "required": true}, {"name": "create", "required": true}]},
        {"target": "#{domain}.#{grand}", "actions": [{"name": "create", "required": true}]}
      ]))
      missing_read = Facet::Document::Create.call(
        db, domain, grand, %({"body": "No root read"}), no_root_read,
        meta_overrides: {"parent_id" => JSON::Any.new(child_id)},
        authorize_path: [root, child, grand],
      )
      expect_create_error(missing_read, status: 403)

      full = f04c_app_ctx(role, %([
        {"target": "#{domain}.#{root}", "actions": [{"name": "read", "required": true}, {"name": "create", "required": true}]},
        {"target": "#{domain}.#{child}", "actions": [{"name": "read", "required": true}, {"name": "create", "required": true}]},
        {"target": "#{domain}.#{grand}", "actions": [{"name": "create", "required": true}]}
      ]))
      success = Facet::Document::Create.call(
        db, domain, grand, %({"body": "Allowed"}), full,
        meta_overrides: {"parent_id" => JSON::Any.new(child_id)},
        authorize_path: [root, child, grand],
      )
      expect_create_success(success)
    end
  end

  it "allows a system cascade delete across a broken stored parent link" do
    with_temp_doctype("f04casc") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      f04c_define_trio(db, domain, root, child, grand)

      root_id = f04c_create_root(db, domain, root)
      child_id = f04c_create_child(db, domain, child, root_id)
      grand_id = expect_create_success(f04c_create_grand(db, domain, grand, child_id)).projection.id
      db.exec(
        "UPDATE projections SET meta = jsonb_set(meta, '{parent_id}', '\"ghost-root\"'::jsonb) WHERE id = $1",
        child_id,
      )

      result = Facet::Document::Delete.call(db, domain, child, child_id, f04c_system)
      result.should be_a(Facet::Document::Delete::Result)
      Facet::Mutation::Client.fetch_projection(db, domain, child, child_id).deleted_at.should_not be_nil
      Facet::Mutation::Client.fetch_projection(db, domain, grand, grand_id).deleted_at.should_not be_nil
      Facet::Mutation::Client.fetch_projection(db, domain, root, root_id).deleted_at.should be_nil
    end
  end

  it "denies a direct delete across a broken stored parent link" do
    with_temp_doctype("f04cascdeny") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      f04c_define_trio(db, domain, root, child, grand)

      root_id = f04c_create_root(db, domain, root)
      child_id = f04c_create_child(db, domain, child, root_id)
      grand_id = expect_create_success(f04c_create_grand(db, domain, grand, child_id)).projection.id
      db.exec(
        "UPDATE projections SET meta = jsonb_set(meta, '{parent_id}', '\"ghost-root\"'::jsonb) WHERE id = $1",
        child_id,
      )
      ctx = f04c_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("delete", "#{domain}.#{root}"),
        rbac_perm("delete", "#{domain}.#{child}"),
        rbac_perm("delete", "#{domain}.#{grand}"),
      ])

      result = Facet::Document::Delete.call(db, domain, child, child_id, ctx)
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(404)
      Facet::Mutation::Client.fetch_projection(db, domain, root, root_id).deleted_at.should be_nil
      Facet::Mutation::Client.fetch_projection(db, domain, child, child_id).deleted_at.should be_nil
      Facet::Mutation::Client.fetch_projection(db, domain, grand, grand_id).deleted_at.should be_nil
    end
  end

  it "requires a live parent for trusted definition-child creates" do
    with_db do |db|
      restore_seeded_baseline(db)
      [true, false].each do |skip|
        result = Facet::Document::Create.call(
          db, "core", "CollectionView",
          %({"name": "probe", "label": "Probe", "kind": "grid", "view": "grid", "config": {}}),
          f04c_system,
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

describe "F04 compound create read gate" do
  it "rejects a compound parent with no read grant and rolls back parent and children" do
    with_temp_doctype("f04cmpread") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      f04c_define_trio(db, domain, root, child, grand)

      ctx = f04c_ctx([
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
      ])
      body = %({"$content": {"name": "P", "owner_id": "alice"}, "$children": {"items": [{"label": "C", "owner_id": "alice"}]}})
      result = Facet::Document::CreateWithChildren.call(db, domain, root, body, ctx)
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(403)
      f04c_count(db, domain, root).should eq(0)
      f04c_count(db, domain, child).should eq(0)
    end
  end

  it "authorizes read on a new parent row scope and rolls back on failure" do
    with_temp_doctype("f04cmpscope") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      f04c_define_trio(db, domain, root, child, grand)

      ctx = f04c_ctx([
        rbac_perm("read", "#{domain}.#{root}", ["$mine"]),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
      ])
      body = %({"$content": {"name": "P", "owner_id": "bob"}, "$children": {"items": [{"label": "C", "owner_id": "alice"}]}})
      result = Facet::Document::CreateWithChildren.call(db, domain, root, body, ctx)
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(404)
      f04c_count(db, domain, root).should eq(0)
      f04c_count(db, domain, child).should eq(0)
    end
  end

  it "creates nested compound rows when every new parent is readable and every level is allowed" do
    with_temp_doctype("f04cmpok") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      f04c_define_trio(db, domain, root, child, grand)

      ctx = f04c_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("read", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{grand}"),
      ])
      body = %({
        "$content": {"name": "P", "owner_id": "alice"},
        "$children": {
          "items": [
            {
              "$content": {"label": "C", "owner_id": "alice"},
              "$children": {"notes": [{"body": "N"}]}
            }
          ]
        }
      })
      result = Facet::Document::CreateWithChildren.call(db, domain, root, body, ctx)
      result.should be_a(Facet::Document::CreateWithChildren::Result)
      f04c_count(db, domain, root).should eq(1)
      f04c_count(db, domain, child).should eq(1)
      f04c_count(db, domain, grand).should eq(1)
    end
  end

  it "authorizes read on a new nested parent and rolls back the complete operation" do
    with_temp_doctype("f04cmpnested") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      f04c_define_trio(db, domain, root, child, grand)

      ctx = f04c_ctx([
        rbac_perm("read", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{root}"),
        rbac_perm("create", "#{domain}.#{child}"),
        rbac_perm("create", "#{domain}.#{grand}"),
      ])
      body = %({
        "$content": {"name": "P", "owner_id": "alice"},
        "$children": {
          "items": [
            {
              "$content": {"label": "C", "owner_id": "alice"},
              "$children": {"notes": [{"body": "N"}]}
            }
          ]
        }
      })
      result = Facet::Document::CreateWithChildren.call(db, domain, root, body, ctx)
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(403)
      f04c_count(db, domain, root).should eq(0)
      f04c_count(db, domain, child).should eq(0)
      f04c_count(db, domain, grand).should eq(0)
    end
  end
end

describe "F04 parent-first lock order" do
  it "locks the root ancestor before the immediate parent" do
    with_temp_doctype("f04lock") do |db, domain, root|
      ensure_domain(db, domain)
      child = "#{root}Item"
      grand = "#{root}Note"
      f04c_define_trio(db, domain, root, child, grand)

      root_id = f04c_create_root(db, domain, root)
      child_id = f04c_create_child(db, domain, child, root_id)

      locker_db = db_open
      locker = locker_db.checkout
      outcome_ch = Channel(Facet::Document::Create::Result | Facet::ServiceError).new(1)
      begin
        locker.exec("BEGIN")
        locker.exec("SELECT 1 FROM projections WHERE id = $1 FOR UPDATE", child_id)

        spawn do
          outcome = with_db do |conn|
            f04c_create_grand(conn, domain, grand, child_id)
          end
          outcome_ch.send(outcome)
        end

        with_db do |conn|
          f04c_wait_for_lock_wait(conn)
          # The create holds the root lock while it waits for the child lock.
          expect_raises(PQ::PQError) do
            conn.query_one("SELECT 1 FROM projections WHERE id = $1 FOR UPDATE NOWAIT", root_id, as: Int32)
          end
        end

        locker.exec("COMMIT")
        outcome = outcome_ch.receive
        expect_create_success(outcome)
      ensure
        (locker.exec("ROLLBACK") rescue nil)
        locker.close
        locker_db.close
      end
    end
  end
end
