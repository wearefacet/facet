# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/rbac"

# Builds an in-memory doctype definition exercising the field-driven
# dispatch of `ScopePredicateSql`'s type-aware clause builders:
# - `price`  — money  → routes to `money_clauses`
# - `level`  — integer → routes to `typed_clauses`
# - `name`   — string → text ordering fallback
# - `window` — period → routes to `range_clauses`
def dispatch_definition : Facet::Doctype::DoctypeDefinition
  money_type = Facet::Doctype::FieldType.parse("money")
  int_type = Facet::Doctype::FieldType.parse("integer")
  string_type = Facet::Doctype::FieldType.parse("string")
  period_type = Facet::Doctype::FieldType.parse("period")
  Facet::Doctype::DoctypeDefinition.new(
    doctype: "Thing",
    domain: "crm",
    fields: {
      "price"  => Facet::Doctype::FieldDefinition.new(type: money_type, filters: [] of Facet::Doctype::FilterCapability),
      "level"  => Facet::Doctype::FieldDefinition.new(type: int_type, filters: [] of Facet::Doctype::FilterCapability),
      "name"   => Facet::Doctype::FieldDefinition.new(type: string_type, filters: [] of Facet::Doctype::FilterCapability),
      "window" => Facet::Doctype::FieldDefinition.new(type: period_type, filters: [] of Facet::Doctype::FilterCapability),
    } of String => Facet::Doctype::FieldDefinition,
    actions: {} of String => Facet::Doctype::ActionDefinition,
    scopes: {} of String => Facet::Doctype::NamedScope,
  )
end

# Builds an in-memory doctype definition exercising the JSONB container
# routing:
# - `tags`     — `array` of strings → the JSONB containment path
# - `machines` — collection reference targeting `crm.Machine` → the same
#   path, with bare + qualified stored-form expansion
def container_definition : Facet::Doctype::DoctypeDefinition
  array_type = Facet::Doctype::FieldType.parse("array")
  ref_type = Facet::Doctype::FieldType.parse("reference")
  Facet::Doctype::DoctypeDefinition.new(
    doctype: "Thing",
    domain: "crm",
    fields: {
      "tags"     => Facet::Doctype::FieldDefinition.new(type: array_type, filters: [Facet::Doctype::FilterCapability::Membership]),
      "machines" => Facet::Doctype::FieldDefinition.new(type: ref_type, doctype: "crm.Machine", collection: true, filters: [Facet::Doctype::FilterCapability::Equality]),
    } of String => Facet::Doctype::FieldDefinition,
    actions: {} of String => Facet::Doctype::ActionDefinition,
    scopes: {} of String => Facet::Doctype::NamedScope,
  )
end

# Creates the `crm.DocBoard` doctype with a plain `array` field, for the
# DB-backed container regression specs.
def create_container_array_doctype(db) : Nil
  defn_json = %({
    "doctype": "DocBoard",
    "domain": "crm",
    "schema_version": 1,
    "aggregate_root": true,
    "search": "{{ display_name }}",
    "fields": {
      "title": {"type": "string"},
      "tags":  {"type": "array", "items": {"type": "string"}, "filters": ["membership"]}
    }
  })
  Facet::Document::Create.call(db, "core", "DocType", defn_json, Facet::RBAC::AuthContext.system)
end

# Creates a `crm.DocBoard` document with a title and an optional tags
# array. Returns the document id.
def create_container_board_doc(db, title : String, tags : Array(String)?) : String
  content = {"title" => JSON::Any.new(title)}
  content["tags"] = JSON::Any.new(tags.map { |t| JSON::Any.new(t) }) if tags
  doc_id = "test_#{Facet::Util::ScriptHelpers.ulid.tr("-", "")[0..12]}"
  Facet::Mutation::Client.create(
    db, "crm", "DocBoard",
    doc_id: doc_id,
    content: JSON::Any.new(content).to_json,
    actioner_id: "system",
  )
  doc_id
end

