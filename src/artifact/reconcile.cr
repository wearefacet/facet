# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "option_parser"
require "pg"
require "../cli/parse"
require "../database"
require "../config"
require "./uploader"

module Facet
  module Artifact
    # Reconcile for the artifact object store.
    #
    # The uploader deletes its own object best-effort on a rolled-back
    # transaction (failures swallowed, logged). A crash between the shrine
    # put and the DB commit leaves a hanging object with no `artifacts` row.
    # `artifacts:reconcile` sweeps those: it lists the bucket and deletes
    # every object that (a) has no `artifacts` row and (b) is older than an
    # hour. The hour window protects an in-flight upload whose row has not
    # committed yet. Manual, dry-run by default.
    module Reconcile
      # The age threshold below which an object is never a reconcile
      # candidate, regardless of whether it has an `artifacts` row. An
      # object younger than this may be mid-upload (row not yet committed).
      ORPHAN_AGE = 1.hour

      # Storage lookups and result pages never retain more than this many
      # keys. The temporary table holds the complete candidate set in
      # PostgreSQL, not in the process heap.
      BATCH_SIZE      = 256
      CANDIDATE_TABLE = "artifact_reconcile_candidates"

      # A connection-local, sorted cursor over reconcile candidates. Opening
      # the cursor completes storage enumeration before any caller output or
      # deletion, preserving the CLI's failure boundary.
      class CandidateCursor
        def initialize(@db : DB::Connection)
        end

        def open : Nil
          @db.exec("DROP TABLE IF EXISTS pg_temp.#{CANDIDATE_TABLE}")
          @db.exec("CREATE TEMP TABLE #{CANDIDATE_TABLE} (path text COLLATE \"C\" PRIMARY KEY)")
          collect_candidates
        end

        def close : Nil
          @db.exec("DROP TABLE IF EXISTS pg_temp.#{CANDIDATE_TABLE}")
        end

        def count : Int64
          @db.query_one("SELECT COUNT(*) FROM pg_temp.#{CANDIDATE_TABLE}", as: Int64)
        end

        # Yields candidates in key order through closed keyset pages.
        def each(& : String ->) : Nil
          after_key : String? = nil
          loop do
            keys = page(after_key)
            break if keys.empty?

            keys.each { |key| yield key }
            after_key = keys.last
            break if keys.size < BATCH_SIZE
          end
        end

        private def collect_candidates : Nil
          cutoff = Time.utc - ORPHAN_AGE
          batch = [] of String

          ::Facet::Artifact::Uploader.each_object do |key, last_modified|
            next unless last_modified < cutoff
            batch << key
            if batch.size >= BATCH_SIZE
              store_batch(batch)
              batch.clear
            end
          end
          store_batch(batch) unless batch.empty?
        end

        # Checks only one storage batch against the database. The returned
        # reference set is therefore bounded by BATCH_SIZE as well.
        private def store_batch(keys : Array(String)) : Nil
          referenced = @db.query_all(
            "SELECT path FROM artifacts WHERE path = ANY($1)",
            keys,
            as: String,
          ).to_set
          orphans = keys.reject { |key| referenced.includes?(key) }
          return if orphans.empty?

          @db.exec(
            "INSERT INTO pg_temp.#{CANDIDATE_TABLE} (path) " \
            "SELECT unnest($1::text[]) ON CONFLICT DO NOTHING",
            orphans,
          )
        end

        private def page(after_key : String?) : Array(String)
          sql = "SELECT path FROM pg_temp.#{CANDIDATE_TABLE} "
          if after_key
            sql += "WHERE path > $1 "
          end
          sql += "ORDER BY path ASC LIMIT #{BATCH_SIZE}"

          if after_key
            @db.query_all(sql, after_key, as: String)
          else
            @db.query_all(sql, as: String)
          end
        end
      end

      # Opens a candidate cursor and always removes its temporary table.
      def self.with_candidates(db : DB::Connection, & : CandidateCursor ->) : Nil
        cursor = CandidateCursor.new(db)
        begin
          cursor.open
          yield cursor
        ensure
          cursor.close
        end
      end

      # Returns the storage-native key for a shrine `path` (the value stored
      # in `artifacts.path`). Used to compare listed objects against the DB
      # set — the shrine `Storage::Base` has no shared key-computation
      # method, so this dispatches on the concrete storage.
      def self.storage_key_for(path : String) : String
        storage = ::Facet::Artifact::Uploader.storage
        case storage
        when Shrine::Storage::FileSystem
          storage.path(path)
        when Shrine::Storage::S3
          storage.object_key(path)
        else
          raise "Unsupported storage for reconcile: #{storage.class}"
        end
      end

      # Returns a human-readable description of the resolved bucket and
      # prefix, printed in the reconcile header. For filesystem storage this
      # is the expanded directory; for S3 it is `bucket/prefix`.
      def self.describe_storage : String
        storage = ::Facet::Artifact::Uploader.storage
        case storage
        when Shrine::Storage::FileSystem
          storage.expanded_directory
        when Shrine::Storage::S3
          prefix = storage.object_key("").chomp("/")
          prefix.empty? ? storage.bucket : "#{storage.bucket}/#{prefix}"
        else
          storage.class.to_s
        end
      end
    end

    # CLI subcommand for reconciling the artifact object store.
    #
    # Usage:
    #   facet artifacts:reconcile
    #   facet artifacts:reconcile --dry-run
    module ReconcileCLI
      def self.run(args : Array(String))
        dry_run = false
        Facet::CLI.parse_options(args) do |parser|
          parser.banner = "Usage: facet artifacts:reconcile [--dry-run]"

          parser.on("--dry-run", "Print what would be deleted without deleting") do
            dry_run = true
          end

          parser.on("-h", "--help", "Show help") do
            puts parser
            exit 0
          end
        end

        Database.with_db(:read_write) do |db|
          puts "Reconciling artifact storage: #{::Facet::Artifact::Reconcile.describe_storage}"
          ::Facet::Artifact::Reconcile.with_candidates(db) do |candidates|
            count = candidates.count
            if count.zero?
              puts "No orphan objects found."
              next
            end

            candidates.each { |key| puts "  #{key}" }

            if dry_run
              puts "\nDry-run — #{count} orphan object(s) would be deleted."
            else
              candidates.each do |key|
                ::Facet::Artifact::Uploader.delete(key)
              end
              puts "\nDeleted #{count} orphan object(s)."
            end
          end
        end
      end
    end
  end
end
