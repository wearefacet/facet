# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Doctype
    # Field type for long‑form UTF‑8 text values.
    # Semantically longer than `String`; validated identically through
    # `TextType`, and normalized to canonical `\n` line endings.
    class LongTextType < TextType
      register_type "longtext"

      # Normalizes carriage returns out of longtext values: `\r\n` and
      # bare `\r` are rewritten to `\n`. Done before validation so any
      # stray `\r` (which we don't support in markdown rendering) is
      # canonicalized rather than rejected. Null values pass through —
      # the array/dictionary recursions null-skip too, and an explicit
      # null is a legal value (e.g. the SystemSettings seed).
      def normalize(
        value : JSON::Any,
        field_definition : FieldDefinition,
      ) : JSON::Any
        s = value.as_s?
        return value unless s
        return value unless s.includes?('\r')
        JSON::Any.new(s.gsub(/\r\n/, "\n").gsub(/\r/, "\n"))
      end
    end
  end
end
