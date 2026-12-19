# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "big"
require "../util/filter_set"
require "../util/filter_clauses"
require "../util/predicate_compiler"
require "../doctype/doctype_definition"
require "../rbac/read_enforcer"

module Facet
  module Document
    # User-facing entry point of the document filter grammar.
    #
    # Validates the raw filter hash loud — a key the grammar does not serve
    # answers 422, a field the active role cannot see answers 403 — then
    # delegates the compile to `Util::PredicateCompiler`, the shared core
    # that also serves the RBAC scope surfaces. The partition, the datetime
    # UTC normalization, and every clause family live there, so every
    # surface compiles filters the same way. `Document::List` calls this as
    # its only filter-compile step.
    module FilterCompiler
      # Operator-suffix sets and the relative-date edge tables the
      # validators share with the core. One source of truth, the core's.
      SYSTEM_TIMESTAMP_FIELDS = Util::PredicateCompiler::SYSTEM_TIMESTAMP_FIELDS
      SYSTEM_ACTOR_FIELDS     = Util::PredicateCompiler::SYSTEM_ACTOR_FIELDS
      SYSTEM_COLUMNS          = Util::PredicateCompiler::SYSTEM_COLUMNS
      ID_OPERATORS            = Util::PredicateCompiler::ID_OPERATORS
      TIMESTAMP_OPERATORS     = Util::PredicateCompiler::TIMESTAMP_OPERATORS
      ACTOR_OPERATORS         = Util::PredicateCompiler::ACTOR_OPERATORS

      # Returns the operator suffixes the grammar serves for `field`, or
      # `nil` when the doctype does not declare it (the caller decides the
      # error). Delegates to `Util::PredicateCompiler.allowed_operators` —
      # the shared owner of the operator tables, which also serves the RBAC
      # authoring validator. `agent_tools/read.cr` and the collection-view
      # gate call this delegator, so their call sites do not change.
      def self.allowed_operators(
        definition : Doctype::DoctypeDefinition,
        field : String,
        skip_capability_check : Bool = false,
      ) : Set(String)?
        Util::PredicateCompiler.allowed_operators(definition, field, skip_capability_check)
      end

      # Compiles the raw filter hash against the doctype definition.
      #
      # Returns `{clauses, params}` — the SQL fragments (AND-composed by the
      # caller) and their bound parameters. `offset` is the number of bind
      # parameters the caller has already bound before these clauses; the
      # filter placeholders start at `offset + 1`.
      #
      # Raises `Util::FilterClauses::MoneyFilterError` on a malformed money
      # filter (non-decimal amount, unknown ticker, mixed-currency
      # `__between` bounds) and `Util::FilterClauses::FilterGrammarError`
      # when a filter key names an unknown field, an unserved operator, or
      # a field the active role cannot see, or an array-valued operator
      # receives a value of the wrong shape (reason
      # `malformed_filter_value`, B-41).
      #
      # `auth_context` is the caller's identity. It decides field
      # visibility. It defaults to the system principal, which sees every
      # field. A caller that enforces its own row-level gate passes
      # `skip_visibility_check: true` with `skip_capability_check: true`
      # for internal integrity filters (the sidecar `target` lookup, the
      # reference check).
      def self.compile(
        definition : Doctype::DoctypeDefinition,
        filters : Hash(String, JSON::Any),
        offset : Int32 = 0,
        skip_capability_check : Bool = false,
        auth_context : RBAC::AuthContext = RBAC::AuthContext.system,
        skip_visibility_check : Bool = false,
        parent_id : String? = nil,
      ) : {Array(String), Array(::DB::Any)}
        validate_filters!(filters, definition,
          skip_capability_check: skip_capability_check,
          auth_context: auth_context,
          skip_visibility_check: skip_visibility_check)
        Util::PredicateCompiler.compile_user_filters(definition, filters, offset, parent_id)
      end

      # ── Validation ───────────────────────────────────────────────────────

      # Rejects every filter key the partition in the core would drop
      # silently: a field the active role cannot see, a field that is not
      # declared on the doctype (and is not a system column or `search`), a
      # known field whose operator suffix its family does not serve, or an
      # array-valued operator given a value of the wrong shape. The
      # strictness mirrors `agent_tools/read.cr`'s filter validation — a
      # typo must answer 422, never return unfiltered rows (B-20), and a
      # malformed array value must answer 422, never read as "nothing
      # matches" (B-41).
      #
      # Field visibility runs first: a filter on a field the caller cannot
      # see answers 403, never a 422 that names the field's type contract.
      # Without this gate a caller reads a hidden value from the row count,
      # the row order, or a count aggregate (S4). The gate mirrors the
      # aggregate field gate and the write guard.
      #
      # A bare key (no `__` separator) is its own production: `parse_filter_key`
      # maps it to the `eq` suffix, so it is checked against
      # `allowed_operators` like any suffixed key. `search` is the one
      # exception — its bare key is the production and its allowed set is
      # empty. Only a key carrying a `__` suffix is checked against the
      # value-shape contract.
      def self.validate_filters!(
        filters : Hash(String, JSON::Any),
        definition : Doctype::DoctypeDefinition,
        skip_capability_check : Bool = false,
        auth_context : RBAC::AuthContext = RBAC::AuthContext.system,
        skip_visibility_check : Bool = false,
      ) : Nil
        if filters.size > Util::FilterSet::MAX_FILTERS
          raise Util::FilterClauses::FilterGrammarError.new("filters", "too_many_filters",
            "Too many filters: #{filters.size} (maximum #{Util::FilterSet::MAX_FILTERS})")
        end

        filters.each do |key, value|
          field, op_suffix = Util::FilterSet.parse_filter_key(key)
          unless skip_visibility_check
            invisible = invisible_field_error(field, definition, auth_context)
            raise invisible if invisible
          end

          allowed = allowed_operators(definition, field, skip_capability_check: skip_capability_check)
          if allowed.nil?
            raise Util::FilterClauses::FilterGrammarError.new(key, "unknown_filter_field",
              "Unknown filter field '#{field}' (filterable: #{filterable_fields(definition).join(", ")})")
          end

          # `search` is the bare-key-only production. Its allowed set is
          # empty, so every suffixed form fails the check below; the bare
          # key passes.
          if field == "search"
            next if key == "search"
            raise unsupported_operator_error(key, field, op_suffix, allowed, search_field: true)
          end

          unless allowed.includes?(op_suffix)
            raise unsupported_operator_error(key, field, op_suffix, allowed)
          end

          validate_value_shape!(key, op_suffix, value, definition) if key.includes?("__")
          validate_container_value_limit!(key, field, value, definition)
        end
      end

      # Caps the number of values one container filter (`array` field or
      # collection reference) may carry.
      private def self.validate_container_value_limit!(
        key : String,
        field : String,
        value : JSON::Any,
        definition : Doctype::DoctypeDefinition,
      ) : Nil
        return unless Util::PredicateCompiler.container_family?(field, definition)
        arr = value.as_a?
        return if arr.nil? || arr.size <= Util::FilterSet::MAX_CONTAINER_VALUES

        raise Util::FilterClauses::FilterGrammarError.new(key, "too_many_filter_values",
          "Filter '#{key}' accepts at most #{Util::FilterSet::MAX_CONTAINER_VALUES} values (got #{arr.size})")
      end

      # The value-shape contract the compiler serves for one filter key, or
      # `nil` when the operator takes a single scalar value. Exposed so the
      # write-time gates can refuse a value the runtime would silently
      # mis-serve — an array bound to a scalar operator reads as "nothing
      # matches" (F10-N2). The vocabulary is the compiler's own, so the gate
      # and the runtime agree on which operators take an array.
      def self.value_shape_for(
        definition : Doctype::DoctypeDefinition,
        key : String,
      ) : Symbol?
        field, op_suffix = Util::FilterSet.parse_filter_key(key)
        Util::PredicateCompiler.value_shape_requirement(definition, field, op_suffix)
      end

      private def self.unsupported_operator_error(
        key : String,
        field : String,
        op_suffix : String,
        allowed : Set(String),
        search_field : Bool = false,
      ) : Util::FilterClauses::FilterGrammarError
        # An empty allowed set has two causes: `search` is bare-key-only,
        # and a field that declares no `filters` capability has no operator.
        # `(allowed: )` names no remedy, so state the fix instead.
        message = if !allowed.empty?
                    "Filter operator '#{op_suffix}' is not served for field '#{field}' (allowed: #{allowed.to_a.sort.join(", ")})"
                  elsif search_field
                    "Filter operator '#{op_suffix}' is not served for field '#{field}': `search` takes a bare key only (for example `search=<text>`)."
                  else
                    "Filter operator '#{op_suffix}' is not served for field '#{field}': the field declares no filter capability. Add a `filters:` capability to the field in the doctype definition (for example `filters: [equality]`), then re-deploy the doctype."
                  end
        Util::FilterClauses::FilterGrammarError.new(key, "unsupported_filter_operator", message)
      end

      # The 403 for a filter field the active role cannot see, or `nil`.
      # A field the definition does not declare is not this gate's
      # concern — the unknown-field check answers it with a 422 that names
      # no type. System columns and `search` carry no tags and stay
      # visible. The check is a pure tag test on the definition, so it
      # reads no row.
      private def self.invisible_field_error(
        field : String,
        definition : Doctype::DoctypeDefinition,
        auth_context : RBAC::AuthContext,
      ) : Util::FilterClauses::FilterGrammarError?
        return nil if field == "search" || SYSTEM_COLUMNS.includes?(field)

        field_def = definition.fields[field]?
        return nil if field_def.nil?
        return nil if RBAC::ReadEnforcer.field_visible?(auth_context, definition, field_def)

        Util::FilterClauses::FilterGrammarError.new(field, "invisible_filter_field",
          "field '#{field}' is not visible to the active role")
      end

      # Every filter target the compiler serves for the doctype: fields
      # that declare a `filters` capability, the system columns, and
      # `search`.
      private def self.filterable_fields(definition : Doctype::DoctypeDefinition) : Array(String)
        fields = definition.fields.select { |_, field_def| !field_def.operators.empty? }.keys
        (fields + SYSTEM_COLUMNS.to_a + ["search"]).sort
      end

      # Enforces the value-shape contract for one served filter key.
      # Array-valued operators (`__in`, `__between`, the range intervals)
      # degrade a non-array value to a `FALSE` clause downstream, so a
      # malformed value would silently empty the result — raise a 422 that
      # names the filter key and the required shape instead (B-41).
      # Operators that also serve a scalar form (container membership, the
      # range point `__contains`) accept that scalar, but reject shapes with
      # no containment meaning (objects, `null`) on the same channel.
      private def self.validate_value_shape!(
        key : String,
        op_suffix : String,
        value : JSON::Any,
        definition : Doctype::DoctypeDefinition,
      ) : Nil
        shape = Util::PredicateCompiler.value_shape_requirement(definition, key.split("__", 2)[0], op_suffix)
        return if shape.nil?

        raw = value.raw
        ok = case shape
             when :array           then raw.is_a?(Array(JSON::Any))
             when :point_or_array  then raw.is_a?(Array(JSON::Any) | String)
             when :scalar_or_array then raw.is_a?(Array(JSON::Any) | String | Int64 | Float64 | Bool)
             else                       true
             end
        return if ok

        raise Util::FilterClauses::FilterGrammarError.new(key, "malformed_filter_value",
          "Filter '#{key}' requires #{shape_message(shape)} (got #{describe_json_kind(raw)})")
      end

      # The required-shape phrase for one shape contract, embedded in the
      # `malformed_filter_value` message. The contracts themselves live in
      # the core (`Util::PredicateCompiler.value_shape_requirement`) — this
      # is the user-422 vocabulary only.
      private def self.shape_message(shape : Symbol) : String
        case shape
        when :array          then "a JSON array value"
        when :point_or_array then "an ISO-8601 string or a JSON array value"
        else                      "a scalar or a JSON array value"
        end
      end

      # Names the JSON kind of a rejected value for the error message.
      private def self.describe_json_kind(raw) : String
        case raw
        when Array(JSON::Any) then "an array"
        when String           then "a string"
        when Int64, Float64   then "a number"
        when Bool             then "a boolean"
        when Nil              then "null"
        else                       "an object"
        end
      end
    end
  end
end
