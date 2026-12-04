# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../error"
require "../rbac/grant"
require "../doctype/definition_store"

module Facet
  module App
    # Authoring-time validation for the `app.App` `grants` field.
    #
    # Runs from the doctype-keyed branches in `Document::Create` and
    # `Document::Update` (the `core.DomainGrant` precedent): every entry
    # must parse as a `Grant`, name a concrete target, and declare a valid
    # action vocabulary. The wildcard form (`crm.*`) is refused — an
    # application names the doctypes it uses, one entry each, so the
    # setup-time usability check (`GrantResolver.role_usable?`) and the
    # runtime enforcer agree entry by entry, carve-outs included. Malformed
    # entries are refused with the same gate instead of failing at first
    # request (a grant that cannot parse would 401 the app's key on every
    # route, naming nothing).
    module GrantsAuthoring
      # The reserved action vocabulary of a grant. `write` is the alias for
      # `{create, update}`; the other four are the primitive actions. Any
      # other name must be a named action declared on the target doctype.
      RESERVED_ACTIONS = Set{"read", "create", "update", "delete", "write"}

      # Validates the raw `grants` value. Returns one `ValidationError`
      # per offending entry, `field` carrying the entry index
      # (`grants[0].target`). `nil` (field absent) passes — the doctype
      # default applies.
      def self.validate(db : DB::Connection, raw : JSON::Any?) : Array(ValidationError)
        errors = [] of ValidationError
        return errors if raw.nil?

        entries = raw.as_a?
        unless entries
          errors << ValidationError.new(
            field: "grants",
            message: "App grants must be an array of {target, actions} objects",
            code: "schema",
          )
          return errors
        end

        entries.each_with_index do |entry, i|
          grant = begin
            RBAC::Grant.from_json(entry)
          rescue ex : ArgumentError
            errors << ValidationError.new(
              field: "grants[#{i}]",
              message: ex.message || "Grant entry is malformed",
              code: "schema",
            )
            next
          end

          if grant.wildcard_target?
            errors << ValidationError.new(
              field: "grants[#{i}].target",
              message: "Wildcard grant target '#{grant.target}' is not allowed — name the concrete doctype the app uses",
              code: "wildcard_target",
            )
            next
          end

          validate_actions(db, grant, entry, i, errors)
        end
        errors
      end

      # Validates the action declarations of one grant: every name is in the
      # reserved vocabulary or a named action declared on the target doctype,
      # and no two declarations cover the same action after `write` expansion
      # (`write` + `create`/`update`, or a repeated action). `write` aliases
      # `{create, update}`, so declaring it alongside either — or declaring
      # an action twice — is ambiguous: `Grant.from_json` would silently drop
      # the later declaration (first-wins), losing the author's intent.
      private def self.validate_actions(
        db : DB::Connection,
        grant : RBAC::Grant,
        entry : JSON::Any,
        index : Int32,
        errors : Array(ValidationError),
      ) : Nil
        actions_raw = entry.as_h?.try(&.["actions"]?).try(&.as_a?)
        return unless actions_raw

        named = named_actions(db, grant)

        seen = {} of String => String
        actions_raw.each do |a_raw|
          name = a_raw.as_h?.try(&.["name"]?).try(&.as_s?)
          next unless name

          named_ok = named ? named.includes?(name) : false
          unless RESERVED_ACTIONS.includes?(name) || named_ok
            errors << ValidationError.new(
              field: "grants[#{index}].actions",
              message: "Unknown action '#{name}' on #{grant.target} — use read, create, update, " \
                       "delete, write, or a named action declared on the doctype",
              code: "action_vocabulary",
            )
            next
          end

          RBAC::Grant.expand_action_name(name).each do |expanded|
            if origin = seen[expanded]?
              message =
                if origin == name
                  "Duplicate action '#{name}' on #{grant.target} — declare each action once"
                else
                  "Action '#{name}' conflicts with '#{origin}' on #{grant.target}: both cover " \
                  "'#{expanded}'. 'write' already covers create and update — declare each action once"
                end
              errors << ValidationError.new(
                field: "grants[#{index}].actions",
                message: message,
                code: "action_conflict",
              )
            else
              seen[expanded] = name
            end
          end
        end
      end

      # The named actions declared on the grant's target doctype, or `nil`
      # when the definition is not available (a forward reference or a
      # cross-domain target) — the vocabulary check then accepts any
      # non-reserved name rather than rejecting a legitimate named action it
      # cannot see.
      private def self.named_actions(db : DB::Connection, grant : RBAC::Grant) : Set(String)?
        leaf = grant.path.last?
        return nil unless leaf
        definition = Doctype::DefinitionStore.fetch(db, "#{grant.domain}.#{leaf}")
        return nil unless definition
        definition.actions.keys.to_set
      end
    end
  end
end
