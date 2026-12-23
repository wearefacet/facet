# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/oauth"
require "../../src/http/server"
require "../../src/app/discovery"
require "../../src/app/discovery_cache"
require "../support/app_helper"
require "../support/oauth_helper"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/iam_helper"
require "../support/redis_helper"
require "../support/doctype_helper"
require "../support/cache_freshness_helper"

HTTPTest.init

# `GET /Api/iam/apps/:slug/discovery` — the app's data cross-section.
#
# One call returns the effective manifest (grant ∩ role), the declared
# grants with their per-role `active` flags, and the doctype definitions
# the effective scope reaches, field-masked to the role's `visible_tags`.
# The gate is the launcher predicate (`role_usable?`); an unknown slug, a
# non-active app, and an app the role cannot open all answer the same
# non-disclosing `404`. An app-scoped caller (an app token or an app-owned
# API key) may only ask for its own app, and `?role=` is pinned by its
# credential. The payload is a pure function of `(app, role)`, so it is
# cached per `(app_id, role_id)` and revalidated with a strong ETag — the
# gate runs before the ETag comparison, so a role that lost access gets
# `404`, never `304`.
#
# See `doc/backend/app-system.md` → Discovery for the contract and the
# served behaviour.
describe "GET /Api/iam/apps/:slug/discovery", tags: ["db", "redis"] do
  around_each do |example|
    redis_cleanup
    Facet::HTTP::AuthHandler.enabled = true
    Facet::OAuth::OriginCache.reset
    Facet::App::DiscoveryCache.reset
    begin
      example.run
    ensure
      Facet::HTTP::AuthHandler.enabled = false
      Facet::OAuth::OriginCache.reset
      Facet::App::DiscoveryCache.reset
      redis_cleanup
    end
  end

  before_each do
    with_db do |db|
      seed_app_doctypes(db)
      seed_iam_doctypes(db)
      seed_discovery_crm(db)
    end
  end

  # ── Happy paths ────────────────────────────────────────────────────────

  it "returns only reached doctypes with schema shape, matches /me, flags inactive actions, masks tagged fields" do
    with_db do |db|
      role_id = create_discovery_role(db, "disc_admin", [
        oauth_perm("read", "*.*"), oauth_perm("update", "*.*"),
      ])
      app_id, _client_id = create_test_app(db, "disc-basic",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true), oauth_action("update")])]
      )
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)

      body = JSON.parse(resp.body)

      # The app block: launcher-grade public fields only.
      body["app"]["slug"].as_s.should start_with("disc-basic")
      body["app"]["display_name"].as_s.should eq("Test App")
      body["app"]["description"].as_s.should eq("An app for tests.")
      body["app"]["id"].as_s.should eq(app_id)

      body["role"].as_s.should eq(role_id)
      body["permissions"].as_h.should eq({"crm.Contact" => ["read", "update"]})
      body["scopes"]["crm.Contact"]["read"].as_a.should be_empty
      body["scopes"]["crm.Contact"]["update"].as_a.should be_empty

      # Declared grants with per-role activity.
      grants = body["grants"].as_a
      grants.size.should eq(1)
      grants[0]["target"].as_s.should eq("crm.Contact")
      grants[0]["actions"].as_a.should eq([
        JSON.parse(%({"name": "read",   "required": true,  "active": true})),
        JSON.parse(%({"name": "update", "required": false, "active": true})),
      ])

      # Cross-section, not installation: the parent-only app grant reaches
      # the parent, not its composition child. Other installation doctypes
      # stay out of the payload too.
      doctypes = body["doctypes"].as_h
      doctypes.keys.should eq(["crm.Contact"])
      dt = doctypes["crm.Contact"]
      dt["description"].as_s.should eq("A person")
      # A wildcard-tag role runs the unfiltered walk — every field, no
      # nested sub-schema keys (the frozen MCP shape).
      dt["fields"].as_h.keys.sort!.should eq(["name", "owner", "profile", "ssn"])
      dt["fields"]["profile"].as_h.has_key?("properties").should be_false
      dt["actions"].as_h.should be_empty # the named `import` is not granted
      dt["children"]["comments"]["doctype"].as_s.should eq("Comment")
      dt["member_of"].raw.should be_nil
      dt["sidecars"].as_h.should be_empty
      dt["scopes"]["mine"]["where"]["owner"].as_s.should eq("$self")
    end

    # matches /Api/iam/me permissions and scopes for an app token of the same app and role
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_me_reader", [oauth_perm("read", "*.*")])
      app_id, _client_id = create_test_app(db, "disc-me",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)
      token = sign_app_token(account_id, role_id, app_id)

      me = call_api(HTTP::Request.new("GET", "/Api/iam/me", headers: bearer_headers(token)))
      assert_http_status(me, 200)
      disc = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery", bearer_headers(token))
      assert_http_status(disc, 200)

      me_body = JSON.parse(me.body)
      disc_body = JSON.parse(disc.body)
      disc_body["permissions"].should eq(me_body["permissions"])
      disc_body["scopes"].should eq(me_body["scopes"])
    end

    # flags an optional action the role lacks as inactive and leaves it out of the manifest
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_read_only", [oauth_perm("read", "*.*")])
      app_id, _client_id = create_test_app(db, "disc-optional",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true), oauth_action("delete")])]
      )
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)

      body = JSON.parse(resp.body)
      body["permissions"].as_h.should eq({"crm.Contact" => ["read"]})
      actions = body["grants"][0]["actions"].as_a
      actions[0]["name"].as_s.should eq("read")
      actions[0]["active"].raw.should be_truthy
      actions[1]["name"].as_s.should eq("delete")
      actions[1]["active"].raw.should be_falsey
    end

    # cuts a named action the effective scope does not grant
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_importer", [
        oauth_perm("read", "*.*"), oauth_perm("import", "crm.Contact"),
      ])
      app_id, _client_id = create_test_app(db, "disc-named",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true), oauth_action("import")])]
      )
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)

      dt = JSON.parse(resp.body)["doctypes"]["crm.Contact"]
      dt["actions"].as_h.keys.should eq(["import"])
      dt["actions"]["import"]["args"]["rows"]["type"].as_s.should eq("integer")
    end

    # keeps a flat child action when the ancestors grant only read
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_flat_child_action", [
        oauth_perm("read", "crm.Contact"),
        oauth_perm("promote", "crm.Comment"),
      ])
      app_id, _client_id = create_test_app(db, "disc-flat-child-action",
        grants: [
          oauth_grant("crm.Contact", [oauth_action("read", required: true)]),
          oauth_grant("crm.Comment", [oauth_action("promote", required: true)]),
        ])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      contact = Facet::Document::Create.call(db, "crm", "Contact",
        %({"name": "Flat child"}), Facet::RBAC::AuthContext.system)
      contact_id = contact.as(Facet::Document::Create::Result).projection.id
      comment = Facet::Document::Create.call(db, "crm", "Comment",
        %({"body": "Flat action"}), Facet::RBAC::AuthContext.system,
        meta_overrides: {"parent_id" => JSON::Any.new(contact_id)})
      comment_id = comment.as(Facet::Document::Create::Result).projection.id

      token = sign_app_token(account_id, role_id, app_id)
      headers = bearer_headers(token)
      headers["Content-Type"] = "application/json"
      action = call_api(HTTP::Request.new(
        "POST", "/Api/crm/Comment/#{comment_id}/promote", headers, "{}"))
      assert_http_status(action, 200)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)
      doctypes = JSON.parse(resp.body)["doctypes"].as_h
      doctypes.keys.sort!.should eq(["crm.Comment", "crm.Contact"])
      doctypes["crm.Comment"]["actions"].as_h.keys.should eq(["promote"])
    end

    # keeps nested child create on the per-level action rule
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_child_create_gap", [
        oauth_perm("read", "crm.Contact"),
        oauth_perm("create", "crm.Comment"),
      ])
      app_id, _client_id = create_test_app(db, "disc-child-create-gap",
        grants: [
          oauth_grant("crm.Contact", [oauth_action("read", required: true)]),
          oauth_grant("crm.Comment", [oauth_action("create", required: true)]),
        ])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)
      JSON.parse(resp.body)["doctypes"].as_h.keys.should eq(["crm.Contact"])
    end

    # masks a tagged field and a nested tagged field for a narrower visible_tags set
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_masked", [oauth_perm("read", "*.*")], tags: ["default"])
      app_id, _client_id = create_test_app(db, "disc-mask",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)

      fields = JSON.parse(resp.body)["doctypes"]["crm.Contact"]["fields"].as_h
      fields.has_key?("ssn").should be_false
      # The visible parent keeps its filtered sub-schema; the tagged child
      # is removed inside it.
      profile = fields["profile"].as_h
      profile["properties"].as_h.keys.should eq(["nickname"])
    end
  end

  it "handles wildcard grants, composition chains, carve-outs and enforcement alignment" do
    with_db do |db|
      role_id = create_discovery_role(db, "disc_wild", [oauth_perm("read", "*.*")])
      app_id, _client_id = create_test_app(db, "disc-wild",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      # The authoring gate refuses the wildcard target; the form reaches the
      # store through import, and the resolver keeps the lenient reading.
      rewrite_app_grants(db, app_id,
        %([{"target": "crm.*", "actions": [{"name": "read", "required": true}]}]))
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)

      body = JSON.parse(resp.body)
      body["doctypes"].as_h.keys.sort!.should eq(["crm.Comment", "crm.Contact", "crm.Deal"])
      body["permissions"].as_h.keys.should eq(["crm.*"])
      body["grants"][0]["target"].as_s.should eq("crm.*")
    end

    # does not expand a wildcard action through an unreadable ancestor
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_wild_parent_gap", [
        oauth_perm("read", "crm.Deal"),
        oauth_perm("promote", "*.*"),
      ])
      readable_role = create_discovery_role(db, "disc_wild_parent_read", [
        oauth_perm("read", "crm.Contact"),
        oauth_perm("read", "crm.Deal"),
        oauth_perm("promote", "*.*"),
      ])
      app_id, _client_id = create_test_app(db, "disc-wild-parent-gap",
        grants: [oauth_grant("crm.Deal", [oauth_action("read", required: true)])])
      rewrite_app_grants(db, app_id,
        %([{"target": "crm.*", "actions": [
          {"name": "read", "required": true},
          {"name": "promote", "required": true}
        ]}]))
      account_id = create_test_account(db, roles: [role_id, readable_role], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)
      doctypes = JSON.parse(resp.body)["doctypes"].as_h
      doctypes.has_key?("crm.Deal").should be_true
      doctypes.has_key?("crm.Comment").should be_false

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery?role=#{readable_role}",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)
      comment = JSON.parse(resp.body)["doctypes"]["crm.Comment"]
      comment["actions"].as_h.keys.should eq(["promote"])
    end

    # refuses a nested-path grant without grants at each bare level
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_child", [oauth_perm("read", "*.*")])
      app_id, _client_id = create_test_app(db, "disc-child",
        grants: [oauth_grant("crm.Contact.Comment", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 404)
    end

    # refuses a bare child grant without the parent grant
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_bare_child", [oauth_perm("read", "*.*")])
      app_id, _client_id = create_test_app(db, "disc-bare-child",
        grants: [oauth_grant("crm.Comment", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 404)
    end

    # walks composition children when the app grants every level
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_tree", [oauth_perm("read", "*.*")])
      app_id, _client_id = create_test_app(db, "disc-tree",
        grants: [
          oauth_grant("crm.Contact", [oauth_action("read", required: true)]),
          oauth_grant("crm.Comment", [oauth_action("read", required: true)]),
        ])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)

      body = JSON.parse(resp.body)
      body["doctypes"].as_h.keys.sort!.should eq(["crm.Comment", "crm.Contact"])
      # The child rides the same shape and mask as the parent: its own
      # definition, filtered by the role's visible tags and granted actions.
      comment = body["doctypes"]["crm.Comment"]
      comment["member_of"].as_s.should eq("Contact")
      comment["fields"].as_h.keys.should eq(["body"])
      comment["actions"].as_h.should be_empty
      comment["children"].as_h.should be_empty
    end

    # drops a composition child its carve-out removes
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_carve_child", [
        {"action" => "read", "on" => "*.*", "except" => ["crm.Comment"]},
      ])
      app_id, _client_id = create_test_app(db, "disc-carve-child",
        grants: [
          oauth_grant("crm.Contact", [oauth_action("read", required: true)]),
          oauth_grant("crm.Comment", [oauth_action("read")]),
        ])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)

      # The parent keeps its `read` — the carve-out names the child doctype,
      # not the parent — but the child is gone: the chain gate checks the
      # carve-out at the child's own level (`crm.Comment`, the leaf form it
      # reads), the line no longer matches that level, and `read` was the
      # child's last surviving action. The manifest carries the fold under
      # the reserved descendant-carve-out key so a client matcher can
      # subtract it too.
      body = JSON.parse(resp.body)
      body["doctypes"].as_h.keys.should eq(["crm.Contact"])
      body["permissions"].as_h.keys.sort!.should eq(["crm.Contact", "crm.Contact.except.read"])
    end

    # keeps a composition child when only one of two actions is carved out
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_carve_action", [
        {"action" => "read", "on" => "*.*", "except" => ["crm.Comment"]},
        oauth_perm("update", "*.*"),
      ])
      app_id, _client_id = create_test_app(db, "disc-carve-action",
        grants: [
          oauth_grant("crm.Contact", [oauth_action("read", required: true), oauth_action("update")]),
          oauth_grant("crm.Comment", [oauth_action("read"), oauth_action("update")]),
        ])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)

      # The carve-out takes `read` at the child's level, but `update` still
      # reaches it — the chain rule is per action, so the child stays. The
      # read fold rides the reserved descendant-carve-out key.
      body = JSON.parse(resp.body)
      body["doctypes"].as_h.keys.sort!.should eq(["crm.Comment", "crm.Contact"])
      body["permissions"].as_h.keys.sort!.should eq(["crm.Comment", "crm.Contact", "crm.Contact.except.read"])
      body["permissions"]["crm.Comment"].as_a.map(&.as_s).should eq(["update"])
      body["permissions"]["crm.Contact"].as_a.map(&.as_s).sort!.should eq(["read", "update"])
    end

    # walks a composition grandchild into the cross-section
    discovery_reset_scenario
    with_db do |db|
      create_discovery_doctype(db, "crm.LogEntry", %({
        "doctype": "LogEntry", "domain": "crm", "schema_version": 1,
        "aggregate_root": false, "member_of": "Task",
        "description": "A log line",
        "fields": {"line": {"type": "string", "required": true}}
      }))
      create_discovery_doctype(db, "crm.Task", %({
        "doctype": "Task", "domain": "crm", "schema_version": 1,
        "aggregate_root": false, "member_of": "Project",
        "description": "A task",
        "fields": {"title": {"type": "string", "required": true}},
        "children": {"logs": {"doctype": "LogEntry", "collection": true}}
      }))
      create_discovery_doctype(db, "crm.Project", %({
        "doctype": "Project", "domain": "crm", "schema_version": 1,
        "aggregate_root": true, "search": "{{ name }}",
        "description": "A project",
        "fields": {"name": {"type": "string", "required": true}},
        "children": {"tasks": {"doctype": "Task", "collection": true}}
      }))
      role_id = create_discovery_role(db, "disc_grand", [oauth_perm("read", "*.*")])
      app_id, _client_id = create_test_app(db, "disc-grand",
        grants: [
          oauth_grant("crm.Project", [oauth_action("read", required: true)]),
          oauth_grant("crm.Task", [oauth_action("read", required: true)]),
          oauth_grant("crm.LogEntry", [oauth_action("read", required: true)]),
        ])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)

      body = JSON.parse(resp.body)
      body["doctypes"].as_h.keys.sort!.should eq(["crm.LogEntry", "crm.Project", "crm.Task"])
      body["doctypes"]["crm.Task"]["member_of"].as_s.should eq("Project")
      body["doctypes"]["crm.LogEntry"]["member_of"].as_s.should eq("Task")

      # Enforcement agrees at every level: an app token for the same role
      # reads the root flat, the child through the nested list, and the
      # grandchild through the doubly-nested list.
      project = Facet::Document::Create.call(db, "crm", "Project",
        %({"name": "Eq Project"}), Facet::RBAC::AuthContext.system)
      project_id = project.as(Facet::Document::Create::Result).projection.id
      task = Facet::Document::Create.call(db, "crm", "Task",
        %({"title": "Eq Task"}), Facet::RBAC::AuthContext.system,
        meta_overrides: {"parent_id" => JSON::Any.new(project_id)},
        authorize_path: ["Project", "Task"])
      task_id = task.as(Facet::Document::Create::Result).projection.id

      token = sign_app_token(account_id, role_id, app_id)
      assert_http_status(get_discovery("/Api/crm/Project", bearer_headers(token)), 200)
      tasks = get_discovery("/Api/crm/Project/#{project_id}/tasks", bearer_headers(token))
      assert_http_status(tasks, 200)
      rows = JSON.parse(tasks.body)["data"].as_a
      rows.any? { |row| row["meta"]["id"].as_s == task_id }.should be_true
    end

    # reaches a composition child only when the app and role carry every level
    discovery_reset_scenario
    with_db do |db|
      parent_only = create_discovery_role(db, "disc_parent_only", [oauth_perm("read", "crm.Contact")])
      parent_and_child = create_discovery_role(db, "disc_parent_child", [
        oauth_perm("read", "crm.Contact"), oauth_perm("read", "crm.Comment"),
      ])
      app_id, _client_id = create_test_app(db, "disc-chain",
        grants: [
          oauth_grant("crm.Contact", [oauth_action("read", required: true)]),
          oauth_grant("crm.Comment", [oauth_action("read")]),
        ])
      account_id = create_test_account(db, roles: [parent_only, parent_and_child],
        default_role: parent_only)

      # The parent-only role has no child line. Its effective app scope has
      # no child entry either, so the child stays out of the payload.
      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, parent_only))
      assert_http_status(resp, 200)
      JSON.parse(resp.body)["doctypes"].as_h.keys.should eq(["crm.Contact"])

      # Adding the child role line completes both chains. The child joins
      # the cross-section.
      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery?role=#{parent_and_child}",
        discovery_session_headers(account_id, parent_only))
      assert_http_status(resp, 200)
      JSON.parse(resp.body)["doctypes"].as_h.keys.sort!.should eq(["crm.Comment", "crm.Contact"])
    end

    # keeps the payload aligned with enforcement: listed doctypes read, omitted children are refused
    discovery_reset_scenario
    with_db do |db|
      wildcard_role = create_discovery_role(db, "disc_eq_wild", [oauth_perm("read", "*.*")])
      parent_only = create_discovery_role(db, "disc_eq_parent", [oauth_perm("read", "crm.Contact")])
      app_id, _client_id = create_test_app(db, "disc-eq",
        grants: [
          oauth_grant("crm.Contact", [oauth_action("read", required: true)]),
          oauth_grant("crm.Comment", [oauth_action("read")]),
        ])
      account_id = create_test_account(db, roles: [wildcard_role, parent_only],
        default_role: wildcard_role)

      contact = Facet::Document::Create.call(db, "crm", "Contact",
        %({"name": "Eq Contact"}), Facet::RBAC::AuthContext.system)
      contact_id = contact.as(Facet::Document::Create::Result).projection.id

      # The wildcard role completes the app and role chains. Its payload
      # lists both doctypes, and its app token reads both routes.
      disc = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, wildcard_role))
      assert_http_status(disc, 200)
      JSON.parse(disc.body)["doctypes"].as_h.keys.sort!.should eq(["crm.Comment", "crm.Contact"])

      token = sign_app_token(account_id, wildcard_role, app_id)
      assert_http_status(get_discovery("/Api/crm/Contact", bearer_headers(token)), 200)
      assert_http_status(
        get_discovery("/Api/crm/Contact/#{contact_id}/comments", bearer_headers(token)), 200)

      # The parent-only role has no effective child grant. Its payload lists
      # the parent alone, and its app token is refused on the child.
      disc = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery?role=#{parent_only}",
        discovery_session_headers(account_id, wildcard_role))
      assert_http_status(disc, 200)
      JSON.parse(disc.body)["doctypes"].as_h.keys.should eq(["crm.Contact"])

      token = sign_app_token(account_id, parent_only, app_id)
      assert_http_status(get_discovery("/Api/crm/Contact", bearer_headers(token)), 200)
      assert_http_status(
        get_discovery("/Api/crm/Contact/#{contact_id}/comments", bearer_headers(token)), 403)
    end

    # gates a composition child on the app and role lines at each level
    discovery_reset_scenario
    with_db do |db|
      parent_only = create_discovery_role(db, "disc_nested_gap", [oauth_perm("read", "crm.Contact")])
      parent_and_child = create_discovery_role(db, "disc_nested_full", [
        oauth_perm("read", "crm.Contact"), oauth_perm("read", "crm.Comment"),
      ])
      app_id, _client_id = create_test_app(db, "disc-nested-gap",
        grants: [
          oauth_grant("crm.Contact", [oauth_action("read", required: true)]),
          oauth_grant("crm.Comment", [oauth_action("read")]),
        ])
      account_id = create_test_account(db, roles: [parent_only, parent_and_child],
        default_role: parent_only)

      contact = Facet::Document::Create.call(db, "crm", "Contact",
        %({"name": "Gap Contact"}), Facet::RBAC::AuthContext.system)
      contact_id = contact.as(Facet::Document::Create::Result).projection.id

      # The parent-only role keeps the parent definition. The child stays
      # out because its effective app grant and role line are both absent.
      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, parent_only))
      assert_http_status(resp, 200)
      JSON.parse(resp.body)["doctypes"].as_h.keys.should eq(["crm.Contact"])

      token = sign_app_token(account_id, parent_only, app_id)
      assert_http_status(
        get_discovery("/Api/crm/Contact/#{contact_id}/comments", bearer_headers(token)), 403)

      # The child role line completes both chains. The payload and the app
      # token now reach the child through the nested route.
      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery?role=#{parent_and_child}",
        discovery_session_headers(account_id, parent_only))
      assert_http_status(resp, 200)
      JSON.parse(resp.body)["doctypes"].as_h.keys.sort!.should eq(["crm.Comment", "crm.Contact"])

      token = sign_app_token(account_id, parent_and_child, app_id)
      assert_http_status(
        get_discovery("/Api/crm/Contact/#{contact_id}/comments", bearer_headers(token)), 200)
    end
  end

  it "serves role switching, app tokens, API keys and all sad paths" do
    with_db do |db|
      r1 = create_discovery_role(db, "disc_role_one", [
        oauth_perm("read", "*.*"), oauth_perm("update", "*.*"),
      ])
      r2 = create_discovery_role(db, "disc_role_two", [oauth_perm("read", "*.*")])
      app_id, _client_id = create_test_app(db, "disc-roles",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true), oauth_action("update")])]
      )
      account_id = create_test_account(db, roles: [r1, r2], default_role: r1)
      headers = discovery_session_headers(account_id, r1)

      own = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery", headers)
      assert_http_status(own, 200)
      JSON.parse(own.body)["role"].as_s.should eq(r1)
      JSON.parse(own.body)["permissions"].as_h.should eq({"crm.Contact" => ["read", "update"]})

      switched = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery?role=#{r2}", headers)
      assert_http_status(switched, 200)
      JSON.parse(switched.body)["role"].as_s.should eq(r2)
      JSON.parse(switched.body)["permissions"].as_h.should eq({"crm.Contact" => ["read"]})
    end

    # answers the same payload to an app token and to the user path for the same role
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_equiv", [
        oauth_perm("read", "*.*"), oauth_perm("update", "*.*"),
      ])
      app_id, _client_id = create_test_app(db, "disc-equiv",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true), oauth_action("update")])]
      )
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)
      slug = app_slug(db, app_id)

      user = get_discovery("/Api/iam/apps/#{slug}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(user, 200)

      app_token = get_discovery("/Api/iam/apps/#{slug}/discovery",
        bearer_headers(sign_app_token(account_id, role_id, app_id)))
      assert_http_status(app_token, 200)

      app_token.body.should eq(user.body)
    end

    # serves an app-owned API key caller for its own app
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_key_reader", [oauth_perm("read", "*.*")])
      app_id, _client_id = create_test_app(db, "disc-key",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      slug = app_slug(db, app_id)
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      user = get_discovery("/Api/iam/apps/#{slug}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(user, 200)

      svc = Facet::App::ServiceAccounts.ensure(db, app_id, slug, "Test App", role_id)
      raise "Service account provisioning failed: #{svc.inspect}" if svc.is_a?(Facet::ServiceError)
      key = Facet::IAM::ApiKey.generate(db, svc, role_id, "spec-discovery", app_id: app_id)

      resp = get_discovery("/Api/iam/apps/#{slug}/discovery", bearer_headers(key.key))
      assert_http_status(resp, 200)
      resp.body.should eq(user.body)
    end

    # discovers a no_launcher app
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_headless", [oauth_perm("read", "*.*")])
      app_id, _client_id = create_test_app(db, "disc-headless", no_launcher: true,
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)
    end

    # ── Sad paths ──────────────────────────────────────────────────────────

    # answers the non-disclosing 404 for an unknown slug
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_unknown", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/no-such-app/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 404)
    end

    # answers 404 for a disabled app and for a draft app
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_status", [oauth_perm("read", "*.*")])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)
      headers = discovery_session_headers(account_id, role_id)

      disabled_id, _ = create_test_app(db, "disc-disabled", status: "disabled",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      assert_http_status(
        get_discovery("/Api/iam/apps/#{app_slug(db, disabled_id)}/discovery", headers), 404)

      draft_id, _ = create_test_app(db, "disc-draft", status: "draft",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      assert_http_status(
        get_discovery("/Api/iam/apps/#{app_slug(db, draft_id)}/discovery", headers), 404)
    end

    # answers 404 when the role misses a required action, and the launcher still lists the app
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_short", [oauth_perm("read", "*.*")])
      app_id, _client_id = create_test_app(db, "disc-short",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true), oauth_action("update", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 404)

      apps = Facet::IAM::AppLauncher.launcher_apps(db, role_id)
      apps.size.should eq(1)
      apps.first.usable.should be_false
    end

    # answers 404 when a carve-out removes the whole grant reach
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_carved", [
        {"action" => "read", "on" => "*.*", "except" => ["crm.Contact"]},
      ])
      app_id, _client_id = create_test_app(db, "disc-carved",
        grants: [oauth_grant("crm.Contact", [oauth_action("read")])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 404)
    end

    # answers 404 for an app-scoped caller asking for another app
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_scoped", [oauth_perm("read", "*.*")])
      app_a, _ = create_test_app(db, "disc-mine",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      app_b, _ = create_test_app(db, "disc-other",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      token = sign_app_token(account_id, role_id, app_a)
      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_b)}/discovery", bearer_headers(token))
      assert_http_status(resp, 404)
    end

    # refuses ?role= for an app-scoped caller with 422
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_pinned", [oauth_perm("read", "*.*")])
      app_id, _ = create_test_app(db, "disc-pinned",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      token = sign_app_token(account_id, role_id, app_id)
      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery?role=#{role_id}",
        bearer_headers(token))
      assert_http_status(resp, 422)
    end

    # refuses a ?role= the account does not hold with 422
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_assign", [oauth_perm("read", "*.*")])
      other = create_discovery_role(db, "disc_unassigned", [oauth_perm("read", "*.*")])
      app_id, _ = create_test_app(db, "disc-assign",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery?role=#{other}",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 422)
    end

    # refuses an assigned ?role= whose projection row is gone with 422
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_alive", [oauth_perm("read", "*.*")])
      app_id, _ = create_test_app(db, "disc-gone",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id, "iam.Roles.disc_gone"], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery?role=iam.Roles.disc_gone",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 422)
    end

    # answers 401 without a credential
    discovery_reset_scenario
    get_discovery("/Api/iam/apps/whatever/discovery", HTTP::Headers.new).status_code.should eq(401)

    # never leaks the OAuth registration fields
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_secrets", [oauth_perm("read", "*.*")])
      app_id, _ = create_test_app(db, "disc-secrets",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)

      resp = get_discovery("/Api/iam/apps/#{app_slug(db, app_id)}/discovery",
        discovery_session_headers(account_id, role_id))
      assert_http_status(resp, 200)
      resp.body.should_not contain("client_id")
      resp.body.should_not contain("redirect_uris")
      resp.body.should_not contain("allowed_origins")
    end
  end

  # ── Caching (Phase 2b) ─────────────────────────────────────────────────

  it "caches, revalidates with ETag, and rebuilds after fanout and staleness" do
    with_db do |db|
      role_id = create_discovery_role(db, "disc_cache", [oauth_perm("read", "*.*")])
      app_id, _ = create_test_app(db, "disc-cache",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)
      token = sign_app_token(account_id, role_id, app_id)
      path = "/Api/iam/apps/#{app_slug(db, app_id)}/discovery"

      first = get_discovery(path, bearer_headers(token))
      assert_http_status(first, 200)
      Facet::App::DiscoveryCache.size.should eq(1)

      # Change the doctype definition behind the cache's back — a rebuild
      # would now answer a different description. The second call still
      # serves the stored bytes: same body, same ETag.
      db.exec("UPDATE projections SET content = jsonb_set(content, '{description}', '\"A robot\"') WHERE id = 'crm.Contact'")
      second = get_discovery(path, bearer_headers(token))
      assert_http_status(second, 200)
      second.body.should eq(first.body)
      second.headers["ETag"].should eq(first.headers["ETag"])

      # The doctype fanout bumps the generation: the entry goes stale and
      # the next read rebuilds from the new definition.
      fanout_doctype_changed("core.DocType:crm.Contact")
      third = get_discovery(path, bearer_headers(token))
      assert_http_status(third, 200)
      third.body.should contain("A robot")
      third.headers["ETag"].should_not eq(first.headers["ETag"])
    end

    # answers the same body and ETag to two accounts holding the same role
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_shared", [oauth_perm("read", "*.*")])
      app_id, _ = create_test_app(db, "disc-shared",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      acc1 = create_test_account(db, email: "disc-shared-1@example.com", roles: [role_id], default_role: role_id)
      acc2 = create_test_account(db, email: "disc-shared-2@example.com", roles: [role_id], default_role: role_id)
      path = "/Api/iam/apps/#{app_slug(db, app_id)}/discovery"

      r1 = get_discovery(path, discovery_session_headers(acc1, role_id))
      r2 = get_discovery(path, discovery_session_headers(acc2, role_id))
      assert_http_status(r1, 200)
      assert_http_status(r2, 200)
      r2.body.should eq(r1.body)
      r2.headers["ETag"].should eq(r1.headers["ETag"])
      Facet::App::DiscoveryCache.size.should eq(1)
    end

    # answers 304 with revalidation headers on a matching If-None-Match
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_304", [oauth_perm("read", "*.*")])
      app_id, _ = create_test_app(db, "disc-304",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)
      headers = discovery_session_headers(account_id, role_id)
      path = "/Api/iam/apps/#{app_slug(db, app_id)}/discovery"

      first = get_discovery(path, headers)
      assert_http_status(first, 200)
      etag = first.headers["ETag"]
      etag.should start_with('"')

      revalidated = get_discovery(path, with_header(headers, "If-None-Match", etag))
      assert_http_status(revalidated, 304)
      revalidated.body.should be_empty
      revalidated.headers["ETag"].should eq(etag)
      revalidated.headers["Cache-Control"].should eq("private, no-cache")
      revalidated.headers["Vary"].should eq("Authorization, Cookie")
    end

    # answers 200 with the body on a stale If-None-Match
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_stale", [oauth_perm("read", "*.*")])
      app_id, _ = create_test_app(db, "disc-stale",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)
      headers = discovery_session_headers(account_id, role_id)
      path = "/Api/iam/apps/#{app_slug(db, app_id)}/discovery"

      first = get_discovery(path, headers)
      assert_http_status(first, 200)

      old = get_discovery(path, with_header(headers, "If-None-Match", %("#{("a" * 32)}")))
      assert_http_status(old, 200)
      old.body.should eq(first.body)
    end

    # answers 404 — never 304 — when a warm role loses a required action
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_lose", [
        oauth_perm("read", "*.*"), oauth_perm("update", "*.*"),
      ])
      app_id, _ = create_test_app(db, "disc-lose",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true), oauth_action("update", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)
      headers = discovery_session_headers(account_id, role_id)
      path = "/Api/iam/apps/#{app_slug(db, app_id)}/discovery"

      warm = get_discovery(path, headers)
      assert_http_status(warm, 200)
      etag = warm.headers["ETag"]

      # The role drops `update` behind the cache; the fanout hook (the same
      # one the RoleCache subscriber runs) evicts the entry.
      db.exec(
        "UPDATE projections SET content = jsonb_set(content, '{permissions}', $2::jsonb) WHERE id = $1",
        role_id, %([{"action": "read", "on": "*.*"}]),
      )
      fanout_role_changed(role_id)

      gate = get_discovery(path, with_header(headers, "If-None-Match", etag))
      assert_http_status(gate, 404)
    end

    # rebuilds one app on a grant change and keeps the other app's entries
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_two_apps", [oauth_perm("read", "*.*")])
      app_a, _ = create_test_app(db, "disc-app-a",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      app_b, _ = create_test_app(db, "disc-app-b",
        grants: [oauth_grant("crm.Deal", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)
      headers = discovery_session_headers(account_id, role_id)

      a1 = get_discovery("/Api/iam/apps/#{app_slug(db, app_a)}/discovery", headers)
      b1 = get_discovery("/Api/iam/apps/#{app_slug(db, app_b)}/discovery", headers)
      assert_http_status(a1, 200)
      assert_http_status(b1, 200)
      Facet::App::DiscoveryCache.size.should eq(2)

      result = Facet::Document::Update.call(db, "app", "App", app_a, %({
        "grants": [
          {"target": "crm.Contact", "actions": [{"name": "read", "required": true}]},
          {"target": "crm.Deal",    "actions": [{"name": "read", "required": true}]}
        ]
      }), Facet::RBAC::AuthContext.system)
      raise "Grant change failed: #{result.inspect}" unless result.is_a?(Facet::Document::Update::Result)
      fanout_app_changed(app_a)

      a2 = get_discovery("/Api/iam/apps/#{app_slug(db, app_a)}/discovery", headers)
      assert_http_status(a2, 200)
      a2.headers["ETag"].should_not eq(a1.headers["ETag"])
      # Contact keeps a parent-only grant, so Comment stays out.
      JSON.parse(a2.body)["doctypes"].as_h.keys.sort!.should eq(
        ["crm.Contact", "crm.Deal"])

      b2 = get_discovery("/Api/iam/apps/#{app_slug(db, app_b)}/discovery", headers)
      assert_http_status(b2, 200)
      b2.headers["ETag"].should eq(b1.headers["ETag"])
    end

    # re-masks the fields when the role's visible_tags change
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_remask", [oauth_perm("read", "*.*")], tags: ["default"])
      app_id, _ = create_test_app(db, "disc-remask",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)
      headers = discovery_session_headers(account_id, role_id)
      path = "/Api/iam/apps/#{app_slug(db, app_id)}/discovery"

      before = get_discovery(path, headers)
      assert_http_status(before, 200)
      JSON.parse(before.body)["doctypes"]["crm.Contact"]["fields"].as_h.has_key?("ssn").should be_false

      db.exec(
        "UPDATE projections SET content = jsonb_set(content, '{visible_tags}', '{\"*.*\": [\"*\"]}'::jsonb) WHERE id = $1",
        role_id,
      )
      fanout_role_changed(role_id)

      after = get_discovery(path, headers)
      assert_http_status(after, 200)
      after.headers["ETag"].should_not eq(before.headers["ETag"])
      fields = JSON.parse(after.body)["doctypes"]["crm.Contact"]["fields"].as_h
      fields.has_key?("ssn").should be_true
      fields["profile"].as_h.has_key?("properties").should be_false # the unfiltered walk
    end

    # follows a doctype field change and a new doctype under a domain-wide grant
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_schema", [oauth_perm("read", "*.*")])
      app_id, _ = create_test_app(db, "disc-schema",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      rewrite_app_grants(db, app_id,
        %([{"target": "crm.*", "actions": [{"name": "read", "required": true}]}]))
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)
      headers = discovery_session_headers(account_id, role_id)
      path = "/Api/iam/apps/#{app_slug(db, app_id)}/discovery"

      first = get_discovery(path, headers)
      assert_http_status(first, 200)
      JSON.parse(first.body)["doctypes"].as_h.keys.sort!.should eq(["crm.Comment", "crm.Contact", "crm.Deal"])

      # A new field on one definition — the full fields map rides the patch
      # (a merge patch replaces the key).
      fields = {
        "name":    {"type" => "string", "required" => true},
        "ssn":     {"type" => "string", "tags" => ["secret"]},
        "owner":   {"type" => "reference", "doctype" => "iam.Account"},
        "phone":   {"type" => "string"},
        "profile": {"type" => "object", "properties" => {
          "nickname" => {"type" => "string"},
          "tax_id"   => {"type" => "string", "tags" => ["secret"]},
        }},
      }.to_json
      result = Facet::Document::Update.call(db, "core", "DocType", "crm.Contact",
        %({"fields": #{fields}}), Facet::RBAC::AuthContext.system)
      raise "Field change failed: #{result.inspect}" unless result.is_a?(Facet::Document::Update::Result)
      fanout_doctype_changed("core.DocType:crm.Contact")

      second = get_discovery(path, headers)
      assert_http_status(second, 200)
      second.headers["ETag"].should_not eq(first.headers["ETag"])
      JSON.parse(second.body)["doctypes"]["crm.Contact"]["fields"].as_h.has_key?("phone").should be_true

      # A new doctype under the domain-wide grant joins the cross-section.
      create_discovery_doctype(db, "crm.Invoice", %({
        "doctype": "Invoice", "domain": "crm", "schema_version": 1,
        "aggregate_root": true, "search": "{{ number }}",
        "description": "An invoice",
        "fields": {"number": {"type": "string", "required": true}}
      }))
      fanout_doctype_changed("core.DocType:crm.Invoice")

      third = get_discovery(path, headers)
      assert_http_status(third, 200)
      JSON.parse(third.body)["doctypes"].as_h.keys.sort!.should eq(
        ["crm.Comment", "crm.Contact", "crm.Deal", "crm.Invoice"])
    end

    # rebuilds an entry the staleness bound expired when the fanout was missed
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_ttl", [oauth_perm("read", "*.*")])
      app_id, _ = create_test_app(db, "disc-ttl",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])

      with_cache_ttl(1) do
        build = -> { Facet::App::DiscoveryCache.build_entry(db, app_id, role_id) }

        e1 = Facet::App::DiscoveryCache.fetch(app_id, role_id, &build)
        e2 = Facet::App::DiscoveryCache.fetch(app_id, role_id, &build)
        e2.built_at.should eq(e1.built_at) # served, not rebuilt

        # The fanout is missed: the app is disabled behind the cache.
        db.exec("UPDATE projections SET content = jsonb_set(content, '{status}', '\"disabled\"') WHERE id = $1", app_id)
        e3 = Facet::App::DiscoveryCache.fetch(app_id, role_id, &build)
        e3.built_at.should eq(e1.built_at) # still inside the bound

        sleep 1.2.seconds
        e4 = Facet::App::DiscoveryCache.fetch(app_id, role_id, &build)
        e4.built_at.should_not eq(e1.built_at) # the bound expired — rebuilt
        e4.usable.should be_false              # the rebuild sees the disabled app
      end
    end

    # caches a refusal: repeated 404 calls do not rebuild until eviction
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_refused", [oauth_perm("read", "*.*")])
      app_id, _ = create_test_app(db, "disc-refused",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true), oauth_action("update", required: true)])])
      account_id = create_test_account(db, roles: [role_id], default_role: role_id)
      headers = discovery_session_headers(account_id, role_id)
      path = "/Api/iam/apps/#{app_slug(db, app_id)}/discovery"

      assert_http_status(get_discovery(path, headers), 404)
      Facet::App::DiscoveryCache.size.should eq(1)

      # The role gains the missing action behind the cache — a rebuild would
      # now succeed, so the second 404 proves the refusal is served.
      db.exec(
        "UPDATE projections SET content = jsonb_set(content, '{permissions}', $2::jsonb) WHERE id = $1",
        role_id, %([{"action": "read", "on": "*.*"}, {"action": "update", "on": "*.*"}]),
      )
      assert_http_status(get_discovery(path, headers), 404)

      fanout_role_changed(role_id)
      assert_http_status(get_discovery(path, headers), 200)
    end

    # marks an entry stale when the eviction lands mid-build
    discovery_reset_scenario
    with_db do |db|
      role_id = create_discovery_role(db, "disc_race", [oauth_perm("read", "*.*")])
      app_id, _ = create_test_app(db, "disc-race",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])

      # The eviction lands between the build and the store — the window
      # where an in-flight build used to re-store its result under the
      # still-current generation and serve it as fresh until the bound.
      build = -> {
        entry = Facet::App::DiscoveryCache.build_entry(db, app_id, role_id)
        Facet::App::DiscoveryCache.invalidate_app(app_id)
        entry
      }
      racer = Facet::App::DiscoveryCache.fetch(app_id, role_id, &build)
      Facet::App::DiscoveryCache.size.should eq(1)
      racer.generation.should be < Facet::App::DiscoveryCache.current_generation

      plain = -> { Facet::App::DiscoveryCache.build_entry(db, app_id, role_id) }
      e = Facet::App::DiscoveryCache.fetch(app_id, role_id, &plain)
      e.built_at.should_not eq(racer.built_at) # rebuilt, not served
      e.generation.should eq(Facet::App::DiscoveryCache.current_generation)
    end
  end
end

# ── Fixtures ─────────────────────────────────────────────────────────────────
#
# The crm definitions the discovery specs need. The shipped crm fixtures
# (data/fixtures/crm.facet-domain) carry compute fields, scripts, and a
# cross-domain dependency chain — far more than these examples need — so
# each doctype is built inline through the real document pipeline with the
# exact shape the assertions read: tagged fields (top-level and nested), a
# named action, a child relation, and a named scope.

private def discovery_reset_scenario : Nil
  with_db do |db|
    db.exec(SeededBaseline::TRUNCATE_SQL)
  end
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
  Facet::App::DiscoveryCache.reset
  Facet::OAuth::OriginCache.reset
  redis_cleanup
  with_db do |db|
    seed_app_doctypes(db)
    seed_iam_doctypes(db)
    seed_discovery_crm(db)
  end
end

private def seed_discovery_crm(db) : Nil
  ensure_domain(db, "crm")

  create_discovery_doctype(db, "crm.Comment", %({
    "doctype": "Comment", "domain": "crm", "schema_version": 1,
    "aggregate_root": false, "member_of": "Contact",
    "description": "A note on a contact",
    "fields": {"body": {"type": "string", "required": true}},
    "actions": {"promote": {"args": {}}},
    "script": "local export = {}\\nfunction export.promote(ctx) return true end\\nreturn export"
  }))
  create_discovery_doctype(db, "crm.Deal", %({
    "doctype": "Deal", "domain": "crm", "schema_version": 1,
    "aggregate_root": true, "search": "{{ title }}",
    "description": "An opportunity",
    "fields": {"title": {"type": "string", "required": true}, "value": {"type": "integer"}}
  }))
  create_discovery_doctype(db, "crm.Contact", %({
    "doctype": "Contact", "domain": "crm", "schema_version": 1,
    "aggregate_root": true, "search": "{{ name }}",
    "display_name": "Contact",
    "description": "A person",
    "fields": {
      "name":    {"type": "string", "required": true},
      "ssn":     {"type": "string", "tags": ["secret"]},
      "owner":   {"type": "reference", "doctype": "iam.Account"},
      "profile": {"type": "object", "properties": {
        "nickname": {"type": "string"},
        "tax_id":   {"type": "string", "tags": ["secret"]}
      }}
    },
    "actions": {"import": {"args": {"rows": {"type": "integer"}}}},
    "script": "local export = {}\\nfunction export.import(ctx) return true end\\nreturn export",
    "children": {"comments": {"doctype": "Comment", "collection": true}},
    "scopes": {"mine": {"where": {"owner": "$self"}, "description": "Own contacts"}}
  }))
end

private def create_discovery_doctype(db, id : String, definition : String) : Nil
  result = Facet::Document::Create.call(db, "core", "DocType", definition, Facet::RBAC::AuthContext.system, doc_id: id)
  raise "Failed to seed #{id}: #{result.inspect}" unless result.is_a?(Facet::Document::Create::Result)
  Facet::Doctype::DefinitionStore.invalidate(id)
end

# A role with an explicit `visible_tags` set — `create_test_role` pins the
# wildcard, and the field-mask examples need the narrower form.
private def create_discovery_role(db, name : String, perms : Array, tags : Array(String) = ["*"]) : String
  content = {
    name:         name,
    level:        20,
    description:  "Discovery role #{name}",
    visible_tags: {"*.*" => tags},
    connectivity: ["mcp", "webhook", "api", "assistant"],
    permissions:  perms,
  }.to_json
  Facet::Mutation::Client.create(
    db, "iam", "Roles",
    doc_id: "iam.Roles.#{name}",
    content: content,
    actioner_id: "system",
    meta: %({"parent_id": "iam"}),
  )
  "iam.Roles.#{name}"
end

private def discovery_session_headers(account_id : String, role_id : String) : HTTP::Headers
  payload, _exp = Facet::IAM::JWT.build_access_payload(account_id, "fake-sid", role_id)
  token = Facet::IAM::JWT.sign(payload, Facet::IAM::TokenEmitter.signing_key, "facet-1")
  HTTP::Headers{"Cookie" => "auth_token=#{token}"}
end

# A copy of the headers with one more key — `HTTP::Headers` has no merge.
private def with_header(headers : HTTP::Headers, name : String, value : String) : HTTP::Headers
  copy = HTTP::Headers.new
  headers.each do |k, values|
    values.each { |v| copy.add(k, v) }
  end
  copy[name] = value
  copy
end

private def get_discovery(path : String, headers : HTTP::Headers) : HTTP::Client::Response
  call_api(HTTP::Request.new("GET", path, headers))
end

private def app_slug(db, app_id : String) : String
  db.query_one("SELECT content->>'slug' FROM projections WHERE id = $1", app_id, as: String)
end

# Drives the fanout hook one subscriber runs — the eviction the Redis
# Pub/Sub loop would perform after a real mutation.
private def fanout_role_changed(role_id : String) : Nil
  Facet::Event::Subscriber::RoleCache.new("redis://localhost:6379/0", "spec-discovery")
    .handle_message("fanout:iam.Roles:#{role_id}", "{}")
end

private def fanout_app_changed(app_id : String) : Nil
  Facet::Event::Subscriber::AppCache.new("redis://localhost:6379/0", "spec-discovery")
    .handle_message("fanout:app.App:#{app_id}", "{}")
end

private def fanout_doctype_changed(channel_suffix : String) : Nil
  Facet::Event::Subscriber::DoctypeCache.new("redis://localhost:6379/0", "spec-discovery")
    .handle_message("fanout:#{channel_suffix}", "{}")
end

# Rewrites an app row's grants through direct SQL — the shape the authoring
# gate refuses (the wildcard target) is reachable through import, and the
# resolver keeps the lenient reading for it.
private def rewrite_app_grants(db, app_id : String, grants_json : String) : Nil
  db.exec(
    "UPDATE projections SET content = jsonb_set(content, '{grants}', $2::jsonb) WHERE id = $1",
    app_id, grants_json,
  )
end
