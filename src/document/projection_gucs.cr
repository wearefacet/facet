# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../doctype/doctype_definition"
require "./search"
require "./links"
require "./display_name"

module Facet
  module Document
    # Single computation and staging entry point for the three derived
    # projection columns.
    #
    # `compute` is the one pipeline every derived value flows through:
    # display_name (template + reference resolution), the search corpus
    # (template or the folded display_name fallback — B-115), and the
    # links URN extraction. Two consumers share it, so the values cannot
    # drift between the paths:
    #
    # - `set_all` stages the values on the transaction-local GUCs the
    #   mutations trigger reads (`harness.mutation_search`,
    #   `harness.mutation_links`, `harness.mutation_display_name`) — the
    #   normal document write path.
    # - `Doctype::Reproject` calls `compute` directly and writes the
    #   values straight to the projection columns — the back-fill path.
    #
    # Raises `Templating::Error` when a template fails to render — both
    # paths reject the write.
    #
    # `clear_all` stages empty values for all three — used by services that
    # write rows without a doctype definition (e.g. `core.Domain` creates /
    # audit rollback fallback). Such rows keep a NULL `search` corpus.
    module ProjectionGucs
      # The three derived values for one document. `search` and
      # `display_name` are nil when empty — both write paths store NULL
      # for nil. `links` is the deduplicated URN array (empty when the
      # document points at nothing).
      record Computed,
        search : String?,
        links : Array(String),
        display_name : String?

      def self.compute(
        db : DB::Connection,
        definition : Doctype::DoctypeDefinition,
        content : JSON::Any,
      ) : Computed
        resolver = DisplayName::DatabaseReferenceResolver.new(db)
        display_name = DisplayName.compute(definition, content, resolver)
        search = Search.compute(definition, content, resolver, display_name)
        links = Links.extract_from_content(content, definition)
        Computed.new(search, links, display_name)
      end

      def self.set_all(
        db : DB::Connection,
        definition : Doctype::DoctypeDefinition,
        content : JSON::Any,
      ) : Nil
        computed = compute(db, definition, content)
        DisplayName.stage(db, computed.display_name)
        Search.stage(db, computed.search)
        Links.stage_guc(db, computed.links)
      end

      def self.clear_all(db : DB::Connection) : Nil
        db.exec("SELECT set_config('harness.mutation_search', '', true)")
        db.exec("SELECT set_config($1, $2, true)", Links::GUC_NAME, "[]")
        db.exec("SELECT set_config($1, $2, true)", DisplayName::GUC_NAME, "")
      end
    end
  end
end
