# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "json"
require "db"
require "../../src/doctype/replicate_config"
require "../../src/doctype/field_type"
require "../../src/doctype/field_types/string_type"
require "../../src/doctype/field_types/money_type"
require "../../src/doctype/field_types/array_type"
require "../../src/doctype/field_types/reference_type"
require "../../src/doctype/field_types/integer_type"
require "../../src/doctype/doctype_definition"
require "../../src/util/money"
require "../../src/util/predicate_compiler"

# Unit spec for `Util::PredicateCompiler` — the shared filter core.
# Pure logic: no database, no HTTP.
#
# Two surfaces are pinned here:
# - `compile_user_filters` — the raw `field__op` grammar. The scalar
#   examples absorb the clause examples of the old `Util::FilterSet` spec.
# - `compile_predicates` — the resolved-predicate model that the RBAC
#   scope surfaces feed in trusted mode.

alias PC = Facet::Util::PredicateCompiler
alias Op = Facet::Doctype::Operator
alias PredicateDef = Facet::Doctype::DoctypeDefinition
alias PredicateFieldDef = Facet::Doctype::FieldDefinition

# Top-level fixture helpers (Crystal forbids `def` inside `describe`).
# `private` keeps them file-scoped: the same names exist in
# spec/document/filter_compiler_spec.cr (see spec_defs_check).

private def jv(raw) : JSON::Any
  JSON::Any.new(raw)
end

private def jarr(items : Array(JSON::Any)) : JSON::Any
  JSON::Any.new(items)
end

# A definition with string-only comparison fields. A string field keeps
# the scalar text path; an integer field would route to the typed
# builder instead.
def scalar_definition : PredicateDef
  fields = {
    "amount" => PredicateFieldDef.new(type: Facet::Doctype::StringType.new, filters: [Facet::Doctype::FilterCapability::Comparison]),
    "status" => PredicateFieldDef.new(type: Facet::Doctype::StringType.new, filters: [Facet::Doctype::FilterCapability::Comparison]),
    "name"   => PredicateFieldDef.new(type: Facet::Doctype::StringType.new, filters: [Facet::Doctype::FilterCapability::Comparison]),
    "due_at" => PredicateFieldDef.new(type: Facet::Doctype::StringType.new, filters: [Facet::Doctype::FilterCapability::Comparison]),
  } of String => PredicateFieldDef
  PredicateDef.new(doctype: "Thing", domain: "core", fields: fields)
end

# A definition with one field per clause family the resolved model serves.
def unit_definition : PredicateDef
  fields = {
    "f"        => PredicateFieldDef.new(type: Facet::Doctype::StringType.new, filters: [Facet::Doctype::FilterCapability::Equality]),
    "name"     => PredicateFieldDef.new(type: Facet::Doctype::StringType.new, filters: [Facet::Doctype::FilterCapability::Comparison]),
    "price"    => PredicateFieldDef.new(type: Facet::Doctype::MoneyType.new, filters: [Facet::Doctype::FilterCapability::Comparison, Facet::Doctype::FilterCapability::Currency]),
    "level"    => PredicateFieldDef.new(type: Facet::Doctype::IntegerType.new, filters: [Facet::Doctype::FilterCapability::Equality, Facet::Doctype::FilterCapability::Comparison]),
    "tags"     => PredicateFieldDef.new(type: Facet::Doctype::ArrayType.new, filters: [Facet::Doctype::FilterCapability::Membership]),
    "company"  => PredicateFieldDef.new(type: Facet::Doctype::ReferenceType.new, doctype: "crm.Company", filters: [Facet::Doctype::FilterCapability::Equality]),
    "machines" => PredicateFieldDef.new(type: Facet::Doctype::ReferenceType.new, doctype: "crm.Machine", collection: true, filters: [Facet::Doctype::FilterCapability::Equality]),
  } of String => PredicateFieldDef
  PredicateDef.new(doctype: "Unit", domain: "core", fields: fields)
end

# Builds one resolved predicate.
def rp(field : String, operator : Op, value : PC::ResolvedValue) : PC::ResolvedPredicate
  PC::ResolvedPredicate.new(field, operator, value)
end

# Builds one resolved predicate carrying the numeric marker.
def numeric_rp(field : String, operator : Op, value : PC::ResolvedValue) : PC::ResolvedPredicate
  PC::ResolvedPredicate.new(field, operator, value, numeric: true)
end

# The placeholder list of one membership group, `$from` through `$to`.
def placeholders(from : Int32, to : Int32) : String
  (from..to).map { |i| "$#{i}" }.join(", ")
end

