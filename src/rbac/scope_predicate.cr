# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../util/filter_set"
require "../util/like_escape"
require "../util/identifier"
require "../util/predicate_compiler"
require "../doctype/operator"
require "./scope_value"
require "./scope_context"
require "./scope_value_resolver"

module Facet
  module RBAC
    # A parsed predicate entry from a scope/context-set `where` clause.
    #
    # Field side: `field` is the bare field name; `operator` is the
    # `Doctype::Operator` derived from a `__op` suffix on the key (defaults
    # to `Eq` when no suffix is present). Value side: a `ScopeValue`, which
    # may be a literal, `$self`, `$null`, `$organizational_unit`, an `in`
    # array of literal strings, or a `$<context_set>` reference.
    #
    # The reserved field token `$parent_id` round-trips through the parser:
    # it contains no `__` separator, so `Util::FilterSet.parse_filter_key`
    # returns `{"$parent_id", "eq"}`.
    struct ScopePredicate
      getter field : String
      getter operator : Doctype::Operator
      getter value : ScopeValue

      def initialize(@field : String, @operator : Doctype::Operator, @value : ScopeValue)
      end
    end

    # Parses a `where` map (field → scope value — a string or an `in`
    # array) into predicates. Shared by ScopeExpander (content match),
    # ContextResolver (SQL resolution), and the authoring-time validator.
    module ScopePredicateParser
      PARENT_ID_FIELD = "$parent_id"

      # Reserved field token reading the row's own id (`projections.id`).
      # Needed because a document's identity sometimes lives on the row and
      # not in content — a `core.Domain` row's domain name IS its id. Valid
      # only with `eq`/`ne` (the id is a string), enforced at authoring time.
      DOC_ID_FIELD = "$doc_id"

      def self.parse_where(where : Hash(String, ScopeWhereValue)) : Array(ScopePredicate)
        where.map do |raw_key, raw_value|
          bare_field, op_name = Util::FilterSet.parse_filter_key(raw_key)
          operator = Doctype::Operator.parse(op_name)
          value = ScopeValue.from_where(raw_value)
          ScopePredicate.new(bare_field, operator, value)
        end
      end
    end

    # Compiles parsed `ScopePredicate`s into SQL WHERE fragments against the
    # `projections` table — the scope half of the unified predicate
    # compilation. This is the single owner of the scope entry point: it
    # serves `ReadEnforcer` (named-scope list path) and `ContextResolver`
    # (context-set resolution), and serves the single-row gate
    # (`EnforcerSupport.row_authorized?`) that answers one projection row
    # against the same compiled clauses. All authorization surfaces
    # therefore implement the same operator semantics.
    #
    # Every predicate resolves through `RBAC::ScopeValueResolver` — which
    # absorbs `$self` / `$organizational_unit` / `$<context_set>` / `$null`
    # handling, the stored-form expansion, and the per-request datetime /
    # date normalization — and then compiles through
    # `Util::PredicateCompiler` in trusted mode. The emitters are the
    # core's: a scope `where` compiles exactly like a filter clause on the
    # same doctype, with `FALSE` (never a raise) as the fail-closed
    # degradation for every malformed or unservable shape.
    #
    # LHS: a normal field reads `content->>'field'`; the reserved
    # `$parent_id` token reads the system-managed parent linkage at
    # `meta->>'parent_id'`; the reserved `$doc_id` token reads the row's own
    # `projections.id` column. The field name is validated with
    # `Util::Identifier.validate!` before interpolation (fail closed).
    module ScopePredicateSql
      # Builds the AND-combined SQL fragment for a predicate list.
      #
      # Returns `{clause, params, next_idx}` where `clause` is `nil` for an
      # empty predicate list (matches every row) and `next_idx` is the
      # placeholder index after the last bound parameter.
      def self.build_clauses(
        predicates : Array(ScopePredicate),
        scope_context : ScopeContext,
        context_results : Hash(String, Array(String)),
        start_idx : Int32,
        definition : Doctype::DoctypeDefinition?,
      ) : {String?, Array(::DB::Any), Int32}
        return {nil, [] of ::DB::Any, start_idx} if predicates.empty?

        # Defence in depth: every field name is validated before it reaches
        # the compiler — the same per-predicate guard the scope compiler has
        # always applied. The core validates scalar content fields again
        # with its own label, but its container path interpolates the name
        # into `content->'field'` without re-checking, so this surface gate
        # stays.
        predicates.each do |predicate|
          field_expr(predicate.field)
        end

        resolved = ScopeValueResolver.resolve(predicates, scope_context, context_results, definition)
        clauses, params = Util::PredicateCompiler.compile_predicates(resolved, definition, start_idx - 1, strict: false)

        # Unreachable — the core emits at least one fragment per predicate —
        # but a non-empty predicate list must never degrade to match-all.
        return {"FALSE", [] of ::DB::Any, start_idx} if clauses.empty?

        {clauses.join(" AND "), params, start_idx + params.size}
      end

      # Builds the left-hand SQL expression for a predicate field.
      # `$parent_id` reads from `meta`, `$doc_id` reads the row id column;
      # any other value reads from `content`.
      #
      # The field name is validated against a SQL-safe identifier regex
      # before interpolation (defence in depth — fields are already
      # validated at authoring time, but fail closed here too). `label`
      # names the call surface in the validation error: named-scope
      # predicates, a context set's `where` field, or its `select` field.
      def self.field_expr(field : String, label : String = "Scope predicate field") : String
        if field == ScopePredicateParser::DOC_ID_FIELD
          "id"
        elsif field == ScopePredicateParser::PARENT_ID_FIELD
          "meta->>'parent_id'"
        else
          Util::Identifier.validate!(field, label, allow_parent_token: true)
          "content->>'#{field}'"
        end
      end
    end
  end
end
