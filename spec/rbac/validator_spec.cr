# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/rbac"

# Builds an in-memory doctype definition with three fields exercising the
# operator-union rule:
# - `owner` — string with only the `equality` filter declared,
# - `title` — string with only `text_search`,
# - `level` — enum with `equality` + `comparison`.
private def build_named_scope_definition(scopes : Hash(String, Hash(String, String | Array(String)))) : Facet::Doctype::DoctypeDefinition
  string_type = Facet::Doctype::FieldType.parse("string")
  enum_type = Facet::Doctype::FieldType.parse("enum")
  Facet::Doctype::DoctypeDefinition.new(
    doctype: "Thing",
    domain: "crm",
    fields: {
      "owner" => Facet::Doctype::FieldDefinition.new(type: string_type, filters: [Facet::Doctype::FilterCapability::Equality]),
      "title" => Facet::Doctype::FieldDefinition.new(type: string_type, filters: [Facet::Doctype::FilterCapability::TextSearch]),
      "level" => Facet::Doctype::FieldDefinition.new(type: enum_type, filters: [Facet::Doctype::FilterCapability::Equality, Facet::Doctype::FilterCapability::Comparison]),
    } of String => Facet::Doctype::FieldDefinition,
    actions: {} of String => Facet::Doctype::ActionDefinition,
    scopes: scopes.each_with_object({} of String => Facet::Doctype::NamedScope) do |(name, where), acc|
      acc[name] = Facet::Doctype::NamedScope.new(name: name, where: where)
    end,
  )
end

# Same shape as `build_named_scope_definition`, plus an `array` container
# field with the membership capability, for the container value-matrix
# specs. Scopes are set by the caller.
private def build_container_scope_definition : Facet::Doctype::DoctypeDefinition
  array_type = Facet::Doctype::FieldType.parse("array")
  Facet::Doctype::DoctypeDefinition.new(
    doctype: "Thing",
    domain: "crm",
    fields: {
      "tags" => Facet::Doctype::FieldDefinition.new(type: array_type, filters: [Facet::Doctype::FilterCapability::Membership]),
    } of String => Facet::Doctype::FieldDefinition,
    actions: {} of String => Facet::Doctype::ActionDefinition,
    scopes: {} of String => Facet::Doctype::NamedScope,
  )
end

# One field per authoring-parity surface, each with the capabilities its
# type serves: a text scalar (equality only), a long text (equality +
# text search), an enum and an integer (equality + comparison), money
# (comparison + currency), a datetime (comparison), a date (equality),
# an array container (membership), a collection reference and a
# single-value reference (equality). Exercises the compiler-owned
# admission matrix end to end.
private def build_scope_capability_definition(scopes : Hash(String, Hash(String, String | Array(String)))) : Facet::Doctype::DoctypeDefinition
  string_type = Facet::Doctype::FieldType.parse("string")
  longtext_type = Facet::Doctype::FieldType.parse("longtext")
  enum_type = Facet::Doctype::FieldType.parse("enum")
  money_type = Facet::Doctype::FieldType.parse("money")
  datetime_type = Facet::Doctype::FieldType.parse("datetime")
  date_type = Facet::Doctype::FieldType.parse("date")
  integer_type = Facet::Doctype::FieldType.parse("integer")
  array_type = Facet::Doctype::FieldType.parse("array")
  reference_type = Facet::Doctype::FieldType.parse("reference")
  Facet::Doctype::DoctypeDefinition.new(
    doctype: "Parity",
    domain: "crm",
    fields: {
      "name"   => Facet::Doctype::FieldDefinition.new(type: string_type, filters: [Facet::Doctype::FilterCapability::Equality]),
      "text"   => Facet::Doctype::FieldDefinition.new(type: longtext_type, filters: [Facet::Doctype::FilterCapability::Equality, Facet::Doctype::FilterCapability::TextSearch]),
      "level"  => Facet::Doctype::FieldDefinition.new(type: enum_type, filters: [Facet::Doctype::FilterCapability::Equality, Facet::Doctype::FilterCapability::Comparison]),
      "price"  => Facet::Doctype::FieldDefinition.new(type: money_type, filters: [Facet::Doctype::FilterCapability::Comparison, Facet::Doctype::FilterCapability::Currency]),
      "due_at" => Facet::Doctype::FieldDefinition.new(type: datetime_type, filters: [Facet::Doctype::FilterCapability::Comparison]),
      "day"    => Facet::Doctype::FieldDefinition.new(type: date_type, filters: [Facet::Doctype::FilterCapability::Equality]),
      "count"  => Facet::Doctype::FieldDefinition.new(type: integer_type, filters: [Facet::Doctype::FilterCapability::Comparison]),
      "tags"   => Facet::Doctype::FieldDefinition.new(type: array_type, filters: [Facet::Doctype::FilterCapability::Membership]),
      "shared" => Facet::Doctype::FieldDefinition.new(type: reference_type, collection: true, filters: [Facet::Doctype::FilterCapability::Equality]),
      "team"   => Facet::Doctype::FieldDefinition.new(type: reference_type, filters: [Facet::Doctype::FilterCapability::Equality]),
    } of String => Facet::Doctype::FieldDefinition,
    actions: {} of String => Facet::Doctype::ActionDefinition,
    scopes: scopes.each_with_object({} of String => Facet::Doctype::NamedScope) do |(name, where), acc|
      acc[name] = Facet::Doctype::NamedScope.new(name: name, where: where)
    end,
  )
