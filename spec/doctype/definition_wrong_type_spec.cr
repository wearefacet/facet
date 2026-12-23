# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Specs for the wrong-type contract on the definition grammar: every
# scalar key answers 422 (`DefinitionError`) when it carries the wrong
# JSON type — never a raised cast (`TypeCastError`), which the
# create/update services do not rescue, so it surfaced as an HTTP 500
# (the B-12 class). One inline case per guarded key.

require "spec"
require "json"
require "../../src/doctype"

module Facet::Doctype
  describe "definition grammar wrong-type contract" do
    # ── FieldDefinition scalars ──────────────────────────────────────

    it "rejects wrong-type keys and normalizes empty strings" do
      # rejects wrong-type field boolean scalars
      # rejects a non-boolean required
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "string", "required": 42}))
      end
      ex.message.should contain("'required' must be a boolean (got number)")

      # rejects a non-boolean unique
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "string", "unique": "yes"}))
      end
      ex.message.should contain("'unique' must be a boolean (got string)")

      # rejects a non-boolean collection
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "string", "collection": 1}))
      end
      ex.message.should contain("'collection' must be a boolean (got number)")

      # rejects a non-boolean write_only
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "string", "write_only": "x"}))
      end
      ex.message.should contain("'write_only' must be a boolean (got string)")

      # rejects a non-boolean read_only
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "string", "read_only": 0}))
      end
      ex.message.should contain("'read_only' must be a boolean (got number)")

      # rejects a non-boolean dangling
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "reference", "dangling": "x"}))
      end
      ex.message.should contain("'dangling' must be a boolean (got string)")

      # rejects a non-boolean owned
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "reference", "owned": "x"}))
      end
      ex.message.should contain("'owned' must be a boolean (got string)")

      # accepts a legitimate false for required (the Crystal truthiness trap)
      fd = FieldDefinition.from_json(%({"type": "string", "required": false}))
      fd.required.should be_false

      # rejects wrong-type field integer scalars
      # rejects a non-integer min
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "integer", "min": "5"}))
      end
      ex.message.should contain("'min' must be an integer (got string)")

      # rejects a non-integer max
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "integer", "max": []}))
      end
      ex.message.should contain("'max' must be an integer (got array)")

      # rejects a non-integer ttl_seconds
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "secret", "mode": "token", "ttl_seconds": "x"}))
      end
      ex.message.should contain("'ttl_seconds' must be an integer (got string)")

      # rejects wrong-type field string arrays
      # rejects a non-array compute_when
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "data", "compute": "f", "compute_when": "x"}))
      end
      ex.message.should contain("'compute_when' must be an array of strings (got string)")

      # rejects a non-string entry inside compute_when
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "data", "compute": "f", "compute_when": [42]}))
      end
      ex.message.should contain("'compute_when' must contain only strings (got number)")

      # rejects a non-array accept
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "file", "accept": 42}))
      end
      ex.message.should contain("'accept' must be an array of strings (got number)")

      # rejects a non-array tags
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "string", "tags": {}}))
      end
      ex.message.should contain("'tags' must be an array of strings (got object)")

      # rejects a non-string entry inside tags
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "string", "tags": [42]}))
      end
      ex.message.should contain("'tags' must contain only strings (got number)")

      # rejects a non-object filter
      ex = expect_raises(DefinitionError) do
        FieldDefinition.from_json(%({"type": "reference", "doctype": "x.Thing", "filter": []}))
      end
      ex.message.should contain("'filter' must be an object (got array)")

      # ── ActionDefinition / ActionArgDefinition ───────────────────────

      # rejects wrong-type action strings
      # rejects a non-string event_name
      ex = expect_raises(DefinitionError) do
        ActionDefinition.from_json(JSON.parse(%({"event_name": 42})), "action 'a'")
      end
      ex.message.should contain("'event_name' must be a string (got number)")

      # rejects a non-string action description
      ex = expect_raises(DefinitionError) do
        ActionDefinition.from_json(JSON.parse(%({"description": 42})), "action 'a'")
      end
      ex.message.should contain("'description' must be a string (got number)")

      # rejects wrong-type action arg booleans
      # rejects a non-boolean arg required
      ex = expect_raises(DefinitionError) do
        ActionDefinition.from_json(JSON.parse(%({"args": {"n": {"type": "string", "required": "x"}}})), "action 'a'")
      end
      ex.message.should contain("'required' must be a boolean (got string)")

      # rejects a non-boolean arg collection
      ex = expect_raises(DefinitionError) do
        ActionDefinition.from_json(JSON.parse(%({"args": {"n": {"type": "string", "collection": 42}}})), "action 'a'")
      end
      ex.message.should contain("'collection' must be a boolean (got number)")

      # rejects wrong-type action arg string arrays
      # rejects a non-array arg values
      ex = expect_raises(DefinitionError) do
        ActionDefinition.from_json(JSON.parse(%({"args": {"n": {"type": "enum", "values": 42}}})), "action 'a'")
      end
      ex.message.should contain("'values' must be an array of strings (got number)")

      # rejects a non-string entry inside arg values
      ex = expect_raises(DefinitionError) do
        ActionDefinition.from_json(JSON.parse(%({"args": {"n": {"type": "enum", "values": [42]}}})), "action 'a'")
      end
      ex.message.should contain("'values' must contain only strings (got number)")

      # rejects a non-integer arg min
      ex = expect_raises(DefinitionError) do
        ActionDefinition.from_json(JSON.parse(%({"args": {"n": {"type": "integer", "min": "x"}}})), "action 'a'")
      end
      ex.message.should contain("'min' must be an integer (got string)")

      # rejects a non-string arg doctype
      ex = expect_raises(DefinitionError) do
        ActionDefinition.from_json(JSON.parse(%({"args": {"n": {"type": "reference", "doctype": 42}}})), "action 'a'")
      end
      ex.message.should contain("'doctype' must be a string (got number)")

      # ── ChildrenDefinition ───────────────────────────────────────────

      # rejects a non-string child doctype
      ex = expect_raises(DefinitionError) do
        ChildrenDefinition.from_json(JSON.parse(%({"doctype": 42})), "child 'c'")
      end
      ex.message.should contain("'doctype' must be a string (got number)")

      # rejects a non-boolean child collection
      ex = expect_raises(DefinitionError) do
        ChildrenDefinition.from_json(JSON.parse(%({"doctype": "Thing", "collection": "x"})), "child 'c'")
      end
      ex.message.should contain("'collection' must be a boolean (got string)")

      # rejects a non-string child description
      ex = expect_raises(DefinitionError) do
        ChildrenDefinition.from_json(JSON.parse(%({"doctype": "Thing", "description": 42})), "child 'c'")
      end
      ex.message.should contain("'description' must be a string (got number)")

      # ── NamedScope ───────────────────────────────────────────────────

      # rejects a non-string scope description
      ex = expect_raises(DefinitionError) do
        NamedScope.from_json("s", JSON.parse(%({"description": 42})))
      end
      ex.message.should contain("'description' must be a string (got number)")

      # ── SidecarRef ───────────────────────────────────────────────────

      # rejects a non-string sidecar doctype
      ex = expect_raises(DefinitionError) do
        SidecarRef.from_json(JSON.parse(%({"doctype": 42})), "sidecar 's'")
      end
      ex.message.should contain("'doctype' must be a string (got number)")

      # rejects a non-string sidecar column
      ex = expect_raises(DefinitionError) do
        SidecarRef.from_json(JSON.parse(%({"doctype": "core.Comment", "column": 42})), "sidecar 's'")
      end
      ex.message.should contain("'column' must be a string (got number)")

      # rejects a non-integer sidecar order
      ex = expect_raises(DefinitionError) do
        SidecarRef.from_json(JSON.parse(%({"doctype": "core.Comment", "order": "x"})), "sidecar 's'")
      end
      ex.message.should contain("'order' must be an integer (got string)")

      # rejects a non-string sidecar label
      ex = expect_raises(DefinitionError) do
        SidecarRef.from_json(JSON.parse(%({"doctype": "core.Comment", "label": 42})), "sidecar 's'")
      end
      ex.message.should contain("'label' must be a string (got number)")

      # ── Empty string is an absent string (newly covered keys) ────────

      # normalizes an empty action event_name and description to nil
      a = ActionDefinition.from_json(JSON.parse(%({"event_name": "", "description": ""})), "action 'a'")
      a.event_name.should be_nil
      a.description.should be_nil

      # normalizes an empty arg doctype to nil
      a = ActionDefinition.from_json(JSON.parse(%({"args": {"n": {"type": "reference", "doctype": ""}}})), "action 'a'")
      a.args["n"].doctype.should be_nil

      # normalizes an empty child description to nil
      c = ChildrenDefinition.from_json(JSON.parse(%({"doctype": "Thing", "description": ""})), "child 'c'")
      c.description.should be_nil

      # normalizes an empty scope description to nil
      scope = NamedScope.from_json("s", JSON.parse(%({"description": ""})))
      scope.description.should be_nil

      # normalizes an empty sidecar column to the target default and an empty label to nil
      side = SidecarRef.from_json(JSON.parse(%({"doctype": "core.Comment", "column": "", "label": ""})), "sidecar 's'")
      side.column.should eq("target")
      side.label.should be_nil
    end
  end
end
