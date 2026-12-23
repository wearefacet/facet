# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/doctype"
require "../../src/doctype/validation"
require "../../src/document"
require "../../src/domain/publish_gate"
require "../../src/mutation/client"
require "../../src/rbac"
require "../../src/search"

# Regression specs for legacy doctype definitions whose `display_name` or
# `search` template references a field carrying sensitivity tags. The
# authoring gate rejects such definitions now, but definitions stored before
# the gate still carry their precomputed shared columns.

private def persist_legacy_definition(db, domain : String, doctype : String, content : String)
  ensure_domain(db, domain)
  qualified = "#{domain}.#{doctype}"
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: qualified,
    content: content,
    meta: %({"parent_id": "#{domain}"}),
    actioner_id: "system:test",
  )
  Facet::Doctype::DefinitionStore.invalidate(qualified)
  qualified
end

private def legacy_reader(domain : String, doctype : String, visible : Array(String))
  role = Facet::RBAC::ActiveRole.new(
    role_id: "legacy_reader_#{unique_suffix}",
    visible_tags: Set.new(visible),
    permissions: [Facet::RBAC::Permission.new(action: "read", domain: domain, path: [doctype])],
  )
  Facet::RBAC::AuthContext.authenticated("legacy_account_#{unique_suffix}", role)
end

private def legacy_definition_json(domain : String, doctype : String, display : String, search : String)
  %({
    "doctype": "#{doctype}",
    "domain": "#{domain}",
    "schema_version": 1,
    "aggregate_root": true,
    "display_name": #{display.to_json},
    "search": #{search.to_json},
    "fields": {
      "name": {"type": "string"},
      "salary": {"type": "string", "tags": ["payroll"]}
    }
  })
end

describe Facet::Doctype::Validation do
  describe ".shared_column_leaks" do
    it "reports leaking templates and respects visible tags and inspection failures" do
      # reports a hidden display_name and search template, and treats the wildcard as visible
      defn = Facet::Doctype::DoctypeDefinition.from_json(
        legacy_definition_json("hr", "Employee", "{{ name }} {{ salary }}", "{{ name }} {{ salary }}")
      )

      limited = Facet::Doctype::Validation.shared_column_leaks(defn, Set{"default"})
      limited[:display_name].should be_true
      limited[:search].should be_true

      privileged = Facet::Doctype::Validation.shared_column_leaks(defn, Set{"default", "payroll"})
      privileged[:display_name].should be_false
      privileged[:search].should be_false

      wildcard = Facet::Doctype::Validation.shared_column_leaks(defn, Set{"*"})
      wildcard[:display_name].should be_false
      wildcard[:search].should be_false

      # follows the reserved display_name value into the search corpus
      defn = Facet::Doctype::DoctypeDefinition.from_json(
        legacy_definition_json("hr", "Employee", "{{ name }} {{ salary }}", "{{ display_name }}")
      )

      leaks = Facet::Doctype::Validation.shared_column_leaks(defn, Set{"default"})
      leaks[:display_name].should be_true
      leaks[:search].should be_true

      # treats the display_name fallback corpus as leaking when the label leaks
      defn = Facet::Doctype::DoctypeDefinition.from_json(
        legacy_definition_json("hr", "Employee", "{{ name }} {{ salary }}", "")
      )

      leaks = Facet::Doctype::Validation.shared_column_leaks(defn, Set{"default"})
      leaks[:display_name].should be_true
      leaks[:search].should be_true

      # fails closed when a template cannot be inspected
      defn = Facet::Doctype::DoctypeDefinition.from_json(
        legacy_definition_json("hr", "Employee", "{{ name }} {% include 'other' %}", "{{ name }}")
      )

      leaks = Facet::Doctype::Validation.shared_column_leaks(defn, Set{"default"})
      leaks[:display_name].should be_true
    end
  end
end

