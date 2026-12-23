# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/rbac"
require "../../src/document"
require "../../src/mutation/client"

# The parity suite — the "all features at once" proof of the unified
# predicate compiler. The same predicate runs twice against seeded rows:
# once as a user filter (`Document::FilterCompiler`, the strict surface)
# and once as a scope `where` (`ScopePredicateSql` over the shared core,
# the trusted surface). The two row sets must be identical, because both
# surfaces now compile through `Util::PredicateCompiler`.
#
# Three sections:
# - **User-twin cases** — a predicate both surfaces express; the row sets
#   must match exactly.
# - **Scope-only pinned outcomes** — value kinds the user grammar has no
#   form for (`$null`, `$self`, `$organizational_unit`, context sets,
#   `$doc_id`, `$parent_id`); each asserts an explicit row set.
# - **Gate-level refusals** — predicates at least one surface refuses;
#   each gate refuses at its own layer (the user surface with a 422, the
#   scope surface at authoring validation).
#
# The fixture keeps one row set for the whole suite. The `draft` rows pin
# the boolean contract: a `draft: "true"` filter is a text comparison on
# the JSONB extract, exactly like the seeded `editor_draft_domains` set.

private PARITY_DOMAIN  = "crm"
private PARITY_DOCTYPE = "ParityBoard"

# The in-memory definition. It mirrors the fixture doctype below; the
# compile paths read only the definition structure, so the suite stays
# hermetic (no `DefinitionStore` round-trip).
private def parity_definition : Facet::Doctype::DoctypeDefinition
  string_type = Facet::Doctype::FieldType.parse("string")
  enum_type = Facet::Doctype::FieldType.parse("enum")
  money_type = Facet::Doctype::FieldType.parse("money")
  integer_type = Facet::Doctype::FieldType.parse("integer")
  datetime_type = Facet::Doctype::FieldType.parse("datetime")
  array_type = Facet::Doctype::FieldType.parse("array")
  ref_type = Facet::Doctype::FieldType.parse("reference")
  bool_type = Facet::Doctype::FieldType.parse("boolean")
  Facet::Doctype::DoctypeDefinition.new(
    doctype: "ParityBoard",
    domain: "crm",
    fields: {
      "title"     => Facet::Doctype::FieldDefinition.new(type: string_type, filters: [Facet::Doctype::FilterCapability::Equality, Facet::Doctype::FilterCapability::TextSearch]),
      "status"    => Facet::Doctype::FieldDefinition.new(type: enum_type, values: [Facet::Doctype::EnumValue.new(key: "open"), Facet::Doctype::EnumValue.new(key: "closed")], filters: [Facet::Doctype::FilterCapability::Equality]),
      "owner"     => Facet::Doctype::FieldDefinition.new(type: ref_type, doctype: "crm.Machine", filters: [Facet::Doctype::FilterCapability::Equality]),
      "principal" => Facet::Doctype::FieldDefinition.new(type: ref_type, doctype: "iam.Account", filters: [Facet::Doctype::FilterCapability::Equality]),
      "owner_id"  => Facet::Doctype::FieldDefinition.new(type: string_type, filters: [Facet::Doctype::FilterCapability::Equality]),
      "amount"    => Facet::Doctype::FieldDefinition.new(type: money_type, filters: [Facet::Doctype::FilterCapability::Comparison, Facet::Doctype::FilterCapability::Currency]),
      "level"     => Facet::Doctype::FieldDefinition.new(type: integer_type, filters: [Facet::Doctype::FilterCapability::Equality, Facet::Doctype::FilterCapability::Comparison]),
      "due_at"    => Facet::Doctype::FieldDefinition.new(type: datetime_type, filters: [Facet::Doctype::FilterCapability::Comparison]),
      "tags"      => Facet::Doctype::FieldDefinition.new(type: array_type, filters: [Facet::Doctype::FilterCapability::Membership]),
      "machines"  => Facet::Doctype::FieldDefinition.new(type: ref_type, doctype: "crm.Machine", collection: true, filters: [Facet::Doctype::FilterCapability::Equality]),
      "unit"      => Facet::Doctype::FieldDefinition.new(type: string_type, filters: [Facet::Doctype::FilterCapability::Equality]),
      "draft"     => Facet::Doctype::FieldDefinition.new(type: bool_type, filters: [Facet::Doctype::FilterCapability::Equality]),
    } of String => Facet::Doctype::FieldDefinition,
    actions: {} of String => Facet::Doctype::ActionDefinition,
    scopes: {} of String => Facet::Doctype::NamedScope,
  )