describe Facet::Util::PredicateCompiler do
  # Money filters check tickers against the currency registry. Pure specs
  # run without it, so a USD ticker is registered here.
  Facet::Util::Currency.register({"USD" => Facet::Util::Currency.new(ticker: "USD", symbol: "$", name: "US Dollar", digits: 2)})

  # ── Scalar emitters (absorbed FilterSet) ──────────────────────────────

  describe "scalar emitters (absorbed FilterSet)" do
    definition = scalar_definition

    it "compiles __gt with an integer value through the bigint cast" do
      clauses, params = PC.compile_user_filters(definition, {"amount__gt" => jv(25_i64)})
      clauses.should eq(["(content->>'amount')::bigint > $1::bigint"])
      params.should eq([25_i64])
    end

    it "compiles __gte with an integer value" do
      clauses, params = PC.compile_user_filters(definition, {"amount__gte" => jv(18_i64)})
      clauses.should eq(["(content->>'amount')::bigint >= $1::bigint"])
      params.should eq([18_i64])
    end

    it "compiles __lt with an integer value" do
      clauses, params = PC.compile_user_filters(definition, {"amount__lt" => jv(65_i64)})
      clauses.should eq(["(content->>'amount')::bigint < $1::bigint"])
      params.should eq([65_i64])
    end

    it "compiles __lte with an integer value" do
      clauses, params = PC.compile_user_filters(definition, {"amount__lte" => jv(100_i64)})
      clauses.should eq(["(content->>'amount')::bigint <= $1::bigint"])
      params.should eq([100_i64])
    end

    it "compiles __gt with a float value through the numeric cast" do
      clauses, params = PC.compile_user_filters(definition, {"amount__gt" => jv(9.99_f64)})
      clauses.should eq(["(content->>'amount')::numeric > $1::numeric"])
      params.should eq([9.99_f64])
    end

    it "compiles a boolean value through the boolean cast" do
      clauses, params = PC.compile_user_filters(definition, {"amount__gte" => jv(true)})
      clauses.should eq(["(content->>'amount')::boolean >= $1::boolean"])
      params.should eq([true])
    end

    it "compiles a string value as a bare text comparison" do
      clauses, params = PC.compile_user_filters(definition, {"amount__gt" => jv("Alice")})
      clauses.should eq(["content->>'amount' > $1"])
      params.should eq(["Alice"])
    end

    it "compiles __between with integer bounds" do
      clauses, params = PC.compile_user_filters(definition, {"amount__between" => jarr([jv(18_i64), jv(65_i64)])})
      clauses.should eq(["(content->>'amount')::bigint BETWEEN $1::bigint AND $2::bigint"])
      params.should eq([18_i64, 65_i64])
    end

    it "compiles __between with string bounds and respects the offset" do
      clauses, params = PC.compile_user_filters(definition,
        {"due_at__between" => jarr([jv("2026-01-01"), jv("2026-12-31")])}, offset: 3)
      clauses.should eq(["content->>'due_at' BETWEEN $4 AND $5"])
      params.should eq(["2026-01-01", "2026-12-31"])
    end

    it "degrades a malformed between value to FALSE (non-array)" do
      clauses, params = PC.compile_user_filters(definition, {"amount__between" => jv("oops")})
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end

    it "degrades a malformed between value to FALSE (wrong length)" do
      clauses, params = PC.compile_user_filters(definition, {"amount__between" => jarr([jv(1_i64)])})
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end

    it "compiles __in with one bind per entry and respects the offset" do
      clauses, params = PC.compile_user_filters(definition,
        {"status__in" => jarr([jv("open"), jv("won")])}, offset: 2)
      clauses.should eq(["content->>'status' = ANY(ARRAY[$3, $4])"])
      params.should eq(["open", "won"])
    end

    it "binds __in entries through bind_scalar with insertion order kept" do
      clauses, params = PC.compile_user_filters(definition,
        {"status__in" => jarr([jv("open"), jv(2_i64), jv(true)])})
      clauses.should eq(["content->>'status' = ANY(ARRAY[$1, $2, $3])"])
      params.should eq(["open", 2_i64, true])
    end

    it "degrades __in to FALSE for a non-array value" do
      clauses, params = PC.compile_user_filters(definition, {"status__in" => jv("open")})
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end

    it "degrades __in to FALSE for an empty array" do
      clauses, params = PC.compile_user_filters(definition, {"status__in" => jarr([] of JSON::Any)})
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end

    it "degrades __in to FALSE over the value bound" do
      over = Array.new(Facet::Util::FilterSet::MAX_IN_VALUES + 1) { |i| jv("v#{i}") }
      clauses, params = PC.compile_user_filters(definition, {"status__in" => JSON::Any.new(over)})
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end

    it "compiles __eq" do
      clauses, params = PC.compile_user_filters(definition, {"status__eq" => jv("archived")})
      clauses.should eq(["content->>'status' = $1"])
      params.should eq(["archived"])
    end

    it "compiles __ne" do
      clauses, params = PC.compile_user_filters(definition, {"status__ne" => jv("archived")})
      clauses.should eq(["content->>'status' IS DISTINCT FROM $1"])
      params.should eq(["archived"])
    end

    it "compiles __match as an escaped ILIKE pattern" do
      clauses, params = PC.compile_user_filters(definition, {"name__match" => jv("smith")})
      clauses.should eq(["content->>'name' ILIKE '%' || $1 || '%' ESCAPE '\\'"])
      params.should eq(["smith"])
    end

    it "escapes LIKE special characters in the bound __match value" do
      # The pattern emitter owns the escape: the bind escapes the raw value
      # exactly once, so `%` and `_` match literally, never as wildcards.
      clauses, params = PC.compile_user_filters(definition, {"name__match" => jv("%_")})
      clauses.should eq(["content->>'name' ILIKE '%' || $1 || '%' ESCAPE '\\'"])
      params.should eq(["\\%\\_"])
    end

    it "compiles __starts_with as an escaped prefix ILIKE pattern" do
      clauses, params = PC.compile_user_filters(definition, {"name__starts_with" => jv("Al")})
      clauses.should eq(["content->>'name' ILIKE $1 || '%' ESCAPE '\\'"])
      params.should eq(["Al"])
    end

    it "compiles a bare filter key as equality" do
      clauses, params = PC.compile_user_filters(definition, {"status" => jv("active")})
      clauses.should eq(["content->>'status' = $1"])
      params.should eq(["active"])
    end

    it "AND-combines multiple filters with sequential placeholders" do
      clauses, params = PC.compile_user_filters(definition, {
        "status__eq"  => jv("active"),
        "amount__gte" => jv(18_i64),
        "name__match" => jv("a"),
      })
      clauses.should eq([
        "content->>'status' = $1",
        "(content->>'amount')::bigint >= $2::bigint",
        "content->>'name' ILIKE '%' || $3 || '%' ESCAPE '\\'",
      ])
      params.should eq(["active", 18_i64, "a"])
    end

    it "shifts placeholder numbering by the offset" do
      clauses, params = PC.compile_user_filters(definition, {
        "status__eq"  => jv("active"),
        "amount__gte" => jv(18_i64),
        "name__match" => jv("a"),
      }, offset: 5)
      clauses.should eq([
        "content->>'status' = $6",
        "(content->>'amount')::bigint >= $7::bigint",
        "content->>'name' ILIKE '%' || $8 || '%' ESCAPE '\\'",
      ])
      params.should eq(["active", 18_i64, "a"])
    end

    it "binds user values as parameters, never inline" do
      clauses, params = PC.compile_user_filters(definition, {"name__eq" => jv("O'Brien")})
      clauses.should eq(["content->>'name' = $1"])
      params.should eq(["O'Brien"])
    end
  end

  # ── The resolved-predicate model ──────────────────────────────────────

  describe "compile_predicates" do
    definition = unit_definition

    it "returns empty clauses and params for an empty predicate list" do
      clauses, params = PC.compile_predicates([] of PC::ResolvedPredicate, definition)
      clauses.should eq([] of String)
      params.should eq([] of ::DB::Any)
    end

    describe "forms values" do
      it "compiles eq with a single form" do
        clauses, params = PC.compile_predicates([rp("f", Op::Eq, PC::ResolvedValue.single("v"))], definition)
        clauses.should eq(["content->>'f' = $1"])
        params.should eq(["v"])
      end

      it "OR-combines the dual forms of one logical value under eq" do
        value = PC::ResolvedValue.forms([[PC::Form.new("bare"), PC::Form.new("crm.T.bare")]])
        clauses, params = PC.compile_predicates([rp("f", Op::Eq, value)], definition)
        clauses.should eq(["(content->>'f' = $1 OR content->>'f' = $2)"])
        params.should eq(["bare", "crm.T.bare"])
      end

      it "compiles ne with a single form" do
        clauses, params = PC.compile_predicates([rp("f", Op::Ne, PC::ResolvedValue.single("v"))], definition)
        clauses.should eq(["content->>'f' IS DISTINCT FROM $1"])
        params.should eq(["v"])
      end

      it "AND-combines the dual forms of one logical value under ne" do
        value = PC::ResolvedValue.forms([[PC::Form.new("bare"), PC::Form.new("crm.T.bare")]])
        clauses, params = PC.compile_predicates([rp("f", Op::Ne, value)], definition)
        clauses.should eq(["(content->>'f' IS DISTINCT FROM $1 AND content->>'f' IS DISTINCT FROM $2)"])
        params.should eq(["bare", "crm.T.bare"])
      end

      it "compiles eq against a set as chunked membership" do
        value = PC::ResolvedValue.forms([[PC::Form.new("a")], [PC::Form.new("b")]])
        clauses, params = PC.compile_predicates([rp("f", Op::Eq, value)], definition)
        clauses.should eq(["content->>'f' = ANY(ARRAY[$1, $2])"])
        params.should eq(["a", "b"])
      end

      it "compiles ne against a set as negated membership, never IS DISTINCT FROM" do
        value = PC::ResolvedValue.forms([[PC::Form.new("a")], [PC::Form.new("b")]])
        clauses, params = PC.compile_predicates([rp("f", Op::Ne, value)], definition)
        clauses.should eq(["NOT (content->>'f' = ANY(ARRAY[$1, $2]))"])
        params.should eq(["a", "b"])
      end

      it "splits a 1001-value set into two OR-combined groups" do
        values = Array.new(1001) { |i| [PC::Form.new("v#{i}")] }
        clauses, params = PC.compile_predicates([rp("f", Op::Eq, PC::ResolvedValue.forms(values))], definition)
        clauses.should eq([
          "(content->>'f' = ANY(ARRAY[#{placeholders(1, 1000)}]) OR " +
          "content->>'f' = ANY(ARRAY[$1001]))",
        ])
        params.size.should eq(1001)
        params.first.should eq("v0")
        params.last.should eq("v1000")
      end

      it "splits a 2001-value set into three OR-combined groups" do
        values = Array.new(2001) { |i| [PC::Form.new("v#{i}")] }
        clauses, params = PC.compile_predicates([rp("f", Op::Eq, PC::ResolvedValue.forms(values))], definition)
        clauses.should eq([
          "(content->>'f' = ANY(ARRAY[#{placeholders(1, 1000)}]) OR " +
          "content->>'f' = ANY(ARRAY[#{placeholders(1001, 2000)}]) OR " +
          "content->>'f' = ANY(ARRAY[$2001]))",
        ])
        params.size.should eq(2001)
      end

      it "AND-combines the negated groups of a negated 1001-value set" do
        values = Array.new(1001) { |i| [PC::Form.new("v#{i}")] }
        clauses, params = PC.compile_predicates([rp("f", Op::Ne, PC::ResolvedValue.forms(values))], definition)
        clauses.should eq([
          "NOT (content->>'f' = ANY(ARRAY[#{placeholders(1, 1000)}])) AND " +
          "NOT (content->>'f' = ANY(ARRAY[$1001]))",
        ])
        params.size.should eq(1001)
      end
    end

    describe "pattern operators" do
      it "OR-combines per-value ILIKE fragments for a multi-value match" do
        value = PC::ResolvedValue.forms([[PC::Form.new("al%")], [PC::Form.new("bo_")]])
        clauses, params = PC.compile_predicates([rp("f", Op::Match, value)], definition)
        clauses.should eq([
          "(content->>'f' ILIKE '%' || $1 || '%' ESCAPE '\\' OR " +
          "content->>'f' ILIKE '%' || $2 || '%' ESCAPE '\\')",
        ])
        params.should eq(["al\\%", "bo\\_"])
      end

      it "wraps a multi-value starts_with as a prefix pattern per value" do
        value = PC::ResolvedValue.forms([[PC::Form.new("al")], [PC::Form.new("bo")]])
        clauses, params = PC.compile_predicates([rp("f", Op::StartsWith, value)], definition)
        clauses.should eq([
          "(content->>'f' ILIKE $1 || '%' ESCAPE '\\' OR " +
          "content->>'f' ILIKE $2 || '%' ESCAPE '\\')",
        ])
        params.should eq(["al", "bo"])
      end

      it "escapes LIKE special characters in the pattern bind" do
        clauses, params = PC.compile_predicates([rp("f", Op::Match, PC::ResolvedValue.single("50%"))], definition)
        clauses.should eq(["content->>'f' ILIKE '%' || $1 || '%' ESCAPE '\\'"])
        params.should eq(["50\\%"])
      end
    end

    describe "null value kind" do
      it "reads eq as IS NULL" do
        clauses, params = PC.compile_predicates([rp("f", Op::Eq, PC::ResolvedValue.null)], definition)
        clauses.should eq(["content->>'f' IS NULL"])
        params.should eq([] of ::DB::Any)
      end

      it "reads ne as IS NOT NULL" do
        clauses, params = PC.compile_predicates([rp("f", Op::Ne, PC::ResolvedValue.null)], definition)
        clauses.should eq(["content->>'f' IS NOT NULL"])
        params.should eq([] of ::DB::Any)
      end

      it "fails closed under match" do
        clauses, params = PC.compile_predicates([rp("f", Op::Match, PC::ResolvedValue.null)], definition)
        clauses.should eq(["FALSE"])
        params.should eq([] of ::DB::Any)
      end
    end

    describe "unsatisfiable value kind" do
      it "emits FALSE under eq, ne, match and in" do
        [Op::Eq, Op::Ne, Op::Match, Op::In].each do |operator|
          clauses, params = PC.compile_predicates([rp("f", operator, PC::ResolvedValue.unsatisfiable)], definition)
          clauses.should eq(["FALSE"])
          params.should eq([] of ::DB::Any)
        end
      end
    end

    describe "nil-definition contract" do
      it "compiles eq, ne and the pattern operators without a definition" do
        clauses, params = PC.compile_predicates([rp("f", Op::Eq, PC::ResolvedValue.single("v"))], nil)
        clauses.should eq(["content->>'f' = $1"])
        params.should eq(["v"])

        clauses, _params = PC.compile_predicates([rp("f", Op::Ne, PC::ResolvedValue.single("v"))], nil)
        clauses.should eq(["content->>'f' IS DISTINCT FROM $1"])

        clauses, _params = PC.compile_predicates([rp("f", Op::Match, PC::ResolvedValue.single("v"))], nil)
        clauses.should eq(["content->>'f' ILIKE '%' || $1 || '%' ESCAPE '\\'"])

        clauses, params = PC.compile_predicates([rp("f", Op::StartsWith, PC::ResolvedValue.single("v"))], nil)
        clauses.should eq(["content->>'f' ILIKE $1 || '%' ESCAPE '\\'"])
        params.should eq(["v"])
      end

      it "degrades in to FALSE without a definition" do
        value = PC::ResolvedValue.forms([[PC::Form.new("a")], [PC::Form.new("b")]])
        clauses, params = PC.compile_predicates([rp("f", Op::In, value)], nil)
        clauses.should eq(["FALSE"])
        params.should eq([] of ::DB::Any)
      end

      it "serves in against a definition with chunked membership" do
        value = PC::ResolvedValue.forms([[PC::Form.new("a")], [PC::Form.new("b")]])
        clauses, params = PC.compile_predicates([rp("f", Op::In, value)], definition)
        clauses.should eq(["content->>'f' = ANY(ARRAY[$1, $2])"])
        params.should eq(["a", "b"])
      end
    end

    describe "numeric forms routing (marked data values on integer fields)" do
      it "binds a marked eq against jsonb_as_numeric with the numeric cast" do
        value = PC::ResolvedValue.forms([[PC::Form.new("100.0")]])
        clauses, params = PC.compile_predicates([numeric_rp("level", Op::Eq, value)], definition)
        clauses.should eq(["jsonb_as_numeric(content->'level') = $1::numeric"])
        params.should eq(["100.0"])
      end

      it "binds a marked single ne as a numeric IS DISTINCT FROM (the user path shape)" do
        value = PC::ResolvedValue.forms([[PC::Form.new("100.0")]])
        clauses, params = PC.compile_predicates([numeric_rp("level", Op::Ne, value)], definition)
        clauses.should eq(["jsonb_as_numeric(content->'level') IS DISTINCT FROM $1::numeric"])
        params.should eq(["100.0"])
      end

      it "binds a marked set eq as numeric chunked membership" do
        value = PC::ResolvedValue.forms([[PC::Form.new("100.0")], [PC::Form.new("200")]])
        clauses, params = PC.compile_predicates([numeric_rp("level", Op::Eq, value)], definition)
        clauses.should eq(["jsonb_as_numeric(content->'level') = ANY(ARRAY[$1::numeric, $2::numeric])"])
        params.should eq(["100.0", "200"])
      end

      it "keeps a marked set ne as negated numeric membership, never IS DISTINCT FROM" do
        value = PC::ResolvedValue.forms([[PC::Form.new("100.0")], [PC::Form.new("200")]])
        clauses, params = PC.compile_predicates([numeric_rp("level", Op::Ne, value)], definition)
        clauses.should eq(["NOT (jsonb_as_numeric(content->'level') = ANY(ARRAY[$1::numeric, $2::numeric]))"])
        params.should eq(["100.0", "200"])
      end

      it "routes a marked in as numeric membership" do
        value = PC::ResolvedValue.forms([[PC::Form.new("100.0")], [PC::Form.new("200")]])
        clauses, params = PC.compile_predicates([numeric_rp("level", Op::In, value)], definition)
        clauses.should eq(["jsonb_as_numeric(content->'level') = ANY(ARRAY[$1::numeric, $2::numeric])"])
        params.should eq(["100.0", "200"])
      end

      it "keeps an unmarked predicate on the scalar text path" do
        value = PC::ResolvedValue.forms([[PC::Form.new("100.0")]])
        clauses, params = PC.compile_predicates([rp("level", Op::Eq, value)], definition)
        clauses.should eq(["content->>'level' = $1"])
        params.should eq(["100.0"])
      end

      it "keeps a marked predicate on the text path when the field does not route numeric" do
        value = PC::ResolvedValue.forms([[PC::Form.new("x")]])
        clauses, params = PC.compile_predicates([numeric_rp("f", Op::Eq, value)], definition)
        clauses.should eq(["content->>'f' = $1"])
        params.should eq(["x"])
      end

      it "fails closed when a marked bind is not a numeric literal" do
        value = PC::ResolvedValue.forms([[PC::Form.new("abc")]])
        clauses, params = PC.compile_predicates([numeric_rp("level", Op::Eq, value)], definition)
        clauses.should eq(["FALSE"])
        params.should be_empty
      end

      it "fails closed when any entry of a marked set is not numeric" do
        value = PC::ResolvedValue.forms([[PC::Form.new("100")], [PC::Form.new("oops")]])
        clauses, params = PC.compile_predicates([numeric_rp("level", Op::In, value)], definition)
        clauses.should eq(["FALSE"])
        params.should be_empty
      end
    end

    describe "reserved fields" do
      it "reads the id field from the row id column" do
        clauses, params = PC.compile_predicates([rp("id", Op::Eq, PC::ResolvedValue.single("abc"))], definition)
        clauses.should eq(["id = $1"])
        params.should eq(["abc"])
      end

      it "reads the parent_id field from the meta column" do
        clauses, params = PC.compile_predicates([rp("parent_id", Op::Eq, PC::ResolvedValue.single("p1"))], definition)
        clauses.should eq(["meta->>'parent_id' = $1"])
        params.should eq(["p1"])
      end
    end

    describe "raw ordering values" do
      it "compiles gt on a text field as a text comparison" do
        clauses, params = PC.compile_predicates([rp("name", Op::Gt, PC::ResolvedValue.raw(jv("b")))], definition)
        clauses.should eq(["content->>'name' > $1"])
        params.should eq(["b"])
      end

      it "routes gt on a money field through the numeric money LHS" do
        clauses, params = PC.compile_predicates([rp("price", Op::Gt, PC::ResolvedValue.raw(jv("5.5")))], definition)
        clauses.should eq(["facet_money_value_as_numeric(content->'price') > $1::numeric"])
        params.should eq(["5.5"])
      end

      it "adds the currency predicate for a currency-prefixed money value" do
        clauses, params = PC.compile_predicates([rp("price", Op::Gt, PC::ResolvedValue.raw(jv("USD 5.5")))], definition)
        clauses.should eq([
          "facet_money_value_as_numeric(content->'price') > $1::numeric AND " +
          "content#>>'{price,currency}' = $2",
        ])
        params.should eq(["5.5", "USD"])
      end

      it "degrades gt to FALSE without a definition" do
        clauses, params = PC.compile_predicates([rp("price", Op::Gt, PC::ResolvedValue.raw(jv("5.50")))], nil)
        clauses.should eq(["FALSE"])
        params.should eq([] of ::DB::Any)
      end

      it "refuses text between in trusted mode" do
        value = PC::ResolvedValue.raw(jarr([jv("a"), jv("b")]))
        clauses, params = PC.compile_predicates([rp("name", Op::Between, value)], definition)
        clauses.should eq(["FALSE"])
        params.should eq([] of ::DB::Any)
      end

      it "serves text between in strict mode" do
        value = PC::ResolvedValue.raw(jarr([jv("a"), jv("b")]))
        clauses, params = PC.compile_predicates([rp("name", Op::Between, value)], definition, strict: true)
        clauses.should eq(["content->>'name' BETWEEN $1 AND $2"])
        params.should eq(["a", "b"])
      end
    end

    describe "money value errors" do
      it "degrades an unregistered ticker to FALSE in trusted mode" do
        clauses, params = PC.compile_predicates([rp("price", Op::Eq, PC::ResolvedValue.raw(jv("XYZ 1.0")))], definition)
        clauses.should eq(["FALSE"])
        params.should eq([] of ::DB::Any)
      end

      it "raises MoneyFilterError in strict mode" do
        expect_raises(Facet::Util::FilterClauses::MoneyFilterError) do
          PC.compile_predicates([rp("price", Op::Eq, PC::ResolvedValue.raw(jv("XYZ 1.0")))], definition, strict: true)
        end
      end
    end

    describe "container emission" do
      it "binds all-of containment as one jsonb array for single-form values" do
        value = PC::ResolvedValue.forms([[PC::Form.new("a")], [PC::Form.new("b")]])
        clauses, params = PC.compile_predicates([rp("tags", Op::Contains, value)], definition)
        clauses.should eq(["content->'tags' @> $1::jsonb"])
        params.should eq(["[\"a\",\"b\"]"])
      end

      it "binds a single-value containment as a one-element jsonb array" do
        value = PC::ResolvedValue.forms([[PC::Form.new("a")]])
        clauses, params = PC.compile_predicates([rp("tags", Op::Contains, value)], definition)
        clauses.should eq(["content->'tags' @> $1::jsonb"])
        params.should eq(["[\"a\"]"])
      end

      it "compiles eq on a container as OR-combined element tests" do
        value = PC::ResolvedValue.forms([[PC::Form.new("a")], [PC::Form.new("b")]])
        clauses, params = PC.compile_predicates([rp("tags", Op::Eq, value)], definition)
        clauses.should eq(["(content->'tags' ? $1 OR content->'tags' ? $2)"])
        params.should eq(["a", "b"])
      end

      it "splits a dual-form collection-reference value into per-form containment groups" do
        # Contains is the all-of operator: a value with several stored forms
        # (bare + qualified ids) becomes one @> per form, OR-combined within
        # the value and AND-combined across values.
        value = PC::ResolvedValue.forms([
          [PC::Form.new("m1"), PC::Form.new("crm.Machine.m1")],
          [PC::Form.new("m2"), PC::Form.new("crm.Machine.m2")],
        ])
        clauses, params = PC.compile_predicates([rp("machines", Op::Contains, value)], definition)
        clauses.should eq([
          "((content->'machines' @> $1::jsonb OR content->'machines' @> $2::jsonb) AND " +
          "(content->'machines' @> $3::jsonb OR content->'machines' @> $4::jsonb))",
        ])
        params.should eq(["[\"m1\"]", "[\"crm.Machine.m1\"]", "[\"m2\"]", "[\"crm.Machine.m2\"]"])
      end

      it "compiles eq on a container with a dual-form set as element tests" do
        # Eq is the any-membership operator: the forms flatten and each one
        # becomes a `?` element test, OR-combined.
        value = PC::ResolvedValue.forms([
          [PC::Form.new("m1"), PC::Form.new("crm.Machine.m1")],
          [PC::Form.new("m2"), PC::Form.new("crm.Machine.m2")],
        ])
        clauses, params = PC.compile_predicates([rp("machines", Op::Eq, value)], definition)
        clauses.should eq([
          "(content->'machines' ? $1 OR content->'machines' ? $2 OR " +
          "content->'machines' ? $3 OR content->'machines' ? $4)",
        ])
        params.should eq(["m1", "crm.Machine.m1", "m2", "crm.Machine.m2"])
      end

      it "reads null eq on a container as a text-extract IS NULL" do
        clauses, params = PC.compile_predicates([rp("tags", Op::Eq, PC::ResolvedValue.null)], definition)
        # Text extraction matches both an absent field and an explicit JSON
        # null (`content->'tags'` would return JSON null, not SQL NULL).
        clauses.should eq(["content->>'tags' IS NULL"])
        params.should eq([] of ::DB::Any)
      end

      it "fails closed for null ne and for ne on a container" do
        clauses, params = PC.compile_predicates([rp("tags", Op::Ne, PC::ResolvedValue.null)], definition)
        clauses.should eq(["FALSE"])
        params.should eq([] of ::DB::Any)

        value = PC::ResolvedValue.forms([[PC::Form.new("a")]])
        clauses, params = PC.compile_predicates([rp("tags", Op::Ne, value)], definition)
        clauses.should eq(["FALSE"])
        params.should eq([] of ::DB::Any)
      end
    end
  end

  # ── User-path container and reference resolution ──────────────────────

  describe "user path containers and references" do
    definition = unit_definition

    it "resolves tags__contains to one jsonb containment bind" do
      clauses, params = PC.compile_user_filters(definition, {"tags__contains" => jv("foo")})
      clauses.should eq(["content->'tags' @> $1::jsonb"])
      params.should eq(["[\"foo\"]"])
    end

    it "resolves tags__eq over an array as one all-of bind" do
      clauses, params = PC.compile_user_filters(definition, {"tags__eq" => jarr([jv("a"), jv("b")])})
      clauses.should eq(["content->'tags' @> $1::jsonb"])
      params.should eq(["[\"a\",\"b\"]"])
    end

    it "resolves tags__overlaps as OR-combined element tests" do
      clauses, params = PC.compile_user_filters(definition, {"tags__overlaps" => jarr([jv("a"), jv("b")])})
      clauses.should eq(["(content->'tags' ? $1 OR content->'tags' ? $2)"])
      params.should eq(["a", "b"])
    end

    it "resolves a single scalar overlaps as one element test" do
      clauses, params = PC.compile_user_filters(definition, {"tags__overlaps" => jv("a")})
      clauses.should eq(["content->'tags' ? $1"])
      params.should eq(["a"])
    end

    it "fails closed when an overlaps entry is not a string" do
      clauses, params = PC.compile_user_filters(definition, {"tags__overlaps" => jarr([jv("a"), jv(5_i64)])})
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end

    it "binds a numeric containment value as a one-element number array" do
      clauses, params = PC.compile_user_filters(definition, {"tags__eq" => jv(5_i64)})
      clauses.should eq(["content->'tags' @> $1::jsonb"])
      params.should eq(["[5]"])
    end

    it "expands a single-reference eq to its bare and qualified forms" do
      clauses, params = PC.compile_user_filters(definition, {"company__eq" => jv("abc")})
      clauses.should eq(["(content->>'company' = $1 OR content->>'company' = $2)"])
      params.should eq(["abc", "crm.Company.abc"])
    end

    it "expands a single-reference ne to both forms" do
      clauses, params = PC.compile_user_filters(definition, {"company__ne" => jv("abc")})
      clauses.should eq([
        "(content->>'company' IS DISTINCT FROM $1 AND " +
        "content->>'company' IS DISTINCT FROM $2)",
      ])
      params.should eq(["abc", "crm.Company.abc"])
    end

    it "flattens and dedupes a reference in across entries" do
      clauses, params = PC.compile_user_filters(definition,
        {"company__in" => jarr([jv("abc"), jv("crm.Company.def")])})
      clauses.should eq(["content->>'company' = ANY(ARRAY[$1, $2, $3, $4])"])
      params.should eq(["abc", "crm.Company.abc", "def", "crm.Company.def"])
    end

    it "dedupes repeated reference spellings in in" do
      clauses, params = PC.compile_user_filters(definition,
        {"company__in" => jarr([jv("abc"), jv("crm.Company.abc")])})
      clauses.should eq(["content->>'company' = ANY(ARRAY[$1, $2])"])
      params.should eq(["abc", "crm.Company.abc"])
    end

    it "degrades an over-cap reference in to FALSE" do
      over = Array.new(Facet::Util::FilterSet::MAX_IN_VALUES + 1) { |i| jv("abc#{i}") }
      clauses, params = PC.compile_user_filters(definition, {"company__in" => JSON::Any.new(over)})
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end

    it "degrades an empty reference in to FALSE" do
      clauses, params = PC.compile_user_filters(definition, {"company__in" => jarr([] of JSON::Any)})
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end

    it "expands a collection-reference eq to dual-form containment" do
      clauses, params = PC.compile_user_filters(definition, {"machines__eq" => jv("m1")})
      clauses.should eq(["(content->'machines' @> $1::jsonb OR content->'machines' @> $2::jsonb)"])
      params.should eq(["[\"m1\"]", "[\"crm.Machine.m1\"]"])
    end

    it "expands a collection-reference in to element tests over both forms" do
      clauses, params = PC.compile_user_filters(definition, {"machines__in" => jarr([jv("m1")])})
      clauses.should eq(["(content->'machines' ? $1 OR content->'machines' ? $2)"])
      params.should eq(["m1", "crm.Machine.m1"])
    end

    it "fails closed for a collection-reference ne" do
      clauses, params = PC.compile_user_filters(definition, {"machines__ne" => jv("m1")})
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end

    it "fails closed for a reference eq with a non-string value" do
      clauses, params = PC.compile_user_filters(definition, {"company__eq" => jv(5_i64)})
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end
  end

  # ── Field identifier guard ────────────────────────────────────────────

  describe "field identifier guard" do
    definition = unit_definition

    it "raises ArgumentError for a field name with a single quote" do
      expect_raises(ArgumentError, /PredicateCompiler field/) do
        PC.compile_predicates([rp("x' UNION SELECT 1 --", Op::Eq, PC::ResolvedValue.single("v"))], definition)
      end
    end

    it "raises ArgumentError for a field name with a space" do
      expect_raises(ArgumentError, /PredicateCompiler field/) do
        PC.compile_predicates([rp("bad field", Op::Eq, PC::ResolvedValue.single("v"))], definition)
      end
    end

    it "raises ArgumentError for a field name with a semicolon" do
      expect_raises(ArgumentError, /PredicateCompiler field/) do
        PC.compile_predicates([rp("field; DROP TABLE", Op::Eq, PC::ResolvedValue.single("v"))], definition)
      end
    end

    it "raises ArgumentError for a raw-ordering predicate with an unsafe field name" do
      expect_raises(ArgumentError, /PredicateCompiler field/) do
        PC.compile_predicates([rp("field; DROP TABLE", Op::Gt, PC::ResolvedValue.raw(jv("x")))], definition)
      end
    end

    it "raises ArgumentError for a container field name that is not a SQL-safe identifier" do
      fields = {
        "bad;field" => PredicateFieldDef.new(type: Facet::Doctype::ArrayType.new, filters: [Facet::Doctype::FilterCapability::Membership]),
      } of String => PredicateFieldDef
      bad_definition = PredicateDef.new(doctype: "Bad", domain: "core", fields: fields)
      value = PC::ResolvedValue.forms([[PC::Form.new("x")]])
      expect_raises(ArgumentError, /PredicateCompiler field/) do
        PC.compile_predicates([rp("bad;field", Op::Eq, value)], bad_definition)
      end
    end

    it "interpolates snake_case and camelCase field names" do
      clauses, params = PC.compile_predicates([rp("my_field", Op::Eq, PC::ResolvedValue.single("x"))], definition)
      clauses.should eq(["content->>'my_field' = $1"])
      params.should eq(["x"])

      clauses, params = PC.compile_predicates([rp("myField", Op::Eq, PC::ResolvedValue.single("x"))], definition)
      clauses.should eq(["content->>'myField' = $1"])
      params.should eq(["x"])
    end
  end

  # ── Resource caps ────────────────────────────────────────────────────

  describe "resource caps" do
    definition = unit_definition

    it "raises too_many_filters from compile_user_filters above MAX_FILTERS" do
      filters = {} of String => JSON::Any
      (Facet::Util::FilterSet::MAX_FILTERS + 1).times do |i|
        filters["f#{i}__eq"] = jv("v")
      end

      ex = expect_raises(Facet::Util::FilterClauses::FilterGrammarError, /Too many filters/) do
        PC.compile_user_filters(definition, filters)
      end
      ex.reason.should eq("too_many_filters")
    end

    it "raises too_many_filter_binds above MAX_FILTER_BINDS" do
      fields = {} of String => PredicateFieldDef
      11.times do |i|
        fields["f#{i}"] = PredicateFieldDef.new(
          type: Facet::Doctype::StringType.new,
          filters: [Facet::Doctype::FilterCapability::Comparison],
        )
      end
      bind_def = PredicateDef.new(doctype: "BindCap", domain: "core", fields: fields)
      filters = {} of String => JSON::Any
      11.times do |i|
        values = Array.new(Facet::Util::FilterSet::MAX_IN_VALUES) { |j| jv("v#{i}_#{j}") }
        filters["f#{i}__in"] = jarr(values)
      end

      ex = expect_raises(Facet::Util::FilterClauses::FilterGrammarError, /too many bound values/) do
        PC.compile_user_filters(bind_def, filters)
      end
      ex.reason.should eq("too_many_filter_binds")
    end

    it "degrades a container filter above MAX_CONTAINER_VALUES to FALSE" do
      over = Array.new(Facet::Util::FilterSet::MAX_CONTAINER_VALUES + 1) { |i| jv("t#{i}") }
      clauses, params = PC.compile_user_filters(definition, {"tags__overlaps" => jarr(over)})
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end

    it "degrades an over-form container predicate to FALSE" do
      value = PC::ResolvedValue.forms(
        Array.new(Facet::Util::FilterSet::MAX_CONTAINER_VALUES) do
          [PC::Form.new("a"), PC::Form.new("b"), PC::Form.new("c")]
        end
      )
      clauses, params = PC.compile_predicates([rp("machines", Op::Contains, value)], definition)
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end

    it "degrades an over-value container predicate to FALSE" do
      value = PC::ResolvedValue.forms(
        Array.new(Facet::Util::FilterSet::MAX_CONTAINER_VALUES + 1) { |i| [PC::Form.new("v#{i}")] }
      )
      clauses, params = PC.compile_predicates([rp("tags", Op::Eq, value)], definition)
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end

    it "degrades compile_predicates above MAX_TRUSTED_BINDS to FALSE" do
      predicates = Array.new(11) do |i|
        value = PC::ResolvedValue.forms(
          Array.new(1000) { |j| [PC::Form.new("v#{i}_#{j}")] }
        )
        rp("name", Op::In, value)
      end

      clauses, params = PC.compile_predicates(predicates, definition)
      clauses.should eq(["FALSE"])
      params.should eq([] of ::DB::Any)
    end
  end
end