describe "legacy shared-column runtime guard", tags: "db" do
  it "redacts leaked labels and search corpora for restricted roles while keeping safe corpora matchable" do
    # redacts the list label and refuses the leaked search corpus for a role without the hidden field
    with_db do |db|
      domain = "leglegacy#{unique_suffix}"
      doctype = "Employee"
      persist_legacy_definition(
        db, domain, doctype,
        legacy_definition_json(domain, doctype, "{{ name }} {{ salary }}", "{{ name }} {{ salary }}"),
      )

      created = Facet::Document::Create.call(
        db, domain, doctype,
        %({"name": "Alice", "salary": "SecretSalary42"}),
        Facet::RBAC::AuthContext.system,
      )
      created.should be_a(Facet::Document::Create::Result)
      doc_id = created.as(Facet::Document::Create::Result).projection.id
      doc_id.should_not be_empty

      system_list = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system)
      system_items = system_list.as(Facet::Document::List::Result).items
      system_items.first.display_name.should eq("Alice SecretSalary42")

      limited = legacy_reader(domain, doctype, ["default"])
      masked = Facet::Document::List.call(db, domain, doctype, auth_context: limited)
        .as(Facet::Document::List::Result)
      masked.items.size.should eq(1)
      masked.items.first.display_name.should be_nil
      masked.items.first.content.as_h.has_key?("salary").should be_false

      leaked = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"search" => JSON::Any.new("SecretSalary42")},
        auth_context: limited,
      ).as(Facet::Document::List::Result)
      leaked.items.should be_empty

      privileged = legacy_reader(domain, doctype, ["default", "payroll"])
      visible = Facet::Document::List.call(db, domain, doctype, auth_context: privileged)
        .as(Facet::Document::List::Result)
      visible.items.first.display_name.should eq("Alice SecretSalary42")
      visible_filter = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"search" => JSON::Any.new("SecretSalary42")},
        auth_context: privileged,
      ).as(Facet::Document::List::Result)
      visible_filter.items.size.should eq(1)

      Facet::Search::Query.domain_search("SecretSalary42", domain, limited).should eq([] of Facet::Search::Hit)
      privileged_hits = Facet::Search::Query.domain_search("SecretSalary42", domain, privileged)
      privileged_hits.not_nil!.size.should eq(1)
    end

    # keeps a safe search corpus matchable while redacting a leaking label
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_db do |db|
      domain = "legleglab#{unique_suffix}"
      doctype = "Person"
      persist_legacy_definition(
        db, domain, doctype,
        legacy_definition_json(domain, doctype, "{{ name }} {{ salary }}", "{{ name }}"),
      )

      Facet::Document::Create.call(
        db, domain, doctype,
        %({"name": "Findable", "salary": "SecretSalary42"}),
        Facet::RBAC::AuthContext.system,
      ).should be_a(Facet::Document::Create::Result)

      limited = legacy_reader(domain, doctype, ["default"])
      hits = Facet::Search::Query.domain_search("Findable", domain, limited)
      hits.not_nil!.size.should eq(1)
      hits.not_nil!.first.display_name.should be_nil

      list = Facet::Document::List.call(db, domain, doctype, auth_context: limited)
        .as(Facet::Document::List::Result)
      list.items.first.display_name.should be_nil
      list.items.first.content.as_h.has_key?("salary").should be_false
    end
  end
end

describe Facet::Domain::PublishGate, tags: "db" do
  it "validates an unchanged legacy draft and still accepts an unchanged valid draft" do
    # validates an unchanged legacy draft instead of returning early on structural equality
    with_db do |db|
      live = Facet::Doctype::DoctypeDefinition.from_json(
        legacy_definition_json("orders", "Legacy", "{{ name }} {{ salary }}", "{{ name }} {{ salary }}")
      )
      draft = Facet::Doctype::DoctypeDefinition.from_json(
        legacy_definition_json("draftorders", "Legacy", "{{ name }} {{ salary }}", "{{ name }} {{ salary }}")
      )

      problems = Facet::Domain::PublishGate.check(db, live, draft, "orders")
      problems.should_not be_empty
      problems.any? { |p| p.kind == :validation && p.message.includes?("tagged field 'salary'") }.should be_true
    end

    # still accepts an unchanged valid draft
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_db do |db|
      live = Facet::Doctype::DoctypeDefinition.from_json(%({
        "doctype": "Clean",
        "domain": "orders",
        "schema_version": 1,
        "aggregate_root": true,
        "display_name": "{{ name }}",
        "fields": {"name": {"type": "string"}}
      }))
      draft = Facet::Doctype::DoctypeDefinition.from_json(%({
        "doctype": "Clean",
        "domain": "draftorders",
        "schema_version": 1,
        "aggregate_root": true,
        "display_name": "{{ name }}",
        "fields": {"name": {"type": "string"}}
      }))

      Facet::Domain::PublishGate.check(db, live, draft, "orders").should be_empty
    end
  end
end
