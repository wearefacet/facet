# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "./doctype_definition"

module Facet
  module Doctype
    # Shared serializer for one doctype definition's schema parts: fields
    # (with typed args on actions), actions, children, member_of, sidecars,
    # and named scopes.
    #
    # Two consumers build on it:
    #
    # - `AgentTools::Discover.get_schema` (MCP) — unfiltered; the wire shape
    #   is frozen and the existing MCP specs pin it.
    # - `App::Discovery` (the app discovery endpoint) — filtered: fields the
    #   caller's role cannot see are removed, and named actions are cut to
    #   the ones the effective scope grants.
    #
    # The two optional filters keep MCP byte-identical: with no filter, no
    # nested sub-schema is emitted and every field/action is serialized —
    # exactly the pre-extraction output. With a field filter, the walk
    # recurses into object `properties`, array `items`, and dictionary
    # `dictionary_value` (the same structural children `RBAC::FieldVisibility`
    # masks), applying the predicate at every level; a hidden parent hides
    # its whole subtree because its serialization never runs. Nested
    # sub-schemas are emitted only on the filtered path, so the unfiltered
    # MCP shape never gains keys.
    module SchemaJson
      # One definition's serialized schema parts. `member_of` is `nil` when
      # the doctype is an aggregate root or a parent without `member_of`.
      record Parts,
        fields : JSON::Any,
        actions : JSON::Any,
        children : JSON::Any,
        member_of : String?,
        sidecars : JSON::Any,
        scopes : JSON::Any

      # Serializes the schema parts of one definition.
      #
      # - `field_filter` — when set, a field is serialized only when the
      #   predicate returns true; the predicate runs on nested fields too.
      # - `action_filter` — when set, a named action is serialized only when
      #   the predicate (called with the action name) returns true.
      def self.build(
        definition : DoctypeDefinition,
        field_filter : Proc(FieldDefinition, Bool)? = nil,
        action_filter : Proc(String, Bool)? = nil,
      ) : Parts
        Parts.new(
          fields: fields_json(definition, field_filter),
          actions: actions_json(definition, action_filter),
          children: children_json(definition),
          member_of: definition.member_of,
          sidecars: sidecars_json(definition),
          scopes: scopes_json(definition),
        )
      end

      # ── Internals ───────────────────────────────────────────────────────

      private def self.fields_json(definition : DoctypeDefinition, field_filter : Proc(FieldDefinition, Bool)?) : JSON::Any
        h = {} of String => JSON::Any
        definition.fields.each do |name, field|
          if field_h = field_json(field, field_filter)
            h[name] = JSON::Any.new(field_h)
          end
        end
        JSON::Any.new(h)
      end

      # Returns `nil` when the filter rejects the field — the whole subtree
      # then drops out of the output, the read-mask rule for parents.
      private def self.field_json(field : FieldDefinition, field_filter : Proc(FieldDefinition, Bool)?) : Hash(String, JSON::Any)?
        return nil if field_filter && !field_filter.call(field)

        field_h = {"type" => JSON::Any.new(field.type.try(&.type_name) || "any")} of String => JSON::Any
        field_h["required"] = JSON::Any.new(field.required)
        field_h["collection"] = JSON::Any.new(field.collection)
        field_h["read_only"] = JSON::Any.new(field.read_only?) if field.read_only?
        field_h["write_only"] = JSON::Any.new(field.write_only?) if field.write_only?
        field_h["unique"] = JSON::Any.new(field.unique) if field.unique
        field_h["title"] = JSON::Any.new(field.title) if field.title
        field_h["description"] = JSON::Any.new(field.description) if field.description
        set_optional_field_constraints(field_h, field)
        set_nested_schemas(field_h, field, field_filter)
        field_h
      end

      # Emits the optional constraint keys (default/min/max/target/values)
      # shared by the field serializer. Split out to keep both callers under
      # the cyclomatic-complexity threshold.
      private def self.set_optional_field_constraints(field_h : Hash(String, JSON::Any), field : FieldDefinition) : Nil
        if d = field.default
          field_h["default"] = d
        end
        if m = field.min
          field_h["min"] = JSON::Any.new(m)
        end
        if m = field.max
          field_h["max"] = JSON::Any.new(m)
        end
        if t = field.qualified_doctype
          field_h["target"] = JSON::Any.new(t)
        end
        if values = field.values
          field_h["values"] = JSON::Any.new(values.map { |v| JSON::Any.new(v.key) })
        end
        if mode = field.mode
          field_h["mode"] = JSON::Any.new(mode)
        end
        if ttl = field.ttl_seconds
          field_h["ttl_seconds"] = JSON::Any.new(ttl)
        end
      end

      # Emits the structural children (object `properties`, array `items`,
      # dictionary `dictionary_value`) — filtered builds only. The
      # unfiltered shape must stay byte-identical to the pre-extraction
      # serializer, which emitted none of these keys.
      private def self.set_nested_schemas(field_h : Hash(String, JSON::Any), field : FieldDefinition, field_filter : Proc(FieldDefinition, Bool)?) : Nil
        return if field_filter.nil?

        if props = field.properties
          sub = {} of String => JSON::Any
          props.each do |name, child|
            if child_h = field_json(child, field_filter)
              sub[name] = JSON::Any.new(child_h)
            end
          end
          field_h["properties"] = JSON::Any.new(sub)
        end
        if items = field.items
          if items_h = field_json(items, field_filter)
            field_h["items"] = JSON::Any.new(items_h)
          end
        end
        if dict_value = field.dictionary_value
          if dv_h = field_json(dict_value, field_filter)
            field_h["dictionary_value"] = JSON::Any.new(dv_h)
          end
        end
      end

      private def self.actions_json(definition : DoctypeDefinition, action_filter : Proc(String, Bool)?) : JSON::Any
        h = {} of String => JSON::Any
        definition.actions.each do |name, action|
          next if action_filter && !action_filter.call(name)
          args_h = {} of String => JSON::Any
          action.args.each do |arg_name, arg|
            arg_h = {"type" => JSON::Any.new(arg.type.type_name)} of String => JSON::Any
            arg_h["required"] = JSON::Any.new(arg.required) if arg.required
            if d = arg.default
              arg_h["default"] = d
            end
            if values = arg.values
              arg_h["values"] = JSON::Any.new(values.map { |v| JSON::Any.new(v) })
            end
            if m = arg.min
              arg_h["min"] = JSON::Any.new(m)
            end
            if m = arg.max
              arg_h["max"] = JSON::Any.new(m)
            end
            if t = arg.qualified_doctype
              arg_h["target"] = JSON::Any.new(t)
            end
            arg_h["collection"] = JSON::Any.new(arg.collection) if arg.collection
            args_h[arg_name] = JSON::Any.new(arg_h)
          end
          action_h = {"args" => JSON::Any.new(args_h)} of String => JSON::Any
          action_h["event_name"] = JSON::Any.new(action.event_name) if action.event_name
          h[name] = JSON::Any.new(action_h)
        end
        JSON::Any.new(h)
      end

      private def self.children_json(definition : DoctypeDefinition) : JSON::Any
        h = {} of String => JSON::Any
        definition.children.each do |rel_name, child|
          h[rel_name] = JSON::Any.new({
            "doctype" => JSON::Any.new(child.doctype),
          })
        end
        JSON::Any.new(h)
      end

      private def self.sidecars_json(definition : DoctypeDefinition) : JSON::Any
        h = {} of String => JSON::Any
        definition.sidecars.each do |segment, ref|
          h[segment] = JSON::Any.new({
            "doctype" => JSON::Any.new(ref.doctype),
            "column"  => JSON::Any.new(ref.column),
          } of String => JSON::Any)
        end
        JSON::Any.new(h)
      end

      private def self.scopes_json(definition : DoctypeDefinition) : JSON::Any
        h = {} of String => JSON::Any
        definition.scopes.each do |name, scope|
          scope_h = {} of String => JSON::Any
          scope_h["description"] = JSON::Any.new(scope.description) if scope.description
          where_h = {} of String => JSON::Any
          scope.where.each do |k, v|
            where_h[k] = v.is_a?(String) ? JSON::Any.new(v) : JSON::Any.new(v.map { |s| JSON::Any.new(s) })
          end
          scope_h["where"] = JSON::Any.new(where_h)
          h[name] = JSON::Any.new(scope_h)
        end
        JSON::Any.new(h)
      end
    end
  end
end
