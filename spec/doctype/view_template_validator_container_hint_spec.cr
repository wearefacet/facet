# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "json"
require "../../src/doctype"
require "../../src/mutation/client"
require "../spec_helper"

# F10-N8 — the container-binding hint must never name a node the gate
# refuses. An `input` node on an `object` or `dictionary` field is a
# container binding the validator rejects, so the hint points at the
# fallback form (omit the template) instead of an `input` node.
private def container_hint_definition
  Facet::Doctype::DoctypeDefinition.from_json(%({
    "doctype": "HintWidget",
    "domain": "test-domain",
    "schema_version": 1,
    "fields": {
      "config": {"type": "object", "properties": {"enabled": {"type": "boolean"}}},
      "metadata": {"type": "dictionary", "values": {"type": "string"}}
    }
  }))
end

module Facet::Doctype
  describe ViewTemplateValidator do
    it "points container hints at the fallback form and keeps the object wrapper repair (F10-N8)" do
      # points the object and dictionary container hints at the fallback form, never an input node (F10-N8)
      {"config" => "object", "metadata" => "dictionary"}.each do |field, type_name|
        template = JSON.parse(%({
          "type": "col",
          "children": [
            { "type": "input", "field": "#{field}" }
          ]
        }))
        issues = ViewTemplateValidator.validate(template, container_hint_definition)
        issues.size.should eq(1), "#{type_name}: expected one issue"
        issues.first.severity.should eq(:error), type_name
        message = issues.first.message
        message.should contain("type '#{type_name}'"), type_name
        message.should contain("omit the template"), type_name
        message.should contain("fallback form"), type_name
        # The old hint named the exact node the gate refuses.
        message.should_not contain("'input' node for"), type_name
        message.should_not contain("schema-checked JSON editor"), type_name
      end

      # keeps the object wrapper repair in the object hint (F10-N8)
      template = JSON.parse(%({
        "type": "col",
        "children": [
          { "type": "input", "field": "config" }
        ]
      }))
      issues = ViewTemplateValidator.validate(template, container_hint_definition)
      issues.first.message.should contain("'object' wrapper node")
    end
  end
end
