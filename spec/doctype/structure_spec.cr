# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/doctype"

# Helper: build a `DoctypeDefinition` from a JSON string. The doctype /
# domain / schema_version are structurally irrelevant to `Structure.equal?`
# (only fields, children, actions are compared), so defaults are fine.
private def structure_defn(json : String) : Facet::Doctype::DoctypeDefinition
  Facet::Doctype::DoctypeDefinition.from_json(json)
end

module Facet::Doctype
  describe Structure do
    # ── Non-structural edits: equal ────────────────────────────────────

    it "checks non-structural and identical publish equality cases" do
      # treats an operators change as non-structural
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string", "filters": ["comparison"]}}}))
      Structure.equal?(live, draft).should be_true

      # treats title / description / default / tags / compute edits as non-structural
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string"}}}))
      draft = structure_defn(%({
        "doctype": "T", "domain": "d", "schema_version": 1,
        "fields": {"name": {"type": "string", "title": "Name", "description": "n", "default": "x", "tags": ["a"], "compute": "fn"}}
      }))
      Structure.equal?(live, draft).should be_true

      # treats enum label / color edits as non-structural (keys unchanged)
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"status": {"type": "enum", "values": [{"key": "a", "label": "A", "color": "#111"}]}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"status": {"type": "enum", "values": [{"key": "a", "label": "Alpha", "color": "#222"}]}}}))
      Structure.equal?(live, draft).should be_true

      # treats a reordered field set as identical
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}, "b": {"type": "integer"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"b": {"type": "integer"}, "a": {"type": "string"}}}))
      Structure.equal?(live, draft).should be_true

      # recurses into array `items` — non-structural edit is equal
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"tags": {"type": "array", "items": {"type": "string"}}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"tags": {"type": "array", "items": {"type": "string", "title": "Tag"}}}}))
      Structure.equal?(live, draft).should be_true

      # recurses into object `properties` — non-structural edit is equal
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"addr": {"type": "object", "properties": {"city": {"type": "string"}}}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"addr": {"type": "object", "properties": {"city": {"type": "string", "title": "City"}}}}}))
      Structure.equal?(live, draft).should be_true

      # treats identical children / actions as equal regardless of field presentation noise
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string"}}, "actions": {"go": {}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string", "filters": ["equality"]}}, "actions": {"go": {}}}))
      Structure.equal?(live, draft).should be_true

      # equal? is true when fields, children structure, member_of, and actions are identical
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}}, "children": {"events": {"doctype": "Event"}}, "member_of": "Company", "actions": {"go": {}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string", "title": "A"}}, "children": {"events": {"doctype": "Event", "description": "d"}}, "member_of": "Company", "actions": {"go": {}}}))
      Structure.equal?(live, draft).should be_true
      # flags scalar and field-map structural edits
      # flags a type change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "integer"}}}))
      Structure.equal?(live, draft).should be_false

      # flags a required change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string", "required": true}}}))
      Structure.equal?(live, draft).should be_false

      # flags a unique change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string", "unique": true}}}))
      Structure.equal?(live, draft).should be_false

      # flags a min / max change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"age": {"type": "integer", "min": 0, "max": 100}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"age": {"type": "integer", "min": 0, "max": 200}}}))
      Structure.equal?(live, draft).should be_false

      # flags a pattern change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"code": {"type": "string", "pattern": "^[a-z]+$"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"code": {"type": "string", "pattern": "^[A-Z]+$"}}}))
      Structure.equal?(live, draft).should be_false

      # flags a pattern_flags change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"code": {"type": "string", "pattern": "x", "pattern_flags": "i"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"code": {"type": "string", "pattern": "x", "pattern_flags": "m"}}}))
      Structure.equal?(live, draft).should be_false

      # flags an added field
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}, "b": {"type": "integer"}}}))
      Structure.equal?(live, draft).should be_false

      # flags a removed field
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}, "b": {"type": "integer"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}}}))
      Structure.equal?(live, draft).should be_false
      # flags enum and reference structural edits
      # flags an enum key change (renaming a key)
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"status": {"type": "enum", "values": [{"key": "a"}]}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"status": {"type": "enum", "values": [{"key": "b"}]}}}))
      Structure.equal?(live, draft).should be_false

      # flags an enum key count change (adding a value)
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"status": {"type": "enum", "values": [{"key": "a"}]}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"status": {"type": "enum", "values": [{"key": "a"}, {"key": "b"}]}}}))
      Structure.equal?(live, draft).should be_false

      # flags a reference doctype target change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"ref": {"type": "reference", "doctype": "hr.Employee"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"ref": {"type": "reference", "doctype": "hr.Contractor"}}}))
      Structure.equal?(live, draft).should be_false

      # flags an owned change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"ref": {"type": "reference", "doctype": "hr.Employee", "owned": false}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"ref": {"type": "reference", "doctype": "hr.Employee", "owned": true}}}))
      Structure.equal?(live, draft).should be_false

      # flags a collection change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"ref": {"type": "reference", "doctype": "hr.Employee", "collection": false}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"ref": {"type": "reference", "doctype": "hr.Employee", "collection": true}}}))
      Structure.equal?(live, draft).should be_false

      # flags a replicate config change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string", "replicate": {"via": "ref_id", "field": "full_name"}}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string", "replicate": {"via": "ref_id", "field": "last_name"}}}}))
      Structure.equal?(live, draft).should be_false

      # flags an on_source_delete change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string", "replicate": {"via": "ref_id", "field": "full_name"}, "on_source_delete": "keep"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string", "replicate": {"via": "ref_id", "field": "full_name"}, "on_source_delete": "unset"}}}))
      Structure.equal?(live, draft).should be_false

      # flags a reference filter change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"ref": {"type": "reference", "doctype": "hr.Employee", "filter": {"status_eq": "active"}}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"ref": {"type": "reference", "doctype": "hr.Employee", "filter": {"status_eq": "inactive"}}}}))
      Structure.equal?(live, draft).should be_false
      # recurses into array `items` — structural edit is different
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"tags": {"type": "array", "items": {"type": "string"}}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"tags": {"type": "array", "items": {"type": "integer"}}}}))
      Structure.equal?(live, draft).should be_false

      # recurses into object `properties` — structural edit is different
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"addr": {"type": "object", "properties": {"city": {"type": "string"}}}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"addr": {"type": "object", "properties": {"city": {"type": "string", "required": true}}}}}))
      Structure.equal?(live, draft).should be_false

      # checks dictionary value structural equality and diff labeling
      # recurses into dictionary `values` — structural edit is different
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"meta": {"type": "dictionary", "values": {"type": "string"}}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"meta": {"type": "dictionary", "values": {"type": "integer"}}}}))
      Structure.equal?(live, draft).should be_false

      # reports a dictionary value type change with the nested path
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"meta": {"type": "dictionary", "values": {"type": "string"}}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"meta": {"type": "dictionary", "values": {"type": "integer"}}}}))
      Structure.data_shape_changes(live, draft).map(&.label).should eq(["field 'meta' dictionary value type string → integer"])
    end

    # ── children / actions ────────────────────────────────────────────

    it "reports structural data-shape changes and publish equality" do
      # flags a children doctype change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}, "children": {"events": {"doctype": "Event"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}, "children": {"events": {"doctype": "Activity"}}}))
      Structure.equal?(live, draft).should be_false

      # reports a field addition as an additive change
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}, "b": {"type": "integer", "required": true}}}))
      changes = Structure.data_shape_changes(live, draft)
      changes.size.should eq(1)
      changes[0].kind.should eq(:field)
      changes[0].label.should eq("field 'b' added")
      changes[0].additive.should be_true
      Structure.data_shape_changes?(live, draft).should be_false
      Structure.data_shape_equal?(live, draft).should be_true

      # treats a nested property addition as additive
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"addr": {"type": "object", "properties": {"city": {"type": "string"}}}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"addr": {"type": "object", "properties": {"city": {"type": "string"}, "zip": {"type": "string", "required": true}}}}}))
      changes = Structure.data_shape_changes(live, draft)
      changes.map(&.label).should eq(["field 'addr' property 'zip' added"])
      changes.all?(&.additive).should be_true

      # treats a new property map on a previously free-form object as additive
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"addr": {"type": "object"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"addr": {"type": "object", "properties": {"city": {"type": "string"}}}}}))
      changes = Structure.data_shape_changes(live, draft)
      changes.map(&.label).should eq(["field 'addr' property 'city' added"])
      changes.all?(&.additive).should be_true

      # treats a pure enum key addition as additive
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"status": {"type": "enum", "values": [{"key": "a"}]}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"status": {"type": "enum", "values": [{"key": "a"}, {"key": "b"}]}}}))
      changes = Structure.data_shape_changes(live, draft)
      changes.map(&.label).should eq(["field 'status' enum keys added"])
      changes.all?(&.additive).should be_true

      # treats a new children entry as additive
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}, "children": {"events": {"doctype": "Event"}}}))
      changes = Structure.data_shape_changes(live, draft)
      changes.map(&.label).should eq(["children: entry 'events' added"])
      changes.map(&.kind).should eq([:children])
      changes.all?(&.additive).should be_true

      # reports no data-shape changes when fields are reordered
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}, "b": {"type": "integer"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"b": {"type": "integer"}, "a": {"type": "string"}}}))
      Structure.data_shape_changes(live, draft).should be_empty

      # reports a field removal as non-additive
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}, "b": {"type": "integer"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}}}))
      changes = Structure.data_shape_changes(live, draft)
      changes.map(&.label).should eq(["field 'b' removed"])
      changes.map(&.additive).should eq([false])
      Structure.data_shape_changes?(live, draft).should be_true

      # reports a type change with the source and target type names
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"x": {"type": "string"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"x": {"type": "integer"}}}))
      Structure.data_shape_changes(live, draft).map(&.label).should eq(["field 'x' type string → integer"])

      # reports required / unique / collection flips as non-additive
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"x": {"type": "string"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"x": {"type": "string", "required": true, "unique": true, "collection": true}}}))
      labels = Structure.data_shape_changes(live, draft).map(&.label)
      labels.should contain("field 'x' required false → true")
      labels.should contain("field 'x' unique false → true")
      labels.should contain("field 'x' collection false → true")

      # reports a min/max/pattern change with the combined label
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"age": {"type": "integer", "min": 0, "max": 100}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"age": {"type": "integer", "min": 0, "max": 200}}}))
      Structure.data_shape_changes(live, draft).map(&.label).should eq(["field 'age' min/max/pattern changed"])

      # reports an enum key removal as non-additive
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"status": {"type": "enum", "values": [{"key": "a"}, {"key": "b"}]}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"status": {"type": "enum", "values": [{"key": "a"}]}}}))
      changes = Structure.data_shape_changes(live, draft)
      changes.map(&.label).should eq(["field 'status' enum keys changed"])
      changes.map(&.additive).should eq([false])

      # reports an enum key reorder as non-additive (not a pure addition)
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"status": {"type": "enum", "values": [{"key": "a"}, {"key": "b"}]}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"status": {"type": "enum", "values": [{"key": "b"}, {"key": "a"}]}}}))
      changes = Structure.data_shape_changes(live, draft)
      changes.map(&.label).should eq(["field 'status' enum keys changed"])
      changes.map(&.additive).should eq([false])

      # reports a reference target change with its own label
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"ref": {"type": "reference", "doctype": "hr.Employee"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"ref": {"type": "reference", "doctype": "hr.Contractor"}}}))
      Structure.data_shape_changes(live, draft).map(&.label).should eq(["field 'ref' reference target hr.Employee → hr.Contractor"])

      # reports owned / on_source_delete / replicate / filter edits with the combined label
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"ref": {"type": "reference", "doctype": "hr.Employee", "owned": true, "on_source_delete": "keep", "replicate": {"via": "ref_id", "field": "full_name"}, "filter": {"status_eq": "active"}}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"ref": {"type": "reference", "doctype": "hr.Employee", "owned": false, "on_source_delete": "unset", "replicate": {"via": "ref_id", "field": "last_name"}, "filter": {"status_eq": "inactive"}}}}))
      changes = Structure.data_shape_changes(live, draft)
      changes.size.should eq(1)
      changes[0].label.should eq("field 'ref' owned / on_source_delete / replicate / filter changed")
      changes[0].additive.should be_false

      # reports a nested property removal and type change with the nested path
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"addr": {"type": "object", "properties": {"city": {"type": "string"}, "zip": {"type": "string"}}}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"addr": {"type": "object", "properties": {"city": {"type": "integer"}}}}}))
      changes = Structure.data_shape_changes(live, draft)
      changes.map(&.label).should eq(["field 'addr' property 'city' type string → integer", "field 'addr' property 'zip' removed"])
      changes.all? { |c| !c.additive }.should be_true

      # reports array items appearing as non-additive
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"tags": {"type": "array"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"tags": {"type": "array", "items": {"type": "integer"}}}}))
      Structure.data_shape_changes(live, draft).map(&.label).should eq(["field 'tags' items changed"])

      # reports a children entry removal and retarget as non-additive
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}, "children": {"events": {"doctype": "Event"}, "logs": {"doctype": "Log"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}, "children": {"events": {"doctype": "Activity"}}}))
      changes = Structure.data_shape_changes(live, draft)
      changes.map(&.label).should eq(["children: entry 'events' changed", "children: entry 'logs' removed"])
      changes.map(&.kind).should eq([:children, :children])
      changes.all? { |c| !c.additive }.should be_true

      # reports a children collection flip as non-additive
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}, "children": {"events": {"doctype": "Event"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}, "children": {"events": {"doctype": "Event", "collection": false}}}))
      Structure.data_shape_changes(live, draft).map(&.label).should eq(["children: entry 'events' changed"])

      # reports a member_of change in both directions as non-additive
      plain = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}}))
      member = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}, "member_of": "Company"}))
      Structure.data_shape_changes(plain, member).map(&.label).should eq(["member_of: none → Company"])
      Structure.data_shape_changes(member, plain).map(&.label).should eq(["member_of: Company → none"])
      Structure.data_shape_changes?(plain, member).should be_true

      # ── Data-shape diff API: ignored edits ─────────────────────────────

      # ignores a children description edit (presentation)
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}, "children": {"events": {"doctype": "Event"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}, "children": {"events": {"doctype": "Event", "description": "Career events"}}}))
      Structure.data_shape_changes(live, draft).should be_empty
      Structure.equal?(live, draft).should be_true

      # ignores search paths and the display_name template (derived surface)
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"name": {"type": "string"}}, "search": "{{ name }}", "display_name": "{{ name }}"}))
      Structure.data_shape_changes(live, draft).should be_empty
      Structure.data_shape_equal?(live, draft).should be_true

      # ── Recomposed publish equality ────────────────────────────────────

      # equal? is false when only an additive field addition exists (publish bumps on any data-shape edit)
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}, "b": {"type": "string"}}}))
      Structure.data_shape_equal?(live, draft).should be_true
      Structure.equal?(live, draft).should be_false

      # equal? is false on a member_of change (now part of the publish gate)
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {}, "member_of": "Company"}))
      Structure.equal?(live, draft).should be_false

      # equal? is false when only actions changed
      live = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}}}))
      draft = structure_defn(%({"doctype": "T", "domain": "d", "schema_version": 1, "fields": {"a": {"type": "string"}}, "actions": {"go": {}}}))
      Structure.equal?(live, draft).should be_false
    end
  end
end
