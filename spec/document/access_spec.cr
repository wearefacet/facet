# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/document"
require "../../src/rbac"
require "../support/composition_helper"

private record AccessSpecFixture,
  domain : String,
  root : String,
  child : String,
  root_id : String,
  child_id : String

private def access_spec_setup(db : DB::Connection, domain : String, root : String) : AccessSpecFixture
  ensure_domain(db, domain)
  child = "#{root}Log"
  script = <<-LUA
    local export = {}
    function export.promote(ctx, args) ctx.root.note = "promoted" end
    return export
  LUA
  root_defn = {
    "doctype"        => root,
    "domain"         => domain,
    "aggregate_root" => true,
    "search"         => "{{ name }}",
    "fields"         => JSON.parse(%({"name": {"type": "string"}})),
    "children"       => JSON.parse(%({"logs": {"doctype": "#{child}", "collection": true}})),
  }.to_json
  child_defn = {
    "doctype"        => child,
    "domain"         => domain,
    "aggregate_root" => false,
    "member_of"      => root,
    "search"         => "{{ note }}",
    "fields"         => JSON.parse(%({"note": {"type": "string"}})),
    "actions"        => JSON.parse(%({"promote": {"args": {}}})),
    "script"         => script,
  }.to_json
  {root_defn, child_defn}.each do |definition|
    expect_create_success(Facet::Document::Create.call(db, "core", "DocType", definition, composition_system))
  end

  root_id = expect_create_success(
    Facet::Document::Create.call(db, domain, root, %({"name": "Root"}), composition_system)
  ).projection.id
  child_id = expect_create_success(
    Facet::Document::Create.call(
      db, domain, child, %({"note": "original"}), composition_system,
      meta_overrides: {"parent_id" => JSON::Any.new(root_id)},
    )
  ).projection.id
  AccessSpecFixture.new(domain, root, child, root_id, child_id)
end

private def access_spec_error(result, status : Int32) : Facet::ServiceError
  result.should be_a(Facet::ServiceError)
  error = result.as(Facet::ServiceError)
  error.status.should eq(status)
  error
end

private def access_spec_parents(fixture : AccessSpecFixture) : Array(Facet::Document::RowAccess::ParentRef)
  [Facet::Document::RowAccess::ParentRef.new(fixture.root, fixture.root_id)]
end

private def access_spec_path(fixture : AccessSpecFixture) : Array(String)
  [fixture.root, fixture.child]
end

