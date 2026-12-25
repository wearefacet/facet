# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Specs for the reference-target qualification gate (F02-01): a `reference`
# field must declare its target as the qualified `domain.Doctype` form.
# A bare target is refused at authoring time (422) on the create and update
# doors, on live and draft domains alike — `qualified_doctype` never expands
# a bare name, so normalize would prefix every submitted value with it and
# no value could pass the write-time check. Polymorphic references (no
# `doctype:` declared) stay legal.

require "../spec_helper"
require "json"
require "pg"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"

# ── Helpers (file-owned, private) ────────────────────────────────────────

# Asserts the authoring door refused the definition with the bare-target
# schema error: the error names the field, the bare target, and the
# qualified `{domain}.{Doctype}` remedy.
private def expect_bare_target_rejected(
  result : Facet::Doctype::Create::Result | Facet::Doctype::Update::Result | Facet::ServiceError,
  field : String,
  target : String,
) : Nil
  case result
  in Facet::ServiceError
    result.status.should eq(422)
    result.message.should contain("Doctype validation failed")
    details = result.details
    details.should_not be_nil
    entries = details.not_nil!.select { |e| e.field == field }
    entries.size.should eq(1)
    entries[0].code.should eq("schema")
    entries[0].message.should contain("bare reference target '#{target}'")
    entries[0].message.should contain("qualified '{domain}.{Doctype}'")
  in Facet::Doctype::Create::Result
    fail "Expected 422 (bare reference target '#{target}') but the create succeeded"
  in Facet::Doctype::Update::Result
    fail "Expected 422 (bare reference target '#{target}') but the update succeeded"
  end
end

module Facet::Doctype
  describe "reference-target qualification gate (F02-01)", tags: "db" do
    it "rejects a bare reference target on the create door (422)" do
      with_temp_domain_doctype do |db, domain, dt|
        fields = %({"brand": {"type": "reference", "doctype": "Brand"}})
        result = Facet::Doctype::Create.call(db, "core", "DocType", gate_doctype_body(domain, dt, fields), Facet::RBAC::AuthContext.system)
        expect_bare_target_rejected(result, "brand", "Brand")

        # The authoring door refused it — nothing landed.
        db.query_one(
          "SELECT count(*) FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = '#{domain}.#{dt}'",
          as: Int64
        ).should eq(0)
      end
    end

    it "rejects an implicit reference (doctype without type) with a bare target" do
      with_temp_domain_doctype do |db, domain, dt|
        fields = %({"brand": {"doctype": "Brand"}})
        result = Facet::Doctype::Create.call(db, "core", "DocType", gate_doctype_body(domain, dt, fields), Facet::RBAC::AuthContext.system)
        expect_bare_target_rejected(result, "brand", "Brand")
      end
    end

    it "rejects a bare target nested in array items, object properties, and dictionary values" do
      with_temp_domain_doctype do |db, domain, dt|
        fields = %({
          "payrolls": {"type": "array", "items": {"type": "reference", "doctype": "Payroll"}},
          "meta":     {"type": "object", "properties": {"owner": {"type": "reference", "doctype": "Owner"}}},
          "ext":      {"type": "dictionary", "values": {"type": "reference", "doctype": "Extra"}}
        })
        result = Facet::Doctype::Create.call(db, "core", "DocType", gate_doctype_body(domain, dt, fields), Facet::RBAC::AuthContext.system)

        # All three violations land in one response — the walk collects
        # every error before the door answers.
        {"payrolls.items" => "Payroll", "meta.owner" => "Owner", "ext.values" => "Extra"}.each do |path, target|
          expect_bare_target_rejected(result, path, target)
        end
      end
    end

    it "accepts the qualified target form on the create door" do
      with_temp_domain_doctype do |db, domain, dt|
        fields = %({"brand": {"type": "reference", "doctype": "#{domain}.Brand"}})
        result = Facet::Doctype::Create.call(db, "core", "DocType", gate_doctype_body(domain, dt, fields), Facet::RBAC::AuthContext.system)
        expect_doctype_create_success(result)
      end
    end

    it "accepts a polymorphic reference (no doctype declared)" do
      with_temp_domain_doctype do |db, domain, dt|
        fields = %({"target": {"type": "reference", "dangling": true}})
        result = Facet::Doctype::Create.call(db, "core", "DocType", gate_doctype_body(domain, dt, fields), Facet::RBAC::AuthContext.system)
        expect_doctype_create_success(result)
      end
    end

    it "rejects a bare target on the update door (422) and accepts the qualified form" do
      with_temp_domain_doctype do |db, domain, dt|
        qualified_id = "#{domain}.#{dt}"
        create = Facet::Doctype::Create.call(
          db, "core", "DocType",
          gate_doctype_body(domain, dt, %({"name": {"type": "string"}})),
          Facet::RBAC::AuthContext.system,
        )
        expect_doctype_create_success(create)

        # Same-version additive field addition — the version gates pass,
        # the bare target trips the schema gate.
        bare_body = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 1, "search": "{{ display_name }}", "fields": {"name": {"type": "string"}, "brand": {"type": "reference", "doctype": "Brand"}}})
        update = Facet::Doctype::Update.call(db, qualified_id, bare_body, Facet::RBAC::AuthContext.system)
        expect_bare_target_rejected(update, "brand", "Brand")

        # The qualified spelling of the same edit passes.
        qualified_body = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 1, "search": "{{ display_name }}", "fields": {"name": {"type": "string"}, "brand": {"type": "reference", "doctype": "#{domain}.Brand"}}})
        expect_doctype_update_success(Facet::Doctype::Update.call(db, qualified_id, qualified_body, Facet::RBAC::AuthContext.system))
      end
    end

    it "rejects a bare target inside a draft domain too (the schema gate runs in draft mode)" do
      with_db do |db|
        draft = "_#{unique_suffix(12)}"
        Facet::Mutation::Client.create(
          db, "core", "Domain",
          doc_id: draft,
          content: %({"draft": true}),
          actioner_id: "system:test",
        )
        dt = "T#{unique_suffix}"
        target = "Sibling#{unique_suffix}"
        fields = %({"sibling": {"type": "reference", "doctype": "#{target}"}})
        result = Facet::Doctype::Create.call(db, "core", "DocType", gate_doctype_body(draft, dt, fields), Facet::RBAC::AuthContext.system)
        expect_bare_target_rejected(result, "sibling", target)
      end
    end
  end
end
