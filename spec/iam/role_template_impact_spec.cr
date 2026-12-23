# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/http/server"
require "../../src/document"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/iam_helper"

HTTPTest.init

# `POST /Api/iam/RoleTemplate/:name/impact` — the template editor's
# pre-save dry-run.
#
# The route is grant-gated (`update iam.RoleTemplate`) and ceiling-gated
# like the save itself: a template referenced by a composed role above the
# caller level answers `403` naming the ceiling — the same refusal the
# save produces — so the preview never discloses content the caller could
# not write and cannot end in a refused save (F11-07).
#
# The route's `authorize` gate rejects the test-mode system bypass, so the
# AuthHandler runs for real here: the Bearer token is verified and the
# fiber-local context carries the elected role.

describe "POST /Api/iam/RoleTemplate/:name/impact", tags: ["db", "redis"] do
  around_each do |example|
    redis_cleanup
    Facet::HTTP::AuthHandler.enabled = true
    begin
      example.run
    ensure
      Facet::HTTP::AuthHandler.enabled = false
      redis_cleanup
    end
  end

  it "answers 403 below the ceiling, with save parity, and 200 at the ceiling" do
    with_db do |db|
      restore_seeded_baseline(db)
      Facet::Doctype::DefinitionStore.cache.clear

      create = ->(doctype : String, body : String) do
        Facet::Document::Create.call(db, "iam", doctype, body, Facet::RBAC::AuthContext.system)
      end

      create.call("RoleTemplate",
        %({"name": "sales_rep", "label": "sales_rep", "description": "concern sales_rep", "permissions": [{"action": "read", "on": "core.Domain"}], "visible_tags": {"*.*": ["default"]}})
      ).should be_a(Facet::Document::Create::Result)
      # The composed role rides the template's ceiling above the editor.
      create.call("Roles",
        %({"name": "senior_sales", "level": 60, "description": "role senior_sales", "template_refs": ["sales_rep"]})
      ).should be_a(Facet::Document::Create::Result)
      create.call("Roles",
        %({"name": "template_editor", "level": 40, "description": "role template_editor", "permissions": [{"action": "update", "on": "iam.RoleTemplate"}]})
      ).should be_a(Facet::Document::Create::Result)
      create.call("Roles",
        %({"name": "chief_editor", "level": 60, "description": "role chief_editor", "permissions": [{"action": "update", "on": "iam.RoleTemplate"}]})
      ).should be_a(Facet::Document::Create::Result)

      editor_email = "editor-#{unique_suffix}@example.test"
      create_test_account(db, email: editor_email,
        roles: ["iam.Roles.template_editor"], default_role: "iam.Roles.template_editor")
      editor = login_token(editor_email, "test-password")

      headers = bearer_headers(editor)
      headers["Content-Type"] = "application/json"
      headers["X-Requested-With"] = "XMLHttpRequest"
      proposed = %({"permissions": [{"action": "read", "on": "core.Domain"}]})

      # Below the ceiling: the preview refuses like the save.
      resp = call_api(HTTP::Request.new("POST", "/Api/iam/RoleTemplate/sales_rep/impact",
        headers: headers, body: proposed))
      assert_http_status(resp, 403)
      body = JSON.parse(resp.body)
      body["error"].as_s.should eq("Role authority refused this write")
      body["details"].as_a.size.should eq(1)
      body["details"][0]["message"].as_s.should eq(
        "template is referenced by a role at level 60, above the caller level (40)")

      # Save parity: the write plane refuses with the same detail.
      save = call_api(HTTP::Request.new("PATCH", "/Api/iam/RoleTemplate/iam.RoleTemplate.sales_rep",
        headers: headers, body: %({"description": "nope"})))
      assert_http_status(save, 403)
      JSON.parse(save.body)["details"][0]["message"].as_s.should eq(
        "template is referenced by a role at level 60, above the caller level (40)")

      # At the ceiling the preview answers 200 with the per-role impact.
      chief_email = "chief-#{unique_suffix}@example.test"
      create_test_account(db, email: chief_email,
        roles: ["iam.Roles.chief_editor"], default_role: "iam.Roles.chief_editor")
      chief = login_token(chief_email, "test-password")
      chief_headers = bearer_headers(chief)
      chief_headers["Content-Type"] = "application/json"
      chief_headers["X-Requested-With"] = "XMLHttpRequest"
      ok = call_api(HTTP::Request.new("POST", "/Api/iam/RoleTemplate/sales_rep/impact",
        headers: chief_headers, body: proposed))
      assert_http_status(ok, 200)
      impact = JSON.parse(ok.body)
      impact["template"].as_s.should eq("sales_rep")
      impact["roles"].as_a.size.should eq(1)
      impact["roles"][0]["role"].as_s.should eq("iam.Roles.senior_sales")
    end
  end

  it "resolves a partial proposal body with the write door's merge-patch semantics (IMPACT-DRYRUN-01)" do
    with_db do |db|
      restore_seeded_baseline(db)
      Facet::Doctype::DefinitionStore.cache.clear

      create = ->(doctype : String, body : String) do
        Facet::Document::Create.call(db, "iam", doctype, body, Facet::RBAC::AuthContext.system)
      end

      # A template whose tag map is not the fail-closed default, so a
      # wrong "missing means empty" resolution shows up as tag removals.
      create.call("RoleTemplate",
        %({"name": "sales_rep", "label": "sales_rep", "description": "concern sales_rep", "permissions": [{"action": "read", "on": "core.Domain"}], "visible_tags": {"shop.Order": ["default", "pay"]}})
      ).should be_a(Facet::Document::Create::Result)
      create.call("Roles",
        %({"name": "senior_sales", "level": 60, "description": "role senior_sales", "template_refs": ["sales_rep"]})
      ).should be_a(Facet::Document::Create::Result)
      # The caller holds every line and tag the template carries, so the
      # save-parity PATCH below passes the authority gate. The wildcard
      # default keeps the untagged `permissions` field visible to the
      # caller — a declared tag map replaces the fail-closed default. The
      # role write grant covers the save's propagation step, which
      # re-merges every referencing role under the caller's own authority.
      create.call("Roles",
        %({"name": "chief_editor", "level": 60, "description": "role chief_editor", "permissions": [{"action": "update", "on": "iam.RoleTemplate"}, {"action": "update", "on": "iam.Roles"}, {"action": "read", "on": "core.Domain"}], "visible_tags": {"*.*": ["default"], "shop.Order": ["default", "pay"]}})
      ).should be_a(Facet::Document::Create::Result)

      chief_email = "chief-#{unique_suffix}@example.test"
      create_test_account(db, email: chief_email,
        roles: ["iam.Roles.chief_editor"], default_role: "iam.Roles.chief_editor")
      chief = login_token(chief_email, "test-password")
      headers = bearer_headers(chief)
      headers["Content-Type"] = "application/json"
      headers["X-Requested-With"] = "XMLHttpRequest"

      # A permissions-only body — the same body the save PATCH takes —
      # leaves the tags unchanged: missing `visible_tags` means unchanged.
      proposed = %({"permissions": [{"action": "read", "on": "core.Domain"}]})
      ok = call_api(HTTP::Request.new("POST", "/Api/iam/RoleTemplate/sales_rep/impact",
        headers: headers, body: proposed))
      assert_http_status(ok, 200)
      role = JSON.parse(ok.body)["roles"][0]
      role["role"].as_s.should eq("iam.Roles.senior_sales")
      role["tags_removed"].as_a.should be_empty
      role["tags_added"].as_a.should be_empty

      # `visible_tags: null` — the merge-patch way to clear the map —
      # previews the removal the save would land (the empty map reads as
      # the fail-closed default `*.*:default`).
      clear = call_api(HTTP::Request.new("POST", "/Api/iam/RoleTemplate/sales_rep/impact",
        headers: headers, body: %({"visible_tags": null})))
      assert_http_status(clear, 200)
      cleared = JSON.parse(clear.body)["roles"][0]
      removed = cleared["tags_removed"].as_a.map(&.as_s)
      removed.should contain("shop.Order:default")
      removed.should contain("shop.Order:pay")
      cleared["tags_added"].as_a.map(&.as_s).should contain("*.*:default")

      # Save parity: the identical PATCH leaves the tags intact.
      save = call_api(HTTP::Request.new("PATCH", "/Api/iam/RoleTemplate/iam.RoleTemplate.sales_rep",
        headers: headers, body: proposed))
      assert_http_status(save, 200)
      stored = Facet::RBAC::RoleComposition.load_template(db, "sales_rep").should_not be_nil
      stored["visible_tags"].as_h["shop.Order"].as_a.map(&.as_s).sort!.should eq(["default", "pay"])
    end
  end
end
