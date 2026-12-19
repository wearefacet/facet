# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "big"
require "./diacritic_fold"
require "./filter_set"
require "./filter_clauses"
require "./like_escape"
require "./time_helper"
require "./money"
require "./money_filter_value"
require "./bind_scalar"
require "./identifier"
require "../doctype/doctype_definition"

module Facet
  module Util
    # The shared predicate compiler for every WHERE fragment built against
    # the `projections` table. It owns the resolved-predicate model, the
    # clause emitters, the bucket router, the system/actor clause builders,
    # the datetime UTC normalization, and the search corpus probe — so every
    # surface compiles filters the same way.
    #
    # Two public entries:
    # - `compile_user_filters` — the user filter grammar (a raw
    #   `field__op` filter hash). `Document::FilterCompiler` validates loud
    #   (422 / 403) and delegates here in strict mode.
    # - `compile_predicates` — the resolved-predicate model. The RBAC scope
    #   paths resolve their `where` values into `ResolvedPredicate`s (see
    #   `RBAC::ScopeValueResolver`) and delegate here in trusted mode.
    #
    # The resolved value model: one predicate carries a canonical field (a
    # content field name, `id`, or `parent_id`), an operator, and a value of
    # one of four kinds:
    # - **forms** — one or more logical values, each a list of stored forms
    #   (`Form` = bind value + SQL cast). A reference id matches bare and
    #   qualified; `$self` matches both principal forms; a context set is
    #   one logical value per resolved entry.
    # - **null** — the is-null kind: `eq` reads `IS NULL`, `ne` reads
    #   `IS NOT NULL`.
    # - **unsatisfiable** — an empty or unresolved value: the core emits
    #   `FALSE` under every operator. Fail closed is one mechanism.
    # - **raw** — an unexpanded JSON value for the delegated type-aware
    #   builders (range, money, typed) and the scalar ordering operators.
    #
    # Clause families, in compile order for the user path (the order fixes
    # placeholder numbering; the clauses AND-compose, so the order does not
    # change semantics):
    # 1. range (`period` / `dateperiod` GiST LHS),
    # 2. system columns (`id`, `created_at`, `updated_at`, `deleted_at`),
    # 3. actor columns (`created_by`, `last_updated_by`),
    # 4. typed comparisons (`integer` / `duration` / `boolean` via
    #    `jsonb_as_numeric` / `jsonb_as_boolean`),
    # 5. money (`facet_money_value_as_numeric` + `__currency`),
    # 6. container (`array` / collection-reference JSONB containment),
    # 7. reference (dual-form bare/qualified matches),
    # 8. plain scalars (text extraction — the absorbed `Util::FilterSet`),
    # 9. `search` (trigram ILIKE over the accent-folded corpus; bare key
    #    only — `validate_filters!` rejects a suffixed `search__*` form
    #    before routing, so the router's `FALSE` for it is a defensive
    #    fallback, never the HTTP answer),
    # 10. `parent_id` (the reserved `meta->>'parent_id'` linkage).
    #
    # Malformed filter values degrade to an always-false (`FALSE`) clause —
    # a bad filter is a no-match, not a 500. The one exception is money: a
    # malformed amount or an unregistered ticker raises
    # `Util::FilterClauses::MoneyFilterError` in strict mode so the service
    # layer can surface a 422 with the param named; trusted mode degrades it
    # to `FALSE` instead.
    module PredicateCompiler
      # System-provided columns that are queryable as filter targets even
      # though they are not part of the doctype's `fields` schema. Listed in
      # `Document::List.build_order_clause` too (sorts already accept them)
      # and exposed by the table UI for filtering. `id` is the short document
      # id on `projections`; the timestamps are tz-naive UTC `timestamp`
      # columns, so filter values are normalized to UTC RFC-3339 in
      # `normalize_datetime_query_filters` (matching the `datetime` field
      # contract). `deleted_at` is only meaningful on the trash listing
      # (`include_deleted: true`) — live rows always have it NULL.
      SYSTEM_TIMESTAMP_FIELDS = Set{"id", "created_at", "updated_at", "deleted_at"}

      # System-provided actor columns — `projections.created_by` and
      # `projections.last_updated_by` — queryable as filter targets beside the
      # timestamps. Both are nullable `text` columns holding the
      # `mutations.actioner_id` of the creating / last-writing mutation (NULL
      # = system). They are text columns, so they serve the text comparison
      # family: `eq` / `ne` / `match` (case-insensitive contains) / `in`.
      SYSTEM_ACTOR_FIELDS = Set{"created_by", "last_updated_by"}

      # Every system column that is not a doctype field: the timestamps and
      # the actor ids. `id` belongs to the timestamp set for historical
      # reasons (the same set drives the id clause builder).
      SYSTEM_COLUMNS = SYSTEM_TIMESTAMP_FIELDS | SYSTEM_ACTOR_FIELDS

      # Operator suffixes the compiler serves for each filter-target family.
      ID_OPERATORS        = Set{"eq", "ne", "match", "gt", "gte", "lt", "lte", "between", "in"}
      TIMESTAMP_OPERATORS = Set{"eq", "ne", "gt", "gte", "lt", "lte", "between"} # `match` has no timestamp semantics
      ACTOR_OPERATORS     = Set{"eq", "ne", "match", "in"}                       # text column: no ordering

      # The comparison operators whose relative bound takes the calendar
      # reading of the day it lands on: `lte` covers the whole day (an end
      # bound), `gt` starts at it (a start bound). `gte`, `lt` and `between`
      # stay exact — `-7d` there means the instant itself. Only a bound that
      # started as a relative value is adjusted, so an absolute ISO bound
      # keeps its exact semantics.
      END_DAY_OPERATORS   = Set{"lte"}
      START_DAY_OPERATORS = Set{"gt"}

      # SQL operator for each supported single-value comparison against a
      # tz-naive UTC `timestamp` system column.
      TIMESTAMP_SQL_OPS = {
        "eq"  => "=",
        "ne"  => "IS DISTINCT FROM",
        "gt"  => ">",
        "gte" => ">=",
        "lt"  => "<",
        "lte" => "<=",
      }

      # One `= ANY(ARRAY[...])` group carries at most this many binds; a
      # longer value list splits into OR-combined groups (negation ANDs the
      # negated groups). The bound keeps every statement inside the
      # driver's parameter ceiling on large context sets.
      MEMBERSHIP_CHUNK = 1000

      # ── Authoring surface ───────────────────────────────────────────────
      #
      # One owner for the operator tables the two authoring gates share:
      # the user-filter validator (`Document::FilterCompiler`) and the RBAC
      # scope validator (`RBAC::Validator`) both ask these methods what the
      # compiler serves, so a predicate is either admitted by both or
      # refused by both.

      # The value-side shape of an authored scope predicate. `RBAC::Validator`
      # maps every parsed `ScopeValue` onto one member and asks `serves?`
      # whether the compiler serves the field / operator / shape triple, so
      # scope authoring admits exactly what the runtime compiles. The enum
      # lives here, not in `RBAC` — `Util` never requires `rbac`.
      enum ScopeValueShape
        # A literal data value — a string bound verbatim, normalized on a
        # `datetime` / `date` field.
        Literal
        # An identity value: `$self` or `$organizational_unit`.
        Identity
        # A `$<context_set>` reference resolved per request.
        SetReference
        # The `$null` token.
        NullToken
        # An `in` array of literal strings.
        InArray
      end

      # Operator names `serves?` admits for the text-scalar shapes
      # (`Identity`, `SetReference`) and for a nil definition.
      TEXT_FAMILY_OPERATORS = Set{"eq", "ne", "match", "starts_with"}

      # Operator names `serves?` admits for any data shape on a container
      # field (an `array` field or a collection reference).
      CONTAINER_OPERATORS = Set{"eq", "contains", "overlaps"}

      # Operator names `serves?` admits for a `Literal` value on a scalar
      # field: the text family plus the ordering, range and currency
      # operators, which the raw-value builders serve. `between` is absent
      # (a scope predicate binds one value, never two bounds) and `in` is
      # absent (the array shape owns it); the field-side ceiling check
      # (`allowed_operators`) narrows this further by field type.
      LITERAL_OPERATORS = TEXT_FAMILY_OPERATORS | Set{"gt", "gte", "lt", "lte", "currency", "contains", "overlaps", "within"}

      # The operators the field type's clause builders can compile. This is
      # the runtime ceiling; `allowed_operators` intersects it with the
      # authored `filters` capabilities. One line over the shared type
      # table (`Doctype.supported_operators`) — the same ceiling the
      # derived `operators` metadata is intersected with.
      def self.type_supported_operators(field_def : Doctype::FieldDefinition) : Set(String)
        Doctype.supported_operators(field_def.type.try(&.type_name))
      end

      # Returns the operator suffixes the grammar serves for `field`, or
      # `nil` when the doctype does not declare it (the caller decides the
      # error). An empty set means the field is not filterable: it declares
      # no `filters` capability, so it has no index. `search` is the one
      # bare-key-only production; the user-surface validator raises for
      # every suffixed form, and the RBAC authoring validator never reaches
      # it (its field-existence check refuses `search` first).
      #
      # The authored `filters` capabilities are the queryability signal.
      # The derived operator set is intersected with the type's runtime
      # ceiling (`type_supported_operators`), so a capability never offers
      # an operator the clause builders cannot compile.
      def self.allowed_operators(
        definition : Doctype::DoctypeDefinition,
        field : String,
        skip_capability_check : Bool = false,
      ) : Set(String)?
        if field == "search"
          return Set(String).new
        end
        if SYSTEM_TIMESTAMP_FIELDS.includes?(field)
          return field == "id" ? ID_OPERATORS : TIMESTAMP_OPERATORS
        end
        if SYSTEM_ACTOR_FIELDS.includes?(field)
          return ACTOR_OPERATORS
        end

        field_def = definition.fields[field]?
        return nil if field_def.nil?

        # Internal integrity filters (the reference check's declared filter,
        # the sidecar `target` lookup) are not user queries: they run against
        # a known row and need no index, so they bypass the authored-capability
        # gate and validate against the type's runtime ceiling only.
        return type_supported_operators(field_def) if skip_capability_check

        # `in` is the set-membership form of equality and rides the same
        # btree, so it is declared whenever `eq` is. `ne` is the negation of
        # equality and rides the same btree too. The intersection with the
        # type ceiling drops both where the builders do not serve them
        # (money, containers, ranges).
        declared = field_def.operators.map(&.to_s.underscore).to_set
        if declared.includes?("eq")
          declared << "in"
          declared << "ne"
        end
        declared & type_supported_operators(field_def)
      end

      # Returns the value-shape contract the grammar serves for `field`
      # with `op_suffix`, or `nil` when the operator takes a single scalar
      # value with no shape constraint:
      #
      # - `:array` — only a JSON array is a valid value (`__in`, `__between`,
      #   the range `__eq` / `__overlaps` / `__within` intervals, system
      #   `id__in` / `id__between`, timestamp `__between`).
      # - `:point_or_array` — an ISO-8601 string (point) or a JSON array
      #   (interval) on a `period` / `dateperiod` `__contains`.
      # - `:scalar_or_array` — any scalar or array on array-field
      #   membership (`__eq` / `__contains` / `__overlaps`); a scalar is the
      #   single-element form `container_bound_array` wraps.
      #
      # The family routing mirrors `partition_filters` and the clause
      # builders — by the time a caller asks, the operator check has
      # already rejected every suffix a family does not serve, so the
      # fallthrough only sees the typed and scalar families (both serve
      # `__in` / `__between` through `Util::FilterSet`).
      def self.value_shape_requirement(
        definition : Doctype::DoctypeDefinition,
        field : String,
        op_suffix : String,
      ) : Symbol?
        if shape = system_column_shape_requirement(field, op_suffix)
          return shape
        end
        if Util::FilterClauses.range_field_type(definition, field)
          return :array if {"eq", "overlaps", "within"}.includes?(op_suffix)
          return :point_or_array if op_suffix == "contains"
          return nil
        end
        if Util::FilterClauses.money_field?(definition, field)
          return :array if op_suffix == "between"
          return nil
        end
        if Util::FilterClauses.container_field?(definition, field)
          return :scalar_or_array if {"eq", "contains", "overlaps"}.includes?(op_suffix)
          return nil
        end
        return :array if {"in", "between"}.includes?(op_suffix)
        nil
      end

      # The value-shape contract for a system column (`id` / timestamps /
      # actor ids), or `nil` when `field` is not a system column. Split out
      # of `value_shape_requirement` to keep that method inside ameba's
      # cyclomatic-complexity budget.
      def self.system_column_shape_requirement(field : String, op_suffix : String) : Symbol?
        if SYSTEM_TIMESTAMP_FIELDS.includes?(field)
          return :array if {"between", "in"}.includes?(op_suffix)
          return nil
        end
        if SYSTEM_ACTOR_FIELDS.includes?(field)
          return :array if op_suffix == "in"
          return nil
        end
        nil
      end

      # True when the compiler serves `operator` against `field` for an
      # authored value of `shape`. The RBAC authoring validator asks this
      # for every scope predicate, so a scope is admitted only when the
      # runtime compiles it — authoring parity with the user surface, one
      # owner for the matrix. The field-type narrowing happens in
      # `allowed_operators` (the validator's field-side check); this matrix
      # is the value-side admission on top of it.
      def self.serves?(definition : Doctype::DoctypeDefinition?, field : String, operator : Doctype::Operator, shape : ScopeValueShape) : Bool
        name = operator.to_s.underscore

        # `$null` is eq-only on every field: the scalar emitter also serves
        # `ne`, but authoring stays conservative — a negated is-null in a
        # scope matches every row that has the field, which is never what
        # the author means.
        return name == "eq" if shape.null_token?

        if definition.nil?
          # The nil-definition contract: only the scalar text emitters
          # compile without a field type. `in` is a declared-field operator
          # (its admission rides the field's derived operator set), so
          # authoring refuses it without a definition and the runtime fails
          # closed the same way.
          return TEXT_FAMILY_OPERATORS.includes?(name)
        end

        if container_family?(field, definition)
          # `in` arrays are excluded by the container ceiling — membership
          # on a stored array is the `contains` / `overlaps` surface.
          return false if shape.in_array?
          # A collection reference stores ids; its container path binds
          # exact ids only, so `eq` is the one served operator.
          return name == "eq" if collection_reference?(field, definition)
          return CONTAINER_OPERATORS.includes?(name)
        end

        case shape
        when .in_array?
          name == "in"
        when .identity?, .set_reference?
          # Identity values and context sets resolve per request; the
          # runtime has always answered `FALSE` for ordering operators on
          # them (there is no stored form to order against).
          TEXT_FAMILY_OPERATORS.includes?(name)
        else
          LITERAL_OPERATORS.includes?(name)
        end
      end

      # True when `field` is a `reference` field with `collection: true` —
      # a stored JSONB array of ids. Public: the RBAC authoring validator
      # names the collection-reference rule in its refusals.
      def self.collection_reference?(field : String, definition : Doctype::DoctypeDefinition) : Bool
        field_def = definition.fields[field]?
        return false if field_def.nil?
        field_def.reference? && field_def.collection
      end

      # ── The resolved value model ────────────────────────────────────────

      # One stored form of a logical value: the bind value plus the SQL cast
      # applied at the placeholder (empty for the common text binds).
      struct Form
        getter bind : ::DB::Any
        getter cast : String

        def initialize(@bind : ::DB::Any, @cast : String = "")
        end
      end

      # The kind of a resolved predicate value.
      enum ValueKind
        # One or more logical values, each a list of stored forms.
        Forms
        # The is-null kind — no value; the emitter answers from the operator.
        Null
        # An empty or unresolved value — `FALSE` under every operator.
        Unsatisfiable
        # An unexpanded JSON value for the delegated builders.
        Raw
      end

      # The value side of a `ResolvedPredicate`. Construct through the
      # builders; the `kind` decides which emitter serves the predicate.
      class ResolvedValue
        getter kind : ValueKind
        getter forms : Array(Array(Form))
        getter raw : JSON::Any

        def initialize(@kind : ValueKind, @forms : Array(Array(Form)) = [] of Array(Form), @raw : JSON::Any = JSON::Any.new(nil))
        end

        # One or more logical values, each with its stored forms. An empty
        # logical-value list is the unsatisfiable shape of a set.
        def self.forms(logical_values : Array(Array(Form))) : ResolvedValue
          new(ValueKind::Forms, logical_values)
        end

        # A single logical value with one stored form.
        def self.single(bind : ::DB::Any, cast : String = "") : ResolvedValue
          forms([[Form.new(bind, cast)]])
        end

        def self.null : ResolvedValue
          new(ValueKind::Null)
        end

        def self.unsatisfiable : ResolvedValue
          new(ValueKind::Unsatisfiable)
        end

        def self.raw(value : JSON::Any) : ResolvedValue
          new(ValueKind::Raw, raw: value)
        end
      end

      # One compiled predicate: a canonical row property (`field` — a
      # content field name, `id`, or `parent_id`), the operator, and the
      # resolved value.
      #
      # `set_value` marks a value that is a resolved set (a
      # `$<context_set>` reference). A negation against a set must keep the
      # `NOT (lhs = ANY(…))` membership clause even when the set resolved
      # to a single value: a single-value `IS DISTINCT FROM` rewrite would
      # match absent-field rows and widen access. Equality never reads the
      # marker — `lhs = $n` and `lhs = ANY(ARRAY[$n])` answer rows
      # identically.
      #
      # `numeric` marks a data value (a literal, an `in` array, or a set)
      # resolved on an `integer` / `duration` field: the emitter binds the
      # predicate against `jsonb_as_numeric` with `::numeric` casts, the
      # same shape the user filter surface compiles for the field — a text
      # extract would compare `'100.0'` unequal to `100` and miss the
      # `btree_numeric` index. Identity values (`$self`,
      # `$organizational_unit`) are never marked: their binds are account
      # ids and paths, not numbers.
      struct ResolvedPredicate
        getter field : String
        getter operator : Doctype::Operator
        getter value : ResolvedValue
        getter? set_value : Bool
        getter? numeric : Bool

        def initialize(@field : String, @operator : Doctype::Operator, @value : ResolvedValue, @set_value : Bool = false, @numeric : Bool = false)
        end
      end

      # ── Public entries ──────────────────────────────────────────────────

      # Compiles the raw user filter hash against the doctype definition.
      #
      # Returns `{clauses, params}` — the SQL fragments (AND-composed by the
      # caller) and their bound parameters. `offset` is the number of bind
      # parameters the caller has already bound before these clauses; the
      # filter placeholders start at `offset + 1`. `parent_id` (the reserved
      # `parent_id__eq` filter, extracted by `Document::List`) compiles as
      # the `meta->>'parent_id'` equality, after the search clause.
      #
      # The caller (`Document::FilterCompiler`) validates loud before
      # delegating here; this body compiles without re-checking visibility,
      # capability, or value shapes.
      def self.compile_user_filters(
        definition : Doctype::DoctypeDefinition,
        filters : Hash(String, JSON::Any),
        offset : Int32 = 0,
        parent_id : String? = nil,
      ) : {Array(String), Array(::DB::Any)}
        if filters.size > Util::FilterSet::MAX_FILTERS
          raise Util::FilterClauses::FilterGrammarError.new("filters", "too_many_filters",
            "Too many filters: #{filters.size} (maximum #{Util::FilterSet::MAX_FILTERS})")
        end

        normalized_filters = normalize_datetime_query_filters(filters, definition)
        buckets = partition_filters(normalized_filters, definition)

        clauses = [] of String
        params = [] of ::DB::Any

        # 1. Range filters (GiST-range LHS).
        range_clauses, range_params = Util::FilterClauses.range_clauses(buckets.range_filters, definition, offset + params.size)
        clauses.concat(range_clauses)
        params.concat(range_params)

        # 2. System-column filters (`id`, `created_at`, `updated_at`,
        # `deleted_at`) against the projection columns directly.
        # `created_at`/`updated_at` are tz-naive UTC `timestamp` columns, so
        # the bound value is cast to `::timestamp` (not `::timestamptz`) —
        # the matching stored form.
        system_clauses, system_params = build_system_clauses(buckets.system_filters, offset + params.size)
        clauses.concat(system_clauses)
        params.concat(system_params)

        # 2b. Actor-column filters (`created_by` / `last_updated_by`) —
        # nullable `text` projection columns, compared as text (no cast).
        actor_clauses, actor_params = build_actor_clauses(buckets.actor_filters, offset + params.size)
        clauses.concat(actor_clauses)
        params.concat(actor_params)

        # 3. Typed comparison filters (numeric eq/ne/gt/gte/lt/lte/between/in,
        # boolean gt/gte/lt/lte/between/in) against `jsonb_as_numeric` /
        # `jsonb_as_boolean`. Type awareness lives here where the doctype
        # definition is in scope.
        typed_clauses, typed_params = Util::FilterClauses.typed_clauses(buckets.typed_filters, definition, offset + params.size)
        clauses.concat(typed_clauses)
        params.concat(typed_params)

        # 3'. Money field filters — `facet_money_value_as_numeric` LHS with
        # optional currency predicate, plus the `__currency` operator. May
        # raise `MoneyFilterError` (strict mode).
        money_clauses, money_params = Util::FilterClauses.money_clauses(buckets.money_filters, definition, offset + params.size)
        clauses.concat(money_clauses)
        params.concat(money_params)

        # 4. Container, reference, and scalar filters through the resolved
        # model (JSONB containment, dual-form reference matches, text
        # extraction). Each emitter runs at the next free placeholder.
        buckets.container_filters.each do |key, value|
          predicate = resolve_container_predicate(definition, key, value)
          fragment, fragment_params, _next = emit_predicate(predicate, definition, offset + params.size + 1, strict: true)
          clauses << fragment
          params.concat(fragment_params)
        end
        buckets.reference_filters.each do |key, value|
          predicate = resolve_reference_predicate(definition, key, value)
          fragment, fragment_params, _next = emit_predicate(predicate, definition, offset + params.size + 1, strict: true)
          clauses << fragment
          params.concat(fragment_params)
        end
        buckets.scalar_filters.each do |key, value|
          predicate = resolve_scalar_predicate(key, value)
          fragment, fragment_params, _next = emit_predicate(predicate, definition, offset + params.size + 1, strict: true)
          clauses << fragment
          params.concat(fragment_params)
        end

        # 5. Search filter.
        add_search_filter(clauses, params, buckets.search_filter, offset)

        # 6. The reserved `parent_id` linkage — the effective parent id
        # `Document::List` extracts from the reserved filter key.
        if pid = parent_id
          clauses << "meta->>'parent_id' = $#{offset + params.size + 1}"
          params << pid
        end

        if params.size > Util::FilterSet::MAX_FILTER_BINDS
          raise Util::FilterClauses::FilterGrammarError.new("filters", "too_many_filter_binds",
            "Filters emit too many bound values: #{params.size} (maximum #{Util::FilterSet::MAX_FILTER_BINDS})")
        end

        {clauses, params}
      end

      # Compiles resolved predicates against the (nilable) doctype
      # definition in trusted mode or strict mode.
      #
      # Trusted mode (the RBAC scope surfaces) degrades every malformed
      # value to `FALSE` — a money parse error becomes a no-match instead of
      # a raise. Strict mode (the user filter surface) propagates
      # `MoneyFilterError` so the service layer can answer 422.
      #
      # Returns `{clauses, params}`; an empty predicate list returns empty
      # (the caller decides the match-all shape), a non-empty list returns
      # at least one fragment — every predicate emits a clause, with `FALSE`
      # as the fail-closed fallback.
      def self.compile_predicates(
        predicates : Array(ResolvedPredicate),
        definition : Doctype::DoctypeDefinition?,
        offset : Int32 = 0,
        strict : Bool = false,
      ) : {Array(String), Array(::DB::Any)}
        clauses = [] of String
        params = [] of ::DB::Any

        predicates.each do |predicate|
          fragment, fragment_params, _next = emit_predicate(predicate, definition, offset + params.size + 1, strict)
          clauses << fragment
          params.concat(fragment_params)
          return {["FALSE"], [] of ::DB::Any} if params.size > Util::FilterSet::MAX_TRUSTED_BINDS
        end

        {clauses, params}
      end

      # ── User-path value resolution ──────────────────────────────────────

      # Resolves one user container filter (an `array` field or a
      # collection-reference field) into a predicate.
      #
      # `eq` is the alias of `contains` (all-of containment), so both
      # resolve to the `Contains` operator. A whole-array value is one
      # logical value per element, so the all-single-form emission binds
      # every element in one `@>` array — byte-identical to the historical
      # `container_bound_array` bind.
      #
      # A collection-reference value expands to its bare + qualified stored
      # forms (`reference_binds`), so a value matches the array whether the
      # stored elements are bare ids or qualified URNs. A non-string or
      # empty id degrades to unsatisfiable — fail closed where the
      # historical reference builder silently skipped the predicate.
      private def self.resolve_container_predicate(
        definition : Doctype::DoctypeDefinition,
        key : String,
        value : JSON::Any,
      ) : ResolvedPredicate
        field, op_suffix = Util::FilterSet.parse_filter_key(key)
        field_def = definition.fields[field]?
        collection_ref = !field_def.nil? && field_def.reference? && field_def.collection
        operator = Doctype::Operator.parse(op_suffix)

        case op_suffix
        when "eq", "contains"
          elements = containment_elements(value)
          return unsatisfiable_predicate(field, operator) if elements.nil?
          logical = elements.map do |el|
            if collection_ref
              given = el.as_s?
              return unsatisfiable_predicate(field, operator) if given.nil? || given.empty?
              reference_forms(field_def, given).map { |form| Form.new(form) }
            else
              [Form.new(Util.bind_scalar(el.raw))]
            end
          end
          ResolvedPredicate.new(field, Doctype::Operator::Contains, ResolvedValue.forms(logical))
        when "overlaps", "in"
          strings = string_elements(value)
          return unsatisfiable_predicate(field, operator) if strings.nil?
          logical = strings.map do |given|
            forms = collection_ref ? reference_forms(field_def, given) : [given]
            forms.map { |form| Form.new(form) }
          end
          member_op = op_suffix == "in" ? Doctype::Operator::In : Doctype::Operator::Overlaps
          ResolvedPredicate.new(field, member_op, ResolvedValue.forms(logical))
        else
          # `ne` on a stored JSON array has no containment meaning — a text
          # comparison against the serialized blob would match nearly every
          # row. Fail closed.
          unsatisfiable_predicate(field, operator)
        end
      end

      # Resolves one user single-reference filter into a predicate whose
      # value carries the bare + qualified stored forms of the given id. A
      # `__in` becomes one logical value per entry; the forms flatten and
      # dedupe in the membership emitter.
      private def self.resolve_reference_predicate(
        definition : Doctype::DoctypeDefinition,
        key : String,
        value : JSON::Any,
      ) : ResolvedPredicate
        field, op_suffix = Util::FilterSet.parse_filter_key(key)
        operator = Doctype::Operator.parse(op_suffix)

        if op_suffix == "in"
          arr = value.as_a?
          if arr.nil? || arr.empty? || arr.size > Util::FilterSet::MAX_IN_VALUES
            return unsatisfiable_predicate(field, operator)
          end
          binds = [] of ::DB::Any
          arr.each do |entry|
            given = entry.as_s?
            next if given.nil? || given.empty?
            reference_binds(definition, field, given).each do |bind|
              binds << bind unless binds.includes?(bind)
            end
          end
          return unsatisfiable_predicate(field, operator) if binds.empty?
          logical = binds.map { |bind| [Form.new(bind)] }
          return ResolvedPredicate.new(field, operator, ResolvedValue.forms(logical))
        end

        # `eq` / `ne` — a non-string or empty value has no id to match;
        # degrade to unsatisfiable (fail closed; the historical builder
        # silently skipped the predicate).
        given = value.as_s?
        return unsatisfiable_predicate(field, operator) if given.nil? || given.empty?
        forms = reference_binds(definition, field, given).map { |bind| Form.new(bind) }
        ResolvedPredicate.new(field, operator, ResolvedValue.forms([forms]))
      end

      # Resolves one user scalar filter into a predicate. Equality, the
      # pattern operators, and membership carry forms; the ordering
      # operators stay raw (the cast is selected from the bound value's
      # runtime JSON type).
      private def self.resolve_scalar_predicate(key : String, value : JSON::Any) : ResolvedPredicate
        field, op_suffix = Util::FilterSet.parse_filter_key(key)
        operator = Doctype::Operator.parse(op_suffix)

        case op_suffix
        when "eq", "ne"
          ResolvedPredicate.new(field, operator, ResolvedValue.single(Util.bind_scalar(value.raw)))
        when "match", "starts_with"
          # The raw value only — the pattern emitter owns the LIKE escape, so
          # the bind is escaped exactly once.
          ResolvedPredicate.new(field, operator, ResolvedValue.single(Util.bind_scalar(value.raw)))
        when "in"
          arr = value.as_a?
          if arr.nil? || arr.empty? || arr.size > Util::FilterSet::MAX_IN_VALUES
            return unsatisfiable_predicate(field, operator)
          end
          logical = arr.map { |el| [Form.new(Util.bind_scalar(el.raw))] }
          ResolvedPredicate.new(field, operator, ResolvedValue.forms(logical))
        when "gt", "gte", "lt", "lte", "between"
          ResolvedPredicate.new(field, operator, ResolvedValue.raw(value))
        else
          unsatisfiable_predicate(field, operator)
        end
      end

      private def self.unsatisfiable_predicate(field : String, operator : Doctype::Operator) : ResolvedPredicate
        ResolvedPredicate.new(field, operator, ResolvedValue.unsatisfiable)
      end

      # The stored forms one reference id matches on the named field:
      # bare + qualified against the field's declared target; the value
      # alone for a polymorphic target.
      private def self.reference_binds(
        definition : Doctype::DoctypeDefinition,
        field : String,
        given : String,
      ) : Array(String)
        field_def = definition.fields[field]?
        target = field_def.nil? ? nil : field_def.qualified_doctype
        Util::FilterClauses.reference_binds(target, given)
      end

      private def self.reference_forms(field_def : Doctype::FieldDefinition?, given : String) : Array(String)
        target = field_def.nil? ? nil : field_def.qualified_doctype
        Util::FilterClauses.reference_binds(target, given)
      end

      # The scalar elements a `@>` containment value binds: a single scalar
      # wraps as a one-element list, an array of scalars stays verbatim.
      # Any other shape (object, `nil`, nested array) has no containment
      # meaning — `nil` signals "unsatisfiable".
      private def self.containment_elements(value : JSON::Any) : Array(JSON::Any)?
        case raw = value.raw
        when String, Int64, Float64, Bool
          [value]
        when Array(JSON::Any)
          return nil if raw.size > Util::FilterSet::MAX_CONTAINER_VALUES
          return nil unless raw.all? { |item| scalar_json_any?(item) }
          raw
        else
          nil
        end
      end

      # The string elements a `?` membership value binds: a single string
      # wraps as a one-element list, an array of strings stays verbatim.
      # Any non-string entry has no element-test semantics — `nil` signals
      # "unsatisfiable".
      private def self.string_elements(value : JSON::Any) : Array(String)?
        case raw = value.raw
        when String
          [raw]
        when Array(JSON::Any)
          return nil if raw.size > Util::FilterSet::MAX_CONTAINER_VALUES
          binds = [] of String
          raw.each do |item|
            s = item.as_s?
            return nil if s.nil?
            binds << s
          end
          binds
        else
          nil
        end
      end

      private def self.scalar_json_any?(value : JSON::Any) : Bool
        case value.raw
        when String, Int64, Float64, Bool, Nil
          true
        else
          false
        end
      end

      # ── Predicate emission ──────────────────────────────────────────────

      # Emits one resolved predicate as a single SQL fragment plus its binds.
      # Every path returns a fragment — `FALSE` is the fail-closed fallback —
      # so a non-empty predicate list always yields at least one clause.
      private def self.emit_predicate(
        predicate : ResolvedPredicate,
        definition : Doctype::DoctypeDefinition?,
        idx : Int32,
        strict : Bool,
      ) : {String, Array(::DB::Any), Int32}
        value = predicate.value
        return {"FALSE", [] of ::DB::Any, idx} if value.kind.unsatisfiable?

        if container_family?(predicate.field, definition)
          return emit_container_clause(predicate.field, predicate.operator, value, idx)
        end

        lhs = scalar_lhs(predicate.field)

        case value.kind
        when .null?
          emit_null_clause(lhs, predicate.operator, idx)
        when .forms?
          if predicate.numeric? && (numeric_lhs = numeric_forms_lhs(predicate.field, definition))
            # A non-numeric bind would reach PostgreSQL as `'abc'::numeric`
            # and fail the whole query. Fail closed instead (no rows).
            if numeric = numeric_forms(value.forms)
              emit_forms_clause(numeric_lhs, predicate.operator, numeric, definition, idx, strict, predicate.set_value?)
            else
              {"FALSE", [] of ::DB::Any, idx}
            end
          else
            emit_forms_clause(lhs, predicate.operator, value.forms, definition, idx, strict, predicate.set_value?)
          end
        else
          emit_comparison_clause(predicate.field, predicate.operator, value.raw, definition, idx, strict)
        end
      end

      # The typed LHS for a numerically marked predicate: the
      # `jsonb_as_numeric` extract the user surface compiles for the field,
      # or `nil` when the definition is missing, the field is not declared,
      # or the field does not route through the numeric helper — the caller
      # keeps the text extract, which is the fail-closed form for an
      # undeclared field. The field name is validated before interpolation
      # (defence in depth — the resolvers validated it at parse time).
      private def self.numeric_forms_lhs(field : String, definition : Doctype::DoctypeDefinition?) : String?
        return nil if definition.nil?
        return nil if definition.fields[field]?.nil?
        return nil unless Util::FilterClauses.typed_field_type(definition, field) == "jsonb_as_numeric"
        Util::Identifier.validate!(field, "PredicateCompiler field")
        "jsonb_as_numeric(content->'#{field}')"
      end

      # Rebinds a numerically marked predicate's forms with the `::numeric`
      # placeholder cast. The resolvers bind data values verbatim; the cast
      # is an emit-time decision, so a stored `'100.0'` bind compares
      # numerically against the stored JSON number. Returns `nil` when any
      # bind is not a valid numeric literal — the caller emits `FALSE`
      # rather than letting PostgreSQL reject the cast.
      private def self.numeric_forms(values : Array(Array(Form))) : Array(Array(Form))?
        values.map do |forms|
          forms.map do |form|
            return nil unless numeric_bind?(form.bind)
            form.cast.empty? ? Form.new(form.bind, "::numeric") : form
          end
        end
      end

      # True when *bind* is a value PostgreSQL's `numeric` cast accepts. The
      # scope resolvers bind data values as strings; a non-numeric string
      # (e.g. a context-set value on an integer field) must fail closed
      # before it reaches the placeholder.
      private def self.numeric_bind?(bind : ::DB::Any) : Bool
        case bind
        when String
          numeric_literal?(bind)
        when Int32, Int64, Float32, Float64
          true
        else
          false
        end
      end

      # True when *value* is a valid PostgreSQL `numeric` literal. Used by
      # the emitter's fail-closed guard and by the RBAC authoring validator
      # (a scope literal on an `integer` / `duration` field binds through
      # the numeric helper, so a non-numeric literal is a query error). The
      # pattern is a strict subset of PostgreSQL's numeric input syntax —
      # `BigDecimal.new` would accept `1_000`, which the cast rejects.
      def self.numeric_literal?(value : String) : Bool
        value.matches?(NUMERIC_LITERAL)
      end

      # A PostgreSQL `numeric` literal: optional sign, integer or decimal
      # form, optional exponent. Deliberately excludes `NaN` / `Infinity`
      # and digit separators (failing closed on them is safe).
      NUMERIC_LITERAL = /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/

      # True when the predicate targets a stored JSONB array: an `array`
      # field, or a `reference` field with `collection: true`. Needs the
      # definition — without one the core cannot detect the array shape and
      # the scalar emitters serve the field (the nil-definition contract).
      # Public: the RBAC value resolver routes container predicates to the
      # forms model with the same detection.
      def self.container_family?(field : String, definition : Doctype::DoctypeDefinition?) : Bool
        defn = definition
        return false if defn.nil?
        return false if field == "id" || field == "parent_id"

        field_def = defn.fields[field]?
        return false if field_def.nil?
        field_def.type.try(&.type_name) == "array" || (field_def.reference? && field_def.collection)
      end

      # The left-hand SQL expression for a scalar (non-container) field:
      # the reserved `parent_id` reads `meta->>'parent_id'`, the reserved
      # `id` reads the row id column, everything else reads
      # `content->>'field'`. The field name is validated against the
      # identifier contract before interpolation (defence in depth — the
      # user surface already validated, the scope surface re-checks here).
      private def self.scalar_lhs(field : String) : String
        if field == "id"
          "id"
        elsif field == "parent_id"
          "meta->>'parent_id'"
        else
          Util::Identifier.validate!(field, "PredicateCompiler field")
          "content->>'#{field}'"
        end
      end

      # The `null` value kind: `eq` reads `IS NULL`, `ne` reads
      # `IS NOT NULL` ("not equal" includes "not set"), every other
      # operator fails closed.
      private def self.emit_null_clause(lhs : String, operator : Doctype::Operator, idx : Int32) : {String, Array(::DB::Any), Int32}
        if operator.eq?
          {"#{lhs} IS NULL", [] of ::DB::Any, idx}
        elsif operator.ne?
          {"#{lhs} IS NOT NULL", [] of ::DB::Any, idx}
        else
          {"FALSE", [] of ::DB::Any, idx}
        end
      end

      # Emits a forms-valued predicate for the scalar operators: equality
      # ORs across the forms of one logical value, negation ANDs its
      # `IS DISTINCT FROM`s, multi-value equality/negation and `in` compile
      # as chunked `ANY(ARRAY[...])` membership, and the pattern operators
      # OR their ILIKE fragments per form.
      private def self.emit_forms_clause(
        lhs : String,
        operator : Doctype::Operator,
        values : Array(Array(Form)),
        definition : Doctype::DoctypeDefinition?,
        idx : Int32,
        strict : Bool,
        set_value : Bool = false,
      ) : {String, Array(::DB::Any), Int32}
        case operator
        when .eq?
          return emit_membership_clause(lhs, values, idx, negated: false) if values.size > 1
          emit_eq_fragments(lhs, values.first, idx)
        when .ne?
          if values.size > 1 || set_value
            return emit_membership_clause(lhs, values, idx, negated: true)
          end
          emit_ne_fragments(lhs, values.first, idx)
        when .in?
          # Membership needs no type awareness, but the trusted surface
          # keeps the nil-definition contract: `in` is admitted only on
          # declared fields, so a missing definition is a defensive
          # no-match.
          return {"FALSE", [] of ::DB::Any, idx} if definition.nil?
          emit_membership_clause(lhs, values, idx, negated: false)
        when .match?, .starts_with?
          emit_pattern_fragments(lhs, operator, values, idx)
        else
          {"FALSE", [] of ::DB::Any, idx}
        end
      end

      # Equality on one logical value: OR of `=` across its stored forms.
      # A single form stays unparenthesized; several forms parenthesize the
      # OR (the dual-form reference match, the `$self` principal pair).
      private def self.emit_eq_fragments(lhs : String, forms : Array(Form), idx : Int32) : {String, Array(::DB::Any), Int32}
        params = [] of ::DB::Any
        n = idx
        fragments = forms.map do |form|
          placeholder = "$#{n}#{form.cast}"
          params << form.bind
          n += 1
          "#{lhs} = #{placeholder}"
        end
        clause = fragments.size == 1 ? fragments.first : "(" + fragments.join(" OR ") + ")"
        {clause, params, n}
      end

      # Negation on one logical value: AND of `IS DISTINCT FROM` across its
      # stored forms. `IS DISTINCT FROM` keeps absent-field (SQL NULL) rows
      # matching — "not equal" includes "not set".
      private def self.emit_ne_fragments(lhs : String, forms : Array(Form), idx : Int32) : {String, Array(::DB::Any), Int32}
        params = [] of ::DB::Any
        n = idx
        fragments = forms.map do |form|
          placeholder = "$#{n}#{form.cast}"
          params << form.bind
          n += 1
          "#{lhs} IS DISTINCT FROM #{placeholder}"
        end
        clause = fragments.size == 1 ? fragments.first : "(" + fragments.join(" AND ") + ")"
        {clause, params, n}
      end

      # Chunked membership: `lhs = ANY(ARRAY[$n, …])` with one bind per
      # stored form, `MEMBERSHIP_CHUNK` binds per group, OR-combined. The
      # negated form (a `ne` against a set) wraps each group in `NOT (...)`
      # and AND-combines the groups — "in none of the values". It is
      # deliberately NOT an `IS DISTINCT FROM` rewrite, which would match
      # absent-field rows and widen access.
      private def self.emit_membership_clause(
        lhs : String,
        values : Array(Array(Form)),
        idx : Int32,
        negated : Bool,
      ) : {String, Array(::DB::Any), Int32}
        forms = values.flatten
        return {"FALSE", [] of ::DB::Any, idx} if forms.empty?
        return {"FALSE", [] of ::DB::Any, idx} if forms.size > Util::FilterSet::MAX_TRUSTED_BINDS

        params = [] of ::DB::Any
        n = idx
        groups = forms.each_slice(MEMBERSHIP_CHUNK).map do |chunk|
          placeholders = chunk.map do |form|
            placeholder = "$#{n}#{form.cast}"
            params << form.bind
            n += 1
            placeholder
          end
          "#{lhs} = ANY(ARRAY[#{placeholders.join(", ")}])"
        end.to_a

        if negated
          clause = groups.map { |group| "NOT (#{group})" }.join(" AND ")
        else
          clause = groups.size == 1 ? groups.first : "(" + groups.join(" OR ") + ")"
        end
        {clause, params, n}
      end

      # The pattern operators over one or more logical values: one
      # LIKE-escaped bind per stored form, OR-combined — a value matches
      # when any accepted form matches. `match` is the `%v%` contains form,
      # `starts_with` the `v%` prefix form; the SQL concatenates the literal
      # `%` wrappers so the trigram planner constant-folds the pattern.
      private def self.emit_pattern_fragments(
        lhs : String,
        operator : Doctype::Operator,
        values : Array(Array(Form)),
        idx : Int32,
      ) : {String, Array(::DB::Any), Int32}
        forms = values.flatten
        return {"FALSE", [] of ::DB::Any, idx} if forms.size > Util::FilterSet::MAX_TRUSTED_BINDS

        params = [] of ::DB::Any
        n = idx
        fragments = forms.map do |form|
          wrapper = operator.match? ? "'%' || $#{n} || '%'" : "$#{n} || '%'"
          params << Util::LikeEscape.escape(form.bind.to_s)
          n += 1
          "#{lhs} ILIKE #{wrapper} ESCAPE '\\'"
        end
        clause = fragments.size == 1 ? fragments.first : "(" + fragments.join(" OR ") + ")"
        {clause, params, n}
      end

      # ── JSONB container emission (array / collection reference) ────────

      # Emits a predicate against a stored JSONB array. The LHS is
      # `content->'field'` (JSONB-direct, served by `gin_jsonb`), never the
      # text extract.
      #
      # - `Contains` — all-of: one `@>` of the bound array when every value
      #   has a single stored form; a value with several forms (bare +
      #   qualified ids, `$self`'s principal pair) becomes one `@>` per
      #   form, OR-combined within the value and AND-combined across values
      #   — an array holding both forms of the same id is a contradiction,
      #   so the forms stay alternative.
      # - `Eq` / `Overlaps` / `In` — any-membership: one `?` element test
      #   per stored form, OR-combined — the array shares at least one
      #   element with the bound values.
      # - the `null` value kind with `Eq` — `lhs IS NULL` (the array is
      #   absent or JSON null), the container form of the scalar contract.
      # - every other combination fails closed.
      private def self.emit_container_clause(
        field : String,
        operator : Doctype::Operator,
        value : ResolvedValue,
        idx : Int32,
      ) : {String, Array(::DB::Any), Int32}
        Util::Identifier.validate!(field, "PredicateCompiler field")
        lhs = "content->'#{field}'"

        if value.kind.null?
          if operator.eq?
            # Text extraction, not the JSONB extract: `content->'field'`
            # returns JSON null (not SQL NULL) for `{"field": null}`, so
            # `IS NULL` on it would miss an explicitly cleared field. The
            # scalar path and the documented scope contract match both
            # absent and JSON-null values.
            return {"content->>'#{field}' IS NULL", [] of ::DB::Any, idx}
          end
          return {"FALSE", [] of ::DB::Any, idx}
        end

        # Only forms values reach here: unsatisfiable was filtered in
        # `emit_predicate` and raw values on container fields are never
        # produced (the resolvers route comparison operators away from
        # containers).
        return {"FALSE", [] of ::DB::Any, idx} unless value.kind.forms?

        case operator
        when .contains?
          emit_container_contains(lhs, value.forms, idx)
        when .eq?, .overlaps?, .in?
          emit_container_any(lhs, value.forms, idx)
        else
          {"FALSE", [] of ::DB::Any, idx}
        end
      end

      # True when a container value list exceeds the element or stored-form
      # cap. The resolvers cap the user path before this point; the emitter
      # keeps the fail-closed fallback for every resolved-value caller.
      private def self.container_values_over_limit?(values : Array(Array(Form))) : Bool
        return true if values.size > Util::FilterSet::MAX_CONTAINER_VALUES
        total = 0
        values.each do |forms|
          total += forms.size
          return true if total > Util::FilterSet::MAX_CONTAINER_FORMS
        end
        false
      end

      # All-of containment: one `@>` of the array of all forms when every
      # logical value carries a single form; per-form `@>` groups otherwise.
      private def self.emit_container_contains(
        lhs : String,
        values : Array(Array(Form)),
        idx : Int32,
      ) : {String, Array(::DB::Any), Int32}
        # An empty value list is a vacuous all-of: `@> '[]'::jsonb` matches
        # every stored array. Fail closed instead (the resolver already
        # returns unsatisfiable for an empty context set; this is the
        # compiler-side guard).
        return {"FALSE", [] of ::DB::Any, idx} if values.empty?
        return {"FALSE", [] of ::DB::Any, idx} if container_values_over_limit?(values)

        if values.all? { |forms| forms.size == 1 }
          binds = values.map(&.first.bind)
          {"#{lhs} @> $#{idx}::jsonb", [encode_json_array(binds)] of ::DB::Any, idx + 1}
        else
          params = [] of ::DB::Any
          n = idx
          groups = values.map do |forms|
            ors = forms.map do |form|
              placeholder = "$#{n}"
              params << encode_json_array([form.bind])
              n += 1
              "#{lhs} @> #{placeholder}::jsonb"
            end
            ors.size == 1 ? ors.first : "(" + ors.join(" OR ") + ")"
          end
          clause = groups.size == 1 ? groups.first : "(" + groups.join(" AND ") + ")"
          {clause, params, n}
        end
      end

      # Any-membership: one `?` element test per stored form, deduplicated,
      # chunked at `MEMBERSHIP_CHUNK`, OR-combined. A non-string form has no
      # element-test semantics (the `?` operator tests top-level string
      # elements) — fail closed.
      private def self.emit_container_any(
        lhs : String,
        values : Array(Array(Form)),
        idx : Int32,
      ) : {String, Array(::DB::Any), Int32}
        return {"FALSE", [] of ::DB::Any, idx} if container_values_over_limit?(values)
        binds = values.flatten.map(&.bind)
        return {"FALSE", [] of ::DB::Any, idx} unless binds.all?(String)

        binds.uniq!
        return {"FALSE", [] of ::DB::Any, idx} if binds.empty?

        params = [] of ::DB::Any
        n = idx
        groups = binds.each_slice(MEMBERSHIP_CHUNK).map do |chunk|
          fragments = chunk.map do |bind|
            placeholder = "$#{n}"
            params << bind
            n += 1
            "#{lhs} ? #{placeholder}"
          end
          fragments.size == 1 ? fragments.first : "(" + fragments.join(" OR ") + ")"
        end.to_a

        clause = groups.size == 1 ? groups.first : "(" + groups.join(" OR ") + ")"
        {clause, params, n}
      end

      # Encodes bind values as a JSON array string for `@>` binds — the
      # same bound shape the historical container builders produced.
      private def self.encode_json_array(binds : Array(::DB::Any)) : String
        JSON.build do |json|
          json.array do
            binds.each do |bind|
              case bind
              when String, Int64, Float64, Bool, Nil
                JSON::Any.new(bind).to_json(json)
              else
                JSON::Any.new(bind.to_s).to_json(json)
              end
            end
          end
        end
      end

      # ── Comparison / delegated builders ─────────────────────────────────

      # Emits an ordering / range / money / typed predicate from a raw JSON
      # value, routing to the type-aware `Util::FilterClauses` builders in
      # field-driven priority order (range operator → money field → typed
      # field), with the scalar text-ordering fallback last. Field-driven
      # routing is what makes `price__gt` on a money field compare the
      # numeric `value` member.
      #
      # The reserved row properties (`id`, `parent_id`) never serve
      # ordering operators, and the trusted surface keeps the nil-definition
      # contract: every delegated builder needs the definition, so a nil
      # definition fails closed. Text `between` is a user-grammar
      # production only (strict mode) — the scope grammar refuses it at
      # authoring, and the trusted runtime keeps it a no-match.
      private def self.emit_comparison_clause(
        field : String,
        operator : Doctype::Operator,
        raw : JSON::Any,
        definition : Doctype::DoctypeDefinition?,
        idx : Int32,
        strict : Bool,
      ) : {String, Array(::DB::Any), Int32}
        return {"FALSE", [] of ::DB::Any, idx} if field == "id" || field == "parent_id"

        Util::Identifier.validate!(field, "PredicateCompiler field")

        defn = definition
        return {"FALSE", [] of ::DB::Any, idx} if defn.nil?

        key = "#{field}#{operator.suffix}"
        filters = {key => raw}

        if operator.range?
          clauses, params = Util::FilterClauses.range_clauses(filters, defn, idx - 1)
        elsif Util::FilterClauses.money_field?(defn, field)
          begin
            clauses, params = Util::FilterClauses.money_clauses(filters, defn, idx - 1)
          rescue e : Util::FilterClauses::MoneyFilterError
            raise e if strict
            return {"FALSE", [] of ::DB::Any, idx}
          end
        elsif Util::FilterClauses.typed_field_type(defn, field)
          clauses, params = Util::FilterClauses.typed_clauses(filters, defn, idx - 1)
        else
          return emit_scalar_comparison(field, operator, raw, idx, strict)
        end

        return {"FALSE", [] of ::DB::Any, idx} if clauses.empty?
        {clauses.join(" AND "), params, idx + params.size}
      end

      # The scalar (text-extract) ordering operators: the SQL cast is
      # selected from the bound value's runtime JSON type — never a blanket
      # `::text` — so `100 >= 9` compares numerically when the caller binds
      # a number, while the common string binds stay text comparisons.
      private def self.emit_scalar_comparison(
        field : String,
        operator : Doctype::Operator,
        raw : JSON::Any,
        idx : Int32,
        strict : Bool,
      ) : {String, Array(::DB::Any), Int32}
        if operator.gt? || operator.gte? || operator.lt? || operator.lte?
          sql_op = Util::SQLOPS.lookup(operator.to_s.underscore)
          return {"FALSE", [] of ::DB::Any, idx} if sql_op.nil?

          extract, cast = sql_extract_and_cast(field, raw.raw)
          {"#{extract} #{sql_op} $#{idx}#{cast}", [Util.bind_scalar(raw.raw)] of ::DB::Any, idx + 1}
        elsif operator.between?
          # Trusted mode refuses text between: the scope grammar does not
          # serve it (a single-string RHS cannot express two bounds) and
          # authoring rejects it.
          return {"FALSE", [] of ::DB::Any, idx} unless strict

          arr = raw.as_a?
          return {"FALSE", [] of ::DB::Any, idx} if arr.nil? || arr.size != 2

          lo_raw = arr[0].raw
          hi_raw = arr[1].raw
          extract, cast = sql_extract_and_cast(field, lo_raw)
          clause = "#{extract} BETWEEN $#{idx}#{cast} AND $#{idx + 1}#{cast}"
          {clause, [Util.bind_scalar(lo_raw), Util.bind_scalar(hi_raw)] of ::DB::Any, idx + 2}
        else
          {"FALSE", [] of ::DB::Any, idx}
        end
      end

      # Returns the SQL extract expression and optional `::type` cast
      # suffix for a scalar comparison, selected from the raw value type:
      # `Int64` → `::bigint`, `Float64` → `::numeric`, `Bool` →
      # `::boolean`, everything else (strings, `nil`) → the bare text
      # extract. The casts are immutable, so the btree on the text extract
      # stays usable.
      private def self.sql_extract_and_cast(field : String, raw : JSON::Any::Type) : {String, String}
        case raw
        when Int64
          {"(content->>'#{field}')::bigint", "::bigint"}
        when Float64
          {"(content->>'#{field}')::numeric", "::numeric"}
        when Bool
          {"(content->>'#{field}')::boolean", "::boolean"}
        else
          # String, Nil, etc. — text comparison is correct
          {"content->>'#{field}'", ""}
        end
      end

      # ── Datetime / date normalization ───────────────────────────────────

      # Pre-processes the raw filter hash: for every filter targeting
      # a `datetime` field (or a system timestamp column — `created_at` /
      # `updated_at`), normalizes the supplied value — an ISO‑8601 string
      # (which may carry a timezone offset) or a relative date (`-7d`,
      # `-1mo6d`, `-20m`) — to its UTC RFC‑3339 form so that the
      # subsequent text-based comparison against the tz‑naive UTC stored
      # value succeeds. A `date` field resolves the same way and truncates
      # to the UTC calendar day. Other filters are passed through
      # unchanged.
      #
      # A relative value with a clock unit (`h`, `m`, `s`) on a `date` field
      # raises `FilterGrammarError` (reason `relative_date_time_unit`): the
      # field holds no clock, so the bound has no meaning and a silent
      # truncation would hide the caller's mistake.
      private def self.normalize_datetime_query_filters(
        filters : Hash(String, JSON::Any),
        definition : Doctype::DoctypeDefinition,
      ) : Hash(String, JSON::Any)
        result = {} of String => JSON::Any
        filters.each do |key, value|
          field, op_suffix = Util::FilterSet.parse_filter_key(key)
          field_type = definition.fields[field]?.try(&.type)
          if field_type && field_type.type_name == "datetime"
            result[key] = normalize_datetime_filter_value(value, key, op_suffix)
          elsif field_type && field_type.type_name == "date"
            result[key] = normalize_date_filter_value(value, key, op_suffix)
          elsif field == "created_at" || field == "updated_at" || field == "deleted_at"
            # System-managed timestamp columns: same UTC RFC-3339 contract
            # as `datetime` fields — see AGENTS.md → Time / Timezone.
            result[key] = normalize_datetime_filter_value(value, key, op_suffix)
          else
            result[key] = value
          end
        end
        result
      end

      # Normalizes a single `datetime` field filter value to UTC RFC‑3339.
      # Handles both scalar string values (for `eq`/`ne`/`gt`/`gte`/`lt`/`lte`/
      # `match`) and two‑element array values (for `between`). A string bound
      # that resolves to nothing raises `FilterGrammarError` (reason
      # `unparseable_filter_value`) — invalid input must answer 422, never
      # read as "nothing matches". A bare calendar date (`2026-12-31`) is the
      # one exception: it is not a datetime here and keeps the deliberate
      # no-match degradation. Non-string values pass through unchanged (the
      # clause builders degrade them to `FALSE`).
      private def self.normalize_datetime_filter_value(value : JSON::Any, key : String, op_suffix : String) : JSON::Any
        case raw = value.raw
        when String
          normalized = resolve_relative_datetime(raw, op_suffix)
          if normalized
            JSON::Any.new(normalized)
          else
            raise_unless_date_only(key, raw)
            value
          end
        when Array(JSON::Any)
          new_arr = raw.map do |item|
            case sub = item.raw
            when String
              sub_normalized = Util::TimeHelper.resolve_bound(sub)
              if sub_normalized
                JSON::Any.new(sub_normalized)
              else
                raise_unless_date_only(key, sub)
                item
              end
            else
              item
            end
          end
          JSON::Any.new(new_arr)
        else
          value
        end
      end

      # Raises the 422 for a datetime bound that resolves to nothing, unless
      # the value is a bare calendar date — that shape keeps the deliberate
      # no-match degradation (a date-only bound on a datetime surface matches
      # nothing by design; `Util::TimeHelper.resolve_bound_with_date` is the
      # audit-only midnight reader). The message names the key, the accepted
      # shapes, and the offending value, mirroring the audit surface's
      # `emitted_at` refusal. Returns normally when the bound is a calendar
      # date, so the caller keeps the value unchanged.
      private def self.raise_unless_date_only(key : String, raw : String) : Nil
        return if Util::TimeHelper.date_only?(raw)

        raise Util::FilterClauses::FilterGrammarError.new(key, "unparseable_filter_value",
          "Filter '#{key}' expects an ISO-8601 datetime with an explicit offset (e.g. 2026-01-31T00:00:00Z) or a relative date (e.g. -7d), got '#{raw}'"
        )
      end

      # Resolves one scalar `datetime` bound. A relative value is shifted to
      # the calendar edge its operator implies (`lte` → end of day, `gt` →
      # start of day); an absolute ISO value resolves as itself. Returns
      # `nil` when the value is neither a relative date nor an ISO datetime —
      # the caller refuses the value with a 422 unless it is a bare calendar
      # date, which keeps the no-match degradation.
      private def self.resolve_relative_datetime(raw : String, op_suffix : String) : String?
        resolved = Util::TimeHelper.resolve_bound(raw)
        return nil if resolved.nil?
        return resolved unless Util::TimeHelper.relative?(raw)

        if END_DAY_OPERATORS.includes?(op_suffix)
          Util::TimeHelper.day_edge(resolved, :end)
        elsif START_DAY_OPERATORS.includes?(op_suffix)
          Util::TimeHelper.day_edge(resolved, :start)
        else
          resolved
        end
      end

      # Normalizes one scope-literal bound for a `datetime` or `date` field
      # — the scope grammar shares the user grammar's time contract. An
      # offset-bearing ISO value resolves to UTC RFC-3339 and a relative
      # value resolves per request (a rolling window, widened/narrowed to
      # the operator's calendar edge). Returns `nil` when the bound cannot
      # serve: an unparseable non-date value on a `datetime` field, or a
      # relative value with a clock unit on a `date` field. Authoring
      # refuses both shapes; the trusted runtime degrades them to
      # no-match. A bare calendar date on a `datetime` field keeps the
      # deliberate no-match degradation (the raw text binds and matches
      # nothing). Any other field type — or an unknown field — passes the
      # raw text through.
      def self.normalize_scope_bound(field_type_name : String?, raw : String, operator : Doctype::Operator) : String?
        op_suffix = operator.to_s.underscore
        case field_type_name
        when "datetime"
          normalized = resolve_relative_datetime(raw, op_suffix)
          return normalized if normalized
          Util::TimeHelper.date_only?(raw) ? raw : nil
        when "date"
          return raw unless Util::TimeHelper.relative?(raw)
          return nil if Util::TimeHelper.relative_has_time_unit?(raw)

          day = Util::TimeHelper.apply_relative(raw).to_s("%F")
          if END_DAY_OPERATORS.includes?(op_suffix)
            "#{day}T23:59:59Z"
          elsif START_DAY_OPERATORS.includes?(op_suffix)
            "#{day}T00:00:00Z"
          else
            day
          end
        else
          raw
        end
      end

      # Normalizes a single `date` field filter value. A relative value
      # resolves against now and truncates to its UTC calendar day — `lte`
      # widens it to the end of that day and `gt` narrows it to the start,
      # the calendar reading. An ISO `YYYY-MM-DD` string passes through
      # untouched. A relative value that carries a clock unit raises — a
      # calendar date has no clock.
      private def self.normalize_date_filter_value(value : JSON::Any, key : String, op_suffix : String) : JSON::Any
        case raw = value.raw
        when String
          JSON::Any.new(resolve_date_bound(raw, key, op_suffix))
        when Array(JSON::Any)
          new_arr = raw.map do |item|
            case sub = item.raw
            when String then JSON::Any.new(resolve_date_bound(sub, key, op_suffix))
            else             item
            end
          end
          JSON::Any.new(new_arr)
        else
          value
        end
      end

      # Resolves one `date` filter bound: a relative value truncates to its
      # UTC calendar day, everything else keeps its text form (a `date`
      # field stores `YYYY-MM-DD`, so a plain string already compares).
      private def self.resolve_date_bound(raw : String, key : String, op_suffix : String) : String
        return raw unless Util::TimeHelper.relative?(raw)

        if Util::TimeHelper.relative_has_time_unit?(raw)
          raise Util::FilterClauses::FilterGrammarError.new(key, "relative_date_time_unit",
            "Relative date '#{raw}' carries a time unit (h, m or s) but field '#{Util::FilterSet.parse_filter_key(key)[0]}' is a calendar date — use a datetime field, or drop the time unit")
        end

        day = Util::TimeHelper.apply_relative(raw).to_s("%F")
        if END_DAY_OPERATORS.includes?(op_suffix)
          "#{day}T23:59:59Z"
        elsif START_DAY_OPERATORS.includes?(op_suffix)
          "#{day}T00:00:00Z"
        else
          day
        end
      end

      # ── Bucket routing ──────────────────────────────────────────────────

      # One field per filter family. `partition_filters` fills the
      # buckets; `compile_user_filters` reads them. Each hash field is a
      # reference type, so mutation through the struct updates the shared
      # hash. `search_filter` stays nil until a `search` key arrives.
      private struct Buckets
        property search_filter : NamedTuple(key: String, value: JSON::Any)? = nil
        property range_filters : Hash(String, JSON::Any) = {} of String => JSON::Any
        property system_filters : Hash(String, JSON::Any) = {} of String => JSON::Any
        property actor_filters : Hash(String, JSON::Any) = {} of String => JSON::Any
        property typed_filters : Hash(String, JSON::Any) = {} of String => JSON::Any
        property money_filters : Hash(String, JSON::Any) = {} of String => JSON::Any
        property container_filters : Hash(String, JSON::Any) = {} of String => JSON::Any
        property reference_filters : Hash(String, JSON::Any) = {} of String => JSON::Any
        property scalar_filters : Hash(String, JSON::Any) = {} of String => JSON::Any
      end

      # Partitions raw filters into `Buckets`:
      # - a search filter (if present),
      # - a hash of range filters keyed by their original filter key
      #   (only those whose field is `period`/`dateperiod` and whose
      #   operator is range-aware: `eq`, `contains`, `overlaps`, `within`),
      # - a hash of system-column filters (`id`, `created_at`, `updated_at`)
      #   whose LHS targets the projection column rather than JSONB content,
      # - a hash of typed comparison filters (`__eq`/`__ne`/`__gt`/`__gte`/
      #   `__lt`/`__lte`/`__between`/`__in` on `integer` / `duration`
      #   fields; `__gt`/`__gte`/`__lt`/`__lte`/`__between`/`__in` on
      #   `boolean` fields) that are built against `jsonb_as_numeric` /
      #   `jsonb_as_boolean` rather than the text-extract
      #   `content->>'field'` — see `Util::FilterClauses.typed_clauses`,
      # - a hash of money field filters routed to `Util::FilterClauses.money_clauses`,
      # - a hash of container filters (stored JSONB arrays: `array` fields
      #   and collection references) routed through the resolved model
      #   (JSONB `@>` / `?` containment over `content->'field'`),
      # - a hash of single-reference filters routed through the resolved
      #   model (the dual-form bare/qualified match),
      # - a hash of plain scalar filters (text-based: `eq`/`ne`/`match`/
      #   `starts_with`/`in`, and the ordering operators on text-typed
      #   fields).
      #
      # Filters whose field is a period/dateperiod but whose operator
      # is not range-aware (e.g. `gte`) are dropped — schema validation
      # already rejected this case at doctype authoring time, but we
      # degrade gracefully here rather than 500-ing the request.
      # Filters on any other unknown field are silently dropped (existing
      # contract: a non-matching filter is a no-op rather than a 500).
      private def self.partition_filters(
        filters : Hash(String, JSON::Any),
        definition : Doctype::DoctypeDefinition,
      ) : Buckets
        known_fields = definition.fields.keys.to_set
        buckets = Buckets.new

        filters.each do |key, value|
          field, op_suffix = Util::FilterSet.parse_filter_key(key)
          if field == "search"
            # The raw key rides along: `add_search_filter` accepts only the
            # bare `search` key and rejects every suffixed form.
            buckets.search_filter = {key: key, value: value}
          elsif SYSTEM_TIMESTAMP_FIELDS.includes?(field)
            buckets.system_filters[key] = value
          elsif SYSTEM_ACTOR_FIELDS.includes?(field)
            buckets.actor_filters[key] = value
          elsif known_fields.includes?(field)
            route_known_field_filter(key, field, op_suffix, value, definition, buckets)
          end
        end

        buckets
      end

      # Routes a known-field filter key into the matching bucket. Maintains
      # the field-type priority: range, money, container, reference,
      # typed (integer/duration/boolean), then scalar fallback. Extracted
      # from `partition_filters` to keep that method under ameba's
      # cyclomatic-complexity limit.
      private def self.route_known_field_filter(
        key : String,
        field : String,
        op_suffix : String,
        value : JSON::Any,
        definition : Doctype::DoctypeDefinition,
        buckets : Buckets,
      ) : Nil
        range_kind = Util::FilterClauses.range_field_type(definition, field)
        if range_kind
          # Range operators route to the range builder; a non-range operator
          # on a range field is dropped (validation should have caught it at
          # authoring time).
          route_range_filter(key, op_suffix, value, range_kind, buckets.range_filters)
        elsif route_object_filter(key, field, op_suffix, value, definition, buckets.money_filters, buckets.container_filters, buckets.reference_filters)
          nil
        elsif route_typed_comparison(key, field, op_suffix, value, definition, buckets.typed_filters, buckets.scalar_filters)
          nil
        else
          buckets.scalar_filters[key] = value
        end
      end

      # Routes a `period`/`dateperiod` field filter into the range bucket.
      # A filter with a non-range operator is dropped here. Validation
      # rejects this case at authoring time; the drop is a safe fallback.
      private def self.route_range_filter(
        key : String,
        op_suffix : String,
        value : JSON::Any,
        range_kind : String,
        range_filters : Hash(String, JSON::Any),
      ) : Nil
        return unless {"eq", "contains", "overlaps", "within"}.includes?(op_suffix)
        range_filters[key] = value
      end

      # Routes money, container (stored JSONB arrays), and single-reference
      # fields to their type-aware emitters. Returns true when the key was
      # routed. A collection reference (`collection: true`) routes to the
      # container family beside the `array` fields: both store a JSONB
      # array, and the scalar text comparison would match against the
      # serialized blob.
      private def self.route_object_filter(
        key : String,
        field : String,
        op_suffix : String,
        value : JSON::Any,
        definition : Doctype::DoctypeDefinition,
        money_filters : Hash(String, JSON::Any),
        container_filters : Hash(String, JSON::Any),
        reference_filters : Hash(String, JSON::Any),
      ) : Bool
        if Util::FilterClauses.money_field?(definition, field) &&
           {"eq", "gt", "gte", "lt", "lte", "between", "currency"}.includes?(op_suffix)
          # Money field — routed to its own builder that handles the
          # `<CCY> <amount>` filter grammar and the `__currency` operator.
          money_filters[key] = value
          return true
        end
        if container_family_field?(definition, field) &&
           {"eq", "contains", "overlaps", "in", "ne"}.includes?(op_suffix)
          # Stored JSONB array — routed through the resolved model (JSONB
          # `@>` / `?` containment over `content->'field'`). `FilterSet`
          # would otherwise compare the JSON-stringified array against the
          # filter value via `content->>'field' = 'foo'`, which never
          # matches. A `ne` has no containment meaning and fails closed in
          # the emitter.
          container_filters[key] = value
          return true
        end
        if Util::FilterClauses.reference_field?(definition, field) &&
           {"eq", "ne", "in"}.includes?(op_suffix)
          # Single-value reference field with a scalar match — the stored
          # form is qualified (`app.App.<id>`) while clients naturally hold
          # the bare row id (meta.id) and address single-document routes with
          # either form (canonical_doc_id). The clause matches both so the
          # two surfaces agree. `in` is the set form of the same lookup and
          # rides the same btree. Collection references were routed above.
          reference_filters[key] = value
          return true
        end
        false
      end

      # True when the field stores a JSONB array: an `array` field, or a
      # `reference` field with `collection: true`.
      private def self.container_family_field?(definition : Doctype::DoctypeDefinition, field : String) : Bool
        field_def = definition.fields[field]?
        return false if field_def.nil?
        field_def.type.try(&.type_name) == "array" || (field_def.reference? && field_def.collection)
      end

      # Routes comparison operators on typed fields (`integer`/`duration`/
      # `boolean`) to the type-aware builder; everything else keeps the
      # scalar (text-extract) path. Returns true when the key was routed.
      #
      # `eq` / `ne` route through the numeric helper only for `integer` /
      # `duration` fields that declare an `equality` / `comparison`
      # capability. That declaration is what makes `Index::Planner` create
      # the `btree_numeric` index on `jsonb_as_numeric(content->'field')`,
      # so equality can use it and both operators compare numerically. A
      # unique `integer` / `duration` field without those capabilities has
      # only the text `unique_btree`, which the text equality matches — it
      # stays on the scalar path. `boolean` also keeps the scalar text
      # path: its index is a plain btree on `content->>'field'`.
      private def self.route_typed_comparison(
        key : String,
        field : String,
        op_suffix : String,
        value : JSON::Any,
        definition : Doctype::DoctypeDefinition,
        typed_filters : Hash(String, JSON::Any),
        scalar_filters : Hash(String, JSON::Any),
      ) : Bool
        field_def = definition.fields[field]?
        return false if field_def.nil?

        helper = Util::FilterClauses.typed_field_type(definition, field)
        return false if helper.nil?

        comparison = {"gt", "gte", "lt", "lte", "between", "in"}.includes?(op_suffix)
        caps = field_def.filters
        btree_numeric = helper == "jsonb_as_numeric" &&
                        !caps.nil? &&
                        caps.any? { |c| c.equality? || c.comparison? }
        equality = btree_numeric && {"eq", "ne"}.includes?(op_suffix)
        return false unless comparison || equality

        # Type-aware LHS (`jsonb_as_numeric` / `jsonb_as_boolean`) so
        # query-string string values do not collapse to text ordering.
        typed_filters[key] = value
        true
      end

      # ── System / actor clause builders ──────────────────────────────────

      # Builds SQL where-clause fragments for filters targeting system columns on
      # the `projections` table (`id`, `created_at`, `updated_at`, `deleted_at`). These are
      # not doctype fields and so cannot go through the scalar emitters (whose LHS is
      # always `content->>'field'`). The LHS here is the projection column
      # itself; for the timestamp columns the bound value is cast to
      # `::timestamp` because the columns are tz-naive UTC (see AGENTS.md →
      # Time / Timezone) — casting to `::timestamptz` would cross tz-aware
      # and tz-naive semantics and pull the session TimeZone into the result.
      #
      # Supported operators:
      # - `id`: `eq`, `ne`, `match`, `gt`, `gte`, `lt`, `lte`, `between`
      #   (lexicographic ULID comparison — ULIDs sort by their embedded
      #   timestamp, so this is also a useful chronological ordering).
      # - `created_at`/`updated_at`: same operators, with `between` accepting
      #   a two-element `[start, end]` ISO-8601 array. `match` is rejected
      #   (no useful `ILIKE` semantics on a `timestamp` column).
      #
      # Invalid operator/value combinations degrade to `FALSE` so a bad
      # filter never 500s the request (same contract as the scalar emitters).
      private def self.build_system_clauses(
        system_filters : Hash(String, JSON::Any),
        base_offset : Int32,
      ) : {Array(String), Array(::DB::Any)}
        clauses = [] of String
        params = [] of ::DB::Any

        system_filters.each do |key, value|
          field, op = Util::FilterSet.parse_filter_key(key)
          n = base_offset + params.size + 1
          clause, vals = build_system_clause(field, op, value, n)
          clauses << clause
          params.concat(vals)
        end

        {clauses, params}
      end

      # Builds SQL where-clause fragments for filters targeting the actor
      # columns (`created_by` / `last_updated_by`). These are nullable `text`
      # columns on `projections` holding a `mutations.actioner_id`; the LHS is
      # the column itself and the bound value is compared as text (no cast).
      #
      # Supported operators: `eq`, `ne`, `match` (escaped substring, the same
      # contract as a text field), `in` (a two-hundred-capped value array).
      # An unsupported operator or a wrong-shaped value degrades to `FALSE`,
      # so a bad filter never 500s the request.
      private def self.build_actor_clauses(
        actor_filters : Hash(String, JSON::Any),
        base_offset : Int32,
      ) : {Array(String), Array(::DB::Any)}
        clauses = [] of String
        params = [] of ::DB::Any

        actor_filters.each do |key, value|
          field, op = Util::FilterSet.parse_filter_key(key)
          n = base_offset + params.size + 1
          clause, vals = build_actor_clause(field, op, value, n)
          clauses << clause
          params.concat(vals)
        end

        {clauses, params}
      end

      # Builds a single actor-column WHERE clause fragment.
      private def self.build_actor_clause(
        field : String,
        op : String,
        value : JSON::Any,
        n : Int32,
      ) : {String, Array(::DB::Any)}
        if op == "in"
          arr = value.as_a?
          if arr.nil? || arr.empty? || arr.size > Util::FilterSet::MAX_IN_VALUES
            return {"FALSE", [] of ::DB::Any}
          end
          placeholders = arr.map_with_index { |_, i| "$#{n + i}" }
          vals = [] of ::DB::Any
          arr.each { |el| vals << Util.bind_scalar(el.raw) }
          return {"#{field} = ANY(ARRAY[#{placeholders.join(", ")}])", vals}
        end

        raw = value.raw
        return {"FALSE", [] of ::DB::Any} unless raw.is_a?(String)

        case op
        when "eq"    then {field + " = $" + n.to_s, [raw] of ::DB::Any}
        when "ne"    then {field + " IS DISTINCT FROM $" + n.to_s, [raw] of ::DB::Any}
        when "match" then {field + " ILIKE '%' || $" + n.to_s + " || '%' ESCAPE '\\'", [Util::LikeEscape.escape(raw)] of ::DB::Any}
        else              {"FALSE", [] of ::DB::Any}
        end
      end

      # Builds a single system-column WHERE clause fragment.
      private def self.build_system_clause(
        field : String,
        op : String,
        value : JSON::Any,
        n : Int32,
      ) : {String, Array(::DB::Any)}
        if field == "id"
          return build_id_clause(op, value, n)
        end

        # `created_at` / `updated_at` / `deleted_at` — tz-naive UTC `timestamp`
        # columns. `match` is rejected (no useful text-pattern semantics on a
        # timestamp).
        return {"FALSE", [] of ::DB::Any} if op == "match"

        if op == "between"
          return build_timestamp_between_clause(field, value, n)
        end

        build_timestamp_comparison_clause(field, op, value, n)
      end

      # Builds a single-value comparison clause against a timestamp system
      # column. The bound value is cast to `::timestamp`; the columns are
      # tz-naive UTC. Degrades to `FALSE` when the operator is unsupported,
      # the value is not a string, or the string is a bare calendar date —
      # the deliberate no-match for a date-only bound. An ISO-shaped but
      # unparseable value never reaches here: the datetime normalizer
      # upstream refuses it with a 422 (`unparseable_filter_value`). The
      # `FALSE` fallback keeps the builder safe for direct callers, so a bad
      # filter never 500s the request.
      private def self.build_timestamp_comparison_clause(
        field : String,
        op : String,
        value : JSON::Any,
        n : Int32,
      ) : {String, Array(::DB::Any)}
        sql_op = TIMESTAMP_SQL_OPS[op]?
        return {"FALSE", [] of ::DB::Any} unless sql_op

        raw = value.raw
        return {"FALSE", [] of ::DB::Any} unless raw.is_a?(String)
        normalized = Util::TimeHelper.to_utc_rfc3339(raw)
        return {"FALSE", [] of ::DB::Any} unless normalized

        {"#{field} #{sql_op} $#{n}::timestamp", [normalized] of ::DB::Any}
      end

      # Builds a clause for the short document `id` column on `projections`.
      # ULIDs sort lexicographically by their embedded timestamp, so the
      # ordering operators are also chronologically meaningful.
      private def self.build_id_clause(op : String, value : JSON::Any, n : Int32) : {String, Array(::DB::Any)}
        if op == "between"
          arr = value.as_a?
          return {"FALSE", [] of ::DB::Any} if arr.nil? || arr.size != 2
          lo = Util.bind_scalar(arr[0].raw)
          hi = Util.bind_scalar(arr[1].raw)
          return {"id BETWEEN $#{n} AND $#{n + 1}", [lo, hi] of ::DB::Any}
        end

        if op == "in"
          arr = value.as_a?
          if arr.nil? || arr.empty? || arr.size > Util::FilterSet::MAX_IN_VALUES
            return {"FALSE", [] of ::DB::Any}
          end
          placeholders = arr.map_with_index { |_, i| "$#{n + i}" }
          vals = [] of ::DB::Any
          arr.each { |el| vals << Util.bind_scalar(el.raw) }
          return {"id = ANY(ARRAY[#{placeholders.join(", ")}])", vals}
        end

        val = Util.bind_scalar(value.raw)
        clause = id_comparison_clause(op, n)
        return {"FALSE", [] of ::DB::Any} if clause.nil?
        # `match` follows the escaped-substring contract — the bound value
        # must be LIKE-escaped before binding.
        bound = op == "match" ? Util::LikeEscape.escape(val.to_s) : val
        {clause, [bound] of ::DB::Any}
      end

      # Returns the SQL fragment for a single-value comparison against the
      # `id` column, or `nil` if the operator is not supported.
      #
      # `match` follows the general text-pattern contract: the caller passes
      # a plain substring; it is escaped and wrapped as `%…% ESCAPE '\'` so
      # `%` / `_` in the input never act as ILIKE wildcards.
      private def self.id_comparison_clause(op : String, n : Int32) : String?
        case op
        when "eq"    then "id = $#{n}"
        when "ne"    then "id IS DISTINCT FROM $#{n}"
        when "match" then "id ILIKE '%' || $#{n} || '%' ESCAPE '\\'"
        when "gt"    then "id > $#{n}"
        when "gte"   then "id >= $#{n}"
        when "lt"    then "id < $#{n}"
        when "lte"   then "id <= $#{n}"
        else              nil
        end
      end

      # Builds a `BETWEEN` clause for a tz-naive UTC timestamp column. Both
      # array elements are normalized to UTC RFC-3339 before binding. The
      # `FALSE` degradation serves the same shapes as the single-value
      # builder (non-string elements, bare calendar dates, wrong arity); an
      # unparseable ISO-shaped element was already refused upstream by the
      # datetime normalizer with a 422 (`unparseable_filter_value`).
      private def self.build_timestamp_between_clause(
        field : String,
        value : JSON::Any,
        n : Int32,
      ) : {String, Array(::DB::Any)}
        arr = value.as_a?
        return {"FALSE", [] of ::DB::Any} if arr.nil? || arr.size != 2
        lo_raw = arr[0].raw
        hi_raw = arr[1].raw
        return {"FALSE", [] of ::DB::Any} unless lo_raw.is_a?(String) && hi_raw.is_a?(String)
        lo = Util::TimeHelper.to_utc_rfc3339(lo_raw)
        hi = Util::TimeHelper.to_utc_rfc3339(hi_raw)
        return {"FALSE", [] of ::DB::Any} unless lo && hi
        {"#{field} BETWEEN $#{n}::timestamp AND $#{n + 1}::timestamp", [lo, hi] of ::DB::Any}
      end

      # ── Search ──────────────────────────────────────────────────────────

      # Adds a search filter clause using substring (ILIKE) matching against
      # the `search` column.
      #
      # `search` is an operator-keyword of the filter grammar, not a column:
      # the bare key `search` is the only valid production. A suffixed form
      # (`search__match`, `search__eq`, `search__starts_with`, ...) is not a
      # production — it emits `FALSE`, the same no-silent-widening rule as
      # `created_at__match`: a bad filter matches nothing, it does not
      # silently become a contains match.
      #
      # The column is plain `text`; the corpus folded at write time
      # (`Document::Search`) and the term folded here make the match
      # case- and accent-insensitive without a citext column.
      #
      # The term folds through `Util::DiacriticFold` before escaping — the
      # corpus folded at write time (`Document::Search`), the term folds
      # here, so a term without diacritics matches an accented corpus. Fold
      # never creates a LIKE metacharacter; the folded term is then wrapped
      # in `%...%` and `\`, `%`, `_` are escaped so user input is matched
      # literally (contains semantics) rather than as a LIKE pattern. The
      # pattern is a bind parameter concatenated into the literal
      # (`'%' || $n || '%'`), which the trigram planner constant-folds into a
      # usable GIN search key. Terms shorter than three characters degrade to
      # a full GIN scan (correct results, slower) — this matches PostgreSQL's
      # trigram minimum-pattern behavior.
      private def self.add_search_filter(
        where_clauses : Array(String),
        all_params : Array(::DB::Any),
        search_filter : NamedTuple(key: String, value: JSON::Any)?,
        offset : Int32,
      ) : Nil
        return if search_filter.nil?

        # Only the bare key is a production of the grammar — check the raw
        # key, since a suffixed form and the operator form are distinguishable
        # only through it (`search__eq` parses to op `eq` exactly like a bare
        # key would).
        unless search_filter[:key] == "search"
          where_clauses << "FALSE"
          return
        end

        search_val = search_filter[:value].raw
        return if search_val.nil?

        term = Util::LikeEscape.escape(Util::DiacriticFold.fold(search_val.to_s))

        n = offset + all_params.size + 1
        where_clauses << "search ILIKE '%' || $#{n} || '%' ESCAPE '\\'"
        all_params << term
      end
    end
  end
end
