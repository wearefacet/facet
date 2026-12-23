# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/document"
require "../../src/rbac/auth_context"
require "../../src/agent_tools"
require "../support/doctype_helper"
require "../support/agent_tools_helper"

describe "AgentTools metadata pagination", tags: "db" do
  before_each do
    with_db do |db|
      seed_iam_doctypes(db)
    end
  end

  it "walks doctype pages in stable order without duplicates" do
    with_db do |db|
      domain = "mb20#{unique_suffix}"
      expected = Array.new(3) { build_simple_doctype(db, domain)[1] }
      ctx = build_context(db)

      first = call_tool(ctx, "list_doctypes", %({"domain":"#{domain}","limit":2}))
      first["doctypes"].as_a.size.should eq(2)
      first["has_more"].as_bool.should be_true
      first["limit"].as_i64.should eq(2)
      cursor = first["next_cursor"].as_s

      second = call_tool(ctx, "list_doctypes", %({"domain":"#{domain}","limit":2,"cursor":#{cursor.to_json}}))
      second["doctypes"].as_a.size.should eq(1)
      second["has_more"].as_bool.should be_false
      second["next_cursor"].raw.should be_nil

      names = first["doctypes"].as_a + second["doctypes"].as_a
      names.map(&.["doctype"].as_s).sort!.should eq(expected.sort)
      names.map(&.["doctype"].as_s).uniq!.size.should eq(3)
    end
  end

  it "bounds domain pages and rejects an invalid cursor" do
    with_db do |db|
      ensure_domain(db, "mb20a#{unique_suffix}")
      ensure_domain(db, "mb20b#{unique_suffix}")
      ctx = build_context(db)

      first = call_tool(ctx, "list_domains", %({"limit":1}))
      first["domains"].as_a.size.should eq(1)
      first["has_more"].as_bool.should be_true
      cursor = first["next_cursor"].as_s
      second = call_tool(ctx, "list_domains", %({"limit":1,"cursor":#{cursor.to_json}}))
      second["domains"].as_a.size.should eq(1)
      second["domains"].as_a.first["name"].as_s.should_not eq(first["domains"].as_a.first["name"].as_s)

      error = expect_raises(Facet::AgentTools::InvalidParams) do
        call_tool(ctx, "list_domains", %({"cursor":"not-a-cursor"}))
      end
      error.data.not_nil!.as_h["argument"].as_s.should eq("cursor")
    end
  end
end
