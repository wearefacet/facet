# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../util/predicate_compiler"
require "../util/filter_clauses"
require "../doctype/doctype_definition"
require "./scope_value"
require "./scope_context"
require "./scope_predicate"

module Facet
  module RBAC
    # Resolves parsed scope predicates into the shared compiler's
    # resolved-predicate model (`Util::PredicateCompiler::ResolvedPredicate`).
    #
    # This is the scope-grammar half of the unified compilation: the parser
    # (`ScopePredicateParser`) produces `ScopePredicate`s over the scope
    # value grammar, this module resolves every value kind into stored forms
    # (or the null / unsatisfiable kinds), and the core compiles the result
    # with the same emitters the user filter surface uses. The per-request
    # actioner attributes come from `ScopeContext`; the resolved context-set
    # values from the enforcers' `context_results`.
    #
    # Value resolution:
    # - a literal or `$organizational_unit` — one logical value. On a
    #   reference field it expands to its bare + qualified stored forms (the
    #   rule the user filter path applies), otherwise it binds verbatim. On
    #   a `datetime` / `date` field the bound normalizes first
    #   (`Util::PredicateCompiler.normalize_scope_bound` — offsets to UTC,
    #   relative values resolved per request); an unresolvable bound
    #   degrades to unsatisfiable, fail closed.
    # - `$self` — one logical value carrying both stored principal forms
    #   (`RBAC.principal_forms`).
    # - `$<context_set>` — one logical value per resolved entry, each with
    #   its stored forms; an empty or missing set is unsatisfiable. A `ne`
    #   against a set keeps the `NOT (lhs = ANY(…))` membership clause at
    #   any resolved count (`set_value`) — a single-value `IS DISTINCT FROM`
    #   rewrite would match absent-field rows and widen access.
    # - an `in` array — one logical value per literal entry; valid only
    #   under the `in` operator, anything else fails closed.
    # - `$null` — the null value kind; the emitter answers `IS NULL` /
    #   `IS NOT NULL` from the operator pair.
    #
    # A container field (a stored JSONB array — an `array` field or a
    # collection reference) routes its whole value to forms, whatever the
    # value kind: the container emitters bind element tests and `@>` arrays
    # from them, with reference collections expanding bare + qualified
    # forms per entry.
    module ScopeValueResolver
      # Resolves every predicate into the core's model, in order.
      def self.resolve(
        predicates : Array(ScopePredicate),
        scope_context : ScopeContext,
        context_results : Hash(String, Array(String)),
        definition : Doctype::DoctypeDefinition?,
      ) : Array(Util::PredicateCompiler::ResolvedPredicate)
        predicates.map do |predicate|
          resolve_one(predicate, scope_context, context_results, definition)
        end
      end

      # ── Private ────────────────────────────────────────────────────────

      private def self.resolve_one(
        predicate : ScopePredicate,
        scope_context : ScopeContext,
        context_results : Hash(String, Array(String)),
        definition : Doctype::DoctypeDefinition?,
      ) : Util::PredicateCompiler::ResolvedPredicate
        field = canonical_field(predicate.field)
        operator = predicate.operator
        sv = predicate.value

        # `$null` is a value, not an operator: the emitter answers
        # `IS NULL` / `IS NOT NULL` (scalar) or the container null form
        # from the operator pair.
        if sv.type == ScopeValueType::Null
          return Util::PredicateCompiler::ResolvedPredicate.new(field, operator, Util::PredicateCompiler::ResolvedValue.null)
        end

        field_def = field_definition(field, definition)

        # A stored JSONB array never compares as a scalar — every value kind
        # carries forms so the container emitters bind element tests and
        # `@>` arrays. An empty resolved container set (an empty or missing
        # `$<context_set>`, or an empty `in` array) is unsatisfiable: a
        # vacuous all-of would emit `@> '[]'::jsonb` and match every row.
        if Util::PredicateCompiler.container_family?(field, definition)
          forms = container_forms(sv, scope_context, context_results, field_def)
          return unsatisfiable(field, operator) if forms.empty?
          return Util::PredicateCompiler::ResolvedPredicate.new(field, operator, Util::PredicateCompiler::ResolvedValue.forms(forms))
        end

        case sv.type
        when ScopeValueType::Self
          forms = RBAC.principal_forms(scope_context.account_id).map { |bind| Util::PredicateCompiler::Form.new(bind) }
          Util::PredicateCompiler::ResolvedPredicate.new(field, operator, Util::PredicateCompiler::ResolvedValue.forms([forms]))
        when ScopeValueType::ContextSet
          resolve_context_set(field, operator, sv, context_results, field_def, definition)
        when ScopeValueType::Array
          resolve_in_array(field, operator, sv, field_def, definition)
        else
          resolve_scalar_value(field, operator, sv, scope_context, field_def, definition)
        end
      end

      # A `$<context_set>` value: one logical value per resolved entry, a
      # `set_value` marker so a negation keeps its membership clause, and
      # unsatisfiable for an empty or missing set (fail closed under every
      # operator).
      private def self.resolve_context_set(
        field : String,
        operator : Doctype::Operator,
        sv : ScopeValue,
        context_results : Hash(String, Array(String)),
        field_def : Doctype::FieldDefinition?,
        definition : Doctype::DoctypeDefinition?,
      ) : Util::PredicateCompiler::ResolvedPredicate
        values = context_results[sv.context_set_name]? || [] of String
        return unsatisfiable(field, operator) if values.empty?

        logical = values.map do |value|
          bound_forms(field, value, field_def, definition).map { |bind| Util::PredicateCompiler::Form.new(bind) }
        end
        Util::PredicateCompiler::ResolvedPredicate.new(
          field, operator, Util::PredicateCompiler::ResolvedValue.forms(logical), set_value: true,
          numeric: numeric_data_predicate?(field_def, operator, sv.type),
        )
      end

      # An `in` array value (D3): one logical value per literal entry. The
      # authoring validator restricts the shape to the `in` operator with
      # literal strings; anything else at runtime fails closed.
      private def self.resolve_in_array(
        field : String,
        operator : Doctype::Operator,
        sv : ScopeValue,
        field_def : Doctype::FieldDefinition?,
        definition : Doctype::DoctypeDefinition?,
      ) : Util::PredicateCompiler::ResolvedPredicate
        return unsatisfiable(field, operator) unless operator.in?

        logical = sv.values.map do |value|
          bound_forms(field, value, field_def, definition).map { |bind| Util::PredicateCompiler::Form.new(bind) }
        end
        Util::PredicateCompiler::ResolvedPredicate.new(
          field, operator, Util::PredicateCompiler::ResolvedValue.forms(logical),
          numeric: numeric_data_predicate?(field_def, operator, sv.type),
        )
      end

      # A literal or `$organizational_unit` value: normalize the bound on a
      # datetime / date field, then carry it as one logical value with its
      # stored forms — or as a raw bound for the ordering / range / currency
      # operators, which the core's type-aware builders parse themselves.
      private def self.resolve_scalar_value(
        field : String,
        operator : Doctype::Operator,
        sv : ScopeValue,
        scope_context : ScopeContext,
        field_def : Doctype::FieldDefinition?,
        definition : Doctype::DoctypeDefinition?,
      ) : Util::PredicateCompiler::ResolvedPredicate
        raw = sv.type == ScopeValueType::OrganizationalUnit ? scope_context.organizational_unit : sv.raw

        # `in` serves array values only — a scalar literal under `in` has no
        # membership meaning. Fail closed, the user path's scalar-in shape.
        return unsatisfiable(field, operator) if operator.in?

        # Ordering / range / currency operators delegate for literal data
        # values only. `$organizational_unit` is an identity value — the
        # runtime has always answered FALSE for comparisons on it, and
        # authoring refuses them (step-4 parity). A literal `eq` on a money
        # field delegates too: the stored form is an object, so a text
        # equality binds against the serialized object and matches nothing —
        # the money builder's numeric value-member clause is the served
        # equality, identical to the user filter surface.
        if sv.type == ScopeValueType::Literal &&
           (delegated_operator?(operator) || delegated_money_eq?(field_def, operator))
          return delegated_predicate(field, operator, raw, field_def)
        end

        normalized = Util::PredicateCompiler.normalize_scope_bound(field_type_name(field_def), raw, operator)
        return unsatisfiable(field, operator) if normalized.nil?

        forms = bound_forms(field, normalized, field_def, definition).map { |bind| Util::PredicateCompiler::Form.new(bind) }
        Util::PredicateCompiler::ResolvedPredicate.new(
          field, operator, Util::PredicateCompiler::ResolvedValue.forms([forms]),
          numeric: numeric_data_predicate?(field_def, operator, sv.type),
        )
      end

      # True when a data value on this field must bind through the typed
      # numeric builder: an `integer` / `duration` field routes its
      # `eq` / `ne` / `in` predicates against `jsonb_as_numeric` on the
      # user filter surface (`route_typed_comparison`), so the scope
      # surface marks the same routing — a text extract would compare
      # `'100.0'` unequal to the stored `100` and miss the `btree_numeric`
      # index. `eq` / `ne` ride the numeric route only when the field
      # declares the `equality` / `comparison` capability that creates the
      # index; `in` follows the field type, the same rule the user path
      # applies. Identity values (`$self`, `$organizational_unit`) bind
      # account ids and paths, never numbers, so they keep the text path.
      private def self.numeric_data_predicate?(field_def : Doctype::FieldDefinition?, operator : Doctype::Operator, sv_type : ScopeValueType) : Bool
        return false if field_def.nil?
        return false if sv_type == ScopeValueType::Self || sv_type == ScopeValueType::OrganizationalUnit || sv_type == ScopeValueType::Null
        type_name = field_def.type.try(&.type_name)
        return false unless type_name == "integer" || type_name == "duration"
        return true if operator.in?
        return false unless operator.eq? || operator.ne?
        caps = field_def.filters
        !caps.nil? && caps.any? { |c| c.equality? || c.comparison? }
      end

      # True when a literal `eq` must route through the money builder: a
      # `money` field stores `{"value","currency"}`, so only the numeric
      # value-member clause serves equality.
      private def self.delegated_money_eq?(field_def : Doctype::FieldDefinition?, operator : Doctype::Operator) : Bool
        return false unless operator.eq?
        field_type_name(field_def) == "money"
      end

      # Ordering, range, and currency operators delegate to the core's
      # type-aware builders, which parse the raw JSON value themselves — the
      # bound stays raw (normalized for datetime / date fields).
      private def self.delegated_operator?(operator : Doctype::Operator) : Bool
        operator.gt? || operator.gte? || operator.lt? || operator.lte? ||
          operator.between? || operator.currency? || operator.range?
      end

      private def self.delegated_predicate(
        field : String,
        operator : Doctype::Operator,
        raw : String,
        field_def : Doctype::FieldDefinition?,
      ) : Util::PredicateCompiler::ResolvedPredicate
        normalized = Util::PredicateCompiler.normalize_scope_bound(field_type_name(field_def), raw, operator)
        return unsatisfiable(field, operator) if normalized.nil?

        Util::PredicateCompiler::ResolvedPredicate.new(
          field, operator, Util::PredicateCompiler::ResolvedValue.raw(JSON::Any.new(normalized))
        )
      end

      # The stored-form lists a value kind binds against a container field.
      # Every kind carries forms here: `$self` its principal pair, a set one
      # entry per resolved value, a literal / OU / `in` entry its stored
      # forms (verbatim on a plain array, bare + qualified on a collection
      # reference).
      private def self.container_forms(
        sv : ScopeValue,
        scope_context : ScopeContext,
        context_results : Hash(String, Array(String)),
        field_def : Doctype::FieldDefinition?,
      ) : Array(Array(Util::PredicateCompiler::Form))
        case sv.type
        when ScopeValueType::Self
          [RBAC.principal_forms(scope_context.account_id).map { |bind| Util::PredicateCompiler::Form.new(bind) }]
        when ScopeValueType::ContextSet
          values = context_results[sv.context_set_name]? || [] of String
          values.map do |value|
            stored_forms(field_def, value).map { |bind| Util::PredicateCompiler::Form.new(bind) }
          end
        else
          # Literal, OrganizationalUnit, Array — data values bound verbatim
          # (or reference-expanded).
          values = sv.type == ScopeValueType::Array ? sv.values : [resolve_data_value(sv, scope_context)]
          values.map do |value|
            stored_forms(field_def, value).map { |bind| Util::PredicateCompiler::Form.new(bind) }
          end
        end
      end

      # The raw data string of a Literal / OrganizationalUnit value.
      private def self.resolve_data_value(sv : ScopeValue, scope_context : ScopeContext) : String
        sv.type == ScopeValueType::OrganizationalUnit ? scope_context.organizational_unit : sv.raw
      end

      # The stored forms one bound value may take on the field: the identity
      # forms on the row-identity tokens, bare + qualified on a reference
      # field (single or collection — the dual form the user filter path
      # binds), verbatim otherwise.
      private def self.bound_forms(
        field : String,
        value : String,
        field_def : Doctype::FieldDefinition?,
        definition : Doctype::DoctypeDefinition?,
      ) : Array(String)
        return identity_forms(field, value, definition) if field == "id" || field == "parent_id"
        stored_forms(field_def, value)
      end

      # The stored forms one data value may take on the field: bare +
      # qualified for a reference field (single or collection — the dual
      # form the user filter path binds), verbatim otherwise.
      private def self.stored_forms(field_def : Doctype::FieldDefinition?, value : String) : Array(String)
        return [value] if field_def.nil?
        return Util::FilterClauses.reference_binds(field_def.qualified_doctype, value) if field_def.reference?
        [value]
      end

      # The stored forms of a row-identity value (`id` / `parent_id` bind).
      # A context set that selects a reference field returns the qualified
      # `{domain}.{Doctype}.{id}` form while `projections.id` is usually the
      # bare ULID; named-id rows and imported fixtures may carry either form
      # as their row id. The identity predicate therefore binds both the
      # exact value and the prefix-stripped bare id, using the scoped
      # doctype for `$doc_id` and the child's parent doctype for
      # `$parent_id`. `reference_binds` owns the prefix logic and returns
      # `[bare, qualified]`; when the given value is already bare the two
      # collapse and only the exact value binds.
      private def self.identity_forms(field : String, value : String, definition : Doctype::DoctypeDefinition?) : Array(String)
        target = identity_target(field, definition)
        return [value] if target.nil?
        bare = Util::FilterClauses.reference_binds(target, value).first
        bare == value ? [value] : [value, bare]
      end

      private def self.identity_target(field : String, definition : Doctype::DoctypeDefinition?) : String?
        return nil if definition.nil?
        if field == "id"
          "#{definition.domain}.#{definition.doctype}"
        else
          parent = definition.member_of
          parent ? "#{definition.domain}.#{parent}" : nil
        end
      end

      private def self.unsatisfiable(field : String, operator : Doctype::Operator) : Util::PredicateCompiler::ResolvedPredicate
        Util::PredicateCompiler::ResolvedPredicate.new(field, operator, Util::PredicateCompiler::ResolvedValue.unsatisfiable)
      end

      # The scope tokens normalize to the core's canonical row properties:
      # `$doc_id` → `id`, `$parent_id` → `parent_id`.
      private def self.canonical_field(field : String) : String
        case field
        when ScopePredicateParser::DOC_ID_FIELD    then "id"
        when ScopePredicateParser::PARENT_ID_FIELD then "parent_id"
        else                                            field
        end
      end

      private def self.field_definition(field : String, definition : Doctype::DoctypeDefinition?) : Doctype::FieldDefinition?
        return nil if definition.nil?
        definition.fields[field]?
      end

      private def self.field_type_name(field_def : Doctype::FieldDefinition?) : String?
        field_def.try(&.type).try(&.type_name)
      end
    end
  end
end
