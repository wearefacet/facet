# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "digest"
require "pg"

module Facet
  module Domain
    module Portable
      # Transaction-local duplicate keys for bulk Phase A. PostgreSQL owns
      # the growing value set; the Crystal heap holds only one scalar at a
      # time. The exact text sits beside a fixed-width SHA-256 key, so a hash
      # collision cannot turn two different values into a duplicate.
      class BulkDuplicateTracker
        TABLE = "facet_bulk_unique_seen"

        def initialize(@db : DB::Connection)
        end

        def open : Nil
          @db.exec("DROP TABLE IF EXISTS pg_temp.#{TABLE}")
          @db.exec(<<-SQL)
            CREATE TEMPORARY TABLE #{TABLE} (
              target_doctype text NOT NULL,
              unique_path text NOT NULL,
              value_hash bytea NOT NULL,
              value_text text NOT NULL
            ) ON COMMIT DROP
          SQL
          @db.exec(<<-SQL)
            CREATE INDEX #{TABLE}_lookup ON #{TABLE}
              (target_doctype, unique_path, value_hash)
          SQL
        end

        def close : Nil
          @db.exec("DROP TABLE IF EXISTS pg_temp.#{TABLE}")
        end

        # Returns true when this exact value was not present. The lookup index
        # uses only the fixed-width hash; the exact text comparison preserves
        # the old scalar-string semantics without indexing a large value.
        def insert(
          target_qualified : String,
          path : String,
          scalar : String,
        ) : Bool
          digest = Digest::SHA256.digest(scalar)
          result = @db.exec(<<-SQL, target_qualified, path, digest, scalar)
            INSERT INTO pg_temp.#{TABLE}
              (target_doctype, unique_path, value_hash, value_text)
            SELECT $1, $2, $3, $4
            WHERE NOT EXISTS (
              SELECT 1 FROM pg_temp.#{TABLE}
              WHERE target_doctype = $1
                AND unique_path = $2
                AND value_hash = $3
                AND value_text = $4
            )
          SQL
          result.rows_affected > 0
        end
      end
    end
  end
end
