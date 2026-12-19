# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "json"
require "../../src/doctype"
require "../../src/mutation/client"
require "../spec_helper"

# A Widget-shaped definition: a nested
# object field, array fields (string / integer items / object items), a
# dictionary and a computed field.
private def binding_definition
  Facet::Doctype::DoctypeDefinition.from_json(%({
    "doctype": "Widget",
    "domain": "test-domain",
    "schema_version": 1,
    "fields": {
      "title": {"type": "string", "required": true},
      "priority": {"type": "integer"},
      "status": {"type": "enum", "values": [{"key": "draft"}, {"key": "active"}]},
      "due_date": {"type": "date"},
      "window": {"type": "period"},
      "days": {"type": "dateperiod"},
      "owner_id": {"type": "reference", "doctype": "iam.Account"},
      "cost": {"type": "money"},
      "description": {"type": "longtext"},
      "is_remote": {"type": "boolean"},
      "tags": {"type": "array", "items": {"type": "string"}},
      "scores": {"type": "array", "items": {"type": "integer"}},
      "owners": {"type": "array", "items": {"type": "reference", "doctype": "iam.Account"}},
      "watchers": {"type": "array", "items": {"doctype": "iam.Account"}},
      "members": {"type": "array", "items": {"type": "object", "properties": {
        "name": {"type": "string"}
      }}},
      "config": {"type": "object", "properties": {
        "enabled": {"type": "boolean"},
        "version": {"type": "string"}
      }},
      "metadata": {"type": "dictionary", "values": {"type": "string"}},
      "computed": {"type": "data", "compute": "build"},
      "manual": {"type": "file"},
      "website": {"type": "url"},
      "readonly_note": {"type": "string", "read_only": true}
    }
  }))
end

# An Order / OrderLine composition pair: `Order` declares a `lines`
# children relationship, `OrderLine` declares `member_of: Order` back and
# carries a nested `details` object. The child re-declares `lines` so a
# template authored on it can list its siblings through its own `member_of`.
private def relation_parent_definition
  Facet::Doctype::DoctypeDefinition.from_json(%({
    "doctype": "Order",
    "domain": "vtvrel",
    "schema_version": 1,
    "aggregate_root": true,
    "fields": {"name": {"type": "string"}},
    "children": {"lines": {"doctype": "OrderLine", "collection": true}}
  }))
end

private def relation_child_definition
  Facet::Doctype::DoctypeDefinition.from_json(%({
    "doctype": "OrderLine",
    "domain": "vtvrel",
    "schema_version": 1,
    "aggregate_root": false,
    "member_of": "Order",
    "fields": {
      "sku": {"type": "string"},
      "details": {"type": "object", "properties": {"qty": {"type": "integer"}}}
    },
    "children": {"lines": {"doctype": "OrderLine", "collection": true}}
  }))
end

# Persists a definition as its `core.DocType` projection so the walk can
# resolve it through `Doctype::DefinitionStore`.
private def persist_relation_doctype(db : DB::Connection, defn : Facet::Doctype::DoctypeDefinition) : Nil
  doc_id = defn.qualified_name
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: doc_id,
    content: defn.to_json,
    actioner_id: "system:test",
  )
  Facet::Doctype::DefinitionStore.invalidate(doc_id)
end

