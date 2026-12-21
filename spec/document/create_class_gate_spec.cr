# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/document"
require "../../src/rbac"
require "../support/composition_helper"

private record CreateClassGateFixture,
  domain : String,
  root : String,
  child : String,
  root_id : String

private def create_class_gate_setup(
  db : DB::Connection,
  domain : String,
  root : String,
) : CreateClassGateFixture
  ensure_domain(db, domain)
  child = "#{root}Kid"
  root_defn = %({
    "doctype": "#{root}", "domain": "#{domain}", "aggregate_root": true,
    "search": "{{ name }}", "fields": {"name": {"type": "string"}},
    "children": {"kids": {"doctype": "#{child}", "collection": true}}
  })
  child_defn = %({
    "doctype": "#{child}", "domain": "#{domain}", "member_of": "#{root}",
    "fields": {"note": {"type": "string"}}
  })
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", root_defn, composition_system))
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", child_defn, composition_system))
  root_id = expect_create_success(
    Facet::Document::Create.call(db, domain, root, %({"name": "Root"}), composition_system)
  ).projection.id
  CreateClassGateFixture.new(domain, root, child, root_id)
end

private def create_class_gate_parents(
  fixture : CreateClassGateFixture,
  parent_id : String,
) : Array(Facet::Document::RowAccess::ParentRef)
  [Facet::Document::RowAccess::ParentRef.new(fixture.root, parent_id)]
end

private def create_class_gate_attempt(
  db : DB::Connection,
  fixture : CreateClassGateFixture,
  auth_context : Facet::RBAC::AuthContext,
  parent_id : String,
) : Facet::Document::Create::Result | Facet::ServiceError
  Facet::Document::Create.call(
    db, fixture.domain, fixture.child, %({"note": "attempted"}), auth_context,
    meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
    authorize_path: [fixture.root, fixture.child],
    expected_parents: create_class_gate_parents(fixture, parent_id),
  )
end

private def create_class_gate_ctx(
  fixture : CreateClassGateFixture,
  permissions : Array(Facet::RBAC::Permission),
) : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.authenticated(
    "alice",
    rbac_role(permissions, "create_class_gate_role"),
  )
end

private def create_class_gate_grant(
  domain : String,
  target : String,
  actions : Array(String),
) : String
  action_entries = actions.map { |action| %({"name": "#{action}", "required": true}) }.join(",")
  %({"target": "#{domain}.#{target}", "actions": [#{action_entries}]})
end

private def create_class_gate_app_ctx(
  fixture : CreateClassGateFixture,
  targets : Array(String),
) : Facet::RBAC::AuthContext
  role = rbac_role([
    rbac_perm("*", "#{fixture.domain}.#{fixture.root}"),
    rbac_perm("*", "#{fixture.domain}.#{fixture.child}"),
  ], "create_class_gate_app_role")
  grants = targets.map do |target|
    create_class_gate_grant(fixture.domain, target, %w[read create])
  end
  composition_app_ctx(role, "[#{grants.join(",")}]")
end

describe "Document::Create child class gates" do
  it "answers 403 for an existing and a missing parent without a child create grant" do
    with_temp_doctype("createclass") do |db, domain, root|
      fixture = create_class_gate_setup(db, domain, root)
      ctx = create_class_gate_ctx(fixture, [
        rbac_perm("read", "#{domain}.#{fixture.root}"),
        rbac_perm("read", "#{domain}.#{fixture.child}"),
        rbac_perm("create", "#{domain}.#{fixture.root}"),
      ])

      [fixture.root_id, "missing-parent"].each do |parent_id|
        expect_create_error(create_class_gate_attempt(db, fixture, ctx, parent_id), 403)
      end
    end
  end

  it "answers 403 for an existing and a missing parent without an ancestor read grant" do
    with_temp_doctype("createclass") do |db, domain, root|
      fixture = create_class_gate_setup(db, domain, root)
      ctx = create_class_gate_ctx(fixture, [
        rbac_perm("create", "#{domain}.#{fixture.root}"),
        rbac_perm("create", "#{domain}.#{fixture.child}"),
        rbac_perm("read", "#{domain}.#{fixture.child}"),
      ])

      [fixture.root_id, "missing-parent"].each do |parent_id|
        expect_create_error(create_class_gate_attempt(db, fixture, ctx, parent_id), 403)
      end
    end
  end

  it "denies a nested child create with an app grant on the parent level only" do
    with_temp_doctype("createclass") do |db, domain, root|
      fixture = create_class_gate_setup(db, domain, root)
      ctx = create_class_gate_app_ctx(fixture, [fixture.root])

      [fixture.root_id, "missing-parent"].each do |parent_id|
        expect_create_error(create_class_gate_attempt(db, fixture, ctx, parent_id), 403)
      end
    end
  end

  it "creates a nested child with an app grant at each level" do
    with_temp_doctype("createclass") do |db, domain, root|
      fixture = create_class_gate_setup(db, domain, root)
      ctx = create_class_gate_app_ctx(fixture, [fixture.root, fixture.child])

      created = expect_create_success(
        create_class_gate_attempt(db, fixture, ctx, fixture.root_id)
      )
      created.projection.content["note"].as_s.should eq("attempted")
    end
  end

  it "creates a nested child when read and create grants cover each level" do
    with_temp_doctype("createclass") do |db, domain, root|
      fixture = create_class_gate_setup(db, domain, root)
      ctx = create_class_gate_ctx(fixture, [
        rbac_perm("read", "#{domain}.#{fixture.root}"),
        rbac_perm("create", "#{domain}.#{fixture.root}"),
        rbac_perm("read", "#{domain}.#{fixture.child}"),
        rbac_perm("create", "#{domain}.#{fixture.child}"),
      ])

      created = expect_create_success(
        create_class_gate_attempt(db, fixture, ctx, fixture.root_id)
      )
      created.projection.content["note"].as_s.should eq("attempted")
    end
  end

  it "keeps the 404 for a missing parent when class grants cover each level" do
    with_temp_doctype("createclass") do |db, domain, root|
      fixture = create_class_gate_setup(db, domain, root)
      ctx = create_class_gate_ctx(fixture, [
        rbac_perm("read", "#{domain}.#{fixture.root}"),
        rbac_perm("create", "#{domain}.#{fixture.root}"),
        rbac_perm("read", "#{domain}.#{fixture.child}"),
        rbac_perm("create", "#{domain}.#{fixture.child}"),
      ])

      expect_create_error(
        create_class_gate_attempt(db, fixture, ctx, "missing-parent"),
        404,
      )
    end
  end
end