end

# Creates the fixture doctype and the seven ParityBoard rows. Returns the
# row ids keyed `r1` .. `r7` (plus the linked child row). The rows cover,
# per field: bare and qualified reference forms, an absent field, a JSON
# null, both money currencies, every comparison edge, and the pattern
# characters `%` and `_`.
#
# - r1: full row — bare owner, USD 100, level 5, tags [eng, misc]
# - r2: qualified owner, qualified principal, USD 250, level 100
# - r3: minimal row — only title, status, level (everything else absent)
# - r4: bare owner `m3`, EUR 100 (same amount as r1), tags [eng]
# - r5: `a_b` title (literal underscore), tags [misc]
# - r6: `axb` title (the underscore's wildcard reading must not match r5)
# - r7: JSON null `owner_id` (the `$null` pin)
private def parity_setup(db) : Hash(String, String)
  Facet::Document::Create.call(db, "core", "DocType", parity_board_doctype_json, Facet::RBAC::AuthContext.system)

  ids = {} of String => String
  {
    "r1" => %({"title":"team-eng","status":"open","owner":"m1","owner_id":"acc_1","amount":{"value":"100","currency":"USD"},"level":5,"due_at":"2030-03-01T10:00:00Z","tags":["eng","misc"],"machines":["m1"],"unit":"/eng/","draft":true}),
    "r2" => %({"title":"at 100% done","status":"closed","owner":"crm.Machine.m2","principal":"iam.Account.acc_1","amount":{"value":"250","currency":"USD"},"level":100,"due_at":"2030-06-01T09:30:00Z","tags":["sales"],"machines":["crm.Machine.m2"],"unit":"/sales/","draft":false}),
    "r3" => %({"title":"plain row","status":"open","level":200}),
    "r4" => %({"title":"a%b literal","status":"closed","owner":"m3","owner_id":"acc_1","amount":{"value":"100","currency":"EUR"},"level":5,"due_at":"2030-03-01T10:00:00Z","tags":["eng"],"machines":["m1","m3"],"unit":"/eng/","draft":true}),
    "r5" => %({"title":"a_b literal","status":"open","tags":["misc"]}),
    "r6" => %({"title":"axb literal","status":"closed"}),
    "r7" => %({"title":"null owner","owner_id":null}),
  }.each do |key, content|
    ids[key] = parity_create_row(db, content)
  end

  # One child row linked to r1 through `meta.parent_id`, for the
  # `$parent_id` pin. (`Mutation::Client.create` returns the mutation id,
  # not the document id — the doc id is the one passed in.)
  ids["child"] = "parity_child"
  Facet::Mutation::Client.create(
    db, PARITY_DOMAIN, PARITY_DOCTYPE,
    doc_id: ids["child"],
    content: %({"title":"child row"}),
    meta: %({"parent_id": "#{ids["r1"]}"}),
    actioner_id: "system",
  )
  ids
end

private def parity_board_doctype_json : String
  %({
    "doctype": "ParityBoard",
    "domain": "crm",
    "schema_version": 1,
    "aggregate_root": true,
    "search": "{{ title }}",
    "fields": {
      "title":     {"type": "string", "filters": ["equality", "text_search"]},
      "status":    {"type": "enum", "values": [{"key": "open"}, {"key": "closed"}], "filters": ["equality"]},
      "owner":     {"type": "reference", "doctype": "crm.Machine", "filters": ["equality"]},
      "principal": {"type": "reference", "doctype": "iam.Account", "filters": ["equality"]},
      "owner_id":  {"type": "string", "filters": ["equality"]},
      "amount":    {"type": "money", "filters": ["comparison", "currency"]},
      "level":     {"type": "integer", "filters": ["equality", "comparison"]},
      "due_at":    {"type": "datetime", "filters": ["comparison"]},
      "tags":      {"type": "array", "items": {"type": "string"}, "filters": ["membership"]},
      "machines":  {"type": "reference", "doctype": "crm.Machine", "collection": true, "filters": ["equality"]},
      "unit":      {"type": "string", "filters": ["equality"]},
      "draft":     {"type": "boolean", "filters": ["equality"]}
    }
  })
end

