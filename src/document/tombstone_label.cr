# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "pg"
require "../doctype/doctype_definition"
require "../doctype/validation"
require "../mutation/client"
require "../rbac"
require "./display_name"

module Facet
  module Document
    # Decides whether a stored tombstone `display_name` is safe to show to
    # one caller. The label column is shared across roles, so field
    # visibility alone cannot protect it.
    module TombstoneLabel
      # Returns the stored label when the caller has unrestricted visibility,
      # or when the label is verified against the retained content under the
      # current definition. Returns nil when the label may expose a hidden
      # field, was computed under an older template, or its payload was
      # pruned.
      #
      # `resolver` lets a caller that checks many rows (the trash list) share
      # one memoising reference resolver instead of building one per row.
      def self.for_projection(
        db : DB::Connection,
        projection : Mutation::Client::Projection,
        definition : Doctype::DoctypeDefinition,
        auth_context : RBAC::AuthContext,
        resolver : DisplayName::ReferenceResolver? = nil,
      ) : String?
        label = projection.display_name
        return nil if label.nil? || label.empty?

        visible_tags = RBAC::FieldVisibility.visible_tags_for(auth_context, definition)
        return label if visible_tags.nil? || visible_tags.includes?(RBAC::VisibleTags::WILDCARD_TAG)
        return nil if Doctype::Validation.shared_column_leaks(definition, visible_tags)[:display_name]
        return nil unless label_matches_content?(
                            definition, projection.content, label,
                            resolver || DisplayName::DatabaseReferenceResolver.new(db),
                          )
        label
      end

      # True when the stored label is exactly what the current template renders
      # from the retained content. A pruned payload or a changed template fails
      # the check and hides the label.
      private def self.label_matches_content?(
        definition : Doctype::DoctypeDefinition,
        content : JSON::Any,
        label : String,
        resolver : DisplayName::ReferenceResolver,
      ) : Bool
        DisplayName.compute(definition, content, resolver) == label
      rescue
        false
      end
    end
  end
end