end

# Registers a sidecar doctype in `core` (with a `mine` named scope) and an
# `hr.Employee` host doctype whose `sidecars` map targets that sidecar.
# Returns `{sidecar_doctype, sidecar_id}`.
private def register_hr_host_with_core_sidecar(db : DB::Connection) : {String, String}
  ensure_domain(db, "core")
  ensure_domain(db, "hr")
  sidecar_doctype = "Side#{unique_suffix}"
  sidecar_id = "core.#{sidecar_doctype}"
  sidecar_defn = %({
    "doctype": "#{sidecar_doctype}",
    "domain": "core",
    "sidecar": true,
    "aggregate_root": true,
    "search": "{{ display_name }}",
    "fields": {
      "target": {"type": "reference", "required": true, "read_only": true},
      "owner": {"type": "string", "filters": ["equality"]},
      "body": {"type": "string"}
    },
    "scopes": {"mine": {"where": {"owner": "$self"}}}
  })
  expect_create_success(
    Facet::Document::Create.call(db, "core", "DocType", sidecar_defn, Facet::RBAC::AuthContext.system)
  )

  host_defn = %({
    "doctype": "Employee",
    "domain": "hr",
    "fields": {"name": {"type": "string"}},
    "sidecars": {"comments": {"doctype": "#{sidecar_id}"}}
  })
  expect_create_success(
    Facet::Document::Create.call(db, "core", "DocType", host_defn, Facet::RBAC::AuthContext.system)
  )

  {sidecar_doctype, sidecar_id}
end

