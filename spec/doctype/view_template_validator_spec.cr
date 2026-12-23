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
    # ── Trivial inputs and node-level structure ───────────────────────

    it "checks trivial and node-level structure cases" do
      # returns no issues for nil (the template field is optional)
      ViewTemplateValidator.validate(nil).should eq([] of ViewTemplateValidator::Issue)

      # returns no issues for a valid tree
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "tabs",
        "tabs": [
          { "type": "tab", "label": "Identity", "children": [
            { "type": "section", "label": "Name", "children": [
              { "type": "field", "label": "Full name", "value": "$full_name" },
              { "type": "capsule", "value": "$status" }
            ]}
          ]}
        ]
      }))).should eq([] of ViewTemplateValidator::Issue)

      # errors on a node that is not an object
      ViewTemplateValidator.validate(JSON.parse(%([1, 2]))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template", "template node at 'template' is not an object"),
      ])

      # errors on a node without a type discriminator
      ViewTemplateValidator.validate(JSON.parse(%({"label": "no type"}))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.type", "template node at 'template' has no 'type' discriminator (received keys: label)"),
      ])

      # names an empty node in the discriminator error
      ViewTemplateValidator.validate(JSON.parse(%({}))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.type", "template node at 'template' has no 'type' discriminator (the node is empty)"),
      ])

      # errors on an unknown node type
      ViewTemplateValidator.validate(JSON.parse(%({"type": "marquee", "value": "x"}))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template", "unknown template node type 'marquee' — the frontend renders nothing for it"),
      ])

      # errors on an input node missing its field binding
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-text", "label": "Broken" }
        ]
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.children.0.field", "'input-text' node is missing required 'field'"),
      ])

      # errors on a col without children
      ViewTemplateValidator.validate(JSON.parse(%({"type": "col"}))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.children", "'col' node is missing required 'children'"),
      ])

      # accepts a markdown node bound to a field
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "section",
        "label": "Body",
        "children": [
          { "type": "markdown", "field": "description" }
        ]
      }))).should eq([] of ViewTemplateValidator::Issue)

      # errors on a markdown node missing its field binding
      ViewTemplateValidator.validate(JSON.parse(%({"type": "markdown"}))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.field", "'markdown' node is missing required 'field'"),
      ])

      # errors on a required string property of the wrong shape
      ViewTemplateValidator.validate(JSON.parse(%({"type": "title", "value": 42}))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.value", "'title' node property 'value' must be a non-empty string"),
      ])
    end

    # ── Recursion ─────────────────────────────────────────────────────

    it "walks nested template branches" do
      # walks nested children and reports deep paths
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "grid",
        "layout": "1 1",
        "children": [
          { "type": "col", "children": [
            { "type": "if", "field": "status", "children": [
              { "type": "label" }
            ]}
          ]}
        ]
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.children.0.children.0.children.0.value", "'label' node is missing required 'value'"),
      ])

      # walks the else branch of an if node
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "if",
        "field": "active",
        "children": [{ "type": "label", "value": "yes" }],
        "else": [{ "type": "capsule" }]
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.else.0.value", "'capsule' node is missing required 'value'"),
      ])

      # walks optional field children
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "field",
        "label": "Email",
        "value": "$email",
        "children": [{ "type": "email", "href": "$email" }]
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.children.0.label", "'email' node is missing required 'label'"),
      ])
    end

    # ── Tabs ──────────────────────────────────────────────────────────

    it "checks tabs and array layouts" do
      # errors on a tab entry missing a label (layout: missing-label)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "tabs",
        "tabs": [{ "type": "tab", "children": [] }]
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.tabs.0.label", "tab entry is missing a 'label'"),
      ])

      # errors on a non-array tabs property (layout: non-array)
      ViewTemplateValidator.validate(JSON.parse(%({"type": "tabs", "tabs": "main"}))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.tabs", "'tabs' node property 'tabs' must be an array"),
      ])

      # warns on an unknown array layout value (layout: unknown)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "array", "field": "tags", "layout": "grid",
        "children": [{ "type": "label", "value": "$value" }]
      }))).should eq([
        ViewTemplateValidator::Issue.new(:warning, "template.layout", "array node layout must be 'inline' or 'stack'"),
      ])

      # accepts the known array layout values (layout: inline)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "array", "field": "tags", "layout": "inline",
        "children": [{ "type": "label", "value": "$value" }]
      }))).should eq([] of ViewTemplateValidator::Issue)

      # accepts the known array layout values (layout: stack)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "array", "field": "tags", "layout": "stack",
        "children": [{ "type": "label", "value": "$value" }]
      }))).should eq([] of ViewTemplateValidator::Issue)
    end

    # ── input-select options ──────────────────────────────────────────

    it "checks input-select options" do
      # errors on input-select without options
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "input-select", "field": "status", "label": "Status"
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.options", "'input-select' node is missing required 'options'"),
      ])

      # warns on an empty options array
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "input-select", "field": "status", "label": "Status", "options": []
      }))).should eq([
        ViewTemplateValidator::Issue.new(:warning, "template.options", "input-select has an empty 'options' array — the select renders without choices"),
      ])

      # errors on an option entry missing value or label
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "input-select", "field": "status", "label": "Status",
        "options": [{ "value": "open" }, { "value": "closed", "label": "Closed" }]
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.options.0.label", "option entry is missing a 'label' string"),
      ])
    end

    # ── header chips (F10-N10) ────────────────────────────────────────

    it "checks header chips" do
      # errors on a header chip entry that is not a string
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "header", "chips": [{ "field": "status" }]
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.chips.0", "header chip must be a non-empty field key string (for example \"$f_enum\"), not an object or number"),
      ])

      # errors when header chips is not an array
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "header", "chips": "$status"
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.chips", "header 'chips' must be an array of field key strings (for example [\"$f_enum\"])"),
      ])

      # accepts header chips as non-empty strings
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "header", "chips": ["$status", "category"]
      }))).should eq([] of ViewTemplateValidator::Issue)
    end

    # ── relation ──────────────────────────────────────────────────────

    it "checks relation doctype and source requirements" do
      # errors on a relation with a bare doctype (F10-N9)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Lines", "doctype": "SpecLine",
        "source": { "kind": "children", "rel": "spec_lines" }
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.doctype", "relation 'doctype' must be qualified as 'domain.Doctype' — 'SpecLine' renders an empty section (use the full 'domain.Doctype' id)"),
      ])

      # errors on a relation source of unknown kind
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "magic" }
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.source.kind", "relation source 'kind' must be 'children' or 'filter'"),
      ])

      # errors on a children source without rel
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children" }
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.source.rel", "relation source kind 'children' requires a non-empty 'rel'"),
      ])

      # errors on a filter source without field
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "filter" }
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.source.field", "relation source kind 'filter' requires a non-empty 'field'"),
      ])
    end

    describe "relation graph", tags: "db" do
      it "suggests the same-domain qualified doctype for a bare relation doctype" do
        with_db do |db|
          ensure_domain(db, "vtvrel")
          parent = relation_parent_definition
          persist_relation_doctype(db, parent)
          persist_relation_doctype(db, relation_child_definition)

          ViewTemplateValidator.validate(JSON.parse(%({
            "type": "relation", "label": "Lines", "doctype": "OrderLine",
            "source": { "kind": "children", "rel": "lines" }
          })), parent).should eq([
            ViewTemplateValidator::Issue.new(:error, "template.doctype", "relation 'doctype' must be qualified as 'domain.Doctype' — 'OrderLine' renders an empty section (did you mean 'vtvrel.OrderLine'?)"),
          ])
        end
      end

      it "errors when a children relation doctype does not match the child named by source.rel" do
        with_db do |db|
          ensure_domain(db, "vtvrel")
          parent = relation_parent_definition
          persist_relation_doctype(db, parent)
          persist_relation_doctype(db, relation_child_definition)

          ViewTemplateValidator.validate(JSON.parse(%({
            "type": "relation", "label": "Lines", "doctype": "vtvrel.Other",
            "source": { "kind": "children", "rel": "lines" }
          })), parent).should eq([
            ViewTemplateValidator::Issue.new(:error, "template.doctype", "relation 'doctype' 'vtvrel.Other' does not match the child 'vtvrel.OrderLine' named by source.rel 'lines'"),
          ])
        end
      end

      it "errors when a children relation names no relationship" do
        with_db do |db|
          ensure_domain(db, "vtvrel")
          parent = relation_parent_definition
          persist_relation_doctype(db, parent)
          persist_relation_doctype(db, relation_child_definition)

          ViewTemplateValidator.validate(JSON.parse(%({
            "type": "relation", "label": "Lines", "doctype": "vtvrel.OrderLine",
            "source": { "kind": "children", "rel": "nope" }
          })), parent).should eq([
            ViewTemplateValidator::Issue.new(:error, "template.source.rel", "relation source names no child relationship 'nope' on 'vtvrel.Order'"),
          ])
        end
      end

      it "resolves a children relation through the child's own member_of" do
        with_db do |db|
          ensure_domain(db, "vtvrel")
          parent = relation_parent_definition
          child = relation_child_definition
          persist_relation_doctype(db, parent)
          persist_relation_doctype(db, child)

          ViewTemplateValidator.validate(JSON.parse(%({
            "type": "relation", "label": "Lines", "doctype": "vtvrel.OrderLine",
            "source": { "kind": "children", "rel": "lines" }
          })), child).should eq([] of ViewTemplateValidator::Issue)
        end
      end

      it "warns on a relation column that names no field on the row doctype" do
        with_db do |db|
          ensure_domain(db, "vtvrel")
          parent = relation_parent_definition
          child = relation_child_definition
          persist_relation_doctype(db, parent)
          persist_relation_doctype(db, child)

          ViewTemplateValidator.validate(JSON.parse(%({
            "type": "relation", "label": "Lines", "doctype": "vtvrel.OrderLine",
            "source": { "kind": "children", "rel": "lines" },
            "view": "table",
            "columns": [
              { "key": "sku", "label": "SKU" },
              { "key": "ghost", "label": "Ghost" },
              { "key": "details.qty", "label": "Qty" },
              { "key": "details.nope", "label": "Bad" }
            ]
          })), parent).should eq([
            ViewTemplateValidator::Issue.new(:warning, "template.columns.1.key", "relation column 'ghost' names no field on 'vtvrel.OrderLine' — the cell renders empty"),
          ])
        end
      end
    end

    it "checks relation view and editable columns" do
      # warns on an unknown relation view
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children", "rel": "deals" },
        "view": "carousel"
      }))).should eq([
        ViewTemplateValidator::Issue.new(:warning, "template.view", "relation 'view' must be 'capsule', 'inline', or 'table' — the frontend falls back to capsule"),
      ])

      # warns when a dotted relation column is marked editable
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children", "rel": "deals" },
        "view": "table",
        "columns": [
          { "key": "contact.primary_flag", "label": "Primary", "editable": true },
          { "key": "stage_done", "label": "Done", "editable": true }
        ]
      }))).should eq([
        ViewTemplateValidator::Issue.new(:warning, "template.columns.0.editable", "relation column 'contact.primary_flag' is dotted — 'editable' applies to the row document's own fields only; the toggle does not render for this column"),
      ])
    end

    it "checks relation column object and key errors" do
      # errors on a string relation column (B-114)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children", "rel": "deals" },
        "view": "table",
        "columns": ["stage"]
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.columns.0", "column must be an object with 'key'"),
      ])

      # errors on a relation column without a non-empty key (B-114)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children", "rel": "deals" },
        "view": "table",
        "columns": [
          { "label": "No key" },
          { "key": "", "label": "Empty key" }
        ]
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.columns.0.key", "column is missing a non-empty 'key'"),
        ViewTemplateValidator::Issue.new(:error, "template.columns.1.key", "column is missing a non-empty 'key'"),
      ])
    end

    it "checks valid and duplicate relation columns" do
      # passes a valid relation table through the column checks (B-114)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children", "rel": "deals" },
        "view": "table",
        "columns": [
          { "key": "stage", "label": "Stage" },
          { "key": "contact.name", "label": "Contact" }
        ]
      }))).should eq([] of ViewTemplateValidator::Issue)

      # errors on duplicate relation column keys (F10-M)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "relation", "label": "Deals", "doctype": "crm.Deal",
        "source": { "kind": "children", "rel": "deals" },
        "view": "table",
        "columns": [
          { "key": "stage", "label": "Stage" },
          { "key": "stage", "label": "Stage again" },
          { "key": "stage", "label": "Stage once more" },
          { "key": "owner", "label": "Owner" }
        ]
      }))).should eq([
        ViewTemplateValidator::Issue.new(:error, "template.columns.1.key", "duplicate relation column 'stage' — the renderer collapses duplicates to the first occurrence, so this column never renders"),
        ViewTemplateValidator::Issue.new(:error, "template.columns.2.key", "duplicate relation column 'stage' — the renderer collapses duplicates to the first occurrence, so this column never renders"),
      ])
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

    it "accepts valid definition-aware binding cases" do
      # accepts a form bound to defined fields (object wrapper, bare sub-fields, input-list)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-text", "field": "title", "label": "Title" },
          { "type": "input-list", "field": "tags", "label": "Tags" },
          { "type": "object", "field": "config", "children": [
            { "type": "input-toggle", "field": "enabled", "label": "Enabled" },
            { "type": "input-text", "field": "version", "label": "Version" }
          ]}
        ]
      })), binding_definition).should be_empty

      # accepts an auto input node bound to scalar fields (label optional, derives)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input", "field": "title" },
          { "type": "input", "field": "status", "label": "Status", "helper": "Workflow state" }
        ]
      })), binding_definition).should be_empty

      # accepts an auto input node bound to a reference-item array (F10-N1)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input", "field": "owners" },
          { "type": "input", "field": "watchers" }
        ]
      })), binding_definition).should be_empty

      # accepts the date and range input nodes bound to their field types
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input-date", "field": "due_date", "label": "Due date" },
          { "type": "input-period", "field": "window", "label": "Window" },
          { "type": "input-dateperiod", "field": "days", "label": "Days" }
        ]
      })), binding_definition).should be_empty

      # warns on input bindings inside a scalar-array scope instead of erroring
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "array", "field": "tags", "children": [
          { "type": "label", "value": "$value" }
        ]
      })), binding_definition).should be_empty

      # accepts `$key` and `$value` inside a dict over a free-form object (F10-07)
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "dict", "field": "config", "children": [
          { "type": "field", "label": "Key", "value": "$key" },
          { "type": "field", "label": "Value", "value": "$value" }
        ]
      })), binding_definition).should be_empty

      # accepts an if node over any resolvable field type
      ViewTemplateValidator.validate(JSON.parse(%({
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
      })), binding_definition).should be_empty

      # accepts bare input bindings inside an object wrapper and array item scope
      ViewTemplateValidator.validate(JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "object", "field": "config", "children": [
            { "type": "input-text", "field": "version", "label": "Version" }
          ]},
          { "type": "array", "field": "members", "children": [
            { "type": "input-text", "field": "name", "label": "Name" }
          ]}
        ]
      })), binding_definition).should be_empty
    end

    # ── Auto `input` node ─────────────────────────────────────────────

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

    describe "action nodes with a persisted definition", tags: "db" do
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
    end

    describe "action nodes" do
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
