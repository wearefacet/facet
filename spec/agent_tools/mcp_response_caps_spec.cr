# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/document"
require "../../src/rbac/auth_context"
require "../../src/agent_tools"
require "../support/doctype_helper"
require "../support/agent_tools_helper"

private def mb22_with_caps(rows : Int32, bytes : Int32, & : -> Nil) : Nil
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

private def mb22_row(value : String) : JSON::Any
  JSON::Any.new({"value" => JSON::Any.new(value)})
end

private def mb22_envelope(rows : Array(JSON::Any), resolved : Hash(String, JSON::Any)? = nil) : Hash(String, JSON::Any)
  payload = {
    "data" => JSON::Any.new(rows),
    "meta" => JSON::Any.new({
      "total"       => JSON::Any.new(rows.size.to_i64),
      "page"        => JSON::Any.new(1_i64),
      "items"       => JSON::Any.new(rows.size.to_i64),
      "truncated"   => JSON::Any.new(false),
      "next_cursor" => JSON::Any.new(nil),
    } of String => JSON::Any),
  } of String => JSON::Any
  payload["resolved"] = JSON::Any.new(resolved) if resolved
  payload
end

describe "AgentTools MCP response caps" do
  it "keeps an exact-fit payload byte-for-byte unchanged" do
    rows = [mb22_row("a"), mb22_row("b")]
    payload = mb22_envelope(rows)
    encoded = payload.to_json
    mb22_with_caps(20, encoded.bytesize) do
      result = Facet::AgentTools::Caps.enforce_response_cap(payload)
      result.to_json.should eq(encoded)
      Facet::AgentTools::Caps.bounded_json(result, encoded.bytesize).should eq(encoded)
    end
  end

  it "rejects an over-cap payload and a single row that cannot fit" do
    payload = mb22_envelope([mb22_row("a")])
    mb22_with_caps(20, payload.to_json.bytesize - 1) do
      expect_raises(Facet::AgentTools::Capped) do
        Facet::AgentTools::Caps.enforce_response_cap(payload)
      end
    end

    mb22_with_caps(20, 1) do
      empty = mb22_envelope([] of JSON::Any)
      accumulator = Facet::AgentTools::Caps::RowAccumulator.new(empty, nil, 0, 1)
      accumulator.add(mb22_row("too large")).should be_false
      expect_raises(Facet::AgentTools::Capped, /One row cannot fit/) do
        accumulator.finish(1)
      end
    end
  end

  it "counts resolved bytes while retaining rows" do
    resolved = {
      "urn:facet:example.Target.1" => JSON::Any.new({"data" => JSON::Any.new("x" * 200)}),
    } of String => JSON::Any
    row_urns = [["urn:facet:example.Target.1"]]
    without_resolved = mb22_envelope([mb22_row("a")])
    cap = without_resolved.to_json.bytesize
    mb22_with_caps(20, cap) do
      payload = mb22_envelope([] of JSON::Any, resolved)
      accumulator = Facet::AgentTools::Caps::RowAccumulator.new(payload, row_urns, 0, 1)
      accumulator.add(mb22_row("a")).should be_false
      expect_raises(Facet::AgentTools::Capped) do
        accumulator.finish(1)
      end
    end
  end

  it "drops resolved entries with omitted rows and cursors at the kept offset" do
    rows = [mb22_row("a"), mb22_row("b" * 200), mb22_row("c" * 200)]
    resolved = {
      "urn:1" => JSON::Any.new({"data" => JSON::Any.new("r" * 200)}),
      "urn:2" => JSON::Any.new({"data" => JSON::Any.new("s" * 200)}),
      "urn:3" => JSON::Any.new({"data" => JSON::Any.new("t" * 200)}),
    } of String => JSON::Any
    row_urns = [["urn:1"], ["urn:2"], ["urn:3"]]
    full = mb22_envelope(rows, resolved)
    meta = full["meta"].as_h.dup
    meta["items"] = JSON::Any.new(1_i64)
    meta["total"] = JSON::Any.new(1_i64)
    meta["truncated"] = JSON::Any.new(true)
    meta["next_cursor"] = JSON::Any.new(Facet::AgentTools::Caps.cursor_at(0, 3, 1))
    expected = full.dup
    expected["data"] = JSON::Any.new(rows.first(1))
    expected["meta"] = JSON::Any.new(meta)
    expected["resolved"] = JSON::Any.new(resolved.select { |urn, _value| urn == "urn:1" })
    cap = expected.to_json.bytesize
    full.to_json.bytesize.should be > cap

    mb22_with_caps(3, cap) do
      template = full.dup
      template["data"] = JSON::Any.new([] of JSON::Any)
      accumulator = Facet::AgentTools::Caps::RowAccumulator.new(template, row_urns, 0, 3)
      rows.each do |row|
        break unless accumulator.add(row)
      end
      result = accumulator.finish(rows.size)
      result.to_json.bytesize.should be <= cap
      result["data"].as_a.size.should eq(1)
      result["resolved"].as_h.keys.should eq(["urn:1"])
      cursor = result["meta"]["next_cursor"].as_s
      decoded = Facet::AgentTools::Caps.decode_offset_cursor(cursor)
      decoded.offset.should eq(1)
      decoded.items.should eq(3)
    end
  end

  it "decodes only strict offset cursors" do
    cursor = Facet::AgentTools::Caps.encode_offset_cursor(40_i64, 100)
    decoded = Facet::AgentTools::Caps.decode_offset_cursor(cursor)
    decoded.offset.should eq(40)
    decoded.items.should eq(100)

    expect_raises(Facet::AgentTools::InvalidParams) do
      Facet::AgentTools::Caps.decode_offset_cursor("not-a-cursor")
    end
    expect_raises(Facet::AgentTools::InvalidParams) do
      Facet::AgentTools::Caps.decode_offset_cursor(Base64.urlsafe_encode(%({"v":1,"offset":-1,"items":100}), padding: false))
    end
  end

  it "rejects an invalid cursor through the tool boundary", tags: "db" do
    with_db do |db|
      domain, doctype = build_simple_doctype(db, "mb22invalid")
      ctx = build_context(db, "iam.Roles.viewer")
      expect_raises(Facet::AgentTools::InvalidParams) do
        call_tool(ctx, "list_documents", %({"domain":"#{domain}","doctype":"#{doctype}","cursor":"bad"}))
      end
    end
  end

  it "walks byte-truncation cursors without gaps or duplicates", tags: "db" do
    with_db do |db|
      domain, doctype = build_simple_doctype(db, "mb22walk")
      ids = Array.new(12) do |i|
        create_doc_via_service(db, domain, doctype, %({"name":"doc-#{i}"}))
      end
      ctx = build_context(db, "iam.Roles.viewer")

      mb22_with_caps(5, 1_000_000) do
        expected = [] of String
        page = 1
        loop do
          result = call_tool(ctx, "list_documents", %({"domain":"#{domain}","doctype":"#{doctype}","items":5,"page":#{page}}))
          expected.concat(result["data"].as_a.map(&.["meta"]["id"].as_s))
          cursor = result["meta"]["next_cursor"]
          break if cursor.raw.nil?
          page = cursor.as_i64.to_i32
        end
        expected.should eq(ids.sort)

        full_page = call_tool(ctx, "list_documents", %({"domain":"#{domain}","doctype":"#{doctype}","items":5,"page":1}))
        cap = full_page.to_json.bytesize - 1
        mb22_with_caps(5, cap) do
          actual = [] of String
          current_offset = 0
          result = call_tool(ctx, "list_documents", %({"domain":"#{domain}","doctype":"#{doctype}","items":5,"page":1}))
          first_cursor = result["meta"]["next_cursor"].as_s?
          first_cursor.should_not be_nil
          loop do
            rows = result["data"].as_a
            actual.concat(rows.map(&.["meta"]["id"].as_s))
            cursor = result["meta"]["next_cursor"]
            break if cursor.raw.nil?
            raw = cursor.as_s?
            if raw
              decoded = Facet::AgentTools::Caps.decode_offset_cursor(raw)
              decoded.offset.should eq(current_offset + rows.size)
              current_offset = decoded.offset
              result = call_tool(ctx, "list_documents", %({"domain":"#{domain}","doctype":"#{doctype}","cursor":#{raw.to_json}}))
            else
              page = cursor.as_i64.to_i32
              current_offset = (page - 1) * 5
              result = call_tool(ctx, "list_documents", %({"domain":"#{domain}","doctype":"#{doctype}","items":5,"page":#{page}}))
            end
          end
          actual.should eq(expected)
          actual.uniq.size.should eq(actual.size)
        end
      end
    end
  end

  it "raises instead of issuing an unusable search continuation", tags: "db" do
    with_db do |db|
      domain, doctype = build_simple_doctype(db, "mb22search", search: "{{ name }}")
      create_doc_via_service(db, domain, doctype, %({"name":"Acme"}))
      ctx = build_context(db, "iam.Roles.viewer")
      mb22_with_caps(20, 1) do
        expect_raises(Facet::AgentTools::Capped) do
          call_tool(ctx, "search_documents", %({"query":"Acme","domain":"#{domain}"}))
        end
      end
    end
  end

  it "does not emit a false cursor for an exact-fit final page", tags: "db" do
    with_db do |db|
      domain, doctype = build_simple_doctype(db, "mb22exact")
      2.times { |i| create_doc_via_service(db, domain, doctype, %({"name":"doc-#{i}"})) }
      ctx = build_context(db, "iam.Roles.viewer")
      mb22_with_caps(5, 1_000_000) do
        result = call_tool(ctx, "list_documents", %({"domain":"#{domain}","doctype":"#{doctype}","items":5}))
        encoded = result.to_json
        mb22_with_caps(5, encoded.bytesize) do
          exact = call_tool(ctx, "list_documents", %({"domain":"#{domain}","doctype":"#{doctype}","items":5}))
          exact.to_json.should eq(encoded)
          exact["meta"]["next_cursor"].raw.should be_nil
          exact["meta"]["truncated"].as_bool.should be_false
        end
      end
    end
  end
end
