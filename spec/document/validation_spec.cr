# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "json"
require "../../src/util/money"
require "../../src/config"
require "../../src/document"
require "../../src/doctype"
require "../support/money_helper"

# Build a definition from a field map for this file's validation cases.
private def make_definition(domain = "production", doctype = "WorkOrder", fields = {} of String => String, references = {} of String => String, **opts)
  parts = [] of String
  parts << "\"doctype\": \"#{doctype}\""
  parts << "\"domain\": \"#{domain}\""
  opts.each do |k, v|
    parts << "\"#{k}\": #{v}"
  end

  unless fields.empty?
    field_entries = fields.map do |name, type_def|
      "\"#{name}\": #{type_def}"
    end
    parts << "\"fields\": {#{field_entries.join(",")}}"
  end

  unless references.empty?
    ref_entries = references.map do |name, ref_def|
      "\"#{name}\": #{ref_def}"
    end
    parts << "\"references\": {#{ref_entries.join(",")}}"
  end

  Facet::Doctype::DoctypeDefinition.from_json("{#{parts.join(",")}}")
end

module Facet::Document
  describe Validation do
    # Money field validation requires a populated currency registry so
    # `MoneyType#validate` recognises tickers like USD. Setup runs in
    # `before_each` and between inline cases to preserve origin isolation.
    before_each do
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
    end

    # ── Basic validation ─────────────────────────────────────────────

    it "validates fields, references, patterns, read-only and system-write rules" do
      defn = make_definition(fields: {
        "name" => %({"type": "string", "required": true}),
        "age"  => %({"type": "integer"}),
      })
      doc = JSON.parse(%({"name": "Alice", "age": 30}))
      Validation.validate(doc, defn).should be_empty

      # accepts missing non-required field
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "name" => %({"type": "string"}),
      })
      doc = JSON.parse(%({}))
      Validation.validate(doc, defn).should be_empty

      # accepts server-owned key names the doctype declares as fields
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "id"   => %({"type": "string"}),
        "name" => %({"type": "string"}),
      })
      doc = JSON.parse(%({"name": "Alice", "id": "kept"}))
      Validation.validate(doc, defn).should be_empty

      # rejects a non-object document
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      doc = JSON.parse(%("just a string"))
      errors = Validation.validate(doc, make_definition)
      errors.map(&.message).should eq(["Document must be a JSON object"])

      # rejects missing required field
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "name" => %({"type": "string", "required": true}),
      })
      doc = JSON.parse(%({}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "name" && e.code == "required" }.should be_true
      errors.first.message.should contain("missing")

      # rejects unknown fields
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {"name" => %({"type": "string"})})
      doc = JSON.parse(%({"name": "Alice", "unknown_field": "value"}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "unknown_field" && e.code == "unknown_field" }.should be_true

      # names the wrapped-body fix for a lone content wrapper (F03-5)
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "name" => %({"type": "string"}),
      })

      # Wrapped body: the only unknown key is `content` with an object
      # value — the message must tell the caller how to fix it.
      doc = JSON.parse(%({"content": {"name": "Alice"}}))
      errors = Validation.validate(doc, defn)
      errors.size.should eq(1)
      errors.first.field.should eq("content")
      errors.first.message.should eq(
        "is not a defined field — this looks like a wrapped body: send the fields at the top level; there is no content wrapper"
      )

      # The `data` wrapper gets the same hint.
      data_doc = JSON.parse(%({"data": {"name": "Alice"}}))
      data_errors = Validation.validate(data_doc, defn)
      data_errors.size.should eq(1)
      data_errors.first.message.should contain("wrapped body")

      # A wrapper with a non-object value, and a mixed unknown set, keep
      # the plain message.
      plain = JSON.parse(%({"content": "not-an-object"}))
      Validation.validate(plain, defn).first.message.should eq("is not a defined field")
      mixed = JSON.parse(%({"content": {"name": "Alice"}, "bogus": 1}))
      mixed_errors = Validation.validate(mixed, defn)
      mixed_errors.any?(&.message.includes?("wrapped body")).should be_false

      # rejects server-owned keys as stray content fields
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "name" => %({"type": "string"}),
      })
      doc = JSON.parse(%({
        "name": "Alice",
        "id": "123",
        "doctype": "WorkOrder",
        "domain": "production",
        "created_at": "2024-01-01T00:00:00Z",
        "updated_at": "2024-01-02T00:00:00Z"
      }))
      errors = Validation.validate(doc, defn)
      errors.map(&.field).compact_map { |f| f }.sort!.should eq([
        "created_at", "doctype", "domain", "id", "updated_at",
      ])
      errors.each(&.code.should(eq("reserved")))

      # rejects server-owned keys on a patch
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "name" => %({"type": "string"}),
      })
      patch = JSON.parse(%({"name": "Alice", "id": "123"}))
      errors = Validation.validate_update(patch, defn)
      errors.size.should eq(1)
      errors.first.field.should eq("id")
      errors.first.code.should eq("reserved")

      # ── Type validation ──────────────────────────────────────────────

      # validates string field
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {"name" => %({"type": "string"})})
      doc = JSON.parse(%({"name": "Alice"}))
      Validation.validate(doc, defn).should be_empty

      doc = JSON.parse(%({"name": 42}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "name" && e.message.includes?("must be a string") }.should be_true

      # validates integer field
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {"age" => %({"type": "integer"})})
      doc = JSON.parse(%({"age": 30}))
      Validation.validate(doc, defn).should be_empty

      doc = JSON.parse(%({"age": "thirty"}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "age" && e.message.includes?("must be an integer") }.should be_true

      # validates boolean field
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {"active" => %({"type": "boolean"})})
      doc = JSON.parse(%({"active": true}))
      Validation.validate(doc, defn).should be_empty

      doc = JSON.parse(%({"active": "yes"}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "active" && e.message.includes?("must be a boolean") }.should be_true

      # validates datetime field
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {"due_at" => %({"type": "datetime"})})
      doc = JSON.parse(%({"due_at": "2024-06-01T12:00:00Z"}))
      Validation.validate(doc, defn).should be_empty

      doc = JSON.parse(%({"due_at": "not-a-date"}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "due_at" && e.message.includes?("valid ISO 8601") }.should be_true

      # validates object field
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {"specs" => %({"type": "object"})})
      doc = JSON.parse(%({"specs": {"key": "value"}}))
      Validation.validate(doc, defn).should be_empty

      doc = JSON.parse(%({"specs": "not-an-object"}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "specs" && e.message.includes?("must be an object") }.should be_true

      # validates money field
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {"cost" => %({"type": "money"})})
      doc = JSON.parse(%({"cost": #{money_json("12.34", "USD")}}))
      Validation.validate(doc, defn).should be_empty

      doc = JSON.parse(%({"cost": #{money_json("100", "USD")}}))
      Validation.validate(doc, defn).should be_empty

      doc = JSON.parse(%({"cost": "not-money"}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "cost" && e.message.includes?("money") }.should be_true

      # Bare numbers / decimal strings are rejected — `money` is always an object.
      errors = Validation.validate(JSON.parse(%({"cost": 100})), defn)
      errors.any? { |e| e.field == "cost" && e.message.includes?("money") }.should be_true
      errors = Validation.validate(JSON.parse(%({"cost": "9.99"})), defn)
      errors.any? { |e| e.field == "cost" && e.message.includes?("money") }.should be_true

      # validates money field rejects an unregistered currency
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {"cost" => %({"type": "money"})})
      doc = JSON.parse(%({"cost": #{money_json("100", "XYZ")}}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "cost.currency" && e.message.includes?("registered currency") }.should be_true

      # validates money field rejects an object missing value or currency
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {"cost" => %({"type": "money"})})
      errors = Validation.validate(JSON.parse(%({"cost": {"value": "100"}})), defn)
      errors.any? { |e| e.field == "cost.currency" }.should be_true
      errors = Validation.validate(JSON.parse(%({"cost": {"currency": "USD"}})), defn)
      errors.any? { |e| e.field == "cost.value" }.should be_true

      # ── Enum validation ──────────────────────────────────────────────

      # validates enum field with allowed values
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "status" => %({"type": "enum", "values": ["open", "closed", "pending"]}),
      })
      doc = JSON.parse(%({"status": "open"}))
      Validation.validate(doc, defn).should be_empty

      doc = JSON.parse(%({"status": "invalid_status"}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "status" && e.message.includes?("invalid enum") }.should be_true

      # rejects enum field with non-string value
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "status" => %({"type": "enum", "values": ["open", "closed"]}),
      })
      doc = JSON.parse(%({"status": 42}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "status" && e.message.includes?("must be a string (enum)") }.should be_true

      # ── Reference validation ──────────────────────────────────────────

      # validates scalar references by case
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "product" => %({"doctype": "catalog.Product"}),
      })

      # validates reference field (qualified ID)
      doc = JSON.parse(%({"product": "catalog.Product.prod-123"}))
      Validation.validate(doc, defn).should be_empty
      doc = JSON.parse(%({"product": null}))
      Validation.validate(doc, defn).should be_empty
      doc = JSON.parse(%({"product": 42}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "product" && e.message.includes?("must be a string") }.should be_true

      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies

      # rejects a bare reference id (normalize must run before validate)
      doc = JSON.parse(%({"product": "prod-123"}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "product" && e.code == "invalid_reference_format" }.should be_true

      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies

      # rejects a reference whose prefix does not match the declared doctype
      doc = JSON.parse(%({"product": "hr.Employee.prod-123"}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "product" && e.code == "reference_doctype_mismatch" }.should be_true

      # A `collection: true` reference field carries a JSON array of qualified
      # ids; each element is validated in turn. Mirrors the collection handling
      # in `ReferenceCheck`, `Links`, and the CSV serializer.
      # accepts valid collection references by case
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "assignees" => %({"doctype": "hr.Employee", "collection": true}),
      })

      # validates a collection reference field from an array of qualified ids
      doc = JSON.parse(%({"assignees": ["hr.Employee.01AAA", "hr.Employee.01BBB"]}))
      Validation.validate(doc, defn).should be_empty

      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies

      # skips null elements in a collection reference field
      doc = JSON.parse(%({"assignees": [null, "hr.Employee.01AAA"]}))
      Validation.validate(doc, defn).should be_empty

      # rejects invalid collection reference shapes by case
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "assignees" => %({"doctype": "hr.Employee", "collection": true}),
      })

      # rejects a scalar value on a collection reference field
      doc = JSON.parse(%({"assignees": "hr.Employee.01AAA"}))
      errors = Validation.validate(doc, defn)
      errors.map(&.message).should eq(["must be an array"])

      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies

      # reports an invalid collection reference element at its indexed path
      doc = JSON.parse(%({"assignees": ["hr.Employee.01AAA", 42]}))
      errors = Validation.validate(doc, defn)
      errors.map(&.field).should eq(["assignees.1"])

      # A repeated target renders one capsule per token against a keyed
      # each-block whose key is the token, so the render throws (F10-A). The
      # write path rejects the value; it never dedupes stored content.
      # rejects a collection reference that repeats the same target (F10-A)
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "assignees" => %({"doctype": "hr.Employee", "collection": true}),
      })
      doc = JSON.parse(%({"assignees": ["hr.Employee.01AAA", "hr.Employee.01BBB", "hr.Employee.01AAA"]}))
      errors = Validation.validate(doc, defn)
      errors.size.should eq(1)
      errors.first.field.should eq("assignees")
      errors.first.code.should eq("duplicate_reference_target")
      errors.first.message.should contain("repeats the reference target 'hr.Employee.01AAA'")

      # rejects a duplicated target spelled as bare ids once normalized (pipeline order)
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "assignees" => %({"doctype": "hr.Employee", "collection": true}),
      })
      doc = JSON.parse(%({"assignees": ["01AAA", "hr.Employee.01AAA"]}))
      normalized = Normalize.call(doc, defn)
      errors = Validation.validate(normalized, defn)
      errors.any? { |e| e.code == "duplicate_reference_target" }.should be_true

      # ── Read‑only field ───────────────────────────────────────────────

      # rejects caller writes to read-only and computed fields by case
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      # rejects input for read_only fields
      defn = make_definition(fields: {"slug" => %({"type": "string", "read_only": true})})
      doc = JSON.parse(%({"slug": "my-doc"}))
      errors = Validation.validate(doc, defn)
      errors.map(&.message).should eq(["is read-only and should not be set"])
      errors.first.try(&.field).should eq("slug")

      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies

      # rejects input for computed (data) fields
      defn = make_definition(fields: {"progress" => %({"type": "data", "compute": "wo_progress"})})
      doc = JSON.parse(%({"progress": "some_value"}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "progress" && e.code == "read_only" && e.message.includes?("computed") }.should be_true

      # allows absent read-only and computed fields by case
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      # allows read_only field to be absent
      defn = make_definition(fields: {"slug" => %({"type": "string", "read_only": true})})
      doc = JSON.parse(%({}))
      Validation.validate(doc, defn).should be_empty

      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies

      # allows computed field to be absent
      defn = make_definition(fields: {"progress" => %({"type": "data", "compute": "wo_progress"})})
      doc = JSON.parse(%({}))
      Validation.validate(doc, defn).should be_empty

      # type-checks write_only field like normal
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "password" => %({"type": "string", "write_only": true}),
      })
      doc = JSON.parse(%({"password": "secret"}))
      errors = Validation.validate(doc, defn)
      errors.should be_empty

      doc = JSON.parse(%({"password": 42}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "password" && e.message.includes?("must be a string") }.should be_true

      # ── Data (computed) field ─────────────────────────────────────────

      # A system write (the portable import, the replication handler) carries
      # the stored computed value — the refusal is a caller-write gate, the
      # same family as read_only/replicated. A caller write keeps the refusal.
      # accepts a computed (data) value on a system write
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "progress" => %({"type": "data", "compute": "wo_progress"}),
      })
      doc = JSON.parse(%({"progress": "some_value"}))
      errors = Validation.validate(doc, defn, allow_system_writes: true)
      errors.should be_empty

      # ── Multiple errors ──────────────────────────────────────────────

      # returns multiple errors for multiple field violations
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "name" => %({"type": "string", "required": true}),
        "age"  => %({"type": "integer", "required": true}),
      })
      doc = JSON.parse(%({"name": 42, "age": "old"}))
      errors = Validation.validate(doc, defn)
      errors.size.should be >= 2

      # ── Implicit reference ───────────────────────────────────────

      # validates implicit reference (doctype without type)
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "product" => %({"doctype": "catalog.Product"}),
      })
      doc = JSON.parse(%({"product": "catalog.Product.prod-001"}))
      errors = Validation.validate(doc, defn)
      errors.should be_empty

      # ── LongText validation ───────────────────────────────────────────

      # validates text and pattern fields by case
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      # validates longtext field as a string
      defn = make_definition(fields: {"description" => %({"type": "longtext"})})
      Validation.validate(JSON.parse(%({"description": "a long description"})), defn).should be_empty
      errors = Validation.validate(JSON.parse(%({"description": 42})), defn)
      errors.any? { |e| e.field == "description" && e.message.includes?("must be a string") }.should be_true

      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies

      # validates string matches pattern
      defn = make_definition(fields: {"code" => %({"type": "string", "pattern": "^WO-[0-9]{4}$"})})
      Validation.validate(JSON.parse(%({"code": "WO-1234"})), defn).should be_empty
      errors = Validation.validate(JSON.parse(%({"code": "invalid"})), defn)
      errors.any? { |e| e.field == "code" && e.message.includes?("does not match pattern") }.should be_true

      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies

      # validates longtext matches pattern
      defn = make_definition(fields: {"bio" => %({"type": "longtext", "pattern": "^[A-Z]"})})
      Validation.validate(JSON.parse(%({"bio": "Hello world"})), defn).should be_empty
      errors = Validation.validate(JSON.parse(%({"bio": "hello world"})), defn)
      errors.any? { |e| e.field == "bio" && e.message.includes?("does not match pattern") }.should be_true

      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies

      # applies case-insensitive pattern via pattern_flags
      defn = make_definition(fields: {"email" => %({"type": "string", "pattern": "^[a-z]+@example.com$", "pattern_flags": "i"})})
      Validation.validate(JSON.parse(%({"email": "User@example.com"})), defn).should be_empty
      errors = Validation.validate(JSON.parse(%({"email": "user@other.com"})), defn)
      errors.any? { |e| e.field == "email" && e.message.includes?("does not match pattern") }.should be_true

      # ── Pattern validation ────────────────────────────────────────────

      # skips unset pattern constraints by case
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      # skips pattern validation when pattern is not set
      defn = make_definition(fields: {"name" => %({"type": "string"})})
      Validation.validate(JSON.parse(%({"name": "anything goes here"})), defn).should be_empty

      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies

      # skips pattern validation for null values
      defn = make_definition(fields: {"code" => %({"type": "string", "pattern": "^WO-[0-9]{4}$"})})
      Validation.validate(JSON.parse(%({"code": null})), defn).should be_empty

      # returns error for invalid pattern regex
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "code" => %({"type": "string", "pattern": "[invalid"}),
      })
      doc = JSON.parse(%({"code": "test"}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "code" && (e.message.includes?("invalid pattern") || e.message.includes?("Regex")) }.should be_true
    end

    # ── Array field validation ────────────────────────────────────────────

    describe "Array field validation" do
      it "validates array fields, element types and enums" do
        # accepts array of strings
        defn = make_definition(fields: {
          "tags" => %({"type": "array", "items": {"type": "string"}}),
        })
        Validation.validate(JSON.parse(%({"tags": ["hello", "world"]})), defn).should be_empty

        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies

        # accepts empty array
        Validation.validate(JSON.parse(%({"tags": []})), defn).should be_empty

        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies

        # accepts null value
        Validation.validate(JSON.parse(%({"tags": null})), defn).should be_empty

        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies

        # validates array of objects with properties
        defn = make_definition(fields: {
          "items" => %({"type": "array", "items": {"type": "object", "properties": {"name": {"type": "string", "required": true}, "qty": {"type": "integer"}}}}),
        })
        Validation.validate(JSON.parse(%({"items": [{"name": "foo", "qty": 2}, {"name": "bar"}]})), defn).should be_empty

        # rejects non-array value
        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies
        defn = make_definition(fields: {
          "tags" => %({"type": "array", "items": {"type": "string"}}),
        })
        doc = JSON.parse(%({"tags": "not-an-array"}))
        errors = Validation.validate(doc, defn)
        errors.any? { |e| e.field == "tags" && e.message.includes?("must be an array") }.should be_true

        # validates element types
        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies
        defn = make_definition(fields: {
          "scores" => %({"type": "array", "items": {"type": "integer"}}),
        })
        doc = JSON.parse(%({"scores": [1, "two", 3]}))
        errors = Validation.validate(doc, defn)
        errors.any? { |e| e.field == "scores.1" && e.message.includes?("must be an integer") }.should be_true

        # validates array of enums
        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies
        defn = make_definition(fields: {
          "sizes" => %({"type": "array", "items": {"type": "enum", "values": ["small", "medium", "large"]}}),
        })
        doc = JSON.parse(%({"sizes": ["small", "large"]}))
        errors = Validation.validate(doc, defn)
        errors.should be_empty

        doc = JSON.parse(%({"sizes": ["small", "xlarge"]}))
        errors = Validation.validate(doc, defn)
        errors.any? { |e| e.field == "sizes.1" && e.message.includes?("invalid enum") }.should be_true
      end
    end

    # ── Object field with properties ──────────────────────────────────────

    describe "Object field with properties" do
      it "validates object fields, required sub-fields and sub-field types" do
        # accepts a valid object with matching sub-fields
        defn = make_definition(fields: {
          "address" => %({"type": "object", "properties": {"street": {"type": "string", "required": true}, "city": {"type": "string"}}}),
        })
        Validation.validate(JSON.parse(%({"address": {"street": "123 Main", "city": "Springfield"}})), defn).should be_empty

        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies

        # allows null values for non-required sub-fields
        defn = make_definition(fields: {
          "address" => %({"type": "object", "properties": {"street": {"type": "string"}, "zip": {"type": "integer"}}}),
        })
        Validation.validate(JSON.parse(%({"address": {"street": "123 Main", "zip": null}})), defn).should be_empty

        # rejects non-object value
        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies
        defn = make_definition(fields: {
          "address" => %({"type": "object", "properties": {"street": {"type": "string"}}}),
        })
        doc = JSON.parse(%({"address": "not-an-obj"}))
        errors = Validation.validate(doc, defn)
        errors.any? { |e| e.field == "address" && e.message.includes?("must be an object") }.should be_true

        # requires required sub-fields
        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies
        defn = make_definition(fields: {
          "address" => %({"type": "object", "properties": {"street": {"type": "string", "required": true}, "city": {"type": "string"}}}),
        })
        doc = JSON.parse(%({"address": {"city": "Springfield"}}))
        errors = Validation.validate(doc, defn)
        errors.any? { |e| e.field == "address.street" && e.code == "required" }.should be_true

        # rejects unknown sub-fields
        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies
        defn = make_definition(fields: {
          "address" => %({"type": "object", "properties": {"street": {"type": "string"}}}),
        })
        doc = JSON.parse(%({"address": {"street": "123 Main", "unknown": "value"}}))
        errors = Validation.validate(doc, defn)
        errors.any? { |e| e.field == "address.unknown" && e.code == "unknown_field" }.should be_true

        # validates sub-field types
        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies
        defn = make_definition(fields: {
          "address" => %({"type": "object", "properties": {"street": {"type": "string"}, "zip": {"type": "integer"}}}),
        })
        doc = JSON.parse(%({"address": {"street": 42, "zip": "wrong"}}))
        errors = Validation.validate(doc, defn)
        errors.any? { |e| e.field == "address.street" && e.message.includes?("must be a string") }.should be_true
        errors.any? { |e| e.field == "address.zip" && e.message.includes?("must be an integer") }.should be_true
      end
    end

    # ── Dictionary field validation ───────────────────────────────────────

    describe "Dictionary field validation" do
      it "validates dictionary fields and value types" do
        # accepts valid dictionary
        defn = make_definition(fields: {
          "metadata" => %({"type": "dictionary", "values": {"type": "string"}}),
        })
        Validation.validate(JSON.parse(%({"metadata": {"env": "prod", "region": "us-east"}})), defn).should be_empty

        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies

        # accepts empty object
        Validation.validate(JSON.parse(%({"metadata": {}})), defn).should be_empty

        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies

        # accepts null values
        Validation.validate(JSON.parse(%({"metadata": {"env": "prod", "notes": null}})), defn).should be_empty

        # rejects non-object value
        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies
        defn = make_definition(fields: {
          "metadata" => %({"type": "dictionary", "values": {"type": "string"}}),
        })
        doc = JSON.parse(%({"metadata": "not-an-obj"}))
        errors = Validation.validate(doc, defn)
        errors.any? { |e| e.field == "metadata" && e.message.includes?("must be an object") }.should be_true

        # validates value types
        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies
        defn = make_definition(fields: {
          "metadata" => %({"type": "dictionary", "values": {"type": "string"}}),
        })
        doc = JSON.parse(%({"metadata": {"env": "prod", "count": 42}}))
        errors = Validation.validate(doc, defn)
        errors.any? { |e| e.field == "metadata.count" && e.message.includes?("must be a string") }.should be_true

        # validates dictionary with integer values
        Facet::Config.reset!
        Facet::Config.instance
        register_seed_currencies
        defn = make_definition(fields: {
          "counts" => %({"type": "dictionary", "values": {"type": "integer"}}),
        })
        doc = JSON.parse(%({"counts": {"a": 1, "b": 2}}))
        errors = Validation.validate(doc, defn)
        errors.should be_empty

        doc = JSON.parse(%({"counts": {"a": "one", "b": 2}}))
        errors = Validation.validate(doc, defn)
        errors.any? { |e| e.field == "counts.a" && e.message.includes?("must be an integer") }.should be_true
      end
    end

    # ── System writes (allow_system_writes) ─────────────────────────

    it "enforces read-only, replicated and trusted-write field rules" do
      defn = make_definition(fields: {
        "slug" => %({"type": "string", "read_only": true}),
      })
      doc = JSON.parse(%({"slug": "my-doc"}))
      errors = Validation.validate(doc, defn)
      errors.any? { |e| e.field == "slug" && e.code == "read_only" }.should be_true

      # rejects user update writes to read-only and replicated fields by case
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      # rejects a read_only field in a user update patch
      defn = make_definition(fields: {
        "slug" => %({"type": "string", "read_only": true}),
      })
      errors = Validation.validate_update(JSON.parse(%({"slug": "my-doc"})), defn)
      errors.any? { |e| e.field == "slug" && e.code == "read_only" }.should be_true

      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies

      # rejects a replicated field in a user update patch
      defn = make_definition(fields: {
        "remote_status" => %({"type": "string", "replicate": {"via": "target", "field": "status"}}),
      })
      errors = Validation.validate_update(JSON.parse(%({"remote_status": "open"})), defn)
      errors.any? { |e| e.field == "remote_status" && e.code == "read_only" }.should be_true

      # accepts a read_only field when allow_system_writes is true
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "slug" => %({"type": "string", "read_only": true}),
      })
      doc = JSON.parse(%({"slug": "my-doc"}))
      errors = Validation.validate(doc, defn, allow_system_writes: true)
      errors.should be_empty

      patch = JSON.parse(%({"slug": "my-doc"}))
      errors = Validation.validate_update(patch, defn, allow_system_writes: true)
      errors.should be_empty

      # accepts a replicated field when allow_system_writes is true
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      defn = make_definition(fields: {
        "remote_status" => %({"type": "string", "replicate": {"via": "target", "field": "status"}}),
      })
      patch = JSON.parse(%({"remote_status": "open"}))
      errors = Validation.validate_update(patch, defn, allow_system_writes: true)
      errors.should be_empty

      # applies trusted write field exemptions by case
      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies
      # rejects read-only fields by default and exempts only trusted_write_fields
      read_only_definition = Facet::Doctype::DoctypeDefinition.from_json(%({
        "doctype": "ValidationFixture",
        "domain": "production",
        "fields": {
          "target": { "type": "reference", "read_only": true, "dangling": true },
          "edited_at": { "type": "datetime", "read_only": true }
        }
      }))
      read_only_doc = JSON.parse(%({"target": "hr.Employee.01HOST", "edited_at": "2026-01-01T00:00:00Z"}))
      all_errors = Validation.readonly_write_errors(read_only_doc, read_only_definition)
      all_errors.compact_map(&.field).sort!.should eq(["edited_at", "target"])
      trusted_errors = Validation.readonly_write_errors(
        read_only_doc,
        read_only_definition,
        trusted_write_fields: Set{"target"}
      )
      trusted_errors.compact_map(&.field).should eq(["edited_at"])
      trusted_errors.first.code.should eq("read_only")

      Facet::Config.reset!
      Facet::Config.instance
      register_seed_currencies

      # exempts a named replicated field only
      replicated_definition = Facet::Doctype::DoctypeDefinition.from_json(%({
        "doctype": "ReplicatedFixture",
        "domain": "production",
        "fields": {
          "remote_status": { "type": "string", "replicate": {"via": "target", "field": "status"} },
          "other_status": { "type": "string", "replicate": {"via": "target", "field": "other"} }
        }
      }))
      replicated_doc = JSON.parse(%({"remote_status": "open", "other_status": "closed"}))
      replicated_errors = Validation.readonly_write_errors(
        replicated_doc,
        replicated_definition,
        trusted_write_fields: Set{"remote_status"}
      )
      replicated_errors.compact_map(&.field).should eq(["other_status"])
      replicated_errors.first.code.should eq("read_only")
    end
  end
end
