# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "../../src/util/keyset_cursor"

describe Facet::Util::KeysetCursor do
  it "round trips a URL-safe cursor with full timestamp precision" do
    timestamp = Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: 123456789)
    raw = Facet::Util::KeysetCursor.encode("artifact-grants:art-1", timestamp, "grant-1")

    raw.should match(/\A[A-Za-z0-9_-]+\z/)
    cursor = Facet::Util::KeysetCursor.decode(raw, "artifact-grants:art-1")
    cursor.timestamp.should eq(timestamp)
    cursor.timestamp.nanosecond.should eq(123456789)
    cursor.id.should eq("grant-1")
  end

  it "rejects malformed and non-canonical cursors" do
    scope = "artifact-grants:art-1"
    valid = Facet::Util::KeysetCursor.encode(scope, Time.utc(2026, 1, 2), "grant-1")
    invalid = [
      "",
      "not-base64!",
      valid + "=",
      Base64.urlsafe_encode("not-json", padding: false),
      Base64.urlsafe_encode("null", padding: false),
      Base64.urlsafe_encode({v: 1, scope: scope, timestamp: "2026-01-02T00:00:00Z", id: "grant-1"}.to_json, padding: false),
      Base64.urlsafe_encode({v: 1, scope: scope, timestamp: "2026-01-02T00:00:00.000000000Z", id: ""}.to_json, padding: false),
      Base64.urlsafe_encode({v: 1, scope: scope, timestamp: "2026-01-02T00:00:00.000000000Z", id: "grant-1", extra: true}.to_json, padding: false),
    ]

    invalid.each do |raw|
      expect_raises(Facet::Util::KeysetCursor::InvalidCursor) do
        Facet::Util::KeysetCursor.decode(raw, scope)
      end
    end
  end

  it "rejects another version or list scope" do
    scope = "artifact-grants:art-1"
    timestamp = "2026-01-02T00:00:00.000000000Z"
    wrong_version = Base64.urlsafe_encode(
      {v: 2, scope: scope, timestamp: timestamp, id: "grant-1"}.to_json,
      padding: false,
    )
    valid = Facet::Util::KeysetCursor.encode(scope, Time.utc(2026, 1, 2), "grant-1")

    expect_raises(Facet::Util::KeysetCursor::InvalidCursor) do
      Facet::Util::KeysetCursor.decode(wrong_version, scope)
    end
    expect_raises(Facet::Util::KeysetCursor::InvalidCursor) do
      Facet::Util::KeysetCursor.decode(valid, "artifact-references:art-1")
    end
  end

  it "keeps version 1 as the default and supports explicit versions" do
    scope = "document-backrefs:urn:facet:crm.Company.1:false"
    fields = {
      "domain" => JSON::Any.new("crm"),
      "id"     => JSON::Any.new("p-1"),
    } of String => JSON::Any
    field_names = ["domain", "id"]

    default_raw = Facet::Util::KeysetCursor.encode_payload(scope, fields)
    default_data = Facet::Util::KeysetCursor.decode_payload(default_raw, scope, field_names)
    default_data["v"].as_i64.should eq(1)

    v2_raw = Facet::Util::KeysetCursor.encode_payload(scope, fields, 2)
    v2_data = Facet::Util::KeysetCursor.decode_payload(v2_raw, scope, field_names, 2)
    v2_data["v"].as_i64.should eq(2)
    v2_data["domain"].as_s.should eq("crm")

    expect_raises(Facet::Util::KeysetCursor::InvalidCursor) do
      Facet::Util::KeysetCursor.decode_payload(v2_raw, scope, field_names)
    end
    expect_raises(Facet::Util::KeysetCursor::InvalidCursor) do
      Facet::Util::KeysetCursor.decode_payload(default_raw, scope, field_names, 2)
    end
  end

  it "round trips surface fields and rejects a different payload shape" do
    scope = "document-backrefs:urn:facet:crm.Company.1:false"
    raw = Facet::Util::KeysetCursor.encode_payload(scope, {
      "domain"   => JSON::Any.new("crm"),
      "doc_type" => JSON::Any.new("Project"),
      "id"       => JSON::Any.new("p-1"),
    })

    data = Facet::Util::KeysetCursor.decode_payload(raw, scope, ["domain", "doc_type", "id"])
    data["domain"].as_s.should eq("crm")
    data["doc_type"].as_s.should eq("Project")
    data["id"].as_s.should eq("p-1")

    expect_raises(Facet::Util::KeysetCursor::InvalidCursor) do
      Facet::Util::KeysetCursor.decode_payload(raw, scope, ["domain"])
    end
    expect_raises(Facet::Util::KeysetCursor::InvalidCursor) do
      Facet::Util::KeysetCursor.decode_payload(raw, "another-scope", ["domain", "doc_type", "id"])
    end
  end
end
