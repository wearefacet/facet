# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"

module Facet
  module Util
    # The filter-key grammar shared by every filter compiler.
    #
    # Clause emission moved to `Util::PredicateCompiler` — the unified core
    # that serves the document filter surface and the RBAC scope surfaces.
    # What stays here is the key vocabulary every reader of a filter map
    # needs: the `field__op` split and the `__in` value bound.
    module FilterSet
      # The maximum number of entries one `__in` filter may carry. A longer
      # array degrades to `FALSE` at compile time (backstop for the REST
      # path); the agent surfaces raise `InvalidParams` instead so the
      # caller learns the bound.
      MAX_IN_VALUES = 100

      # Parses a filter key like `"salary__gt"` into `{"salary", "gt"}`.
      def self.parse_filter_key(key : String) : {String, String}
        if key.includes?("__")
          parts = key.split("__", 2)
          {parts[0], parts[1]}
        else
          {key, "eq"}
        end
      end
    end
  end
end
