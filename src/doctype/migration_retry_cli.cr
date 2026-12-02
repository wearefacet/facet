# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "option_parser"
require "../cli/parse"
require "../database"
require "./migration_retry"

module Facet
  module Doctype
    # CLI subcommand for recovering documents blocked by a
    # `meta.migration_error` marker.
    #
    # Usage:
    #   facet doctype:migrate-retry <qualified_doctype>
    #   facet doctype:migrate-retry crm.Company --limit 10   # smoke test
    #   facet doctype:migrate-retry crm.Company --dry-run    # count only
    #
    # Clears the marker on every live document of the doctype and re-runs
    # the lazy migration in the same pass. Run it after the doctype
    # definition is fixed (script restored, migration entries carried).
    # A document whose migration still fails keeps its marker — nothing is
    # written for it — so the command is safe to re-run. See
    # `Facet::Doctype::MigrationRetry` for the full contract.
    module MigrationRetryCLI
      def self.run(args : Array(String)) : Int32
        limit : Int32? = nil
        dry_run = false

        positional = Facet::CLI.parse_options(args) do |parser|
          parser.banner = banner

          parser.on("--limit N", "Cap the number of documents processed (smoke test)") do |n|
            value = n.to_i
            if value < 1
              abort "Error: --limit must be >= 1\n#{banner}"
            end
            limit = value
          end

          parser.on("--dry-run", "Resolve the doctype and count its marked documents without writing") do
            dry_run = true
          end

          parser.on("-h", "--help", "Show help") do
            puts parser
            exit 0
          end
        end

        qualified_doctype = positional.first?
        if qualified_doctype.nil? || qualified_doctype.empty?
          abort "Error: a qualified doctype (e.g. 'crm.Company') is required.\n#{banner}"
        end

        Facet::Database.init

        # `--dry-run` counts the marked documents the full run would scan and
        # stops — no marker cleared, no migration run, no row written.
        if dry_run
          return dry_run_count(qualified_doctype, limit)
        end

        Facet::Database.with_db do |db|
          result = MigrationRetry.call(db, qualified_doctype, limit: limit)
          case result
          in MigrationRetry::Result
            stats = result.stats
            puts
            puts "Migration retry #{qualified_doctype}:"
            puts "  scanned:  #{stats.scanned} (documents carrying a migration_error marker)"
            puts "  migrated: #{stats.migrated}"
            puts "  failed:   #{stats.failed} (marker kept — fix the definition and re-run)"
            puts "  skipped:  #{stats.skipped} (row gone or marker already cleared)"
            unless stats.failed_ids.empty?
              puts "  failed ids:"
              stats.failed_ids.each { |id| puts "    - #{id}" }
            end
            stats.failed.zero? ? 0 : 1
          in Facet::ServiceError
            STDERR.puts "Error: #{result.message}"
            result.status
          end
        end
      end

      # Prints the marked-document count for *qualified_doctype* and returns
      # the exit code: 0 on success, the service error status when the name is
      # malformed (400) or the doctype is unknown (404).
      private def self.dry_run_count(qualified_doctype : String, limit : Int32?) : Int32
        Facet::Database.with_db do |db|
          result = MigrationRetry.count(db, qualified_doctype, limit: limit)
          case result
          in MigrationRetry::Count
            puts "Dry-run: #{qualified_doctype} — #{result.total} document(s) carry a migration_error marker."
            0
          in Facet::ServiceError
            STDERR.puts "Error: #{result.message}"
            result.status
          end
        end
      end

      private def self.banner : String
        "Usage: facet doctype:migrate-retry <qualified_doctype> [options]"
      end
    end
  end
end
