# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "digest/sha256"

module Facet
  module Util
    # Key-sorted canonical JSON: the form two JSON trees compare equal in
    # whatever key order the source (YAML, JSONB) carried.
    #
    # `encode` sorts object keys at every level. `sha256` hashes that form:
    # the seed reconcile compares a seed entry's content hash with the hash
    # of a stored document's content, and the portable import compares two
    # contents for identity.
    module CanonicalJson
      def self.encode(value : JSON::Any) : String
        String.build { |io| write(io, value) }
      end

      def self.sha256(value : JSON::Any) : String
        Digest::SHA256.hexdigest(encode(value))
      end

      private def self.write(io : IO, value : JSON::Any) : Nil
        case raw = value.raw
        when Hash
          io << '{'
          raw.to_a.sort_by(&.[0]).each_with_index do |(k, v), i|
            io << ',' if i > 0
            k.to_json(io)
            io << ':'
            write(io, v)
          end
          io << '}'
        when Array
          io << '['
          raw.each_with_index do |v, i|
            io << ',' if i > 0
            write(io, v)
          end
          io << ']'
        else
          value.to_json(io)
        end
      end
    end
  end
end