private def parity_create_row(db, content : String) : String
  doc_id = "parity_#{Facet::Util::ScriptHelpers.ulid.tr("-", "")[0..12]}"
  Facet::Mutation::Client.create(
    db, PARITY_DOMAIN, PARITY_DOCTYPE,
    doc_id: doc_id,
    content: content,
    actioner_id: "system",
  )
  doc_id
end

# Runs one scope `where` map through the trusted surface and returns the
# matching row ids. `parity_setup` must have run on the same connection.
private def parity_scope_ids(
  db,
  where : Hash(String, String | Array(String)),
  scope_context : Facet::RBAC::ScopeContext,
  context_results : Hash(String, Array(String)),
) : Array(String)
  predicates = Facet::RBAC::ScopePredicateParser.parse_where(where)
  clause, params, _idx = Facet::RBAC::ScopePredicateSql.build_clauses(
    predicates, scope_context, context_results, 1, parity_definition,
  )
  db.query_all(
    "SELECT id FROM projections WHERE domain = '#{PARITY_DOMAIN}' AND doc_type = '#{PARITY_DOCTYPE}' AND deleted_at IS NULL AND #{clause} ORDER BY id",
    args: params, as: String,
  )
end

# Runs one user filter hash through the strict surface and returns the
# matching row ids.
private def parity_user_ids(db, filters : Hash(String, JSON::Any)) : Array(String)
  clauses, params = Facet::Document::FilterCompiler.compile(parity_definition, filters, 0)
  where = clauses.empty? ? "TRUE" : clauses.join(" AND ")
  db.query_all(
    "SELECT id FROM projections WHERE domain = '#{PARITY_DOMAIN}' AND doc_type = '#{PARITY_DOCTYPE}' AND deleted_at IS NULL AND #{where} ORDER BY id",
    args: params, as: String,
  )
end

private def parity_strings(items : Array(String)) : JSON::Any
  JSON::Any.new(items.map { |s| JSON::Any.new(s) })
end

# Asserts both surfaces return exactly `expected_ids` (sorted) for the
# same predicate.
private def parity_assert_twin(
  db,
  ids : Hash(String, String),
  scope_where : Hash(String, String | Array(String)),
  user_filters : Hash(String, JSON::Any),
  expected_keys : Array(String),
  scope_context : Facet::RBAC::ScopeContext = Facet::RBAC::ScopeContext.new("acc_1", "/eng/"),
  context_results : Hash(String, Array(String)) = {} of String => Array(String),
) : Nil
  expected = expected_keys.map { |k| ids[k] }.sort!
  parity_scope_ids(db, scope_where, scope_context, context_results).should eq(expected)
  parity_user_ids(db, user_filters).should eq(expected)
end

