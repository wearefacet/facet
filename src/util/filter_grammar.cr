# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "./filter_set"
require "./filter_clauses"
require "../error"

module Facet
  module Util
    # Shared filter-key grammar error builders for the non-document list
    # surfaces (`Audit::List`, `Index::List`, `Artifact::Admin`). An unknown
    # field or an unsupported operator answers 422 naming the filterable set
    # or the allowed operators — never a silent unfiltered result.
    module FilterGrammar
      extend self

      # Builds the 422 in the list shape: the message carries the human
      # text; the structured detail carries the filter key and the reason
      # code.
      def service_error(key : String, reason : String, message : String) : Facet::ServiceError
        Facet::ServiceError.new(422, message,
          details: [Facet::ValidationError.new(field: key, code: reason, message: message)])
      end

      # Returns the `too_many_filters` 422 when the map exceeds
      # `FilterSet::MAX_FILTERS`, or nil.
      def count_error(filters : Hash(String, JSON::Any)) : Facet::ServiceError?
        return nil unless filters.size > FilterSet::MAX_FILTERS
        service_error("filters", "too_many_filters",
          "Too many filters: #{filters.size} (maximum #{FilterSet::MAX_FILTERS})")
      end

      # Raises `FilterClauses::FilterGrammarError` for the same bound, for
      # the callers that map the exception to a 422 at the boundary.
      def check_count!(filters : Hash(String, JSON::Any)) : Nil
        return unless filters.size > FilterSet::MAX_FILTERS
        raise FilterClauses::FilterGrammarError.new("filters", "too_many_filters",
          "Too many filters: #{filters.size} (maximum #{FilterSet::MAX_FILTERS})")
      end

      # Validates one filter key against a static field table and the
      # allowed operator set `allowed_for` returns for its field. Returns
      # the first offending 422, or nil when the key is served.
      def key_error(
        key : String,
        filterable_fields : Indexable(String),
        allowed_for : String -> Array(String),
      ) : Facet::ServiceError?
        field, op = FilterSet.parse_filter_key(key)

        unless filterable_fields.includes?(field)
          return service_error(key, "unknown_filter_field",
            "Unknown filter field '#{field}' (filterable: #{filterable_fields.join(", ")})")
        end

        allowed = allowed_for.call(field)
        unless allowed.includes?(op)
          return service_error(key, "unsupported_filter_operator",
            "Filter operator '#{op}' is not served for field '#{field}' (allowed: #{allowed.sort.join(", ")})")
        end

        nil
      end
    end
  end
end
