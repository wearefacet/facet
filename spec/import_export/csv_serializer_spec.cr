# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "csv"
require "big"
require "../../src/doctype"
require "../../src/util/money"
require "../../src/currency"
require "../../src/config"
require "../../src/rbac"
require "../../src/import_export/csv_serializer"
require "../support/money_helper"

alias CsvSerializer = Facet::ImportExport::CsvSerializer
alias DoctypeDefinition = Facet::Doctype::DoctypeDefinition

# Builds a doctype definition with the given fields JSON (definition order
# is the order of the JSON object's keys).
private def make_defn(fields_json : String) : DoctypeDefinition
  DoctypeDefinition.from_json(%({
    "doctype": "Widget",
    "domain": "demo",
    "schema_version": 1,
    "fields": #{fields_json}
  }))
end

describe Facet::ImportExport::CsvSerializer do
  describe ".header" do
    it "puts the id column first, keeps server-managed fields, and omits tag-masked fields" do
      # puts the id column first, then fields in definition order
      defn = make_defn(%({
        "zeta":  {"type": "string"},
        "alpha": {"type": "integer"},
        "mid":   {"type": "boolean"}
      }))
      CsvSerializer.header(defn, system_auth_context).should eq(["id", "zeta", "alpha", "mid"])
      # keeps server-managed fields in the header (export-only)
      defn = make_defn(%({
        "title": {"type": "string"},
        "audit": {"type": "data"}
      }))
      CsvSerializer.header(defn, system_auth_context).should eq(["id", "title", "audit"])
      # omits a field the caller cannot see (tag-masked)
      defn = make_defn(%({
        "title":  {"type": "string"},
        "salary": {"type": "integer", "tags": ["confidential"]},
        "notes":  {"type": "string"}
      }))
      role = Facet::RBAC::ActiveRole.new("restricted", Set{"default"}, [] of Facet::RBAC::Permission)
      ctx = Facet::RBAC::AuthContext.authenticated("acc-1", role)
      CsvSerializer.header(defn, ctx).should eq(["id", "title", "notes"])
    end
  end

  describe ".encode_row / .decode_row — round trip per field type" do
    it "round-trips text, numeric, temporal, structured, secret and collection cells" do

      # round-trips text scalars and empty cells
      # round-trips the text scalars as stored text
      defn = make_defn(%({
        "title": {"type": "string"},
        "notes": {"type": "longtext"},
        "status": {"type": "enum", "values": ["open", "closed"]},
        "phone": {"type": "phone"},
        "site":  {"type": "url"},
        "tint":  {"type": "color"}
      }))
      content = JSON.parse(%({
        "title": "Widget A",
        "notes": "multi\\nline",
        "status": "open",
        "phone": "+1 555 0100",
        "site": "https://example.com",
        "tint": "#3366ff"
      }))
      row = CsvSerializer.encode_row("doc-1", content, defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq("Widget A")
      row[2].should eq("multi\nline")
      row[3].should eq("open")
      decoded.should eq(content.as_h)
      # encodes absent and null values as empty cells and decodes them to explicit null
      defn = make_defn(%({
        "title": {"type": "string"},
        "count": {"type": "integer"}
      }))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"title": null})), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq("")
      row[2].should eq("")
      decoded["title"].raw.nil?.should be_true
      decoded.has_key?("count").should be_true

      # round-trips numeric and boolean scalars
      # round-trips integer and duration as decimal text
      defn = make_defn(%({
        "count": {"type": "integer"},
        "span":  {"type": "duration"}
      }))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"count": 42, "span": 3600})), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq("42")
      row[2].should eq("3600")
      decoded["count"].as_i64.should eq(42)
      decoded["span"].as_i64.should eq(3600)
      # round-trips boolean as true / false
      defn = make_defn(%({
        "active": {"type": "boolean"},
        "locked": {"type": "boolean"}
      }))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"active": true, "locked": false})), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq("true")
      row[2].should eq("false")
      decoded["active"].as_bool.should be_true
      decoded["locked"].as_bool.should be_false

      # round-trips temporal and id scalars
      # round-trips date and datetime as ISO-8601 text
      defn = make_defn(%({
        "born": {"type": "date"},
        "seen": {"type": "datetime"}
      }))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({
        "born": "2001-02-03",
        "seen": "2026-01-15T10:30:00Z"
      })), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq("2001-02-03")
      row[2].should eq("2026-01-15T10:30:00Z")
      decoded["born"].as_s.should eq("2001-02-03")
      decoded["seen"].as_s.should eq("2026-01-15T10:30:00Z")
      # round-trips reference and file as ids
      defn = make_defn(%({
        "company": {"type": "reference", "doctype": "crm.Company"},
        "avatar":  {"type": "file"}
      }))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({
        "company": "demo.Company.01HXXXXXXXXXXXXXXX",
        "avatar": "01JZZZZZZZZZZZZZZZZZZZZZZZ"
      })), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq("demo.Company.01HXXXXXXXXXXXXXXX")
      row[2].should eq("01JZZZZZZZZZZZZZZZZZZZZZZZ")
      decoded["company"].as_s.should eq("demo.Company.01HXXXXXXXXXXXXXXX")
      decoded["avatar"].as_s.should eq("01JZZZZZZZZZZZZZZZZZZZZZZZ")

      # round-trips structured JSON cells
      # round-trips period and dateperiod as JSON
      defn = make_defn(%({
        "window": {"type": "period"},
        "days":   {"type": "dateperiod"}
      }))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({
        "window": {"start": "2026-01-01T08:00:00Z", "end": "2026-01-02T08:00:00Z"},
        "days":   {"start": "2026-01-01", "end": "2026-01-05"}
      })), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq(%({"start":"2026-01-01T08:00:00Z","end":"2026-01-02T08:00:00Z"}))
      decoded["window"].as_h["start"].as_s.should eq("2026-01-01T08:00:00Z")
      decoded["days"].as_h["end"].as_s.should eq("2026-01-05")
      # round-trips object, array, and dictionary as JSON
      defn = make_defn(%({
        "meta": {"type": "object"},
        "tags": {"type": "array"},
        "props": {"type": "dictionary"}
      }))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({
        "meta": {"a": 1, "b": [true, null]},
        "tags": ["x", "y"],
        "props": {"k": "v"}
      })), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq(%({"a":1,"b":[true,null]}))
      row[2].should eq(%(["x","y"]))
      row[3].should eq(%({"k":"v"}))
      decoded["meta"].as_h["a"].as_i.should eq(1)
      decoded["tags"].as_a.size.should eq(2)
      decoded["props"].as_h["k"].as_s.should eq("v")

      # round-trips any, secret, and collection cells
      # round-trips any, secret marker (JSON), and secret handle (text)
      defn = make_defn(%({
        "wild":   {"type": "any"},
        "marker": {"type": "secret", "mode": "hash"},
        "handle": {"type": "secret", "mode": "token"}
      }))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({
        "wild": {"anything": [1, 2]},
        "marker": {"mode": "hash", "version": 1, "set_at": "2026-01-01T00:00:00Z"},
        "handle": "sh_01HZZZZZZZZZZZZZZZZZZZZZZZ"
      })), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq(%({"anything":[1,2]}))
      row[2].should eq(%({"mode":"hash","version":1,"set_at":"2026-01-01T00:00:00Z"}))
      row[3].should eq("sh_01HZZZZZZZZZZZZZZZZZZZZZZZ")
      decoded["wild"].as_h["anything"].as_a.size.should eq(2)
      decoded["marker"].as_h["version"].as_i.should eq(1)
      decoded["handle"].as_s.should eq("sh_01HZZZZZZZZZZZZZZZZZZZZZZZ")
      # round-trips a collection field as a JSON cell
      defn = make_defn(%({
        "labels": {"type": "string", "collection": true}
      }))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"labels": ["a", "b"]})), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq(%(["a","b"]))
      decoded["labels"].as_a.map(&.as_s).should eq(["a", "b"])
    end
  end

  describe "money" do
    # Money decode validates tickers against the currency registry.
    # This setup reads seed YAML, not PostgreSQL or real Redis.
    before_each do
      register_seed_currencies
    end

    it "writes and decodes money cells and rejects invalid ones" do

      # writes and decodes money cells
      # writes the stored value verbatim after the ticker
      defn = make_defn(%({"price": {"type": "money"}}))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"price": {"value": "12.50", "currency": "EUR"}})), defn, system_auth_context)
      CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)
      row[1].should eq("EUR 12.50")
      # decodes a currency-prefixed cell to the structured object
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"price": {"value": "1.0", "currency": "USD"}})), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      decoded["price"].as_h["value"].as_s.should eq("1.0")
      decoded["price"].as_h["currency"].as_s.should eq("USD")

      # rejects invalid money cells with the field named
      register_seed_currencies
      defn = make_defn(%({"price": {"type": "money"}}))
      header = CsvSerializer.header(defn, system_auth_context)
      # rejects a bare amount with the field named
      expect_raises(CsvSerializer::RowError, "price") do
        CsvSerializer.decode_row(header, ["doc-1", "1.0"], defn)
      end
      # rejects an unknown ticker
      expect_raises(CsvSerializer::RowError, "price") do
        CsvSerializer.decode_row(header, ["doc-1", "XYZ 1.0"], defn)
      end
      # rejects a non-decimal amount
      expect_raises(CsvSerializer::RowError, "price") do
        CsvSerializer.decode_row(header, ["doc-1", "USD abc"], defn)
      end
    end
  end

  describe "decode rules" do
    it "applies decode rules for missing, server-managed, invalid and typed cells" do

      # leaves no entry for a column missing from the header
      defn = make_defn(%({
        "title": {"type": "string"},
        "count": {"type": "integer"}
      }))
      # Header omits `count` — the field stays untouched on update.
      result = CsvSerializer.decode_row(["id", "title"], ["doc-1", "Widget A"], defn)
      result[:content].has_key?("title").should be_true
      result[:content].has_key?("count").should be_false

      # drops server-managed fields from the decode target
      defn = make_defn(%({
        "title": {"type": "string"},
        "audit": {"type": "data"},
        "frozen": {"type": "string", "read_only": true},
        "mirror": {"type": "string", "replicate": {"via": "join", "field": "src"}}
      }))
      result = CsvSerializer.decode_row(
        ["id", "title", "audit", "frozen", "mirror"],
        ["doc-1", "A", "{}", "x", "y"], defn)
      result[:content].keys.should eq(["title"])

      # rejects invalid row shapes
      defn = make_defn(%({"title": {"type": "string"}}))
      # rejects a header column that is not a declared field
      expect_raises(CsvSerializer::RowError, "ghost") do
        CsvSerializer.decode_row(["id", "ghost"], ["doc-1", "x"], defn)
      end
      # rejects a cell count that does not match the header
      expect_raises(CsvSerializer::RowError, "header") do
        CsvSerializer.decode_row(["id", "title"], ["doc-1"], defn)
      end
      # rejects a duplicate column
      expect_raises(CsvSerializer::RowError, "duplicate") do
        CsvSerializer.decode_row(["id", "title", "title"], ["doc-1", "a", "b"], defn)
      end

      # returns the id from the row and nil for an empty or absent id cell
      defn = make_defn(%({"title": {"type": "string"}}))
      result = CsvSerializer.decode_row(["id", "title"], ["doc-9", "A"], defn)
      result[:id].should eq("doc-9")

      result = CsvSerializer.decode_row(["id", "title"], ["", "A"], defn)
      result[:id].should be_nil

      result = CsvSerializer.decode_row(["title"], ["A"], defn)
      result[:id].should be_nil

      # rejects a boolean cell that is not exactly true or false
      defn = make_defn(%({"active": {"type": "boolean"}}))
      expect_raises(CsvSerializer::RowError, "active") do
        CsvSerializer.decode_row(["id", "active"], ["doc-1", "True"], defn)
      end

      # rejects a non-integer cell on an integer field
      defn = make_defn(%({"count": {"type": "integer"}}))
      expect_raises(CsvSerializer::RowError, "count") do
        CsvSerializer.decode_row(["id", "count"], ["doc-1", "4.5"], defn)
      end

      # rejects a malformed JSON cell with the field named
      defn = make_defn(%({"meta": {"type": "object"}}))
      expect_raises(CsvSerializer::RowError, "meta") do
        CsvSerializer.decode_row(["id", "meta"], ["doc-1", "{bad"], defn)
      end
    end
  end

  describe "formula-injection guard" do
    it "guards formula injection in text, decode, numeric, view and CSV text paths" do

      # prefixes a text cell that starts with a formula trigger
      defn = make_defn(%({"notes": {"type": "longtext"}}))
      # prefixes a text cell that starts with a formula trigger: = trigger
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"notes": "=cmd|calc"})), defn, system_auth_context)
      CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)
      row[1].should eq("'=cmd|calc")
      # + trigger
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"notes": "+1 2"})), defn, system_auth_context)
      CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)
      row[1].should eq("'+1 2")
      # - trigger
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"notes": "-2 = "})), defn, system_auth_context)
      CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)
      row[1].should eq("'-2 = ")
      # @ trigger
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"notes": "@x"})), defn, system_auth_context)
      CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)
      row[1].should eq("'@x")
      # tab trigger
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"notes": "\\ttab"})), defn, system_auth_context)
      CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)
      row[1].should eq("'\ttab")

      # decodes guarded, plain, and quoted text cells
      # strips the guard prefix on decode, so the round trip keeps the stored value
      defn = make_defn(%({"notes": {"type": "longtext"}}))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"notes": "=cmd|calc"})), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      decoded["notes"].as_s.should eq("=cmd|calc")
      # leaves a plain text cell untouched
      defn = make_defn(%({"notes": {"type": "string"}}))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"notes": "Widget A"})), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq("Widget A")
      decoded["notes"].as_s.should eq("Widget A")
      # does not double-prefix a stored text that itself starts with a quote; decode strips the one leading quote (the documented trade)
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"notes": "'quoted"})), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq("'quoted")
      decoded["notes"].as_s.should eq("quoted")

      # does not guard the numeric path (a negative integer stays bare)
      defn = make_defn(%({"count": {"type": "integer"}}))
      row = CsvSerializer.encode_row("doc-1", JSON.parse(%({"count": -5})), defn, system_auth_context)
      decoded = CsvSerializer.decode_row(CsvSerializer.header(defn, system_auth_context), row, defn)[:content]
      row[1].should eq("-5")
      decoded["count"].as_i64.should eq(-5)

      # guards the view codec too
      defn = make_defn(%({"notes": {"type": "string"}}))
      content = JSON.parse(%({"notes": "=cmd|calc"}))
      time = Time.utc(2026, 1, 1, 0, 0, 0)
      row = CsvSerializer.encode_view_row(
        "doc-1", content, time, time, defn, ["notes"], nil)
      row[0].should eq("'=cmd|calc")

      # survives the CSV text layer: the builder writes the guarded cell raw, the parse keeps it, decode strips it
      defn = make_defn(%({"notes": {"type": "string"}}))
      content = JSON.parse(%({"notes": "=cmd|calc"}))
      row = CsvSerializer.encode_row("doc-1", content, defn, system_auth_context)

      csv = CSV.build do |builder|
        builder.row(CsvSerializer.header(defn, system_auth_context))
        builder.row(row)
      end
      parsed = CSV.parse(csv)
      parsed[1][1].should eq("'=cmd|calc")

      result = CsvSerializer.decode_row(parsed[0], parsed[1], defn)
      result[:content]["notes"].as_s.should eq("=cmd|calc")
    end
  end

  describe "CSV text layer" do
    it "round-trips commas, quotes, and newlines inside cells" do
      defn = make_defn(%({
        "title": {"type": "string"},
        "notes": {"type": "longtext"},
        "meta":  {"type": "object"}
      }))
      content = JSON.parse(%({
        "title": "a,b \\"c\\"",
        "notes": "line1\\nline2, with, commas",
        "meta": {"k": "v, {w}"}
      }))
      row = CsvSerializer.encode_row("doc-1", content, defn, system_auth_context)

      csv = CSV.build do |builder|
        builder.row(CsvSerializer.header(defn, system_auth_context))
        builder.row(row)
      end
      parsed = CSV.parse(csv)
      parsed.size.should eq(2)
      result = CsvSerializer.decode_row(parsed[0], parsed[1], defn)
      result[:content].should eq(content.as_h)
    end
  end
end