private def access_spec_ctx(fixture : AccessSpecFixture, mode : String) : Facet::RBAC::AuthContext
  actions = %w[read create update delete promote]
  grant_actions = actions.map { |action| %({"name": "#{action}", "required": true}) }.join(",")
  role = if mode == "domain"
           rbac_role([rbac_perm("*", "#{fixture.domain}.*")], "access_spec_domain_role")
         else
           rbac_role([
             rbac_perm("*", "#{fixture.domain}.#{fixture.root}"),
             rbac_perm("*", "#{fixture.domain}.#{fixture.child}"),
           ], "access_spec_role")
         end
  grants = case mode
           when "parent"
             %([{"target": "#{fixture.domain}.#{fixture.root}", "actions": [#{grant_actions}]}])
           when "every"
             %([
               {"target": "#{fixture.domain}.#{fixture.root}", "actions": [#{grant_actions}]},
               {"target": "#{fixture.domain}.#{fixture.child}", "actions": [#{grant_actions}]}
             ])
           when "domain"
             %([{"target": "#{fixture.domain}.*", "actions": [#{grant_actions}]}])
           else
             raise "Unknown app matrix mode: #{mode}"
           end
  composition_app_ctx(role, grants)
end

private def access_spec_assert_denied_matrix(
  db : DB::Connection,
  fixture : AccessSpecFixture,
  ctx : Facet::RBAC::AuthContext,
) : Nil
  path = access_spec_path(fixture)
  parents = access_spec_parents(fixture)
  domain = fixture.domain
  child = fixture.child
  id = fixture.child_id

  access_spec_error(Facet::Document::Read.call(db, domain, child, id, ctx, authorize_path: path), 403)
  access_spec_error(Facet::Document::List.call(db, domain, child, parent_id: fixture.root_id, auth_context: ctx, authorize_path: path), 403)
  access_spec_error(Facet::Document::Update.call(db, domain, child, id, %({"note": "denied"}), ctx, authorize_path: path, expected_parents: parents), 403)
  access_spec_error(Facet::Document::Delete.call(db, domain, child, id, ctx, authorize_path: path, expected_parents: parents), 403)
  access_spec_error(Facet::Document::Action.call(db, domain, child, id, "promote", "{}", ctx, authorize_path: path, expected_parents: parents), 403)
  access_spec_error(Facet::Document::Create.call(
    db, domain, child, %({"note": "denied"}), ctx,
    meta_overrides: {"parent_id" => JSON::Any.new(fixture.root_id)},
    authorize_path: path, expected_parents: parents,
  ), 403)

  projection = Facet::Mutation::Client.fetch_projection(db, domain, child, id)
  projection.content["note"].as_s.should eq("original")
  projection.deleted_at.should be_nil
  composition_count(db, domain, child).should eq(1)
end

private def access_spec_assert_success_matrix(
  db : DB::Connection,
  fixture : AccessSpecFixture,
  ctx : Facet::RBAC::AuthContext,
) : Nil
  path = access_spec_path(fixture)
  parents = access_spec_parents(fixture)
  domain = fixture.domain
  child = fixture.child
  id = fixture.child_id

  Facet::Document::Read.call(db, domain, child, id, ctx, authorize_path: path).should be_a(Facet::Document::Read::Result)
  list = Facet::Document::List.call(db, domain, child, parent_id: fixture.root_id, auth_context: ctx, authorize_path: path)
  list.should be_a(Facet::Document::List::Result)
  list.as(Facet::Document::List::Result).items.size.should eq(1)
  Facet::Document::Update.call(db, domain, child, id, %({"note": "updated"}), ctx, authorize_path: path, expected_parents: parents).should be_a(Facet::Document::Update::Result)
  action = Facet::Document::Action.call(db, domain, child, id, "promote", "{}", ctx, authorize_path: path, expected_parents: parents)
  action.should be_a(Facet::Document::Action::Result)
  action.as(Facet::Document::Action::Result).projection.content["note"].as_s.should eq("promoted")
  expect_create_success(Facet::Document::Create.call(
    db, domain, child, %({"note": "created"}), ctx,
    meta_overrides: {"parent_id" => JSON::Any.new(fixture.root_id)},
    authorize_path: path, expected_parents: parents,
  ))
  Facet::Document::Delete.call(db, domain, child, id, ctx, authorize_path: path, expected_parents: parents).should be_a(Facet::Document::Delete::Result)
end

describe "Document write access order", tags: "db" do
  it "enforces access ordering, parent checks, views and denial auditing" do
    # answers 403 for an existing and a missing row when the class gate denies
    with_temp_doctype("accessgate") do |db, domain, root|
      fixture = access_spec_setup(db, domain, root)
      ctx = Facet::RBAC::AuthContext.authenticated("alice", rbac_role([] of Facet::RBAC::Permission))
      path = access_spec_path(fixture)
      parents = access_spec_parents(fixture)

      [fixture.child_id, "missing"].each do |id|
        access_spec_error(Facet::Document::Update.call(db, fixture.domain, fixture.child, id, %({"note": "denied"}), ctx, authorize_path: path, expected_parents: parents), 403)
        access_spec_error(Facet::Document::Delete.call(db, fixture.domain, fixture.child, id, ctx, authorize_path: path, expected_parents: parents), 403)
        access_spec_error(Facet::Document::Action.call(db, fixture.domain, fixture.child, id, "promote", "{}", ctx, authorize_path: path, expected_parents: parents), 403)
      end
    end

    # answers 403 before a core DocType row read when the class gate denies
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_temp_doctype("accessdoctype") do |db, domain, doctype|
      ensure_domain(db, domain)
      definition = %({
        "doctype": "#{doctype}", "domain": "#{domain}",
        "search": "{{ name }}", "fields": {"name": {"type": "string"}}
      })
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", definition, composition_system))
      ctx = Facet::RBAC::AuthContext.authenticated("alice", rbac_role([] of Facet::RBAC::Permission))

      ["#{domain}.#{doctype}", "missing.Ghost"].each do |id|
        access_spec_error(Facet::Document::Update.call(db, "core", "DocType", id, "{}", ctx), 403)
      end
    end

    # creates, updates, and deletes DocType views without a DocType parent link
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_temp_doctype("accessviews") do |db, domain, doctype|
      restore_seeded_baseline(db)
      ensure_domain(db, domain)
      definition = %({
        "doctype": "#{doctype}", "domain": "#{domain}",
        "search": "{{ name }}", "fields": {"name": {"type": "string"}}
      })
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", definition, composition_system))
      parent_id = "#{domain}.#{doctype}"
      db.exec(
        "UPDATE projections SET meta = meta - 'parent_id' WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1",
        parent_id,
      )
      parents = [Facet::Document::RowAccess::ParentRef.new("DocType", parent_id)]
      bodies = {
        {"CollectionView", %({"name": "View", "surface": "table", "config": {"columns": [{"key": "name"}]}})},
        {"DocumentView", %({"parent_doctype": "#{parent_id}", "kind": "view"})},
      }

      bodies.each do |view_type, body|
        path = ["DocType", view_type]
        created = Facet::Document::Create.call(
          db, "core", view_type, body, composition_system,
          meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
          authorize_path: path, expected_parents: parents,
        )
        id = expect_create_success(created).projection.id
        Facet::Document::Update.call(
          db, "core", view_type, id, "{}", composition_system,
          authorize_path: path, expected_parents: parents,
        ).should be_a(Facet::Document::Update::Result)
        Facet::Document::Delete.call(
          db, "core", view_type, id, composition_system,
          authorize_path: path, expected_parents: parents,
        ).should be_a(Facet::Document::Delete::Result)
      end
    end

    # checks Nested Domain -> DocType and view parents under the lock
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_temp_doctype("accessnesteddomain") do |db, domain, doctype|
      restore_seeded_baseline(db)
      ensure_domain(db, domain)
      definition = %({
        "doctype": "#{doctype}", "domain": "#{domain}",
        "search": "{{ name }}", "fields": {"name": {"type": "string"}}
      })
      domain_parent = [Facet::Document::RowAccess::ParentRef.new("Domain", domain)]
      created = expect_create_success(Facet::Document::Create.call(
        db, "core", "DocType", definition, composition_system,
        authorize_path: ["Domain", "DocType"], expected_parents: domain_parent,
      ))
      doctype_id = created.projection.id
      path = ["Domain", "DocType"]

      Facet::Document::Update.call(
        db, "core", "DocType", doctype_id, %({"description": "nested"}), composition_system,
        authorize_path: path, expected_parents: domain_parent,
      ).should be_a(Facet::Document::Update::Result)
      access_spec_error(Facet::Document::Update.call(
        db, "core", "DocType", doctype_id, %({"description": "wrong"}), composition_system,
        authorize_path: path,
        expected_parents: [Facet::Document::RowAccess::ParentRef.new("Domain", "other")],
      ), 404)

      view_path = ["Domain", "DocType", "DocumentView"]
      view_parents = [
        Facet::Document::RowAccess::ParentRef.new("Domain", domain),
        Facet::Document::RowAccess::ParentRef.new("DocType", doctype_id),
      ]
      view = expect_create_success(Facet::Document::Create.call(
        db, "core", "DocumentView",
        %({"parent_doctype": "#{doctype_id}", "kind": "view"}), composition_system,
        meta_overrides: {"parent_id" => JSON::Any.new(doctype_id)},
        authorize_path: view_path, expected_parents: view_parents,
      ))
      view_id = view.projection.id

      Facet::Document::Update.call(
        db, "core", "DocumentView", view_id, "{}", composition_system,
        authorize_path: view_path, expected_parents: view_parents,
      ).should be_a(Facet::Document::Update::Result)
      access_spec_error(Facet::Document::Update.call(
        db, "core", "DocumentView", view_id, "{}", composition_system,
        authorize_path: view_path,
        expected_parents: [
          Facet::Document::RowAccess::ParentRef.new("Domain", "other"),
          Facet::Document::RowAccess::ParentRef.new("DocType", doctype_id),
        ],
      ), 404)
      Facet::Document::Delete.call(
        db, "core", "DocumentView", view_id, composition_system,
        authorize_path: view_path, expected_parents: view_parents,
      ).should be_a(Facet::Document::Delete::Result)
    end

    # requires live ancestors for a live target
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_temp_doctype("accessliveparent") do |db, domain, root|
      fixture = access_spec_setup(db, domain, root)
      db.exec(
        "UPDATE projections SET deleted_at = now() WHERE domain = $1 AND doc_type = $2 AND id = $3",
        domain, fixture.root, fixture.root_id,
      )
      ctx = Facet::RBAC::AuthContext.authenticated("alice", rbac_role([
        rbac_perm("*", "#{domain}.#{fixture.root}"),
        rbac_perm("*", "#{domain}.#{fixture.child}"),
      ]))
      path = access_spec_path(fixture)
      parents = access_spec_parents(fixture)

      Facet::Database.with_transaction(db) do |txn|
        access_spec_error(Facet::Document::Access.update(
          txn, domain, fixture.child, fixture.child_id, ctx, path, parents
        ), 404)
        access_spec_error(Facet::Document::Access.delete(
          txn, domain, fixture.child, fixture.child_id, ctx, path, parents
        ), 404)
        access_spec_error(Facet::Document::Access.action(
          txn, domain, fixture.child, fixture.child_id, "promote", ctx, path, parents
        ), 404)
        nil
      end

      projection = Facet::Mutation::Client.fetch_projection(db, domain, fixture.child, fixture.child_id)
      projection.deleted_at.should be_nil
      projection.content["note"].as_s.should eq("original")
    end

    # keeps a class-denial audit event when delete rolls back
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_temp_doctype("accessdenyaudit") do |db, domain, root|
      Facet::Doctype::Seed.ensure_doctype(db, "iam", "LoginEvent")
      Facet::Doctype::DefinitionStore.cache.clear
      fixture = access_spec_setup(db, domain, root)
      ctx = access_spec_ctx(fixture, "parent")

      result = Facet::Document::Delete.call(
        db, domain, fixture.child, fixture.child_id, ctx,
        authorize_path: access_spec_path(fixture),
        expected_parents: access_spec_parents(fixture),
      )

      access_spec_error(result, 403)
      event = db.query_one?(
        "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'LoginEvent' " \
        "AND content->>'event' = 'layer1_denied' AND content->>'app' = $1",
        "app_composition", as: JSON::Any)
      event.should_not be_nil
      event.not_nil!["details"].as_s.should contain("delete")
    end
  end
end

describe "App document-path grants", tags: "db" do
  it "applies the nested grant matrix for parent-only, per-level and domain-wide grants" do
    # denies every nested operation with a parent-only grant
    with_temp_doctype("appmatrix") do |db, domain, root|
      fixture = access_spec_setup(db, domain, root)
      access_spec_assert_denied_matrix(db, fixture, access_spec_ctx(fixture, "parent"))
    end

    # allows every nested operation with a grant at each level
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_temp_doctype("appmatrix") do |db, domain, root|
      fixture = access_spec_setup(db, domain, root)
      access_spec_assert_success_matrix(db, fixture, access_spec_ctx(fixture, "every"))
    end

    # allows every nested operation with a domain-wide grant
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_temp_doctype("appmatrix") do |db, domain, root|
      fixture = access_spec_setup(db, domain, root)
      access_spec_assert_success_matrix(db, fixture, access_spec_ctx(fixture, "domain"))
    end
  end
end
