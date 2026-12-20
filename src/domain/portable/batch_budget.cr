# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./archive"

module Facet
  module Domain
    module Portable
      # Row and byte limits for portable document batches. The class
      # properties hold the concern defaults and let specs inject small limits.
      module BatchBudget
        class_property export_batch_rows : Int32 = 1_000
        class_property export_batch_bytes : Int64 = 8_388_608_i64
        class_property export_max_row_bytes : Int64 = 8_388_608_i64

        class_property bulk_chunk_rows : Int32 = 5_000
        class_property bulk_chunk_bytes : Int64 = 16_777_216_i64
        class_property bulk_max_row_bytes : Int64 = 8_388_608_i64
        class_property cli_max_chunk_rows : Int32 = 50_000
        class_property cli_max_chunk_bytes : Int64 = 67_108_864_i64

        # A row that cannot fit in an empty batch. The label names the source
        # row without including its content.
        class RowTooLarge < Exception
          getter label : String
          getter bytes : Int64
          getter limit : Int64

          def initialize(@label : String, @bytes : Int64, @limit : Int64)
            super("#{@label}: row size #{@bytes} bytes exceeds the #{@limit}-byte per-row limit")
          end
        end

        # Internal signal used by the bulk writer to split a chunk whose
        # prepared SQL arguments need more bytes than their source rows.
        class ChunkTooLarge < Exception
        end

        # Immutable limits shared by the read and write sides of one batch.
        class Limits
          getter rows : Int32
          getter bytes : Int64
          getter max_row_bytes : Int64

          def initialize(@rows : Int32, @bytes : Int64, @max_row_bytes : Int64)
            raise ArgumentError.new("Batch rows must be greater than zero") if @rows <= 0
            raise ArgumentError.new("Batch bytes must be greater than zero") if @bytes <= 0
            raise ArgumentError.new("Per-row bytes must be greater than zero") if @max_row_bytes <= 0
          end

          def row_limit : Int64
            Math.min(@bytes, @max_row_bytes)
          end

          def accumulator(label : String) : Accumulator
            Accumulator.new(self, label)
          end
        end

        # Tracks one open batch. `add?` returns false before the next row
        # crosses a limit; it never adds that row. A row that cannot fit in
        # an empty batch raises `RowTooLarge`.
        class Accumulator
          getter rows : Int32 = 0
          getter bytes : Int64 = 0_i64

          def initialize(@limits : Limits, @label : String)
          end

          def add?(amount : Int64, row_label : String? = nil) : Bool
            check_row!(amount, row_label || @label)
            return false if @rows > 0 && (@rows >= @limits.rows || @bytes + amount > @limits.bytes)

            @rows += 1
            @bytes += amount
            true
          end

          def add!(amount : Int64, row_label : String? = nil) : Nil
            unless add?(amount, row_label)
              raise ArgumentError.new("A reset batch must accept its first row")
            end
          end

          def full? : Bool
            @rows >= @limits.rows || @bytes >= @limits.bytes
          end

          def reset : Nil
            @rows = 0
            @bytes = 0_i64
          end

          def check_row!(amount : Int64, row_label : String) : Nil
            limit = @limits.row_limit
            raise RowTooLarge.new(row_label, amount, limit) if amount > limit
          end
        end

        # Byte size of the JSONL envelope written by `ShardWriter`. The
        # constant is derived from the literal envelope parts, not a tuned
        # magic number.
        DOCUMENT_JSON_OVERHEAD = "{\"id\":".bytesize + ",\"content\":".bytesize + ",\"meta\":".bytesize + "}\n".bytesize

        def self.document_bytes(id : String, content : JSON::Any, meta : JSON::Any) : Int64
          id.to_json.bytesize.to_i64 + content.to_json.bytesize.to_i64 + meta.to_json.bytesize.to_i64 + DOCUMENT_JSON_OVERHEAD
        end

        def self.document_bytes(document : Archive::DocumentEntry) : Int64
          document_bytes(document.id, document.entry.content, document.entry.meta)
        end

        def self.export_limits(
          rows : Int32? = nil,
          bytes : Int64? = nil,
          max_row_bytes : Int64? = nil,
        ) : Limits
          Limits.new(
            rows || export_batch_rows,
            bytes || export_batch_bytes,
            max_row_bytes || export_max_row_bytes,
          )
        end

        def self.bulk_limits(
          rows : Int32? = nil,
          bytes : Int64? = nil,
          max_row_bytes : Int64? = nil,
        ) : Limits
          Limits.new(
            rows || bulk_chunk_rows,
            bytes || bulk_chunk_bytes,
            max_row_bytes || bulk_max_row_bytes,
          )
        end
      end
    end
  end
end
