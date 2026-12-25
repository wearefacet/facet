# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "json"
require "../../src/doctype"

# Builds an aggregate-root definition body with caller-chosen fields.
# File-owned helper for the reference-target qualification specs.
private def ref_target_defn_json(fields : String) : String
  %({"doctype": "WorkOrder", "domain": "production", "search": "{{ display_name }}", "aggregate_root": true, "fields": #{fields}})
end

module Facet::Doctype
  describe Validation do
    # ── Valid definitions and templates (B-296) ──────────────────────

    it "validates create-time definitions and template gates" do
      # returns empty errors for a valid minimal definition
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ display_name }}"
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # returns empty errors for a full valid definition
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "schema_version": 3,
        "aggregate_root": true,
        "display_name": "{{ code }}",
        "fields": {
          "code":   { "type": "string", "required": true },
          "status": { "type": "enum", "values": ["open", "closed"] }
        },
        "actions": {
          "release": { "args": {} },
          "complete": { "args": {} }
        },
        "script": "local export = {}; function export.release(args) end; function export.complete(args) end; return export"
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # rejects a create of an aggregate root with neither template
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "aggregate_root": true,
        "fields": {"code": {"type": "string"}}
      }))
      errors = Validation.validate(defn)
      errors.size.should eq(1)
      error = errors.first
      error.message.should contain("neither a display_name nor a search template")
      error.message.should contain("search defaults to it")

      # accepts a create when only the search template is declared
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ code }}",
        "fields": {"code": {"type": "string"}}
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # accepts a create when only the display_name template is declared
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "display_name": "{{ code }}",
        "fields": {"code": {"type": "string"}}
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # treats a whitespace-only template as absent
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "aggregate_root": true,
        "display_name": "   ",
        "fields": {"code": {"type": "string"}}
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("neither a display_name nor a search template") }.should be_true

      # exempts an owned child from the template gate
      defn = DoctypeDefinition.from_json(%({
        "doctype": "LineItem",
        "domain": "production",
        "member_of": "WorkOrder",
        "fields": {"label": {"type": "string"}}
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # exempts a doctype that is neither an aggregate root nor an owned child
      defn = DoctypeDefinition.from_json(%({
        "doctype": "Lookup",
        "domain": "production",
        "aggregate_root": false,
        "fields": {"label": {"type": "string"}}
      }))
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    it "skips the template gate on the update door" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "aggregate_root": true,
        "fields": {"code": {"type": "string"}}
      })
      Validation.validate(DoctypeDefinition.from_json(json), creation: false).should be_empty
    end

    it "skips the template gate in draft mode" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "_draft01",
        "aggregate_root": true,
        "fields": {"code": {"type": "string"}}
      })
      Validation.validate_draft(DoctypeDefinition.from_json(json)).should be_empty
    end

    # ── Script requirements for actions and computed fields (B-299, B-274) ──

    it "validates script requirements for actions and computed fields" do
      # rejects declared actions when no script is defined
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ code }}",
        "fields": {"code": {"type": "string"}},
        "actions": {"release": {"args": {}}}
      }))
      errors = Validation.validate(defn)
      errors.size.should eq(1)
      error = errors.first
      error.message.should contain("no script is defined")

      # rejects declared actions when the script is empty
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ code }}",
        "fields": {"code": {"type": "string"}},
        "actions": {"release": {"args": {}}},
        "script": ""
      }))
      errors = Validation.validate(defn)
      errors.any?(&.message.includes?("no script is defined")).should be_true

      # accepts an empty script when no actions are declared
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ code }}",
        "fields": {"code": {"type": "string"}},
        "script": ""
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # rejects a computed field when no script is defined
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ code }}",
        "fields": {
          "code":     { "type": "string" },
          "progress": { "type": "data", "compute": "wo_progress" }
        }
      }))
      errors = Validation.validate(defn)
      errors.size.should eq(1)
      error = errors.first
      error.message.should contain("no script is defined")
      error.message.should contain("computed fields")

      # rejects a computed field when the script is empty
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ code }}",
        "fields": {
          "code":     { "type": "string" },
          "progress": { "type": "data", "compute": "wo_progress" }
        },
        "script": ""
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("computed fields are declared but no script is defined") }.should be_true

      # accepts a doctype without computed fields and without a script
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ code }}",
        "fields": {"code": {"type": "string"}}
      }))
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    # ── Field tag validation ─────────────────────────────────────

    it "validates field tags" do
      # rejects an empty tag string in a field's tags
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "salary": { "type": "money", "tags": ["confidential", ""] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any?(&.message.includes?("empty tags entry")).should be_true

      # accepts free-form tags and passes a definition without tags
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ code }}",
        "fields": {
          "salary": { "type": "money", "tags": ["pii", "confidential"] },
          "code":   { "type": "string" }
        }
      }))
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    # ── Field name validation ────────────────────────────────────────

    it "validates field names" do
      # rejects empty field name
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "": { "type": "string" }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| (e.message.includes?("empty") || e.message.includes?("not a valid identifier")) }.should be_true

      # rejects field name with spaces
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "my field": { "type": "string" }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "my field" }.should be_true

      # rejects field name starting with uppercase
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "Code": { "type": "string" }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "Code" }.should be_true

      # rejects field name starting with a digit
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "1st_field": { "type": "string" }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "1st_field" }.should be_true

      # accepts lower_case_with_underscores field names
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ my_field_name }}",
        "fields": {
          "my_field_name": { "type": "string" }
        }
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # accepts camelCase field names
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ myFieldName }}",
        "fields": {
          "myFieldName": { "type": "string" }
        }
      }))
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    # ── Reserved actions ────────────────────────────────────────────

    it "validates reserved action names" do
      # rejects reserved action 'validate'
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        actions: {"validate" => ActionDefinition.new}
      )
      errors = Validation.validate(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("validate") }.should be_true

      # rejects reserved action 'create'
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        actions: {"create" => ActionDefinition.new}
      )
      errors = Validation.validate(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("create") }.should be_true

      # rejects reserved action 'update'
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        actions: {"update" => ActionDefinition.new}
      )
      errors = Validation.validate(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("update") }.should be_true
    end

    # ── schema_version ──────────────────────────────────────────────

    it "rejects schema_version < 1" do
      defn = DoctypeDefinition.new(doctype: "WorkOrder", domain: "production", schema_version: 0)
      errors = Validation.validate(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("schema_version") && e.message.includes?("0") }.should be_true
    end

    # ── domain name ───────────────────────────────────────────────

    it "validates live domain names" do
      # accepts a domain with dashes
      defn = DoctypeDefinition.new(doctype: "WorkOrder", domain: "hr-ops")
      errors = Validation.validate(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("domain") }.should be_false

      # rejects a domain containing underscores
      defn = DoctypeDefinition.new(doctype: "WorkOrder", domain: "hr_ops")
      errors = Validation.validate(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("domain") && e.message.includes?("hr_ops") }.should be_true

      # rejects a domain starting with a digit
      defn = DoctypeDefinition.new(doctype: "WorkOrder", domain: "2orders")
      errors = Validation.validate(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("domain") && e.message.includes?("2orders") }.should be_true
    end

    it "validates draft domain names" do
      # validates a draft domain name with an underscore prefix and dashes
      defn = DoctypeDefinition.new(doctype: "WorkOrder", domain: "_0001abcd-ef")
      errors = Validation.validate_draft(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("domain") }.should be_false

      # rejects a draft domain name whose body contains underscores
      defn = DoctypeDefinition.new(doctype: "WorkOrder", domain: "_0001abcd_ef")
      errors = Validation.validate_draft(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("domain") && e.message.includes?("_0001abcd_ef") }.should be_true
    end

    # ── member_of and aggregate_root exclusivity ────────────────────

    it "validates member_of and aggregation rules" do
      # rejects member_of with wrong format (lowercase start)
      defn = DoctypeDefinition.new(doctype: "Operation", domain: "production", member_of: "workOrder")
      errors = Validation.validate(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("member_of") && e.message.includes?("workOrder") }.should be_true

      # rejects empty member_of
      defn = DoctypeDefinition.new(doctype: "Operation", domain: "production", member_of: "")
      errors = Validation.validate(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("member_of") }.should be_true

      # accepts valid camelCase member_of
      defn = DoctypeDefinition.new(doctype: "Operation", domain: "production", member_of: "WorkOrder")
      errors = Validation.validate(defn)
      errors.should be_empty

      # rejects aggregate_root: true together with member_of
      defn = DoctypeDefinition.new(
        doctype: "Operation", domain: "production",
        aggregate_root: true, member_of: "WorkOrder",
      )
      errors = Validation.validate(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("either an aggregate root or a member") }.should be_true
    end

    # ── Multiple errors ─────────────────────────────────────────────

    it "returns multiple errors for multiple issues" do
      field = FieldDefinition.new
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder",
        domain: "production",
        schema_version: 0,
        fields: {"" => field},
        actions: {
          "validate" => ActionDefinition.new,
          "release"  => ActionDefinition.new,
        }
      )
      errors = Validation.validate(defn)
      errors.size.should be >= 2
    end

    # ── Array field validation ──────────────────────────────────────

    it "validates array field schemas" do
      # rejects array field without items
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "tags": { "type": "array" }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "tags" && e.message.includes?("items") }.should be_true

      # accepts array field with items
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ tags }}",
        "fields": {
          "tags": { "type": "array", "items": { "type": "string" } }
        }
      }))
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    # ── Object field with properties ────────────────────────────────

    it "accepts object field with properties" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ address }}",
        "fields": {
          "address": { "type": "object", "properties": { "street": { "type": "string" } } }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    # ── Dictionary field validation ─────────────────────────────────

    it "validates dictionary field schemas" do
      # rejects dictionary field without values
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "metadata": { "type": "dictionary" }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "metadata" && e.message.includes?("values") }.should be_true

      # accepts dictionary field with values
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ metadata }}",
        "fields": {
          "metadata": { "type": "dictionary", "values": { "type": "string" } }
        }
      }))
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    # ── read_only / write_only conflict ─────────────────────────────

    it "validates read_only and write_only exclusivity" do
      # rejects a field that is both read_only and write_only
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        fields: {"name" => FieldDefinition.new(read_only: true, write_only: true)}
      )
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "name" && e.message.includes?("read_only") && e.message.includes?("write_only") }.should be_true

      # accepts exclusive read_only
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        search: "{{ display_name }}",
        fields: {"name" => FieldDefinition.new(read_only: true, write_only: false)}
      )
      errors = Validation.validate(defn)
      errors.should be_empty

      # accepts exclusive write_only
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        search: "{{ display_name }}",
        fields: {"name" => FieldDefinition.new(read_only: false, write_only: true)}
      )
      errors = Validation.validate(defn)
      errors.should be_empty

      # accepts neither read_only nor write_only
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        search: "{{ display_name }}",
        fields: {"name" => FieldDefinition.new(read_only: false, write_only: false)}
      )
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    # ── Replicate field schema validation ────────────────────────

    it "accepts a valid replicate configuration" do
      rep_config = ReplicateConfig.new(via: "person", field: "full_name")
      person_field = FieldDefinition.new(type: FieldType.parse("reference"), doctype: "identity.Person")
      name_field = FieldDefinition.new(type: FieldType.parse("string"), replicate: rep_config)
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        search: "{{ person_name }}",
        fields: {
          "person"      => person_field,
          "person_name" => name_field,
        }
      )
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    it "rejects on_source_delete with invalid value" do
      rep_config = ReplicateConfig.new(via: "person", field: "full_name")
      person_field = FieldDefinition.new(type: FieldType.parse("reference"), doctype: "identity.Person")
      name_field = FieldDefinition.new(
        type: FieldType.parse("string"),
        replicate: rep_config,
        on_source_delete: "delete"
      )
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        fields: {
          "person"      => person_field,
          "person_name" => name_field,
        }
      )
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "person_name" && e.message.includes?("on_source_delete") }.should be_true
    end

    # B-45: `on_source_delete` is read only from the field that carries the
    # `replicate` config. Declaring it on a plain reference field stored the
    # value and silently ignored it — the author believed the source-delete
    # policy was armed and it never fired.
    it "rejects on_source_delete on a field without a replicate config (B-45)" do
      person_field = FieldDefinition.new(
        type: FieldType.parse("reference"),
        doctype: "identity.Person",
        on_source_delete: "unset"
      )
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        fields: {"person" => person_field}
      )
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "person" && e.message.includes?("on_source_delete") }.should be_true
    end

    it "rejects a field that is both computed and replicated" do
      rep_config = ReplicateConfig.new(via: "person", field: "full_name")
      person_field = FieldDefinition.new(type: FieldType.parse("reference"), doctype: "identity.Person")
      name_field = FieldDefinition.new(
        type: FieldType.parse("data"),
        compute: "some_func",
        replicate: rep_config
      )
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        fields: {
          "person"      => person_field,
          "person_name" => name_field,
        }
      )
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "person_name" && e.message.includes?("computed") && e.message.includes?("replicated") }.should be_true
    end

    it "rejects a replicated field that is required" do
      rep_config = ReplicateConfig.new(via: "person", field: "full_name")
      person_field = FieldDefinition.new(type: FieldType.parse("reference"), doctype: "identity.Person")
      name_field = FieldDefinition.new(
        type: FieldType.parse("string"),
        required: true,
        replicate: rep_config
      )
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        fields: {
          "person"      => person_field,
          "person_name" => name_field,
        }
      )
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "person_name" && e.message.includes?("required") }.should be_true
    end

    it "rejects a replicated field that is unique" do
      rep_config = ReplicateConfig.new(via: "person", field: "full_name")
      person_field = FieldDefinition.new(type: FieldType.parse("reference"), doctype: "identity.Person")
      name_field = FieldDefinition.new(
        type: FieldType.parse("string"),
        unique: true,
        replicate: rep_config
      )
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        fields: {
          "person"      => person_field,
          "person_name" => name_field,
        }
      )
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "person_name" && e.message.includes?("unique") }.should be_true
    end

    it "rejects when via field does not exist on the doctype" do
      rep_config = ReplicateConfig.new(via: "nonexistent", field: "full_name")
      name_field = FieldDefinition.new(type: FieldType.parse("string"), replicate: rep_config)
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        fields: {
          "person_name" => name_field,
        }
      )
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "person_name" && e.message.includes?("via") && e.message.includes?("nonexistent") }.should be_true
    end

    it "rejects when via field is not a reference" do
      rep_config = ReplicateConfig.new(via: "title", field: "full_name")
      title_field = FieldDefinition.new(type: FieldType.parse("string"))
      name_field = FieldDefinition.new(type: FieldType.parse("string"), replicate: rep_config)
      defn = DoctypeDefinition.new(
        doctype: "WorkOrder", domain: "production",
        fields: {
          "title"       => title_field,
          "person_name" => name_field,
        }
      )
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "person_name" && e.message.includes?("must be a reference") }.should be_true
    end
  end

  # ── Filter-capability / field-type compatibility ────────────────────

  describe "filter capability / field-type compatibility" do
    it "validates filter capabilities by field type" do
      # rejects the interval capability on a string field
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "name": { "type": "string", "filters": ["interval"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "name" && e.message.includes?("interval") }.should be_true

      # rejects the interval capability on an integer field
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "age": { "type": "integer", "filters": ["interval"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "age" && e.message.includes?("interval") }.should be_true

      # rejects the interval capability on a date field
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "hire_date": { "type": "date", "filters": ["interval"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "hire_date" && e.message.includes?("interval") }.should be_true

      # rejects the comparison capability on a period field (misleading semantics)
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "tenure": { "type": "period", "filters": ["comparison"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "tenure" && e.message.includes?("comparison") }.should be_true

      # accepts a fully valid period field with equality + interval
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ tenure }}",
        "fields": {
          "tenure": { "type": "period", "filters": ["equality", "interval"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # accepts a valid date field with comparison
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ hire_date }}",
        "fields": {
          "hire_date": { "type": "date", "filters": ["comparison"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # rejects the comparison capability on a dateperiod field
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "calendar": { "type": "dateperiod", "filters": ["comparison", "interval"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "calendar" && e.message.includes?("comparison") }.should be_true

      # accepts a valid duration field with comparison
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ sla }}",
        "fields": {
          "sla": { "type": "duration", "filters": ["comparison"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # rejects the interval capability on a duration field
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "sla": { "type": "duration", "filters": ["interval"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "sla" && e.message.includes?("interval") && e.message.includes?("duration") }.should be_true

      # `currency` is money-specific. `interval` and `membership` are
      # rejected on money because money has no range or container semantics.
      # accepts a money field with comparison + currency
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ price }}",
        "fields": {
          "price": { "type": "money", "filters": ["comparison", "currency"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # accepts a money field with the currency capability alone
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ price }}",
        "fields": {
          "price": { "type": "money", "filters": ["currency"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # rejects the currency capability on a string field
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "name": { "type": "string", "filters": ["currency"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "name" && e.message.includes?("currency") }.should be_true

      # rejects the currency capability on an integer field
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "age": { "type": "integer", "filters": ["currency"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "age" && e.message.includes?("currency") }.should be_true

      # rejects the currency capability on a period field
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "tenure": { "type": "period", "filters": ["currency"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "tenure" && e.message.includes?("currency") }.should be_true

      # rejects the interval capability on a money field
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "price": { "type": "money", "filters": ["interval"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "price" && e.message.includes?("interval") }.should be_true

      # `membership` is accepted on arrays and rejected on dictionaries
      # and scalar fields.
      # accepts the membership capability on an array field
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ tags }}",
        "fields": {
          "tags": { "type": "array", "items": { "type": "string" }, "filters": ["membership"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.should be_empty

      # rejects the membership capability on a dictionary field
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "props": { "type": "dictionary", "values": { "type": "string" }, "filters": ["membership"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "props" && e.message.includes?("membership") }.should be_true

      # rejects the membership capability on a scalar field
      defn = DoctypeDefinition.from_json(%({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "name": { "type": "string", "filters": ["membership"] }
        }
      }))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "name" && e.message.includes?("membership") }.should be_true
    end
  end

  # ── search ────────────────────────────────────────────────────────

  describe "search validation" do
    it "accepts the reserved display_name variable alongside a real field" do
      # The write path binds the document's display label for the reserved
      # variable, so a search template may reference it without the field
      # existing (B-115).
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ display_name }} {{ code }}",
        "fields": {
          "code": { "type": "string" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    it "rejects an unknown root variable that is not the reserved one" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ display_name }} {{ unknown }}",
        "fields": {
          "code": { "type": "string" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("search") && e.message.includes?("unknown") }.should be_true
    end
  end

  # ── tagged fields in shared templates ────────────────────────────────

  describe "tagged fields in shared templates" do
    it "rejects a tagged field referenced by the search template" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ name }} {{ salary }}",
        "fields": {
          "name":   { "type": "string" },
          "salary": { "type": "money", "tags": ["payroll"] }
        }
      })
      errors = Validation.validate(DoctypeDefinition.from_json(json))
      errors.size.should eq(1)
      errors.first.code.should eq("schema")
      errors.first.message.should contain("search template must not reference the tagged field 'salary'")
      errors.first.message.should contain("payroll")
    end

    it "rejects a tagged field referenced by the display_name template" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "display_name": "{{ name }} {{ salary }}",
        "fields": {
          "name":   { "type": "string" },
          "salary": { "type": "money", "tags": ["payroll"] }
        }
      })
      errors = Validation.validate(DoctypeDefinition.from_json(json))
      errors.any? { |e| e.message.includes?("display_name template must not reference the tagged field 'salary'") }.should be_true
    end

    it "rejects a nested tagged field through its path or its parent" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ profile.grade }} {{ profile }}",
        "fields": {
          "profile": {
            "type": "object",
            "properties": {
              "bio":   { "type": "string" },
              "grade": { "type": "string", "tags": ["personal"] }
            }
          }
        }
      })
      errors = Validation.validate(DoctypeDefinition.from_json(json))
      messages = errors.map(&.message)
      messages.any?(&.includes?("search template must not reference the tagged field 'profile.grade'")).should be_true
      messages.any?(&.includes?("search template must not reference the tagged field 'profile'")).should be_true
    end

    it "rejects a tagged ancestor of a nested path" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "display_name": "{{ profile.bio }}",
        "fields": {
          "profile": {
            "type": "object",
            "tags": ["personal"],
            "properties": {
              "bio": { "type": "string" }
            }
          }
        }
      })
      errors = Validation.validate(DoctypeDefinition.from_json(json))
      errors.any? { |e| e.message.includes?("display_name template must not reference the tagged field 'profile.bio'") }.should be_true
    end

    it "rejects a tagged field reached through the reserved content variable" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ content.salary }}",
        "fields": {
          "name":   { "type": "string" },
          "salary": { "type": "money", "tags": ["payroll"] }
        }
      })
      errors = Validation.validate(DoctypeDefinition.from_json(json))
      errors.any? { |e| e.message.includes?("search template must not reference the tagged field 'salary'") }.should be_true
    end

    it "rejects the bare content object when the doctype declares tagged fields" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "display_name": "{{ content }}",
        "fields": {
          "name":   { "type": "string" },
          "salary": { "type": "money", "tags": ["payroll"] }
        }
      })
      errors = Validation.validate(DoctypeDefinition.from_json(json))
      errors.any? { |e| e.message.includes?("display_name template must not reference the reserved content object") }.should be_true
    end

    it "accepts untagged templates beside tagged fields" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ name }}",
        "display_name": "{{ name }}",
        "fields": {
          "name":   { "type": "string" },
          "salary": { "type": "money", "tags": ["payroll"] }
        }
      })
      Validation.validate(DoctypeDefinition.from_json(json)).should be_empty
    end

    it "accepts an untagged nested path when a sibling field is tagged" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "display_name": "{{ profile.bio }}",
        "fields": {
          "profile": {
            "type": "object",
            "properties": {
              "bio":   { "type": "string" },
              "grade": { "type": "string", "tags": ["personal"] }
            }
          }
        }
      })
      Validation.validate(DoctypeDefinition.from_json(json)).should be_empty
    end

    it "accepts a content path to an untagged field when another field is tagged" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ content.name }}",
        "fields": {
          "name":   { "type": "string" },
          "salary": { "type": "money", "tags": ["payroll"] }
        }
      })
      Validation.validate(DoctypeDefinition.from_json(json)).should be_empty
    end

    it "rejects a tagged field referenced only in an if condition" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{% if salary > 100000 %}high{% else %}low{% endif %}",
        "fields": {
          "name":   { "type": "string" },
          "salary": { "type": "money", "tags": ["payroll"] }
        }
      })
      errors = Validation.validate(DoctypeDefinition.from_json(json))
      errors.any? { |e| e.message.includes?("search template must not reference the tagged field 'salary'") }.should be_true
    end

    it "rejects a tagged field copied by assignment into an untagged variable" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "display_name": "{% set label = salary %}{{ label }}",
        "fields": {
          "label":  { "type": "string" },
          "salary": { "type": "money", "tags": ["payroll"] }
        }
      })
      errors = Validation.validate(DoctypeDefinition.from_json(json))
      errors.any? { |e| e.message.includes?("display_name template must not reference the tagged field 'salary'") }.should be_true
    end

    it "rejects a shared template whose tag dependencies cannot be checked" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{% include 'other' %}",
        "fields": {
          "name": { "type": "string" }
        }
      })
      errors = Validation.validate(DoctypeDefinition.from_json(json))
      errors.any? { |e| e.message.includes?("search: Cannot check the dependencies of the 'include' tag") }.should be_true
    end

    it "accepts a loop variable as a local in a supported template" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{% for item in items if item.active %}{{ item.name }}{% endfor %}",
        "fields": {
          "items": {
            "type": "array",
            "items": {
              "type": "object",
              "properties": {
                "name": { "type": "string" },
                "active": { "type": "boolean" }
              }
            }
          }
        }
      })
      Validation.validate(DoctypeDefinition.from_json(json)).should be_empty
    end

    it "accepts assignment and with locals in shared templates" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{% set label = name %}{{ label }}",
        "display_name": "{% with x = name %}{{ x }}{% endwith %}",
        "fields": {
          "name": { "type": "string" }
        }
      })
      Validation.validate(DoctypeDefinition.from_json(json)).should be_empty
    end

    it "accepts non-tagged tag conditions and assignments beside tagged fields" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{% if status == 'active' %}{{ name }}{% else %}{{ label }}{% endif %}",
        "display_name": "{% set label = name %}{{ label }}",
        "fields": {
          "name":   { "type": "string" },
          "label":  { "type": "string" },
          "status": { "type": "string" },
          "salary": { "type": "money", "tags": ["payroll"] }
        }
      })
      Validation.validate(DoctypeDefinition.from_json(json)).should be_empty
    end
  end

  # ── display_name ────────────────────────────────────────────────────

  describe "display_name validation" do
    it "accepts a template with existing root field variables" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "display_name": "{{ code }} - {{ status }}",
        "fields": {
          "code":   { "type": "string" },
          "status": { "type": "string" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    it "accepts a template with nested paths whose root segment is a field" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "display_name": "{{ address.city }}",
        "fields": {
          "address": { "type": "object" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    it "accepts a reference-field variable without resolving the target" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "display_name": "{{ owner_id }}",
        "fields": {
          "owner_id": { "type": "reference", "doctype": "iam.Account" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    it "rejects a variable whose root field does not exist" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "display_name": "{{ code }} - {{ unknown }}",
        "fields": {
          "code": { "type": "string" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("display_name") && e.message.includes?("unknown") }.should be_true
    end

    it "rejects a self-reference to the display_name column" do
      # The self-reference would read the value the same write is
      # computing — the validator rejects it at authoring time.
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "display_name": "{{ display_name }} {{ code }}",
        "fields": {
          "code": { "type": "string" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.message == "display_name template must not reference the display_name column" }.should be_true
    end

    # ── sidecar flag ────────────────────────────────────────────────

    it "rejects sidecar with no target field" do
      json = %({
        "doctype": "Comment",
        "domain": "core",
        "sidecar": true,
        "fields": {
          "body": { "type": "longtext" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.code == "schema" && e.message.includes?("field named 'target'") }.should be_true
    end

    it "rejects sidecar whose target field is not a reference" do
      json = %({
        "doctype": "Comment",
        "domain": "core",
        "sidecar": true,
        "fields": {
          "target": { "type": "string", "required": true, "read_only": true },
          "body":   { "type": "longtext" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("'target' field of a sidecar doctype must be of type 'reference'") }.should be_true
    end

    it "rejects sidecar with a nullable target field" do
      json = %({
        "doctype": "Comment",
        "domain": "core",
        "sidecar": true,
        "fields": {
          "target": { "type": "reference", "doctype": "crm.Contact", "read_only": true },
          "body":   { "type": "longtext" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("'target' field of a sidecar doctype must be required") }.should be_true
    end

    it "rejects sidecar whose target field has a default" do
      json = %({
        "doctype": "Comment",
        "domain": "core",
        "sidecar": true,
        "fields": {
          "target": { "type": "reference", "doctype": "crm.Contact", "required": true, "read_only": true, "default": "abc" },
          "body":   { "type": "longtext" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("'target' field of a sidecar doctype must not have a default") }.should be_true
    end

    it "rejects sidecar whose target field is not read_only" do
      json = %({
        "doctype": "Comment",
        "domain": "core",
        "sidecar": true,
        "fields": {
          "target": { "type": "reference", "doctype": "crm.Contact", "required": true },
          "body":   { "type": "longtext" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("'target' field of a sidecar doctype must be read_only") }.should be_true
    end

    it "accepts a sidecar with a target reference plus a non-target author reference" do
      json = %({
        "doctype": "Comment",
        "domain": "core",
        "sidecar": true,
        "search": "{{ body }}",
        "fields": {
          "target": { "type": "reference", "doctype": "crm.Contact", "required": true, "read_only": true },
          "author": { "type": "reference", "doctype": "iam.Account", "read_only": true },
          "body":   { "type": "longtext" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    it "rejects sidecar in a non-core domain" do
      json = %({
        "doctype": "Comment",
        "domain": "crm",
        "sidecar": true,
        "fields": {
          "target": { "type": "reference", "doctype": "crm.Contact", "required": true, "read_only": true },
          "body":   { "type": "longtext" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("sidecar doctypes must live in the 'core' domain") }.should be_true
    end

    it "accepts a valid sidecar in core with a single required read_only target reference" do
      json = %({
        "doctype": "Comment",
        "domain": "core",
        "sidecar": true,
        "search": "{{ body }}",
        "fields": {
          "target": { "type": "reference", "doctype": "crm.Contact", "required": true, "read_only": true },
          "body":   { "type": "longtext" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    it "rejects a sidecar segment colliding with a children key" do
      json = %({
        "doctype": "Contact",
        "domain": "crm",
        "children": {
          "notes": { "doctype": "Note" }
        },
        "sidecars": {
          "notes": { "doctype": "core.Note" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("sidecar segment 'notes' collides") }.should be_true
    end

    it "rejects a sidecar segment containing uppercase" do
      json = %({
        "doctype": "Contact",
        "domain": "crm",
        "sidecars": {
          "Comments": { "doctype": "core.Comment" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("sidecar segment 'Comments' is not a valid identifier") }.should be_true
    end

    it "accepts a sidecar entry whose column is omitted (defaults to target)" do
      json = %({
        "doctype": "Contact",
        "domain": "crm",
        "search": "{{ name }}",
        "fields": { "name": { "type": "string" } },
        "sidecars": {
          "comments": { "doctype": "core.Comment" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    # ── Compute keys on non-data fields (B-274) ──────────────────────

    it "rejects compute on a field that is not a data field" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "price": { "type": "money", "compute": "price" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "price" && e.message.includes?("'compute' applies only to a data field") }.should be_true
    end

    it "rejects compute_when without compute on a field that is not a data field" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "fields": {
          "name":  { "type": "string" },
          "price": { "type": "money", "compute_when": ["name"] }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "price" && e.message.includes?("'compute_when' applies only to a data field") }.should be_true
    end

    it "accepts compute and compute_when on a data field" do
      json = %({
        "doctype": "WorkOrder",
        "domain": "production",
        "search": "{{ name }}",
        "fields": {
          "name":  { "type": "string" },
          "total": { "type": "data", "compute": "total", "compute_when": ["name"] }
        },
        "script": "local export = {}\\nfunction export.compute_total(ctx) return 0 end\\nreturn export"
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.should be_empty
    end

    it "keeps the secret-specific message for compute on a secret field" do
      # A `secret` field cannot ride a search template (the corpus would
      # stage the plaintext), so this aggregate root declares neither
      # template: the run carries the secret compute error plus the B-296
      # gate error.
      json = %({
        "doctype": "Vault",
        "domain": "secretpage",
        "aggregate_root": true,
        "fields": {
          "cred": { "type": "secret", "mode": "hash", "compute": "return 1" }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.size.should eq(2)
      secret_error = errors.find! { |e| e.field == "cred" }
      secret_error.message.should eq("secret field cannot declare compute/compute_when")
      errors.any?(&.message.includes?("neither a display_name nor a search template")).should be_true
    end
  end

  # ── sidecar surface field ─────────────────────────────────────────

  describe "surface validation" do
    it "accepts a valid lowercase surface on a sidecar doctype" do
      json = %({
        "doctype": "Comment",
        "domain": "core",
        "sidecar": true,
        "surface": "comment",
        "search": "{{ body }}",
        "fields": {
          "target": { "type": "reference", "doctype": "crm.Contact", "required": true, "read_only": true },
          "body":   { "type": "longtext", "required": true }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      Validation.validate(defn).should be_empty
    end

    it "rejects a surface that is not a lowercase identifier" do
      json = %({
        "doctype": "Comment",
        "domain": "core",
        "sidecar": true,
        "surface": "Comment Thread",
        "fields": {
          "target": { "type": "reference", "doctype": "crm.Contact", "required": true, "read_only": true },
          "body":   { "type": "longtext", "required": true }
        }
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("surface 'Comment Thread' is not a valid lowercase identifier") }.should be_true
    end

    it "rejects a surface on a doctype that is not a sidecar" do
      json = %({
        "doctype": "Contact",
        "domain": "crm",
        "surface": "comment"
      })
      defn = DoctypeDefinition.from_json(json)
      errors = Validation.validate(defn)
      errors.any? { |e| e.message.includes?("surface is only meaningful on a sidecar doctype") }.should be_true
    end
  end

  # ── reference target qualification (F02-01) ──────────────────────

  describe "reference target qualification" do
    it "validates reference target qualification" do
      # rejects a bare reference target
      defn = DoctypeDefinition.from_json(ref_target_defn_json(%({"brand": {"type": "reference", "doctype": "Brand"}})))
      errors = Validation.validate(defn)
      errors.size.should eq(1)
      error = errors.first
      error.field.should eq("brand")
      error.code.should eq("schema")
      error.message.should contain("bare reference target 'Brand'")
      error.message.should contain("qualified '{domain}.{Doctype}'")
      error.message.should contain("identity.Person")

      # accepts a qualified reference target
      defn = DoctypeDefinition.from_json(ref_target_defn_json(%({"brand": {"type": "reference", "doctype": "shop.Brand"}})))
      errors = Validation.validate(defn)
      errors.should be_empty

      # accepts a polymorphic reference (no doctype declared)
      defn = DoctypeDefinition.from_json(ref_target_defn_json(%({"target": {"type": "reference", "dangling": true}})))
      errors = Validation.validate(defn)
      errors.should be_empty

      # rejects a bare target nested in array items
      defn = DoctypeDefinition.from_json(ref_target_defn_json(%({"payrolls": {"type": "array", "items": {"type": "reference", "doctype": "Payroll"}}})))
      errors = Validation.validate(defn)
      errors.size.should eq(1)
      error = errors.first
      error.field.should eq("payrolls.items")
      error.message.should contain("bare reference target 'Payroll'")

      # rejects a bare target nested in object properties
      defn = DoctypeDefinition.from_json(ref_target_defn_json(%({"meta": {"type": "object", "properties": {"owner": {"type": "reference", "doctype": "Owner"}}}})))
      errors = Validation.validate(defn)
      errors.size.should eq(1)
      error = errors.first
      error.field.should eq("meta.owner")

      # rejects a bare target nested in dictionary values
      defn = DoctypeDefinition.from_json(ref_target_defn_json(%({"ext": {"type": "dictionary", "values": {"type": "reference", "doctype": "Extra"}}})))
      errors = Validation.validate(defn)
      errors.size.should eq(1)
      error = errors.first
      error.field.should eq("ext.values")

      # rejects an implicit reference (doctype without type) with a bare target
      defn = DoctypeDefinition.from_json(ref_target_defn_json(%({"brand": {"doctype": "Brand"}})))
      errors = Validation.validate(defn)
      errors.any? { |e| e.field == "brand" && e.message.includes?("bare reference target 'Brand'") }.should be_true
    end
  end
end