module Facet::RBAC
  describe ScopePredicateSql do
    describe "Ne against a context set (fail closed)" do
      it "fails closed for Ne against empty or missing context sets and emits ANY for non-empty sets" do

        # emits FALSE for an empty resolved set (no rows, never vacuous-true)
        predicates = ScopePredicateParser.parse_where({"team__ne" => "$my_teams"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_teams" => [] of String}, 1, nil,
        )
        clause.should eq("FALSE")
        params.should be_empty
        idx.should eq(1)

        # treats a missing set name as an empty set and emits FALSE
        predicates = ScopePredicateParser.parse_where({"team__ne" => "$my_teams"})
        clause, _params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, nil,
        )
        clause.should eq("FALSE")

        # emits NOT (... = ANY(...)) for a non-empty resolved set
        predicates = ScopePredicateParser.parse_where({"team__ne" => "$my_teams"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_teams" => ["eng", "design"] of String}, 1, nil,
        )
        # One bound parameter per resolved value — the comma-joined
        # `string_to_array` bind is gone (values containing a comma would
        # corrupt it).
        clause.should eq("NOT (content->>'team' = ANY(ARRAY[$1, $2]))")
        params.should eq(["eng", "design"] of ::DB::Any)
        idx.should eq(3)
      end
    end

    describe "Eq and pattern clauses through the unified compiler" do
      it "emits membership, FALSE and escaped pattern clauses for Eq and Match context sets" do

        # emits membership for Eq against a non-empty resolved set
        predicates = ScopePredicateParser.parse_where({"team" => "$my_teams"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_teams" => ["eng", "design"] of String}, 1, nil,
        )
        # One bound parameter per resolved value — the same chunked
        # membership emitter the user filter surface uses.
        clause.should eq("content->>'team' = ANY(ARRAY[$1, $2])")
        params.should eq(["eng", "design"] of ::DB::Any)
        idx.should eq(3)

        # emits FALSE for Eq against an empty resolved set
        predicates = ScopePredicateParser.parse_where({"team" => "$my_teams"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_teams" => [] of String}, 1, nil,
        )
        # The one fail-closed marker for an empty or unresolved set — the
        # compiler-internal `1=0` unified on FALSE (the enforcer denial
        # branches keep their own `1=0`).
        clause.should eq("FALSE")
        params.should be_empty

        # emits a per-value escaped pattern clause for Match against a non-empty set
        predicates = ScopePredicateParser.parse_where({"team__match" => "$my_teams"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_teams" => ["eng"] of String}, 1, nil,
        )
        # One LIKE-escaped bind per resolved value, OR-combined — the old
        # `EXISTS (... unnest ...)` clause ILIKEd the whole comma-joined
        # bind and never used the unnested alias (multi-value sets matched
        # ~nothing; `%`/`_` in a value acted as wildcards).
        clause.should eq("content->>'team' ILIKE '%' || $1 || '%' ESCAPE '\\'")
        params.should eq(["eng"] of ::DB::Any)
        idx.should eq(2)

        # emits FALSE for Match against an empty resolved set
        predicates = ScopePredicateParser.parse_where({"team__match" => "$my_teams"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_teams" => [] of String}, 1, nil,
        )
        clause.should eq("FALSE")
        params.should be_empty
      end
    end

    describe "$self across both stored principal forms" do
      it "binds both $self forms for Eq, Ne and StartsWith" do

        # binds the bare id and the qualified reference for Eq
        predicates = ScopePredicateParser.parse_where({"owner_id" => "$self"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, nil,
        )
        clause.should eq("(content->>'owner_id' = $1 OR content->>'owner_id' = $2)")
        params.should eq(["account_1", "iam.Account.account_1"] of ::DB::Any)
        idx.should eq(3)

        # keeps IS DISTINCT FROM for Ne across both forms
        predicates = ScopePredicateParser.parse_where({"owner_id__ne" => "$self"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, nil,
        )
        clause.should eq(
          "(content->>'owner_id' IS DISTINCT FROM $1 AND content->>'owner_id' IS DISTINCT FROM $2)"
        )
        params.should eq(["account_1", "iam.Account.account_1"] of ::DB::Any)
        idx.should eq(3)

        # ORs the StartsWith pattern across both forms
        predicates = ScopePredicateParser.parse_where({"owner_id__starts_with" => "$self"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, nil,
        )
        clause.should eq(
          "(content->>'owner_id' ILIKE $1 || '%' ESCAPE '\\' OR " \
          "content->>'owner_id' ILIKE $2 || '%' ESCAPE '\\')"
        )
        # Pattern bounds are LIKE-escaped (the `_` in `account_1` becomes
        # `\_`), the same contract as the literal pattern clause.
        params.should eq(["account\\_1", "iam.Account.account\\_1"] of ::DB::Any)
        idx.should eq(3)
      end

      it "matches both stored forms against real rows (regression pair)", tags: "db" do
        with_db do |db|
          ensure_domain(db, "crm")
          create_rbac_project_doctype(db)

          # The pair: a bare-id string field (what the documented
          # `ctx.root.owner_id = ctx.actor.id` recipe stores) and the
          # qualified reference form (what a reference-typed owner field
          # stores). Both must match their owner's `$self` predicate.
          bare_id = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "account_1"})
          qualified_id = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "iam.Account.account_1"})
          create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "someone_else"})

          predicates = ScopePredicateParser.parse_where({"owner_id" => "$self"})
          clause, params, _idx = ScopePredicateSql.build_clauses(
            predicates, ScopeContext.root("account_1"),
            {} of String => Array(String), 1, nil,
          )
          ids = db.query_all(
            "SELECT id FROM projections WHERE domain = 'crm' AND doc_type = 'Project' AND deleted_at IS NULL AND #{clause}",
            args: params, as: String,
          )
          ids.size.should eq(2)
          ids.should contain(bare_id)
          ids.should contain(qualified_id)
        end
      end
    end

    describe "money / range dispatch (field-driven)" do
      it "dispatches money, typed, text and period operators and fails closed without definitions" do

        # routes gt on a money field to the numeric money value clause
        predicates = ScopePredicateParser.parse_where({"price__gt" => "5"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, dispatch_definition,
        )
        clause.should eq("facet_money_value_as_numeric(content->'price') > $1::numeric")
        params.size.should eq(1)
        idx.should eq(2)

        # never falls back to a text comparison on a money field
        predicates = ScopePredicateParser.parse_where({"price__lte" => "5"})
        clause, _params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, dispatch_definition,
        )
        clause.should_not be_nil
        clause.to_s.should contain("facet_money_value_as_numeric")
        clause.to_s.should_not contain("content->>'price'")

        # routes the currency operator on a money field to the ticker clause
        predicates = ScopePredicateParser.parse_where({"price__currency" => "USD"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, dispatch_definition,
        )
        clause.should eq("content#>>'{price,currency}' = $1")
        params.should eq(["USD"] of ::DB::Any)
        idx.should eq(2)

        # fails closed for between on a money field (single-string RHS cannot express two bounds)
        predicates = ScopePredicateParser.parse_where({"price__between" => "5"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, dispatch_definition,
        )
        clause.should eq("FALSE")
        params.should be_empty

        # fails closed for the currency operator on a non-money field
        predicates = ScopePredicateParser.parse_where({"name__currency" => "USD"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, dispatch_definition,
        )
        clause.should eq("FALSE")
        params.should be_empty

        # routes gte on a typed field to the numeric cast clause
        predicates = ScopePredicateParser.parse_where({"level__gte" => "5"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, dispatch_definition,
        )
        clause.should eq("jsonb_as_numeric(content->'level') >= $1::numeric")
        params.should eq(["5"] of ::DB::Any)
        idx.should eq(2)

        # falls back to a text comparison for gt on a text field
        predicates = ScopePredicateParser.parse_where({"name__gt" => "b"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, dispatch_definition,
        )
        clause.should eq("content->>'name' > $1")
        params.should eq(["b"] of ::DB::Any)
        idx.should eq(2)

        # routes contains on a period field to the tstzrange clause
        predicates = ScopePredicateParser.parse_where({"window__contains" => "2026-01-01T00:00:00Z"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, dispatch_definition,
        )
        clause.should_not be_nil
        clause.to_s.should contain("facet_tstzrange")
        clause.to_s.should contain("@>")
        params.should eq(["2026-01-01T00:00:00Z"] of ::DB::Any)

        # fails closed for a range operator without a definition
        predicates = ScopePredicateParser.parse_where({"window__contains" => "2026-01-01T00:00:00Z"})
        clause, _params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, nil,
        )
        clause.should eq("FALSE")
      end
    end

    describe "JSONB container fields (array / collection reference)" do
      it "emits array membership, overlaps, contains, null and self clauses and fails closed" do

        # emits any-membership for Eq against a non-empty resolved set on an array field
        predicates = ScopePredicateParser.parse_where({"tags" => "$my_tags"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_tags" => ["eng", "design"] of String}, 1, container_definition,
        )
        clause.should eq("(content->'tags' ? $1 OR content->'tags' ? $2)")
        params.should eq(["eng", "design"] of ::DB::Any)
        idx.should eq(3)

        # emits any-membership for Overlaps against a resolved set on an array field
        predicates = ScopePredicateParser.parse_where({"tags__overlaps" => "$my_tags"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_tags" => ["eng"] of String}, 1, container_definition,
        )
        clause.should eq("content->'tags' ? $1")
        params.should eq(["eng"] of ::DB::Any)

        # emits all-of for Contains against a resolved set on an array field
        predicates = ScopePredicateParser.parse_where({"tags__contains" => "$my_tags"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_tags" => ["eng", "design"] of String}, 1, container_definition,
        )
        clause.should eq("content->'tags' @> $1::jsonb")
        params.should eq(["[\"eng\",\"design\"]"] of ::DB::Any)

        # fails closed for Eq against an empty resolved set on an array field
        predicates = ScopePredicateParser.parse_where({"tags" => "$my_tags"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_tags" => [] of String}, 1, container_definition,
        )
        clause.should eq("FALSE")
        params.should be_empty

        # treats a missing set name as an empty set on an array field
        predicates = ScopePredicateParser.parse_where({"tags" => "$my_tags"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, container_definition,
        )
        clause.should eq("FALSE")
        params.should be_empty

        # emits element containment for a literal Eq on an array field
        predicates = ScopePredicateParser.parse_where({"tags__contains" => "eng"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, container_definition,
        )
        clause.should eq("content->'tags' @> $1::jsonb")
        params.should eq(["[\"eng\"]"] of ::DB::Any)

        # binds both $self principal forms for Eq on an array field
        predicates = ScopePredicateParser.parse_where({"tags" => "$self"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, container_definition,
        )
        clause.should eq("(content->'tags' ? $1 OR content->'tags' ? $2)")
        params.should eq(["account_1", "iam.Account.account_1"] of ::DB::Any)
        idx.should eq(3)

        # keeps $self forms alternative for Contains on an array field
        predicates = ScopePredicateParser.parse_where({"tags__contains" => "$self"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, container_definition,
        )
        clause.should eq(
          "(content->'tags' @> $1::jsonb OR content->'tags' @> $2::jsonb)"
        )
        params.should eq(["[\"account_1\"]", "[\"iam.Account.account_1\"]"] of ::DB::Any)
        idx.should eq(3)

        # fails closed for Contains against an empty resolved set on an array field
        predicates = ScopePredicateParser.parse_where({"tags__contains" => "$my_tags"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_tags" => [] of String}, 1, container_definition,
        )
        # A vacuous all-of would emit `@> '[]'::jsonb` and match every row.
        clause.should eq("FALSE")
        params.should be_empty

        # treats a missing set name as an empty set for Contains on an array field
        predicates = ScopePredicateParser.parse_where({"tags__contains" => "$my_tags"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, container_definition,
        )
        clause.should eq("FALSE")
        params.should be_empty

        # emits IS NULL for $null Eq on an array field
        predicates = ScopePredicateParser.parse_where({"tags" => "$null"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {} of String => Array(String), 1, container_definition,
        )
        # Text extraction, not the JSONB extract: `content->'tags'` returns
        # JSON null (not SQL NULL) for `{"tags": null}`.
        clause.should eq("content->>'tags' IS NULL")
        params.should be_empty
      end

      it "matches both absent and JSON-null arrays for $null Eq (regression)", tags: "db" do
        with_db do |db|
          ensure_domain(db, "crm")
          create_container_array_doctype(db)

          absent = create_container_board_doc(db, "absent", nil)
          cleared = create_container_board_doc(db, "cleared", nil)
          db.exec(
            "UPDATE projections SET content = content || '{\"tags\": null}'::jsonb " \
            "WHERE domain = 'crm' AND doc_type = 'DocBoard' AND id = $1",
            cleared,
          )
          create_container_board_doc(db, "tagged", ["eng"])

          predicates = ScopePredicateParser.parse_where({"tags" => "$null"})
          clause, params, _idx = ScopePredicateSql.build_clauses(
            predicates, ScopeContext.root("account_1"),
            {} of String => Array(String), 1, container_definition,
          )
          ids = db.query_all(
            "SELECT id FROM projections WHERE domain = 'crm' AND doc_type = 'DocBoard' AND deleted_at IS NULL AND #{clause}",
            args: params, as: String,
          )
          ids.should contain(absent)
          ids.should contain(cleared)
          ids.size.should eq(2)
        end
      end

      it "fails closed outside containers and expands collection references to bare and qualified forms" do

        # fails closed for operators outside the container surface
        {"tags__ne" => "eng", "tags__match" => "eng", "tags__gt" => "eng"}.each do |key, value|
          predicates = ScopePredicateParser.parse_where({key => value})
          clause, params, _idx = ScopePredicateSql.build_clauses(
            predicates, ScopeContext.new("account_1", "/engineering/"),
            {} of String => Array(String), 1, container_definition,
          )
          clause.should eq("FALSE")
          params.should be_empty
        end

        # expands a collection reference to bare + qualified stored forms for Eq
        predicates = ScopePredicateParser.parse_where({"machines" => "$my_machines"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_machines" => ["m1", "m2"] of String}, 1, container_definition,
        )
        clause.should eq(
          "(content->'machines' ? $1 OR content->'machines' ? $2 OR " \
          "content->'machines' ? $3 OR content->'machines' ? $4)"
        )
        params.should eq(["m1", "crm.Machine.m1", "m2", "crm.Machine.m2"] of ::DB::Any)

        # keeps already-qualified set values single-form for Eq
        predicates = ScopePredicateParser.parse_where({"machines" => "$my_machines"})
        clause, params, _idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_machines" => ["crm.Machine.m1"] of String}, 1, container_definition,
        )
        clause.should eq("(content->'machines' ? $1 OR content->'machines' ? $2)")
        params.should eq(["m1", "crm.Machine.m1"] of ::DB::Any)

        # combines Contains per value with form alternatives on a collection reference
        predicates = ScopePredicateParser.parse_where({"machines__contains" => "$my_machines"})
        clause, params, idx = ScopePredicateSql.build_clauses(
          predicates, ScopeContext.new("account_1", "/engineering/"),
          {"my_machines" => ["m1", "m2"] of String}, 1, container_definition,
        )
        clause.should eq(
          "((content->'machines' @> $1::jsonb OR content->'machines' @> $2::jsonb) AND " \
          "(content->'machines' @> $3::jsonb OR content->'machines' @> $4::jsonb))"
        )
        params.should eq([
          "[\"m1\"]", "[\"crm.Machine.m1\"]",
          "[\"m2\"]", "[\"crm.Machine.m2\"]",
        ] of ::DB::Any)
        idx.should eq(5)
      end

      it "matches rows whose array shares an element with the resolved set (regression)", tags: "db" do
        with_db do |db|
          ensure_domain(db, "crm")
          create_container_array_doctype(db)

          matched = create_container_board_doc(db, "mine", ["eng", "misc"])
          create_container_board_doc(db, "other", ["sales"])
          create_container_board_doc(db, "untagged", nil)

          predicates = ScopePredicateParser.parse_where({"tags__overlaps" => "$my_tags"})
          clause, params, _idx = ScopePredicateSql.build_clauses(
            predicates, ScopeContext.root("account_1"),
            {"my_tags" => ["eng", "design"] of String}, 1, container_definition,
          )
          ids = db.query_all(
            "SELECT id FROM projections WHERE domain = 'crm' AND doc_type = 'DocBoard' AND deleted_at IS NULL AND #{clause}",
            args: params, as: String,
          )
          ids.should eq([matched])
        end
      end
    end
  end
end
