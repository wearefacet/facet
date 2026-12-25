# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "json"
require "../../src/doctype"
require "../../src/index/naming"

# Builds a minimal aggregate-root definition with caller-chosen fields.
private def identifier_defn_json(fields : String) : String
  %({"doctype": "WorkOrder", "domain": "production", "search": "{{ display_name }}", "fields": #{fields}})
end

module Facet::Doctype
  describe Validation do
    describe "author-controlled identifiers" do
      it "rejects a nested object property name that is not a SQL-safe identifier" do
        # a quote in a nested property name must be refused before any DDL is built
        errors = Validation.validate(DoctypeDefinition.from_json(identifier_defn_json(%({
          "payload": { "type": "object", "properties": { "bad'name": { "type": "string" } } }
        }))))
        errors.any? { |e| e.field == "payload.bad'name" && e.message.includes?("not a valid identifier") }.should be_true

        # a valid snake_case nested name passes
        errors = Validation.validate(DoctypeDefinition.from_json(identifier_defn_json(%({
          "payload": { "type": "object", "properties": { "postal_code": { "type": "string" } } }
        }))))
        errors.should be_empty
      end

      it "rejects invalid identifiers inside array items and dictionary values" do
        # array of object with a crafted property name
        errors = Validation.validate(DoctypeDefinition.from_json(identifier_defn_json(%({
          "lines": { "type": "array", "items": { "type": "object", "properties": { "x'; DROP": { "type": "string" } } } }
        }))))
        errors.any? { |e| e.message.includes?("not a valid identifier") }.should be_true

        # dictionary of object with a crafted property name
        errors = Validation.validate(DoctypeDefinition.from_json(identifier_defn_json(%({
          "attrs": { "type": "dictionary", "values": { "type": "object", "properties": { "bad name": { "type": "string" } } } }
        }))))
        errors.any? { |e| e.message.includes?("not a valid identifier") }.should be_true

        # valid nested names in both containers pass
        errors = Validation.validate(DoctypeDefinition.from_json(identifier_defn_json(%({
          "lines": { "type": "array", "items": { "type": "object", "properties": { "unitPrice": { "type": "integer" } } } },
          "attrs": { "type": "dictionary", "values": { "type": "object", "properties": { "note_text": { "type": "string" } } } }
        }))))
        errors.should be_empty
      end

      it "rejects a sidecar column that is not a SQL-safe identifier" do
        # the column is interpolated into `content->>'<column>'` at runtime
        errors = Validation.validate(DoctypeDefinition.from_json(%({
          "doctype": "WorkOrder",
          "domain": "production",
          "search": "{{ display_name }}",
          "fields": { "name": { "type": "string" } },
          "sidecars": { "comments": { "doctype": "core.Comment", "column": "target' OR '1'='1" } }
        })))
        errors.any? { |e| e.message.includes?("sidecar segment 'comments' column") && e.message.includes?("not a valid identifier") }.should be_true

        # the default column passes
        errors = Validation.validate(DoctypeDefinition.from_json(%({
          "doctype": "WorkOrder",
          "domain": "production",
          "search": "{{ display_name }}",
          "fields": { "name": { "type": "string" } },
          "sidecars": { "comments": { "doctype": "core.Comment" } }
        })))
        errors.should be_empty
      end

      it "raises when the index access expression receives a non-identifier path part" do
        expect_raises(ArgumentError) do
          Facet::Index::Naming.access_expression("payload.bad'name", "btree")
        end
        expect_raises(ArgumentError) do
          Facet::Index::Naming.access_expression("payload.bad name", "btree")
        end

        # valid simple and nested paths still build
        Facet::Index::Naming.access_expression("name", "btree").should eq("content->>'name'")
        Facet::Index::Naming.access_expression("address.postalCode", "btree").should eq("content#>>'{address,postalCode}'")
      end
    end
  end
end
