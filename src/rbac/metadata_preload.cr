# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../doctype/doctype_definition"
require "./context_set"
require "./scope_context"

module Facet
  module RBAC
    # Domain metadata read during a preload phase. The contained values are
    # treated as immutable after the preload is built.
    record DomainMetadata,
      content : JSON::Any?,
      context_sets : Hash(String, ContextSet)

    # Explicit metadata input for scope evaluation. A preload contains no
    # connection and never reads the database. The data connection remains a
    # separate argument for context-set source projections.
    class MetadataPreload
      getter scope_context : ScopeContext

      def initialize(
        @scope_context : ScopeContext,
        @domains : Hash(String, DomainMetadata),
        @definitions : Hash(String, Doctype::DoctypeDefinition),
      )
      end

      def domain_content(domain : String) : JSON::Any?
        @domains[domain]?.try(&.content)
      end

      def context_sets(domain : String) : Hash(String, ContextSet)
        @domains[domain]?.try(&.context_sets) || {} of String => ContextSet
      end

      def definition(domain : String, doctype : String) : Doctype::DoctypeDefinition?
        @definitions["#{domain}.#{doctype}"]?
      end
    end
  end
end
