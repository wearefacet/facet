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

      # The maximum number of filter keys one filter map may carry.
      MAX_FILTERS = 100

      # The maximum number of values one container filter (`array` field or
      # collection reference) may carry.
      MAX_CONTAINER_VALUES = 100

      # The maximum number of stored forms (binds) one container filter may
      # emit. A collection reference expands each value to two stored forms.
      MAX_CONTAINER_FORMS = MAX_CONTAINER_VALUES * 2

      # The maximum number of binds one user filter compilation may emit.
      MAX_FILTER_BINDS = 1_000

      # The maximum number of binds one trusted scope compilation may emit.
      # Higher than `MAX_FILTER_BINDS` so large RBAC context sets keep
      # working.
      MAX_TRUSTED_BINDS = 10_000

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
