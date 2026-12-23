# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/document"
require "../../src/iam/jwt"
require "../../src/iam/token_emitter"
require "../../src/rbac/auth_context"
require "../../src/agent_tools"
require "../support/doctype_helper"
require "../support/iam_helper"
require "../support/agent_tools_helper"
require "../support/oauth_helper"

# MCP tool registry (`doc/backend/mcp.md`).
#
# Acceptance:
# - `tools/list` is role-filtered through `list_for`.
# - A system principal never receives a listing (D6 — fail closed).
# - `mark_stale` bumps the generation; dispatch observes the bump and can
#   signal `list_changed` to open sessions.
# - `ping` executes under a Real principal and reports the mounted role.
# - No catalogue entry takes the `read_skill` name — every surface's
#   tools/call intercepts it before the registry (see mcp.md).
describe "AgentTools", tags: "db" do
  before_each do
    with_db do |db|
      seed_iam_doctypes(db)
    end
  end

  it "lists role-filtered tools, advertises definitions and reserves read_skill" do
    # returns no tools for a system principal (fail closed)
    system_ctx = Facet::RBAC::AuthContext.system
    Facet::AgentTools.list_for(system_ctx).should be_empty

    # bumps the generation on mark_stale so dispatch can emit list_changed
    before = Facet::AgentTools.current_generation
    Facet::AgentTools.mark_stale
    Facet::AgentTools.current_generation.should be > before

    # reserves the read_skill name for the per-surface skill loader
    # Every surface's tools/call intercepts `read_skill` before the
    # registry (the surface is a property of the mount, see mcp.md); a
    # catalogue entry with that name would be silently unreachable.
    Facet::AgentTools::Registry.entries.map(&.name).should_not contain("read_skill")

    with_db do |db|
      # lists tools for an authenticated context
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.editor").not_nil!
      active_role = Facet::RBAC::ActiveRole.from_projection_content(role_content)
      ctx = Facet::RBAC::AuthContext.authenticated(account_id, active_role)

      tools = Facet::AgentTools.list_for(ctx)
      names = tools.map(&.name)
      names.should contain("ping")

      # shows call_action to a role holding only the wildcard action line
      # Enforcement accepts `*` for named actions; the listing gate must
      # agree (visibility that contradicts enforcement hides a usable tool).
      wildcard_ctx = build_context_with_permissions(db, [{"action" => "*", "on" => "*.*"}])
      names = Facet::AgentTools.list_for(wildcard_ctx).map(&.name)
      names.should contain("call_action")

      # advertises every tool definition with name, description, and input schema
      admin_account_id = create_test_account(db, roles: ["iam.Roles.admin"], default_role: "iam.Roles.admin")
      admin_role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.admin").not_nil!
      admin_role = Facet::RBAC::ActiveRole.from_projection_content(admin_role_content)
      admin_ctx = Facet::RBAC::AuthContext.authenticated(admin_account_id, admin_role)

      Facet::AgentTools.list_for(admin_ctx).each do |tool|
        tool.name.should_not be_empty
        tool.description.should_not be_empty
        tool.input_schema.as_h["type"].as_s.should eq("object")
      end
    end
  end

  it "reports identity, executes ping, and rejects unknown tools and arguments" do
    with_db do |db|
      # reports the caller's identity, manifest, and tags on whoami
      # viewer: read-only manifest, default tags.
      viewer = build_context(db, "iam.Roles.viewer")
      result = Facet::AgentTools.call(viewer, "whoami", JSON.parse("{}"))
      result.as_h["account"].as_h["id"].as_s.should eq(viewer.account_id)
      result.as_h["account"].as_h["display_name"].as_s.should_not be_empty
      result.as_h["role"].as_s.should eq("viewer")
      perms = result.as_h["permissions"].as_h
      perms["*.*"].as_a.map(&.as_s).should contain("read")
      result.as_h["visible_tags"].as_h["*.*"].as_a.map(&.as_s).should eq(["default"])

      # admin: wildcard permissions, the all-seeing tag.
      admin = build_context(db, "iam.Roles.admin")
      result = Facet::AgentTools.call(admin, "whoami", JSON.parse("{}"))
      result.as_h["role"].as_s.should eq("admin")
      result.as_h["permissions"].as_h["*.*"].as_a.map(&.as_s).should contain("*")
      result.as_h["visible_tags"].as_h["*.*"].as_a.map(&.as_s).should eq(["*"])

      # executes ping with the mounted role and acting account
      account_id = create_test_account(db, roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.editor").not_nil!
      active_role = Facet::RBAC::ActiveRole.from_projection_content(role_content)
      ctx = Facet::RBAC::AuthContext.authenticated(account_id, active_role)

      ping_result = Facet::AgentTools.call(ctx, "ping", JSON.parse("{}"))
      # `ActiveRole#role_id` is the role's bare `name` (see
      # `from_projection_content`); the qualified projection id is what the
      # URL pins and the token claims.
      ping_result.as_h["role"].as_s.should eq("editor")
      ping_result.as_h["account"].as_s.should eq(account_id)
      ping_result.as_h["server"].as_s.should eq("facet")

      # raises ToolError for an unknown tool
      ex = expect_raises(Facet::AgentTools::ToolError, /Unknown tool/) do
        Facet::AgentTools.call(ctx, "delete_everything", JSON.parse("{}"))
      end
      # Every raise site carries a machine-readable data payload — unknown
      # tools included.
      ex.data.not_nil!.as_h["reason"].as_s.should eq("unknown_tool")
      ex.data.not_nil!.as_h["tool"].as_s.should eq("delete_everything")

      # rejects unknown argument keys on every tool
      admin2_id = create_test_account(db, roles: ["iam.Roles.admin"], default_role: "iam.Roles.admin")
      admin2_role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.admin").not_nil!
      admin2_role = Facet::RBAC::ActiveRole.from_projection_content(admin2_role_content)
      admin_ctx = Facet::RBAC::AuthContext.authenticated(admin2_id, admin2_role)

      # One bogus key per registered entry — every tool rejects a key its
      # handler does not read, before dispatch, on every surface.
      Facet::AgentTools::Registry.entries.each do |entry|
        arg_ex = expect_raises(Facet::AgentTools::InvalidParams, /bogus/) do
          Facet::AgentTools.call(admin_ctx, entry.name, JSON.parse(%({"bogus_key": 1})))
        end
        arg_ex.message.not_nil!.should contain("bogus_key")
        arg_ex.message.not_nil!.should contain(entry.name)
      end

      # serves the fields argument once it is real (Step 9 regression)
      viewer_ctx = build_context(db, "iam.Roles.viewer")

      # `fields` is now a read argument; a bogus key still raises.
      fields_ex = expect_raises(Facet::AgentTools::InvalidParams, /'bogus'/) do
        Facet::AgentTools.call(viewer_ctx, "list_documents", JSON.parse(%({"domain": "x", "doctype": "Y", "bogus": 1})))
      end
      fields_ex.message.not_nil!.should contain("domain")
      fields_ex.data.not_nil!.as_h["reason"].as_s.should eq("unknown_argument")
      fields_ex.data.not_nil!.as_h["argument"].as_s.should eq("bogus")
    end
  end
end
