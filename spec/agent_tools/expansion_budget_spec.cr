# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/document"
require "../../src/rbac/auth_context"
require "../../src/agent_tools"
require "../support/doctype_helper"
require "../support/agent_tools_helper"

private def mb19_with_caps(rows : Int32, bytes : Int32, & : -> Nil) : Nil
  original = Facet::Config.instance
  begin
    Facet::Config.instance = Facet::Config.new(
      artifact_grant_secret: "test-secret",
      mcp: Facet::Config::MCPConfig.new(max_result_rows: rows, max_response_bytes: bytes),
    )
    yield
  ensure
    Facet::Config.instance = original
  end
end

private def mb19_expand_fixture(db : DB::Connection) : Tuple(String, String, String, Array(String))
  domain = "mb19#{unique_suffix}"
  ensure_domain(db, domain)
  Facet::Document::Create.call(db, "core", "DocType", %({
    "doctype":"Target", "domain":"#{domain}", "aggregate_root":true,
    "search":"{{ display_name }}", "fields":{"name":{"type":"string"}}
  }), Facet::RBAC::AuthContext.system)
  Facet::Document::Create.call(db, "core", "DocType", %({
    "doctype":"Source", "domain":"#{domain}", "aggregate_root":true,
    "search":"{{ display_name }}", "fields":{
      "name":{"type":"string"},
      "refs":{"type":"reference", "doctype":"#{domain}.Target", "collection":true}
    }
  }), Facet::RBAC::AuthContext.system)

  target_ids = Array.new(3) do |i|
    Facet::Document::Create.call(
      db, domain, "Target", %({"name":"target-#{i}"}),
      Facet::RBAC::AuthContext.system
    ).as(Facet::Document::Create::Result).projection.id
  end
  source_id = Facet::Document::Create.call(
    db, domain, "Source", %({"name":"source", "refs":#{target_ids.to_json}}),
    Facet::RBAC::AuthContext.system
  ).as(Facet::Document::Create::Result).projection.id
  {domain, source_id, "Source", target_ids}
end

describe "AgentTools expansion budgets", tags: "db" do
  before_each do
    with_db do |db|
      seed_iam_doctypes(db)
    end
  end

  it "stops reference expansion at the count cap and keeps the direct input cap" do
    with_db do |db|
      domain, source_id, source_type, target_ids = mb19_expand_fixture(db)
      mb19_with_caps(2, 1_000_000) do
        ctx = build_context(db, "iam.Roles.viewer")
        error = expect_raises(Facet::AgentTools::Capped) do
          call_tool(ctx, "get_document", %({
            "domain":"#{domain}", "doctype":"#{source_type}", "doc_id":"#{source_id}", "expand":["refs"]
          }))
        end
        error.message.not_nil!.should contain("reference_count")

        refs = target_ids.map { |id| "urn:facet:#{domain}.Target.#{id}" }
        direct_error = expect_raises(Facet::AgentTools::Capped) do
          call_tool(ctx, "resolve_refs", %({"refs":#{refs.to_json}}))
        end
        direct_error.data.not_nil!.as_h["reason"].as_s.should eq("capped")
        nil
      end
    end
  end

  it "surfaces the resolved-byte cap instead of returning a partial map" do
    with_db do |db|
      domain, source_id, source_type, _target_ids = mb19_expand_fixture(db)
      mb19_with_caps(200, 32) do
        ctx = build_context(db, "iam.Roles.viewer")
        error = expect_raises(Facet::AgentTools::Capped) do
          call_tool(ctx, "get_document", %({
            "domain":"#{domain}", "doctype":"#{source_type}", "doc_id":"#{source_id}", "expand":["refs"]
          }))
        end
        error.message.not_nil!.should contain("resolved_bytes")
        nil
      end
    end
  end
end
