# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../error"

module Facet
  module Util
    # Overflow-safe pagination arithmetic shared by every list service.
    module Pagination
      # The largest offset a page may start at. Larger offsets answer 422
      # instead of wrapping `Int32` arithmetic or issuing an unbounded scan.
      MAX_OFFSET = Int32::MAX

      # The shared 422 message for an invalid or overflowing page pair.
      ERROR_MESSAGE = "Invalid pagination: page and items must be positive and the page offset must not exceed #{MAX_OFFSET}"

      # Computes `(page - 1) * items_per_page` in `Int64` and returns it when
      # it fits `Int32`. Returns `nil` for non-positive inputs or a larger
      # offset.
      def self.offset(page : Int32, items_per_page : Int32) : Int32?
        return nil if page < 1 || items_per_page < 1
        offset = (page.to_i64 - 1_i64) * items_per_page.to_i64
        return nil if offset < 0 || offset > MAX_OFFSET
        offset.to_i32
      end

      # The shared 422 service error for a rejected page pair.
      def self.error : Facet::ServiceError
        Facet::ServiceError.new(422, ERROR_MESSAGE)
      end
    end
  end
end