module Facet::RBAC
  describe Validator do
    # ── validate_permissions ───────────────────────────────────────────────

    describe ".validate_permissions", tags: "db" do
      it "validates permission content by case" do
        with_db do |db|
          # passes valid permissions without scopes
          perms = [
            JSON.parse(%({"action": "read", "on": "crm.Project"})),
            JSON.parse(%({"action": "update", "on": "crm.Project.Comment"})),
          ]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.should be_empty

          # collects error when permission is missing action
          perms = [JSON.parse(%({"on": "crm.Project"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.size.should eq(1)
          errors.first.message.should contain("Permission #0")
          errors.first.message.should contain("action")

          # collects error when permission is missing on
          perms = [JSON.parse(%({"action": "read"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.size.should eq(1)
          errors.first.message.should contain("Permission #0")
          errors.first.message.should contain("on")

          # collects error for invalid domain format
          perms = [JSON.parse(%({"action": "read", "on": "Crm.Project"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.any? { |e| e.message.includes?("domain") && e.message.includes?("Crm") }.should be_true

          # allows a hyphenated domain
          perms = [JSON.parse(%({"action": "read", "on": "qa-final.WorkItem"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.should be_empty

          # collects error for an underscored domain
          perms = [JSON.parse(%({"action": "read", "on": "foo_bar.Project"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.any? { |e| e.message.includes?("domain") && e.message.includes?("foo_bar") }.should be_true

          # collects error for invalid path segment
          perms = [JSON.parse(%({"action": "read", "on": "crm.project"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.any? { |e| e.message.includes?("path segment") && e.message.includes?("project") }.should be_true
          errors.any?(&.message.includes?("bare domain")).should be_true

          # allows the bare domain form (domain-wide scope)
          perms = [JSON.parse(%({"action": "read", "on": "crm"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.should be_empty

          # collects error for wildcard domain without wildcard path
          perms = [JSON.parse(%({"action": "read", "on": "*.Project"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.any?(&.message.includes?("wildcard domain")).should be_true

          # allows wildcard domain with wildcard path
          perms = [JSON.parse(%({"action": "read", "on": "*.*"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.should be_empty

          # rejects the grant-only 'write' action and names the fix
          perms = [JSON.parse(%({"action": "write", "on": "crm.Project"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.size.should eq(1)
          errors.first.message.should contain("Permission #0")
          errors.first.message.should contain("'write' is not a role action")
          errors.first.message.should contain("read, create, update, delete")
          errors.first.message.should contain("use 'create/update'")

          # allows a named action on a role line
          perms = [JSON.parse(%({"action": "approve", "on": "crm.Project"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.should be_empty

          # allows the $all scope unconditionally (no doctype lookup)
          perms = [JSON.parse(%({"action": "read", "on": "crm.Project", "scope": "$all"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.should be_empty

          # rejects a named scope alias when the doctype is not registered
          perms = [JSON.parse(%({"action": "read", "on": "crm.Project", "scope": "$mine"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.any?(&.message.includes?("not registered")).should be_true
        end
      end

      it "validates aliases on registered doctypes by case" do
        with_db do |db|
          ensure_domain(db, "crm")

          # rejects a named scope alias when the doctype declares no scopes
          defn_json = %({"doctype": "ProjectNoScopes", "domain": "crm", "fields": {"name": {"type": "string"}}})
          expect_create_success(
            Facet::Document::Create.call(db, "core", "DocType", defn_json, Facet::RBAC::AuthContext.system)
          )
          perms = [JSON.parse(%({"action": "read", "on": "crm.ProjectNoScopes", "scope": "$mine"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.any? { |e| e.message.includes?("$mine") && e.message.includes?("not declared") }.should be_true

          # accepts a named scope alias when the doctype declares it
          defn_json = %({"doctype": "ProjectMine", "domain": "crm", "fields": {"owner_id": {"type": "string"}}, "scopes": {"mine": {"where": {"owner_id": "$self"}}}})
          expect_create_success(
            Facet::Document::Create.call(db, "core", "DocType", defn_json, Facet::RBAC::AuthContext.system)
          )
          perms = [JSON.parse(%({"action": "read", "on": "crm.ProjectMine", "scope": "$mine"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.should be_empty

          # accepts every alias in a multi-scope array permission when declared
          defn_json = %({"doctype": "ProjectMulti", "domain": "crm", "fields": {"owner_id": {"type": "string"}}, "scopes": {"mine": {"where": {"owner_id": "$self"}}, "global": {"where": {"owner_id": "$null"}}}})
          expect_create_success(
            Facet::Document::Create.call(db, "core", "DocType", defn_json, Facet::RBAC::AuthContext.system)
          )
          perms = [JSON.parse(%({"action": "read", "on": "crm.ProjectMulti", "scope": ["$mine", "$global"]}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.should be_empty

          # rejects a multi-scope permission when one alias is undeclared
          defn_json = %({"doctype": "ProjectGhost", "domain": "crm", "fields": {"owner_id": {"type": "string"}}, "scopes": {"mine": {"where": {"owner_id": "$self"}}}})
          expect_create_success(
            Facet::Document::Create.call(db, "core", "DocType", defn_json, Facet::RBAC::AuthContext.system)
          )
          perms = [JSON.parse(%({"action": "read", "on": "crm.ProjectGhost", "scope": ["$mine", "$ghost"]}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.any? { |e| e.message.includes?("$ghost") && e.message.includes?("not declared") }.should be_true
          errors.none? { |e| e.message.includes?("$mine") && e.message.includes?("not declared") }.should be_true
        end
      end

      it "checks sidecar targets with a shared fixture" do
        with_db do |db|
          sidecar_doctype, sidecar_id = register_hr_host_with_core_sidecar(db)
          nested_target = "hr.Employee.#{sidecar_doctype}"

          # rejects a named scope on a cross-domain sidecar target
          perms = [JSON.parse(%({"action": "read", "on": "#{nested_target}", "scope": "$mine"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.size.should eq(1)
          errors.first.message.should contain("scope is not supported on sidecar target")
          errors.first.message.should contain(nested_target)

          # keeps an unscoped cross-domain sidecar grant valid
          perms = [JSON.parse(%({"action": "read", "on": "#{nested_target}"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.should be_empty

          # keeps a named scope on the flat sidecar doctype valid
          perms = [JSON.parse(%({"action": "read", "on": "#{sidecar_id}", "scope": "$mine"}))]
          errors = [] of Facet::ValidationError
          Validator.validate_permissions(perms, db, errors)
          errors.should be_empty
        end
      end

      it "rejects a scoped path when a sidecar and a child share a leaf name" do
        errors = [] of Facet::ValidationError
        with_db do |db|
          ensure_domain(db, "core")
          ensure_domain(db, "hr")
          leaf = "Shared#{unique_suffix}"
          target = "hr.Manager.#{leaf}"
          sidecar_defn = %({
            "doctype": "#{leaf}",
            "domain": "core",
            "sidecar": true,
            "aggregate_root": true,
            "search": "{{ body }}",
            "fields": {
              "target": {"type": "reference", "required": true, "read_only": true},
              "owner": {"type": "string", "filters": ["equality"]},
              "body": {"type": "string"}
            },
            "scopes": {"mine": {"where": {"owner": "$self"}}}
          })
          child_defn = %({
            "doctype": "#{leaf}",
            "domain": "hr",
            "aggregate_root": false,
            "member_of": "Manager",
            "fields": {"body": {"type": "string"}}
          })
          host_defn = %({
            "doctype": "Manager",
            "domain": "hr",
            "aggregate_root": true,
            "search": "{{ name }}",
            "fields": {"name": {"type": "string"}},
            "sidecars": {"comments": {"doctype": "core.#{leaf}"}},
            "children": {"notes": {"doctype": "#{leaf}", "collection": true}}
          })
          expect_create_success(Facet::Document::Create.call(
            db, "core", "DocType", sidecar_defn, Facet::RBAC::AuthContext.system))
          expect_create_success(Facet::Document::Create.call(
            db, "core", "DocType", child_defn, Facet::RBAC::AuthContext.system))
          expect_create_success(Facet::Document::Create.call(
            db, "core", "DocType", host_defn, Facet::RBAC::AuthContext.system))

          perms = [JSON.parse(%({"action": "read", "on": "#{target}", "scope": "$mine"}))]
          Validator.validate_permissions(perms, db, errors)
          errors.size.should eq(1)
          errors.first.message.should contain("scope is not supported on sidecar target")
          errors.first.message.should contain(target)
        end
      end

      it "still resolves a composition child path in the same domain" do
        errors = [] of Facet::ValidationError
        with_db do |db|
          sidecar_doctype, _sidecar_id = register_hr_host_with_core_sidecar(db)
          note_defn = %({
            "doctype": "Note",
            "domain": "hr",
            "fields": {"owner_id": {"type": "string"}},
            "scopes": {"mine": {"where": {"owner_id": "$self"}}}
          })
          expect_create_success(
            Facet::Document::Create.call(db, "core", "DocType", note_defn, Facet::RBAC::AuthContext.system)
          )
          perms = [JSON.parse(%({"action": "read", "on": "hr.Employee.Note", "scope": "$mine"}))]
          Validator.validate_permissions(perms, db, errors)
          errors.should be_empty
          errors.none?(&.message.includes?(sidecar_doctype)).should be_true

          bad_errors = [] of Facet::ValidationError
          bad_perms = [JSON.parse(%({"action": "read", "on": "hr.Employee.Note", "scope": "$ghost"}))]
          Validator.validate_permissions(bad_perms, db, bad_errors)
          bad_errors.size.should eq(1)
          bad_errors.first.message.should contain("hr.Note")
        end
      end
    end

    # ── scoped_create_warnings (the scoped-create lint) ────────────────

    describe ".scoped_create_warnings_for" do
      it "collects warning cases" do
        # warns for a scoped create permission
        perms = [JSON.parse(%({"action": "create", "on": "core.Domain", "scope": ["$domain_editor"]}))]
        warnings = Validator.scoped_create_warnings_for(perms)
        warnings.size.should eq(1)
        warnings.first.message.should contain("Permission #0")
        warnings.first.message.should contain("create core.Domain")
        warnings.first.message.should contain("not enforced")
        warnings.first.message.should contain("ctx.actor.scope")
        warnings.first.code.should eq("rbac")

        # warns for the legacy single-string scope form
        perms = [JSON.parse(%({"action": "create", "on": "core.DocumentView", "scope": "$domain_editor"}))]
        warnings = Validator.scoped_create_warnings_for(perms)
        warnings.size.should eq(1)

        # does not warn for an unrestricted create permission
        perms = [JSON.parse(%({"action": "create", "on": "core.Domain"}))]
        Validator.scoped_create_warnings_for(perms).should be_empty

        # does not warn for an explicit $all create permission
        perms = [
          JSON.parse(%({"action": "create", "on": "core.Domain", "scope": "$all"})),
          JSON.parse(%({"action": "create", "on": "core.Domain", "scope": ["$all", "$mine"]})),
        ]
        Validator.scoped_create_warnings_for(perms).should be_empty

        # does not warn for scoped read or update permissions
        perms = [
          JSON.parse(%({"action": "read", "on": "core.Comment", "scope": ["$mine"]})),
          JSON.parse(%({"action": "update", "on": "core.Comment", "scope": ["$mine"]})),
        ]
        Validator.scoped_create_warnings_for(perms).should be_empty

        # does not warn for a wildcard action with a scope
        perms = [JSON.parse(%({"action": "*", "on": "crm.Project", "scope": ["$mine"]}))]
        Validator.scoped_create_warnings_for(perms).should be_empty

        # skips malformed lines and warns on the valid scoped create
        perms = [
          JSON.parse(%({"on": "core.Domain"})),
          JSON.parse(%({"action": "create", "on": "core.SchematicLayout", "scope": ["$domain_editor"]})),
        ]
        warnings = Validator.scoped_create_warnings_for(perms)
        warnings.size.should eq(1)
        warnings.first.message.should contain("Permission #1")
      end
    end

    # ── validate_named_scopes (operator / value grammar) ───────────────

    describe ".validate_named_scopes" do
      it "checks operator and value grammar by case" do
        no_sets = {} of String => ContextSet
        teams_by_id = {"my_teams" => ContextSet.new(
          name: "my_teams", from: "T",
          where: {"account" => "$self"} of String => String | Array(String),
          select_field: "id",
        )}
        teams_by_name = {"my_teams" => ContextSet.new(
          name: "my_teams", from: "T",
          where: {"account" => "$self"} of String => String | Array(String),
          select_field: "name",
        )}

        # accepts an operator valid for the field's declared filters
        defn = build_named_scope_definition({"by_title" => {"title__starts_with" => "Eng"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, no_sets, errors)
        errors.should be_empty

        # rejects an operator outside the field's declared filters
        defn = build_named_scope_definition({"by_owner" => {"owner__gt" => "a"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, no_sets, errors)
        errors.any? { |e| e.message.includes?("__gt") && e.message.includes?("owner") }.should be_true

        # rejects an unknown operator suffix
        defn = build_named_scope_definition({"bad" => {"owner__frobnicate" => "a"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, no_sets, errors)
        errors.size.should eq(1)
        errors.first.message.should contain("not a valid predicate")

        # rejects a field that does not exist after suffix stripping
        defn = build_named_scope_definition({"ghost" => {"missing__eq" => "a"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, no_sets, errors)
        errors.any?(&.message.includes?("missing")).should be_true

        # accepts $organizational_unit as a value
        defn = build_named_scope_definition({"my_ou" => {"owner" => "$organizational_unit"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, no_sets, errors)
        errors.should be_empty

        # rejects $null combined with ne
        defn = build_named_scope_definition({"unassigned" => {"owner__ne" => "$null"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, no_sets, errors)
        errors.any? { |e| e.message.includes?("$null") && e.message.includes?("eq") }.should be_true

        # accepts $null combined with eq
        defn = build_named_scope_definition({"unassigned" => {"owner" => "$null"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, no_sets, errors)
        errors.should be_empty

        # rejects a context-set value under a comparison operator
        defn = build_named_scope_definition({"by_team" => {"owner__gt" => "$my_teams"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, teams_by_id, errors)
        errors.any?(&.message.includes?("eq/ne/match/starts_with")).should be_true

        # accepts a context-set value under match
        defn = build_named_scope_definition({"by_team" => {"title__match" => "$my_teams"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, teams_by_name, errors)
        errors.should be_empty

        # rejects an undeclared context-set reference
        defn = build_named_scope_definition({"by_team" => {"owner" => "$ghost"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, no_sets, errors)
        errors.any?(&.message.includes?("$ghost")).should be_true

        # still rejects contains/overlaps for a context-set value on a non-array field
        defn = build_named_scope_definition({"by_team" => {"owner__overlaps" => "$my_teams"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, teams_by_id, errors)
        errors.any?(&.message.includes?("eq/ne/match/starts_with")).should be_true
      end

      it "accepts contains/overlaps for a context-set value on an array field" do
        sets = {"my_tags" => ContextSet.new(name: "my_tags", from: "T", where: {"account" => "$self"} of String => String | Array(String), select_field: "tag")}

        # accepts contains/overlaps for a context-set value on an array field: overlaps
        defn = build_container_scope_definition
        defn.scopes["by_tag"] = Facet::Doctype::NamedScope.new(name: "by_tag", where: {"tags__overlaps" => "$my_tags"} of String => String | Array(String))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, sets, errors)
        errors.should be_empty

        # accepts contains/overlaps for a context-set value on an array field: contains
        defn = build_container_scope_definition
        defn.scopes["by_tag"] = Facet::Doctype::NamedScope.new(name: "by_tag", where: {"tags__contains" => "$my_tags"} of String => String | Array(String))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, sets, errors)
        errors.should be_empty

        # accepts contains/overlaps for a context-set value on an array field: equality
        defn = build_container_scope_definition
        defn.scopes["by_tag"] = Facet::Doctype::NamedScope.new(name: "by_tag", where: {"tags" => "$my_tags"} of String => String | Array(String))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, sets, errors)
        errors.should be_empty
      end

      it "rejects a non-numeric literal on an integer field" do
        defn = build_scope_capability_definition({"by_count" => {"count" => "abc"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.any? { |e| e.message.includes?("not a valid number") && e.message.includes?("count") }.should be_true
      end

      it "accepts a numeric literal on an integer field" do
        defn = build_scope_capability_definition({"by_count" => {"count" => "42"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.should be_empty
      end

      it "rejects a non-numeric in entry on an integer field" do
        defn = build_scope_capability_definition({"by_count" => {"count__in" => ["1", "x"]} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.any?(&.message.includes?("'in' entry 'x'")).should be_true
      end
    end

    # ── validate_context_set_definitions ───────────────────────────────

    describe ".validate_context_set_definitions" do
      it "passes when there are no context sets" do
        errors = [] of Facet::ValidationError
        Validator.validate_context_set_definitions(nil, "crm", {} of String => ContextSet, errors)
        errors.should be_empty
      end

      it "passes for acyclic context sets" do
        cs_a = ContextSet.new(name: "my_teams", from: "TeamMembership", where: {"account" => "$self"} of String => String | Array(String), select_field: "team")
        cs_b = ContextSet.new(name: "my_projects", from: "Project", where: {"team" => "$my_teams"} of String => String | Array(String), select_field: "id")
        parsed = {"my_teams" => cs_a, "my_projects" => cs_b}
        raw = JSON.parse(%({"my_teams": {"from": "TeamMembership", "select": "team", "where": {"account": "$self"}}, "my_projects": {"from": "Project", "select": "id", "where": {"team": "$my_teams"}}}))
        errors = [] of Facet::ValidationError
        Validator.validate_context_set_definitions(raw, "crm", parsed, errors)
        errors.should be_empty
      end

      it "detects a direct cycle" do
        cs = ContextSet.new(name: "self_ref", from: "Thing", where: {"ref" => "$self_ref"} of String => String | Array(String), select_field: "id")
        parsed = {"self_ref" => cs}
        raw = JSON.parse(%({"self_ref": {"from": "Thing", "select": "id", "where": {"ref": "$self_ref"}}}))
        errors = [] of Facet::ValidationError
        Validator.validate_context_set_definitions(raw, "crm", parsed, errors)
        errors.any? { |e| e.message.includes?("cycle") && e.message.includes?("self_ref") }.should be_true
      end

      it "detects an indirect cycle" do
        cs_a = ContextSet.new(name: "a", from: "A", where: {"b" => "$b"} of String => String | Array(String), select_field: "id")
        cs_b = ContextSet.new(name: "b", from: "B", where: {"a" => "$a"} of String => String | Array(String), select_field: "id")
        parsed = {"a" => cs_a, "b" => cs_b}
        raw = JSON.parse(%({"a": {"from": "A", "select": "id", "where": {"b": "$b"}}, "b": {"from": "B", "select": "id", "where": {"a": "$a"}}}))
        errors = [] of Facet::ValidationError
        Validator.validate_context_set_definitions(raw, "crm", parsed, errors)
        errors.any?(&.message.includes?("cycle")).should be_true
      end

      it "rejects a SQL injection attempt in the select field" do
        cs = ContextSet.new(name: "mine", from: "Thing", where: {"account" => "$self"} of String => String | Array(String), select_field: "x' UNION SELECT password_hash FROM auth_secrets --")
        parsed = {"mine" => cs}
        raw = JSON.parse(%({"mine": {"from": "Thing", "select": "x' UNION SELECT password_hash FROM auth_secrets --", "where": {"account": "$self"}}}))
        errors = [] of Facet::ValidationError
        Validator.validate_context_set_definitions(raw, "crm", parsed, errors)
        errors.any? { |e| e.code == "context_set" && e.message.includes?("select") && e.message.includes?("mine") }.should be_true
      end

      it "rejects a SQL injection attempt in a where field" do
        cs = ContextSet.new(name: "mine", from: "Thing", where: {"x' UNION SELECT 1 --" => "$self"} of String => String | Array(String), select_field: "id")
        parsed = {"mine" => cs}
        raw = JSON.parse(%({"mine": {"from": "Thing", "select": "id", "where": {"x' UNION SELECT 1 --": "$self"}}}))
        errors = [] of Facet::ValidationError
        Validator.validate_context_set_definitions(raw, "crm", parsed, errors)
        errors.any? { |e| e.code == "context_set" && e.message.includes?("where") && e.message.includes?("mine") }.should be_true
      end

      it "accepts the $parent_id token in select and where" do
        cs = ContextSet.new(name: "mine", from: "Thing", where: {"$parent_id" => "$self"} of String => String | Array(String), select_field: "$parent_id")
        parsed = {"mine" => cs}
        raw = JSON.parse(%({"mine": {"from": "Thing", "select": "$parent_id", "where": {"$parent_id": "$self"}}}))
        errors = [] of Facet::ValidationError
        Validator.validate_context_set_definitions(raw, "crm", parsed, errors)
        errors.should be_empty
      end

      it "accepts camelCase field names" do
        cs = ContextSet.new(name: "mine", from: "Thing", where: {"accountId" => "$self"} of String => String | Array(String), select_field: "teamId")
        parsed = {"mine" => cs}
        raw = JSON.parse(%({"mine": {"from": "Thing", "select": "teamId", "where": {"accountId": "$self"}}}))
        errors = [] of Facet::ValidationError
        Validator.validate_context_set_definitions(raw, "crm", parsed, errors)
        errors.should be_empty
      end

      it "rejects a field name with a space" do
        cs = ContextSet.new(name: "mine", from: "Thing", where: {"account" => "$self"} of String => String | Array(String), select_field: "bad field")
        parsed = {"mine" => cs}
        raw = JSON.parse(%({"mine": {"from": "Thing", "select": "bad field", "where": {"account": "$self"}}}))
        errors = [] of Facet::ValidationError
        Validator.validate_context_set_definitions(raw, "crm", parsed, errors)
        errors.any? { |e| e.message.includes?("select") && e.message.includes?("bad field") }.should be_true
      end
    end

    # ── validate_named_scopes ──────────────────────────────────────────────

    describe ".validate_named_scopes" do
      it "passes when no scopes are declared" do
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Project", domain: "crm",
          fields: {"name" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string"))},
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
        )
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.should be_empty
      end

      it "passes for a literal scope over an existing field" do
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Project", domain: "crm",
          fields: {"status" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("enum"), values: [Doctype::EnumValue.new(key: "active")])},
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
          scopes: {
            "active_only" => Doctype::NamedScope.new(
              name: "active_only",
              where: {"status" => "active"} of String => String | Array(String),
            ),
          },
        )
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.should be_empty
      end

      it "passes for a $self scope referencing any field" do
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Project", domain: "crm",
          fields: {"owner_id" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("reference"))},
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
          scopes: {
            "mine" => Doctype::NamedScope.new(
              name: "mine",
              where: {"owner_id" => "$self"} of String => String | Array(String),
            ),
          },
        )
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.should be_empty
      end

      it "passes for a $parent_id field reference" do
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Task", domain: "crm",
          fields: {"title" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string"))},
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
          scopes: {
            "all_parents" => Doctype::NamedScope.new(
              name: "all_parents",
              where: {"$parent_id" => "$self"} of String => String | Array(String),
            ),
          },
        )
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.should be_empty
      end

      it "passes for a $<context_set> value when the context set is declared" do
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Project", domain: "crm",
          fields: {"team" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("reference"))},
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
          scopes: {
            "mine_or_my_teams" => Doctype::NamedScope.new(
              name: "mine_or_my_teams",
              where: {"team" => "$my_teams"} of String => String | Array(String),
            ),
          },
        )
        ctx = ContextSet.new(name: "my_teams", from: "TeamMembership", where: {"account" => "$self"} of String => String | Array(String), select_field: "team")
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {"my_teams" => ctx}, errors)
        errors.should be_empty
      end

      it "passes for a $null value (IS NULL predicate)" do
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Project", domain: "crm",
          fields: {"owner_id" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string"))},
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
          scopes: {
            "global" => Doctype::NamedScope.new(
              name: "global",
              where: {"owner_id" => "$null"} of String => String | Array(String),
            ),
          },
        )
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.should be_empty
      end

      it "rejects where field that does not exist on the doctype" do
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Project", domain: "crm",
          fields: {"name" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string"))},
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
          scopes: {
            "broken" => Doctype::NamedScope.new(
              name: "broken",
              where: {"nonexistent_field" => "x"} of String => String | Array(String),
            ),
          },
        )
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.any? { |e| e.message.includes?("broken") && e.message.includes?("nonexistent_field") }.should be_true
      end

      it "rejects $<context_set> value when the context set is not declared" do
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Project", domain: "crm",
          fields: {"team" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("reference"))},
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
          scopes: {
            "broken" => Doctype::NamedScope.new(
              name: "broken",
              where: {"team" => "$unknown_set"} of String => String | Array(String),
            ),
          },
        )
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.any? { |e| e.message.includes?("broken") && e.message.includes?("unknown_set") }.should be_true
      end
    end

    # ── validate_named_scopes (authoring parity with the compiler) ────

    describe ".validate_named_scopes — authoring parity" do
      # One definition per example: the helper's scope map keys by scope
      # name, so a fresh definition keeps each case independent.

      it "accepts ne and in on an equality-only scalar (the ride-along operators)" do
        defn = build_scope_capability_definition({
          "not_x"  => {"name__ne" => "x"} of String => String | Array(String),
          "either" => {"name__in" => ["x", "y"]} of String => String | Array(String),
        } of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.should be_empty
      end

      it "accepts an in array on enum, reference, text, and numeric fields" do
        defn = build_scope_capability_definition({
          "by_level" => {"level__in" => ["a", "b"]} of String => String | Array(String),
          "by_team"  => {"team__in" => ["iam.Account.1"]} of String => String | Array(String),
          "by_text"  => {"text__in" => ["x"]} of String => String | Array(String),
          "by_count" => {"count__in" => ["5", "100.0"]} of String => String | Array(String),
        } of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.should be_empty
      end

      it "accepts a relative datetime bound on a datetime field" do
        defn = build_scope_capability_definition({"recent" => {"due_at__gte" => "-7d"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.should be_empty
      end

      it "accepts a context-set value with eq on a collection reference" do
        sets = {"my_teams" => ContextSet.new(name: "my_teams", from: "T", where: {"account" => "$self"} of String => String | Array(String), select_field: "id")}
        defn = build_scope_capability_definition({"by_team" => {"shared" => "$my_teams"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, sets, errors)
        errors.should be_empty
      end

      it "refuses between on a literal value (one bind cannot express two bounds)" do
        defn = build_scope_capability_definition({"mid" => {"count__between" => "5"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.any? { |e| e.message.includes?("__between") && e.message.includes?("two bounds") }.should be_true
      end

      it "refuses a scalar string under in" do
        defn = build_scope_capability_definition({"mid" => {"level__in" => "a"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.any? { |e| e.message.includes?("must be an array of strings") }.should be_true
      end

      it "refuses in arrays on a money field (the money ceiling excludes in)" do
        defn = build_scope_capability_definition({"mid" => {"price__in" => ["5"]} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.any? { |e| e.message.includes?("__in") && e.message.includes?("price") }.should be_true
      end

      it "refuses an empty in array and one over the entry bound" do
        defn = build_scope_capability_definition({
          "empty" => {"level__in" => [] of String} of String => String | Array(String),
          "over"  => {"level__in" => Array.new(Facet::Util::FilterSet::MAX_IN_VALUES + 1) { |i| "v#{i}" }} of String => String | Array(String),
        } of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.any?(&.message.includes?("at least one entry")).should be_true
        errors.any?(&.message.includes?("at most #{Facet::Util::FilterSet::MAX_IN_VALUES}")).should be_true
      end

      it "refuses a $-prefixed entry inside an in array" do
        defn = build_scope_capability_definition({"mid" => {"level__in" => ["$self"]} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.any?(&.message.includes?("must be literal strings")).should be_true
      end

      it "refuses an in array on an array container and on a collection reference" do
        sets = {"my_teams" => ContextSet.new(name: "my_teams", from: "T", where: {"account" => "$self"} of String => String | Array(String), select_field: "id")}
        defn = build_scope_capability_definition({
          "by_tags"   => {"tags__in" => ["a"]} of String => String | Array(String),
          "by_shared" => {"shared__in" => ["iam.Account.1"]} of String => String | Array(String),
        } of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, sets, errors)
        errors.any?(&.message.includes?("tags")).should be_true
        errors.any?(&.message.includes?("shared")).should be_true
      end

      it "refuses ordering and membership operators on $self and $organizational_unit" do
        sets = {"my_teams" => ContextSet.new(name: "my_teams", from: "T", where: {"account" => "$self"} of String => String | Array(String), select_field: "id")}
        defn = build_scope_capability_definition({
          "by_self" => {"team__gt" => "$self"} of String => String | Array(String),
          "by_ou"   => {"name__contains" => "$organizational_unit"} of String => String | Array(String),
        } of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, sets, errors)
        errors.any? { |e| e.message.includes?("$self") && e.message.includes?("eq/ne/match/starts_with") }.should be_true
        errors.any? { |e| e.message.includes?("$organizational_unit") && e.message.includes?("eq/ne/match/starts_with") }.should be_true
      end

      it "refuses contains, ne, and in arrays on a collection reference" do
        sets = {"my_teams" => ContextSet.new(name: "my_teams", from: "T", where: {"account" => "$self"} of String => String | Array(String), select_field: "id")}

        # refuses contains, ne, and in arrays on a collection reference: contains
        defn = build_scope_capability_definition({"by_shared" => {"shared__contains" => "$my_teams"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, sets, errors)
        errors.any?(&.message.includes?("collection reference")).should be_true

        # refuses contains, ne, and in arrays on a collection reference: ne
        defn = build_scope_capability_definition({"by_shared" => {"shared__ne" => "$my_teams"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, sets, errors)
        errors.any?(&.message.includes?("collection reference")).should be_true
      end

      it "refuses a relative datetime with a clock unit on a date field" do
        defn = build_scope_capability_definition({"todayish" => {"day__gte" => "-7h"} of String => String | Array(String)} of String => Hash(String, String | Array(String)))
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.any? { |e| e.message.includes?("clock unit") && e.message.includes?("date field") }.should be_true
      end
    end

    describe ".validate_tags" do
      it "passes when visible_tags is nil" do
        warnings = [] of String
        Validator.validate_tags(nil, Set{"default", "confidential"}, warnings)
        warnings.should be_empty
      end

      it "passes for known tags" do
        warnings = [] of String
        Validator.validate_tags(VisibleTags.from_set(Set{"default", "confidential"}), Set{"default", "confidential"}, warnings)
        warnings.should be_empty
      end

      it "skips '*' and 'default' tags" do
        warnings = [] of String
        Validator.validate_tags(VisibleTags.from_set(Set{"*", "default"}), Set{"confidential"}, warnings)
        warnings.should be_empty
      end

      it "warns for unknown tags" do
        warnings = [] of String
        Validator.validate_tags(VisibleTags.from_set(Set{"unknown_tag"}), Set{"default"}, warnings)
        warnings.any?(&.includes?("unknown_tag")).should be_true
      end
    end

    # ── known_tags_from_definition ─────────────────────────────────────────

    describe ".known_tags_from_definition" do
      it "includes 'default' even when no fields have tags" do
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Person", domain: "hr", schema_version: 1,
          fields: {
            "name" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string")),
          },
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
        )
        tags = Validator.known_tags_from_definition(defn)
        tags.should eq(Set{"default"})
      end

      it "collects tags from all fields" do
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Person", domain: "hr", schema_version: 1,
          fields: {
            "name" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string")),
            "ssn"  => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string"), tags: ["confidential"]),
            "role" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string"), tags: ["internal", "confidential"]),
          },
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
        )
        tags = Validator.known_tags_from_definition(defn)
        tags.should eq(Set{"default", "confidential", "internal"})
      end
    end
  end
end