module Facet::Doctype
  describe ViewTemplateValidator do
    # ── Trivial inputs ────────────────────────────────────────────────

    it "returns no issues for nil (the template field is optional)" do
      ViewTemplateValidator.validate(nil).should be_empty
    end

    it "returns no issues for a valid tree" do
      template = JSON.parse(%({
        "type": "tabs",
        "tabs": [
          { "type": "tab", "label": "Identity", "children": [
            { "type": "section", "label": "Name", "children": [
              { "type": "field", "label": "Full name", "value": "$full_name" },
              { "type": "capsule", "value": "$status" }
            ]}
          ]}
        ]
      }))
      ViewTemplateValidator.validate(template).should be_empty
    end

    # ── Node-level structure ──────────────────────────────────────────

    it "errors on a node that is not an object" do
      issues = ViewTemplateValidator.validate(JSON.parse(%([1, 2])))
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
    end

    it "errors on a node without a type discriminator" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({"label": "no type"})))
      issues.first.severity.should eq(:error)
      issues.first.path.should eq("template.type")
      # The message names the keys the node actually carried — a truncated
      # or mis-shaped payload is diagnosable from the error alone.
      issues.first.message.should contain("received keys: label")
    end

    it "names an empty node in the discriminator error" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({})))
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("the node is empty")
    end

    it "errors on an unknown node type" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({"type": "marquee", "value": "x"})))
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("unknown template node type 'marquee'")
    end

    it "errors on an input node missing its field binding" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-text", "label": "Broken" }
        ]
      })))
      field_issues = issues.select { |i| i.path == "template.children.0.field" }
      field_issues.size.should eq(1)
      field_issues.first.severity.should eq(:error)
      field_issues.first.message.should contain("'input-text' node is missing required 'field'")
    end

    it "errors on a col without children" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({"type": "col"})))
      issues.size.should eq(1)
      issues.first.path.should eq("template.children")
    end

    it "accepts a markdown node bound to a field" do
      template = JSON.parse(%({
        "type": "section",
        "label": "Body",
        "children": [
          { "type": "markdown", "field": "description" }
        ]
      }))
      ViewTemplateValidator.validate(template).should be_empty
    end

    it "errors on a markdown node missing its field binding" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({"type": "markdown"})))
      issues.size.should eq(1)
      issues.first.path.should eq("template.field")
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("'markdown' node is missing required 'field'")
    end

    it "errors on a required string property of the wrong shape" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({"type": "title", "value": 42})))
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("'value' must be a non-empty string")
    end

    # ── Recursion ─────────────────────────────────────────────────────

    it "walks nested children and reports deep paths" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "grid",
        "layout": "1 1",
        "children": [
          { "type": "col", "children": [
            { "type": "if", "field": "status", "children": [
              { "type": "label" }
            ]}
          ]}
        ]
      })))
      issues.size.should eq(1)
      issues.first.path.should eq("template.children.0.children.0.children.0.value")
      issues.first.severity.should eq(:error)
    end

    it "walks the else branch of an if node" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "if",
        "field": "active",
        "children": [{ "type": "label", "value": "yes" }],
        "else": [{ "type": "capsule" }]
      })))
      issues.size.should eq(1)
      issues.first.path.should eq("template.else.0.value")
    end

    it "walks optional field children" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "field",
        "label": "Email",
        "value": "$email",
        "children": [{ "type": "email", "href": "$email" }]
      })))
      issues.size.should eq(1)
      issues.first.path.should eq("template.children.0.label")
    end

    # ── Tabs ──────────────────────────────────────────────────────────

    it "errors on a tab entry missing a label" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "tabs",
        "tabs": [{ "type": "tab", "children": [] }]
      })))
      issues.size.should eq(1)
      issues.first.path.should eq("template.tabs.0.label")
    end

    it "errors on a non-array tabs property" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({"type": "tabs", "tabs": "main"})))
      issues.size.should eq(1)
      issues.first.message.should contain("'tabs' must be an array")
    end

    it "warns on an unknown array layout value" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "array", "field": "tags", "layout": "grid",
        "children": [{ "type": "label", "value": "$value" }]
      })))
      issues.size.should eq(1)
      issues.first.severity.should eq(:warning)
      issues.first.path.should eq("template.layout")
    end

    it "accepts the known array layout values" do
      {"inline", "stack"}.each do |layout|
        issues = ViewTemplateValidator.validate(JSON.parse(%({
          "type": "array", "field": "tags", "layout": "#{layout}",
          "children": [{ "type": "label", "value": "$value" }]
        })))
        issues.select(&.severity.==(:error)).empty?.should be_true
        issues.map(&.path).should_not contain("template.layout")
      end
    end

    # ── input-select options ──────────────────────────────────────────

    it "errors on input-select without options" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "input-select", "field": "status", "label": "Status"
      })))
      issues.map(&.path).should contain("template.options")
    end

    it "warns on an empty options array" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "input-select", "field": "status", "label": "Status", "options": []
      })))
      issues.size.should eq(1)
      issues.first.severity.should eq(:warning)
    end

    it "errors on an option entry missing value or label" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "input-select", "field": "status", "label": "Status",
        "options": [{ "value": "open" }, { "value": "closed", "label": "Closed" }]
      })))
      issues.size.should eq(1)
      issues.first.path.should eq("template.options.0.label")
    end

    # ── header chips (F10-N10) ────────────────────────────────────────

    it "errors on a header chip entry that is not a string" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "header", "chips": [{ "field": "status" }]
      })))
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.path.should eq("template.chips.0")
      issues.first.message.should contain("non-empty field key string")
    end

    it "errors when header chips is not an array" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "header", "chips": "$status"
      })))
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.path.should eq("template.chips")
    end

    it "accepts header chips as non-empty strings" do
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "header", "chips": ["$status", "category"]
      }))).should be_empty
    end

    # ── relation ──────────────────────────────────────────────────────

    it "errors on a relation with a bare doctype (F10-N9)" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Lines", "doctype": "SpecLine",
        "source": { "kind": "children", "rel": "spec_lines" }
      })))
      rel_issues = issues.select { |i| i.path == "template.doctype" }
      rel_issues.size.should eq(1)
      rel_issues.first.severity.should eq(:error)
      rel_issues.first.message.should contain("must be qualified as 'domain.Doctype'")
      rel_issues.first.message.should contain("SpecLine")
    end

    it "suggests the same-domain qualified doctype for a bare relation doctype" do
      with_db do |db|
        ensure_domain(db, "vtvrel")
        parent = relation_parent_definition
        persist_relation_doctype(db, parent)
        persist_relation_doctype(db, relation_child_definition)

        issues = ViewTemplateValidator.validate(JSON.parse(%({
          "type": "relation", "label": "Lines", "doctype": "OrderLine",
          "source": { "kind": "children", "rel": "lines" }
        })), parent)
        issue = issues.find! { |i| i.path == "template.doctype" }
        issue.severity.should eq(:error)
        issue.message.should contain("did you mean 'vtvrel.OrderLine'?")
      end
    end

    it "errors when a children relation doctype does not match the child named by source.rel" do
      with_db do |db|
        ensure_domain(db, "vtvrel")
        parent = relation_parent_definition
        persist_relation_doctype(db, parent)
        persist_relation_doctype(db, relation_child_definition)

        issues = ViewTemplateValidator.validate(JSON.parse(%({
          "type": "relation", "label": "Lines", "doctype": "vtvrel.Other",
          "source": { "kind": "children", "rel": "lines" }
        })), parent)
        issue = issues.find! { |i| i.path == "template.doctype" }
        issue.severity.should eq(:error)
        issue.message.should contain("does not match the child 'vtvrel.OrderLine'")
      end
    end

    it "errors on a relation source of unknown kind" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "magic" }
      })))
      issues.size.should eq(1)
      issues.first.path.should eq("template.source.kind")
    end

    it "errors on a children source without rel" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children" }
      })))
      issues.first.path.should eq("template.source.rel")
    end

    it "errors on a filter source without field" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "filter" }
      })))
      issues.first.path.should eq("template.source.field")
    end

    it "warns on an unknown relation view" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children", "rel": "deals" },
        "view": "carousel"
      })))
      issues.size.should eq(1)
      issues.first.severity.should eq(:warning)
      issues.first.path.should eq("template.view")
    end

    it "warns when a dotted relation column is marked editable" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children", "rel": "deals" },
        "view": "table",
        "columns": [
          { "key": "contact.primary_flag", "label": "Primary", "editable": true },
          { "key": "stage_done", "label": "Done", "editable": true }
        ]
      })))
      issues.size.should eq(1)
      issues.first.severity.should eq(:warning)
      issues.first.path.should eq("template.columns.0.editable")
    end

    it "errors on a string relation column (B-114)" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children", "rel": "deals" },
        "view": "table",
        "columns": ["stage"]
      })))
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.path.should eq("template.columns.0")
      issues.first.message.should eq("column must be an object with 'key'")
    end

    it "errors on a relation column without a non-empty key (B-114)" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children", "rel": "deals" },
        "view": "table",
        "columns": [
          { "label": "No key" },
          { "key": "", "label": "Empty key" }
        ]
      })))
      issues.size.should eq(2)
      issues.all?(&.severity.==(:error)).should be_true
      issues[0].path.should eq("template.columns.0.key")
      issues[1].path.should eq("template.columns.1.key")
    end

    it "passes a valid relation table through the column checks (B-114)" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children", "rel": "deals" },
        "view": "table",
        "columns": [
          { "key": "stage", "label": "Stage" },
          { "key": "contact.name", "label": "Contact" }
        ]
      })))
      issues.size.should eq(0)
    end

    it "errors on duplicate relation column keys (F10-M)" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children", "rel": "deals" },
        "view": "table",
        "columns": [
          { "key": "stage", "label": "Stage" },
          { "key": "stage", "label": "Stage again" },
          { "key": "stage", "label": "Stage once more" },
          { "key": "owner", "label": "Owner" }
        ]
      })))
      issues.size.should eq(2)
      issues.all?(&.severity.==(:error)).should be_true
      issues[0].path.should eq("template.columns.1.key")
      issues[0].message.should contain("duplicate relation column 'stage'")
      issues[0].message.should contain("never renders")
      issues[1].path.should eq("template.columns.2.key")
    end

    # ── errors helper ─────────────────────────────────────────────────

    it ".errors keeps only :error issues" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-text", "label": "Broken" },
          { "type": "marquee", "value": "x" }
        ]
      })))
      errors = ViewTemplateValidator.errors(issues)
      errors.size.should eq(2)
      errors.map(&.path).should eq(["template.children.0.field", "template.children.1"])
    end

    # ── Definition-aware binding checks ───────────────────────────

    it "accepts a form bound to defined fields (object wrapper, bare sub-fields, input-list)" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-text", "field": "title", "label": "Title" },
          { "type": "input-list", "field": "tags", "label": "Tags" },
          { "type": "object", "field": "config", "children": [
            { "type": "input-toggle", "field": "enabled", "label": "Enabled" },
            { "type": "input-text", "field": "version", "label": "Version" }
          ]}
        ]
      }))
      ViewTemplateValidator.validate(template, binding_definition).should be_empty
    end

    # ── Auto `input` node ─────────────────────────────────────────────

    it "accepts an auto input node bound to scalar fields (label optional, derives)" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input", "field": "title" },
          { "type": "input", "field": "status", "label": "Status", "helper": "Workflow state" }
        ]
      }))
      ViewTemplateValidator.validate(template, binding_definition).should be_empty
    end

    it "errors on an auto input node missing its field binding" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({"type": "input"})))
      issues.size.should eq(1)
      issues.first.path.should eq("template.field")
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("'input' node is missing required 'field'")
    end

    it "errors on an auto input node with a dotted binding" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input", "field": "config.enabled" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("dotted field paths are not supported")
    end

    it "errors on an auto input node bound to an unknown field" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input", "field": "nope" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("not a defined field")
    end

    it "errors on an auto input node bound to each container type" do
      {"tags" => "array", "config" => "object", "metadata" => "dictionary", "computed" => "data"}.each do |field, type_name|
        template = JSON.parse(%({
          "type": "col",
          "children": [
            { "type": "input", "field": "#{field}" }
          ]
        }))
        issues = ViewTemplateValidator.validate(template, binding_definition)
        issues.size.should eq(1), "#{type_name}: expected one issue"
        issues.first.severity.should eq(:error), "#{type_name}: expected an error"
        issues.first.message.should contain("'input' node cannot bind '#{field}'"), type_name
      end
    end

    it "warns on any input node bound to a read_only field" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input", "field": "readonly_note", "label": "Note" },
          { "type": "input-text", "field": "readonly_note", "label": "Note" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(2)
      issues.all?(&.severity.==(:warning)).should be_true
      issues.map(&.message).join(' ').should contain("read_only")
    end

    it "errors on a dotted input binding (the config.enabled authoring bug)" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-toggle", "field": "config.enabled", "label": "Enabled" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.path.should eq("template.children.0.field")
      issues.first.message.should contain("dotted field paths are not supported")
    end

    it "errors on an input bound to an unknown field" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-text", "field": "nope", "label": "Nope" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("not a defined field")
    end

    it "errors on a scalar input bound to an array field (the tags authoring bug)" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-text", "field": "tags", "label": "Tags" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("'input-list'")
    end

    it "errors on a scalar input bound to a computed (data) field" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-text", "field": "computed", "label": "Computed" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("read-only")
    end

    it "warns on an input/field-type affinity mismatch with a suggestion" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-toggle", "field": "status", "label": "Status" },
          { "type": "input-money", "field": "title", "label": "Title" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(2)
      issues.all?(&.severity.==(:warning)).should be_true
      # Suggestions point at the auto node first; the specialized node names
      # the control the override forces.
      issues.map(&.message).join(' ').should contain("use 'input' — it renders 'input-select' for this field type")
      issues.map(&.message).join(' ').should contain("use 'input' — it renders 'input-text' for this field type")
    end

    it "errors on input-list bound to an array of references (F10-06)" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-list", "field": "owners", "label": "Owners" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("items are 'reference'")
      issues.first.message.should contain("use an 'input' node")
    end

    it "accepts an auto input node bound to a reference-item array (F10-N1)" do
      # The one container the auto `input` node binds: the node carries
      # the field's collection shape and renders the reference list
      # editor. Both item spellings qualify — an explicit `reference`
      # type and a bare `doctype` (an implicit reference).
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input", "field": "owners" },
          { "type": "input", "field": "watchers" }
        ]
      }))
      ViewTemplateValidator.validate(template, binding_definition).should be_empty
    end

    it "errors on an input-reference node bound to a reference-item array (F10-N1)" do
      # The specialized node keeps the container rejection — the auto
      # `input` node is the binding for this shape.
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-reference", "field": "owners", "label": "Owners" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("'input-reference' node cannot bind 'owners'")
    end

    it "errors on a scalar input bound to a reference-item array and names the input repair (F10-N1)" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-text", "field": "owners", "label": "Owners" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("use an 'input' node — it renders the reference picker list")
    end

    it "errors on an auto input node bound to a plain string array (input-list stays the node)" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input", "field": "tags" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:error)
      issues.first.message.should contain("use an 'input-list' node for string arrays")
    end

    it "covers a reference-item array through the auto input binding (the /check field-coverage path)" do
      # The Doctype::Check coverage warning reads `covered_fields`; the
      # auto `input` binding must count, or the warning stays
      # unsatisfiable for a reference-item array.
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input", "field": "owners" }
        ]
      }))
      ViewTemplateValidator.covered_fields(template, binding_definition).should contain("owners")
    end

    it "warns on input-list bound to a non-array or to object-item arrays" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-list", "field": "title", "label": "Title as list" },
          { "type": "input-list", "field": "scores", "label": "Scores" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(2)
      issues.all?(&.severity.==(:warning)).should be_true
    end

    # ── Date / range inputs ──────────────────────────────────────

    it "accepts the date and range input nodes bound to their field types" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-date", "field": "due_date", "label": "Due date" },
          { "type": "input-period", "field": "window", "label": "Window" },
          { "type": "input-dateperiod", "field": "days", "label": "Days" }
        ]
      }))
      ViewTemplateValidator.validate(template, binding_definition).should be_empty
    end

    it "errors on the date and range input nodes missing their label" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-date", "field": "due_date" },
          { "type": "input-period", "field": "window" },
          { "type": "input-dateperiod", "field": "days" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(3)
      issues.all?(&.severity.==(:error)).should be_true
    end

    it "warns on input-datetime bound to a date field (the picker cannot save YYYY-MM-DD)" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-datetime", "field": "due_date", "label": "Due date" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:warning)
      issues.first.message.should contain("it renders 'input-date' for this field type")
    end

    it "warns on range inputs bound to the wrong range or scalar types" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-period", "field": "days", "label": "Period over dateperiod" },
          { "type": "input-dateperiod", "field": "window", "label": "Dateperiod over period" },
          { "type": "input-date", "field": "computed", "label": "Date over computed" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      # The computed binding is a container/computed `:error`; the two range
      # mismatches are affinity `:warning`s.
      issues.size.should eq(3)
      warnings = issues.select(&.severity.==(:warning))
      warnings.map(&.message).join(' ').should contain("it renders 'input-dateperiod' for this field type")
      warnings.map(&.message).join(' ').should contain("it renders 'input-period' for this field type")
    end

    it "warns on input bindings inside a scalar-array scope instead of erroring" do
      # Inside an array node the scope shifts to the (scalar) items —
      # bindings there cannot be validated and must stay unchecked.
      template = JSON.parse(%({
        "type": "array", "field": "tags", "children": [
          { "type": "label", "value": "$value" }
        ]
      }))
      ViewTemplateValidator.validate(template, binding_definition).should be_empty
    end

    it "types `$value` inside a scalar array so a child input dispatches on the item type (F10-07)" do
      # `scores` is an array of integer. A `$value` binding carries the item
      # schema, so an `input-toggle` on it is the same affinity mismatch as
      # an `input-toggle` on a plain integer field — the scope is typed, not
      # an unknown free-for-all.
      template = JSON.parse(%({
        "type": "array", "field": "scores", "children": [
          { "type": "input-toggle", "field": "value", "label": "Score" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:warning)
      issues.first.message.should contain("binds 'value' of type 'integer'")
      issues.first.message.should contain("use 'input' — it renders 'input-text' for this field type")
    end

    it "types `$value` inside a dict over a dictionary field (F10-07)" do
      # `metadata` is a dictionary whose values are strings. A child
      # `input-toggle` on `$value` must hit the same affinity warning a
      # `input-toggle` on a plain string field hits.
      template = JSON.parse(%({
        "type": "dict", "field": "metadata", "children": [
          { "type": "field", "label": "Key", "value": "$key" },
          { "type": "input-toggle", "field": "value", "label": "Value" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:warning)
      issues.first.message.should contain("use 'input' — it renders 'input-text' for this field type")
    end

    it "accepts `$key` and `$value` inside a dict over a free-form object (F10-07)" do
      # An object with no declared `properties` has no value shape, so the
      # entry value stays untyped and a binding on it is not provably wrong.
      template = JSON.parse(%({
        "type": "dict", "field": "config", "children": [
          { "type": "field", "label": "Key", "value": "$key" },
          { "type": "field", "label": "Value", "value": "$value" }
        ]
      }))
      ViewTemplateValidator.validate(template, binding_definition).should be_empty
    end

    it "accepts an if node over any resolvable field type" do
      # `if` tests truthiness or equality — it does not iterate, so any
      # field type (boolean, array, object) is a legitimate conditional.
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "if", "field": "is_remote", "children": [
            { "type": "label", "value": "on" }
          ]},
          { "type": "if", "field": "tags", "children": [
            { "type": "label", "value": "some" }
          ]},
          { "type": "if", "field": "config", "children": [
            { "type": "label", "value": "set" }
          ]}
        ]
      }))
      ViewTemplateValidator.validate(template, binding_definition).should be_empty
    end

    it "accepts bare input bindings inside an object wrapper and array item scope" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "object", "field": "config", "children": [
            { "type": "input-text", "field": "version", "label": "Version" }
          ]},
          { "type": "array", "field": "members", "children": [
            { "type": "input-text", "field": "name", "label": "Name" }
          ]}
        ]
      }))
      ViewTemplateValidator.validate(template, binding_definition).should be_empty
    end

    it "warns on object/array/dict/if wrappers targeting unknown fields" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "object", "field": "nope", "children": [
            { "type": "input-text", "field": "version", "label": "Version" }
          ]},
          { "type": "array", "field": "missing", "children": [
            { "type": "label", "value": "$value" }
          ]},
          { "type": "dict", "field": "absent", "children": [
            { "type": "label", "value": "$key" }
          ]},
          { "type": "if", "field": "ghost", "children": [
            { "type": "label", "value": "x" }
          ]}
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      # The four unresolved wrapper targets. The dict branch's `$key` is the
      # synthetic dict entry key, so it is not flagged.
      issues.map(&.path).should eq([
        "template.children.0.field",
        "template.children.1.field",
        "template.children.2.field",
        "template.children.3.field",
      ])
      issues.all?(&.severity.==(:warning)).should be_true
    end

    it "warns on wrappers targeting the wrong shape (object over scalar, array over object)" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "object", "field": "title", "children": [
            { "type": "label", "value": "$x" }
          ]},
          { "type": "array", "field": "config", "children": [
            { "type": "label", "value": "$x" }
          ]},
          { "type": "dict", "field": "status", "children": [
            { "type": "label", "value": "$key" }
          ]}
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      wrapper_issues = issues.select { |i| i.message.includes?("wrapper adds no usable scope") }
      wrapper_issues.size.should eq(3)
      wrapper_issues.all?(&.severity.==(:warning)).should be_true
    end

    it "does not flag dotted bindings without a definition (structural-only call)" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-toggle", "field": "config.enabled", "label": "Enabled" }
        ]
      }))
      ViewTemplateValidator.validate(template).should be_empty
    end

    it "warns on a link node interpolating a file field into href" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "link", "href": "$manual", "label": "Open the manual" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:warning)
      issues.first.path.should eq("template.children.0.href")
      issues.first.message.should contain("artifact id, not a URL")
      issues.first.message.should contain("image-artifact")
    end

    it "warns on an image node interpolating a file field into src" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "image", "src": "$manual", "alt": "Manual cover" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:warning)
      issues.first.path.should eq("template.children.0.src")
    end

    it "warns on an email node interpolating a file field into href" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "email", "href": "$manual", "label": "Email" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:warning)
      issues.first.path.should eq("template.children.0.href")
    end

    it "warns once when a url prop interpolates several file fields" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "link", "href": "/files/$manual/$website", "label": "Docs" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, binding_definition)
      issues.size.should eq(1)
      issues.first.message.should contain("'manual'")
    end

    it "accepts a link interpolating a url field" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "link", "href": "$website", "label": "Website" }
        ]
      }))
      ViewTemplateValidator.validate(template, binding_definition).should be_empty
    end

    it "does not flag url interpolations without a definition (structural-only call)" do
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "link", "href": "$manual", "label": "Open the manual" },
          { "type": "image", "src": "$manual", "alt": "Manual cover" }
        ]
      }))
      ViewTemplateValidator.validate(template).should be_empty
    end

    it "resolves dotted scope targets through nested object properties" do
      template = JSON.parse(%({
        "type": "object", "field": "config", "children": [
          { "type": "label", "value": "$version" }
        ]
      }))
      ViewTemplateValidator.validate(template, binding_definition).should be_empty
    end

    # ── Interpolation bindings (F10-03) ───────────────────────────────

    it "warns on a markdown node bound to an unknown field" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "markdown", "field": "ghost"
      })), binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:warning)
      issues.first.path.should eq("template.field")
      issues.first.message.should contain("'ghost'")
    end

    it "warns on a field node value interpolating an unknown field" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "field", "label": "Missing", "value": "$absent"
      })), binding_definition)
      issues.size.should eq(1)
      issues.first.severity.should eq(:warning)
      issues.first.path.should eq("template.value")
      issues.first.message.should contain("'absent'")
    end

    it "warns on a header title and subtitle referencing unknown fields" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "header", "title": "$ghost", "subtitle": "Owner: $missing"
      })), binding_definition)
      issues.size.should eq(2)
      issues.all?(&.severity.==(:warning)).should be_true
      issues.map(&.path).should eq(["template.title", "template.subtitle"])
    end

    it "accepts an interpolation token that resolves at the scope" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "col", "children": [
          { "type": "markdown", "field": "description" },
          { "type": "field", "label": "Status", "value": "$status" }
        ]
      })), binding_definition)
      issues.should be_empty
    end

    it "does not flag interpolation bindings without a definition (structural-only call)" do
      issues = ViewTemplateValidator.validate(JSON.parse(%({
        "type": "markdown", "field": "ghost"
      })))
      issues.should be_empty
    end

    # ── Relation target + column bindings (F10-03) ────────────────────

    it "errors when a children relation names no relationship" do
      with_db do |db|
        ensure_domain(db, "vtvrel")
        parent = relation_parent_definition
        persist_relation_doctype(db, parent)
        persist_relation_doctype(db, relation_child_definition)

        issues = ViewTemplateValidator.validate(JSON.parse(%({
          "type": "relation", "label": "Lines", "doctype": "vtvrel.OrderLine",
          "source": { "kind": "children", "rel": "nope" }
        })), parent)
        rel_issues = issues.select { |i| i.path == "template.source.rel" }
        rel_issues.size.should eq(1)
        rel_issues.first.severity.should eq(:error)
        rel_issues.first.message.should contain("'nope'")
      end
    end

    it "resolves a children relation through the child's own member_of" do
      with_db do |db|
        ensure_domain(db, "vtvrel")
        persist_relation_doctype(db, relation_parent_definition)
        persist_relation_doctype(db, relation_child_definition)

        # The same template authored on the child lists its siblings — the
        # parent's `children` entry resolves through the child's member_of.
        issues = ViewTemplateValidator.validate(JSON.parse(%({
          "type": "relation", "label": "Lines", "doctype": "vtvrel.OrderLine",
          "source": { "kind": "children", "rel": "lines" }
        })), relation_child_definition)
        issues.should be_empty
      end
    end

    it "warns on a relation column that names no field on the row doctype" do
      with_db do |db|
        ensure_domain(db, "vtvrel")
        parent = relation_parent_definition
        persist_relation_doctype(db, parent)
        persist_relation_doctype(db, relation_child_definition)

        issues = ViewTemplateValidator.validate(JSON.parse(%({
          "type": "relation", "label": "Lines", "doctype": "vtvrel.OrderLine",
          "source": { "kind": "children", "rel": "lines" },
          "view": "table",
          "columns": [
            { "key": "sku", "label": "SKU" },
            { "key": "ghost", "label": "Ghost" },
            { "key": "details.qty", "label": "Qty" },
            { "key": "details.nope", "label": "Bad" }
          ]
        })), parent)
        key_warnings = issues.select { |i| i.severity == :warning && i.path.ends_with?(".key") }
        # `ghost` is absent; `details.nope` is dotted and left to the renderer
        # (its head may be a reference or an object), so it is not flagged.
        key_warnings.map(&.message).should eq([
          "relation column 'ghost' names no field on 'vtvrel.OrderLine' — the cell renders empty",
        ])
      end
    end

    describe "action nodes" do
      it "accepts an action node that names a declared action" do
        with_db do |db|
          ensure_domain(db, "vtvact")
          defn = Facet::Doctype::DoctypeDefinition.from_json(%({
            "doctype": "Ticket",
            "domain": "vtvact",
            "schema_version": 1,
            "fields": {"title": {"type": "string"}, "status": {"type": "string"}},
            "actions": {"close": {}}
          }))
          persist_relation_doctype(db, defn)

          issues = ViewTemplateValidator.validate(JSON.parse(%({
            "type": "action", "action": "close", "label": "Close"
          })), defn)
          issues.select(&.severity.==(:error)).should be_empty
        end
      end

      it "errors on an action node that names an undeclared action" do
        with_db do |db|
          ensure_domain(db, "vtvact")
          defn = Facet::Doctype::DoctypeDefinition.from_json(%({
            "doctype": "Ticket",
            "domain": "vtvact",
            "schema_version": 1,
            "fields": {"title": {"type": "string"}},
            "actions": {"close": {}}
          }))
          persist_relation_doctype(db, defn)

          issues = ViewTemplateValidator.validate(JSON.parse(%({
            "type": "action", "action": "nope", "label": "Nope"
          })), defn)
          action_issues = issues.select { |i| i.path == "template.action" }
          action_issues.size.should eq(1)
          action_issues.first.severity.should eq(:error)
          action_issues.first.message.should contain("'nope' which is not a declared action")
        end
      end

      it "warns on an unknown variant and accepts the three known ones" do
        {"primary", "secondary", "danger"}.each do |v|
          issues = ViewTemplateValidator.validate(JSON.parse(%({
            "type": "action", "action": "close", "label": "Close", "variant": "#{v}"
          })))
          issues.map(&.path).should_not contain("template.variant")
        end

        issues = ViewTemplateValidator.validate(JSON.parse(%({
          "type": "action", "action": "close", "label": "Close", "variant": "fancy"
        })))
        warn = issues.find! { |i| i.path == "template.variant" }
        warn.severity.should eq(:warning)
      end

      it "errors when the action node lacks its action or label" do
        issues = ViewTemplateValidator.validate(JSON.parse(%({ "type": "action" })))
        paths = issues.select(&.severity.==(:error)).map(&.path)
        paths.should contain("template.action")
        paths.should contain("template.label")
      end
    end
  end
end
