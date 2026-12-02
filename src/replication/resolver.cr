# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "pg"
require "../doctype/doctype_definition"
require "../doctype/definition_store"
require "../grants"
require "./binding"

module Facet
  module Replication
    # The fail-closed resolution rules for one replicate field declaration.
    #
    # Two callers must agree on whether a `replicate` field may be copied:
    # `Registry#build_binding` (decides which bindings exist at runtime) and
    # `Backfill` (decides which fields a repair pass may re-pull). Keeping the
    # rules in one place is what stops the two from drifting — a gate added
    # here applies to both.
    #
    # A field is copyable only when every gate passes:
    #
    # 1. the `via` field exists on the consumer doctype,
    # 2. the `via` field targets a doctype,
    # 3. the source doctype name is well formed,
    # 4. the source field is declared on the source doctype,
    # 5. the source field is not a `secret`,
    # 6. a cross-domain edge is covered by an active grant (tag-grain);
    #    a same-domain edge needs no grant (the author owns both sides).
    #
    # Gates 4-6 are re-asserted on every call because ordering can defeat the
    # authoring-time invariants: a consumer registered before its producer, or
    # before its grant, is never re-checked when the producer lands (B-164).
    module Resolver
      # Why a field was refused. The caller turns it into its own log line.
      enum Rejection
        MissingVia
        ViaWithoutTarget
        MalformedSource
        SourceFieldUndeclared
        SourceFieldSecret
        GrantMissing
      end

      # The resolved binding, or the rejection that refused it.
      alias Outcome = Binding | Rejection

      def self.resolve(
        db : DB::Connection,
        consumer_def : Doctype::DoctypeDefinition,
        field_name : String,
        field_def : Doctype::FieldDefinition,
        rep_config : Doctype::ReplicateConfig,
      ) : Outcome
        via_field = consumer_def.fields[rep_config.via]?
        return Rejection::MissingVia if via_field.nil?

        source_doctype = via_field.qualified_doctype
        return Rejection::ViaWithoutTarget if source_doctype.nil?

        source_domain = source_doctype.split('.', 2)[0]?
        return Rejection::MalformedSource if source_domain.nil?

        source_defn = Doctype::DefinitionStore.fetch(db, source_doctype)
        source_field_def = source_defn.try(&.fields[rep_config.field]?)
        return Rejection::SourceFieldUndeclared if source_field_def.nil?

        return Rejection::SourceFieldSecret if source_field_def.type.try(&.type_name) == "secret"

        if source_domain != consumer_def.domain
          source_doctype_unqualified = source_doctype.split('.', 2)[1]? || source_doctype
          field_tags = source_field_def.tags || [Grants::DEFAULT_TAG]
          covered = Grants::Registry.covers?(db, consumer_def.domain, source_domain, source_doctype_unqualified, field_tags)
          return Rejection::GrantMissing unless covered
        end

        Binding.new(
          consumer_domain: consumer_def.domain,
          consumer_doctype: consumer_def.doctype,
          ref_field: rep_config.via,
          replica_field: field_name,
          source_doctype: source_doctype,
          source_field: rep_config.field,
          on_source_delete: field_def.on_source_delete,
        )
      end
    end
  end
end