module Facet::RBAC
  describe "Predicate compilation parity (user filter vs scope where)", tags: "db" do
    # ── User-twin cases ────────────────────────────────────────────────

    it "matches eq and ne on a string identically on both surfaces" do
      with_db do |db|
        ids = parity_setup(db)
        parity_assert_twin(db, ids, {"title" => "team-eng"}, {"title" => JSON::Any.new("team-eng")}, ["r1"])
        parity_assert_twin(db, ids, {"title__ne" => "team-eng"}, {"title__ne" => JSON::Any.new("team-eng")}, ["r2", "r3", "r4", "r5", "r6", "r7", "child"])
      end
    end

    it "matches eq and ne on a reference with bare and qualified values identically" do
      with_db do |db|
        ids = parity_setup(db)
        parity_assert_twin(db, ids, {"owner" => "m1"}, {"owner" => JSON::Any.new("m1")}, ["r1"])
        parity_assert_twin(db, ids, {"owner" => "crm.Machine.m2"}, {"owner" => JSON::Any.new("crm.Machine.m2")}, ["r2"])
        parity_assert_twin(db, ids, {"owner__ne" => "m1"}, {"owner__ne" => JSON::Any.new("m1")}, ["r2", "r3", "r4", "r5", "r6", "r7", "child"])
      end
    end

    it "matches eq on integer and money numerically on both surfaces" do
      with_db do |db|
        ids = parity_setup(db)
        parity_assert_twin(db, ids, {"level" => "100"}, {"level__eq" => JSON::Any.new("100")}, ["r2"])
        # Money equality reads the numeric `value` member and ignores the
        # currency unless the filter carries a ticker — r1 (USD 100) and
        # r4 (EUR 100) both match a bare 100.
        parity_assert_twin(db, ids, {"amount" => "100"}, {"amount__eq" => JSON::Any.new("100")}, ["r1", "r4"])
        parity_assert_twin(db, ids, {"amount" => "USD 100"}, {"amount__eq" => JSON::Any.new("USD 100")}, ["r1"])
      end
    end

    it "matches numeric eq, ne, and in with non-canonical literals identically" do
      with_db do |db|
        ids = parity_setup(db)
        # A non-canonical literal (`100.0` vs the stored `100`) matches
        # through the numeric typed builder on both surfaces — the text
        # extract would compare it unequal and miss the row.
        parity_assert_twin(db, ids, {"level" => "100.0"}, {"level__eq" => JSON::Any.new("100.0")}, ["r2"])
        # The negation excludes r2 numerically too: every other row's level
        # is a different number or absent (an absent field is DISTINCT FROM
        # any bound on both surfaces).
        parity_assert_twin(db, ids, {"level__ne" => "100.0"}, {"level__ne" => JSON::Any.new("100.0")},
          ["r1", "r3", "r4", "r5", "r6", "r7", "child"])
        parity_assert_twin(db, ids, {"level__in" => ["100.0", "200"]},
          {"level__in" => parity_strings(["100.0", "200"])}, ["r2", "r3"])
      end
    end

    it "matches a set on an integer field through the numeric builder" do
      with_db do |db|
        ids = parity_setup(db)
        # No user twin exists for a set value; the pin is the numeric
        # semantics: the resolved set binds through jsonb_as_numeric, so a
        # non-canonical set entry still matches the stored number.
        rows = parity_scope_ids(db, {"level" => "$levels"},
          Facet::RBAC::ScopeContext.new("acc_1", "/eng/"),
          {"levels" => ["100.0"]})
        rows.sort.should eq([ids["r2"]])
      end
    end

    it "matches the ordering operators on integer identically" do
      with_db do |db|
        ids = parity_setup(db)
        parity_assert_twin(db, ids, {"level__gt" => "20"}, {"level__gt" => JSON::Any.new("20")}, ["r2", "r3"])
        parity_assert_twin(db, ids, {"level__gte" => "100"}, {"level__gte" => JSON::Any.new("100")}, ["r2", "r3"])
        parity_assert_twin(db, ids, {"level__lt" => "100"}, {"level__lt" => JSON::Any.new("100")}, ["r1", "r4"])
        parity_assert_twin(db, ids, {"level__lte" => "100"}, {"level__lte" => JSON::Any.new("100")}, ["r1", "r2", "r4"])
      end
    end

    it "normalizes an offset-bearing datetime bound the same way on both surfaces" do
      with_db do |db|
        ids = parity_setup(db)
        # +02:00 resolves to 2030-03-31T22:00:00Z on both paths — only r2
        # (June) is at or after it.
        parity_assert_twin(db, ids, {"due_at__gte" => "2030-04-01T00:00:00+02:00"},
          {"due_at__gte" => JSON::Any.new("2030-04-01T00:00:00+02:00")}, ["r2"])
        parity_assert_twin(db, ids, {"due_at__lt" => "2030-06-01T09:30:00Z"},
          {"due_at__lt" => JSON::Any.new("2030-06-01T09:30:00Z")}, ["r1", "r4"])
      end
    end

    it "resolves in arrays on text, enum, and reference fields identically (D3)" do
      with_db do |db|
        ids = parity_setup(db)
        parity_assert_twin(db, ids,
          {"title__in" => ["team-eng", "plain row"]},
          {"title__in" => parity_strings(["team-eng", "plain row"])}, ["r1", "r3"])
        parity_assert_twin(db, ids,
          {"status__in" => ["closed"]},
          {"status__in" => parity_strings(["closed"])}, ["r2", "r4", "r6"])
        # Mixed bare and qualified entries — each entry expands to its
        # stored forms, so both rows match on both surfaces.
        parity_assert_twin(db, ids,
          {"owner__in" => ["m1", "crm.Machine.m2"]},
          {"owner__in" => parity_strings(["m1", "crm.Machine.m2"])}, ["r1", "r2"])
      end
    end

    it "escapes % and _ in pattern values identically on both surfaces" do
      with_db do |db|
        ids = parity_setup(db)
        # `%` in the value is a literal, never a wildcard.
        parity_assert_twin(db, ids, {"title__match" => "%"}, {"title__match" => JSON::Any.new("%")}, ["r2", "r4"])
        parity_assert_twin(db, ids, {"title__starts_with" => "a_b"}, {"title__starts_with" => JSON::Any.new("a_b")}, ["r5"])
        parity_assert_twin(db, ids, {"title__starts_with" => "a%b"}, {"title__starts_with" => JSON::Any.new("a%b")}, ["r4"])
        parity_assert_twin(db, ids, {"title__match" => "a_b"}, {"title__match" => JSON::Any.new("a_b")}, ["r5"])
      end
    end

    it "serves container membership on array fields identically" do
      with_db do |db|
        ids = parity_setup(db)
        parity_assert_twin(db, ids, {"tags" => "eng"}, {"tags" => JSON::Any.new("eng")}, ["r1", "r4"])
        parity_assert_twin(db, ids, {"tags__contains" => "eng"}, {"tags__contains" => JSON::Any.new("eng")}, ["r1", "r4"])
        parity_assert_twin(db, ids, {"tags__overlaps" => "misc"}, {"tags__overlaps" => JSON::Any.new("misc")}, ["r1", "r5"])
      end
    end

    it "reads a multi-value container bound as any-element in scopes, all-of on the user surface" do
      with_db do |db|
        ids = parity_setup(db)
        # The scope grammar binds one value per predicate and OR-combines
        # the set's element tests: a set of two tags matches every row
        # holding at least one of them.
        rows = parity_scope_ids(db, {"tags" => "$my_tags"},
          Facet::RBAC::ScopeContext.new("acc_1", "/eng/"),
          {"my_tags" => ["eng", "misc"]})
        rows.sort.should eq([ids["r1"], ids["r4"], ids["r5"]].sort)
        # The user grammar reads eq on an array as an alias of contains —
        # the row must hold all of the values.
        rows = parity_user_ids(db, {"tags__eq" => parity_strings(["eng", "misc"])})
        rows.sort.should eq([ids["r1"]].sort)
      end
    end

    it "serves collection-reference equality with dual forms identically" do
      with_db do |db|
        ids = parity_setup(db)
        parity_assert_twin(db, ids, {"machines" => "m1"}, {"machines" => JSON::Any.new("m1")}, ["r1", "r4"])
        parity_assert_twin(db, ids, {"machines" => "crm.Machine.m2"}, {"machines" => JSON::Any.new("crm.Machine.m2")}, ["r2"])
      end
    end

    it "serves the currency operator on money identically" do
      with_db do |db|
        ids = parity_setup(db)
        parity_assert_twin(db, ids, {"amount__currency" => "USD"}, {"amount__currency" => JSON::Any.new("USD")}, ["r1", "r2"])
      end
    end

    it "keeps boolean eq on the text path identically (the editor_draft_domains contract)" do
      with_db do |db|
        ids = parity_setup(db)
        parity_assert_twin(db, ids, {"draft" => "true"}, {"draft" => JSON::Any.new("true")}, ["r1", "r4"])
      end
    end

    # ── Scope-only pinned outcomes ─────────────────────────────────────

    it "resolves $null eq to absent-or-null rows and $null ne to present rows" do
      with_db do |db|
        ids = parity_setup(db)
        rows = parity_scope_ids(db, {"owner_id" => "$null"}, ScopeContext.root("acc_1"), {} of String => Array(String))
        # r2 carries `principal`, not `owner_id` — its owner_id is absent.
        rows.sort.should eq([ids["r2"], ids["r3"], ids["r5"], ids["r6"], ids["r7"], ids["child"]].sort)
        rows = parity_scope_ids(db, {"owner_id__ne" => "$null"}, ScopeContext.root("acc_1"), {} of String => Array(String))
        rows.sort.should eq([ids["r1"], ids["r4"]].sort)
      end
    end

    it "binds $self to the qualified form on a reference and the bare form on a string" do
      with_db do |db|
        ids = parity_setup(db)
        rows = parity_scope_ids(db, {"principal" => "$self"}, ScopeContext.root("acc_1"), {} of String => Array(String))
        rows.should eq([ids["r2"]])
        rows = parity_scope_ids(db, {"owner_id" => "$self"}, ScopeContext.root("acc_1"), {} of String => Array(String))
        rows.sort.should eq([ids["r1"], ids["r4"]].sort)
      end
    end

    it "resolves $organizational_unit from the request scope context" do
      with_db do |db|
        ids = parity_setup(db)
        rows = parity_scope_ids(db, {"unit" => "$organizational_unit"}, ScopeContext.new("acc_1", "/eng/"), {} of String => Array(String))
        rows.sort.should eq([ids["r1"], ids["r4"]].sort)
      end
    end

    it "fails closed for an empty and an unresolved set under eq, ne, pattern, and container" do
      with_db do |db|
        parity_setup(db)
        ctx = ScopeContext.root("acc_1")
        {"title" => "$ghost", "title__ne" => "$ghost", "title__match" => "$ghost", "tags__overlaps" => "$ghost"}.each do |key, value|
          parity_scope_ids(db, {key => value}, ctx, {} of String => Array(String)).should be_empty
          parity_scope_ids(db, {key => value}, ctx, {"ghost" => [] of String}).should be_empty
        end
      end
    end

    it "resolves $doc_id as a literal and through a set" do
      with_db do |db|
        ids = parity_setup(db)
        rows = parity_scope_ids(db, {"$doc_id" => ids["r1"]}, ScopeContext.root("acc_1"), {} of String => Array(String))
        rows.should eq([ids["r1"]])
        rows = parity_scope_ids(db, {"$doc_id" => "$known"}, ScopeContext.root("acc_1"), {"known" => [ids["r1"], ids["r3"]]})
        rows.sort.should eq([ids["r1"], ids["r3"]].sort)
      end
    end

    it "resolves $parent_id to the composition linkage" do
      with_db do |db|
        ids = parity_setup(db)
        rows = parity_scope_ids(db, {"$parent_id" => ids["r1"]}, ScopeContext.root("acc_1"), {} of String => Array(String))
        rows.should eq([ids["child"]])
      end
    end

    it "matches a pattern against a multi-value set per value, with % literal" do
      with_db do |db|
        ids = parity_setup(db)
        # The old comma-join ILIKEd one bind ("eng,100%") and matched
        # nothing; the fixed emitter ORs one escaped ILIKE per value.
        rows = parity_scope_ids(db, {"title__match" => "$teams"}, ScopeContext.root("acc_1"),
          {"teams" => ["eng", "100%"] of String})
        rows.sort.should eq([ids["r1"], ids["r2"]].sort)
      end
    end

    # ── Gate-level refusals ────────────────────────────────────────────

    it "refuses ne on money at both gates" do
      with_db do |db|
        parity_setup(db)
        defn = parity_definition
        expect_raises(Facet::Util::FilterClauses::FilterGrammarError) do
          Facet::Document::FilterCompiler.compile(defn, {"amount__ne" => JSON::Any.new("100")}, 0)
        end

        defn.scopes["g"] = Facet::Doctype::NamedScope.new(
          name: "g",
          where: {"amount__ne" => "100"} of String => String | Array(String),
        )
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.any?(&.message.includes?("__ne")).should be_true
      end
    end

    it "refuses contains on a collection reference at both gates" do
      with_db do |db|
        parity_setup(db)
        defn = parity_definition
        expect_raises(Facet::Util::FilterClauses::FilterGrammarError) do
          Facet::Document::FilterCompiler.compile(defn, {"machines__contains" => JSON::Any.new("m1")}, 0)
        end

        defn.scopes["g"] = Facet::Doctype::NamedScope.new(
          name: "g",
          where: {"machines__contains" => "$my_teams"} of String => String | Array(String),
        )
        errors = [] of Facet::ValidationError
        sets = {"my_teams" => ContextSet.new(name: "my_teams", from: "T", where: {"account" => "$self"} of String => String | Array(String), select_field: "id")}
        Validator.validate_named_scopes(defn, sets, errors)
        errors.any?(&.message.includes?("collection reference")).should be_true
      end
    end

    it "keeps the between asymmetry: the user surface serves it, scope authoring refuses it" do
      with_db do |db|
        ids = parity_setup(db)
        # The user surface serves between with a two-bound array.
        rows = parity_user_ids(db, {"level__between" => parity_strings(["5", "100"])})
        rows.sort.should eq([ids["r1"], ids["r2"], ids["r4"]].sort)

        # The scope grammar binds one value per predicate, so authoring
        # refuses between loud instead of letting the runtime fail closed.
        defn = parity_definition
        defn.scopes["g"] = Facet::Doctype::NamedScope.new(
          name: "g",
          where: {"level__between" => "5"} of String => String | Array(String),
        )
        errors = [] of Facet::ValidationError
        Validator.validate_named_scopes(defn, {} of String => ContextSet, errors)
        errors.any?(&.message.includes?("two bounds")).should be_true
      end
    end
  end
end
