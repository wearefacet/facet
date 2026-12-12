# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "option_parser"
require "uri"
require "../cli/parse"
require "../database"
require "./reproject"

module Facet
  module Doctype
    # CLI subcommand for re-projecting a doctype's derived columns.
    #
    # Usage:
    #   facet doctype:reproject <qualified_doctype>
    #   facet doctype:reproject crm.Company --workers 8
    #   facet doctype:reproject crm.Company --limit 10   # smoke test
    #   facet doctype:reproject crm.Company --dry-run    # count only
    #
    # Re-runs the derived-column computation (`ProjectionGucs.compute`) for
    # every live document of the doctype and writes the three derived
    # columns (`search` / `links` / `display_name`) with one guarded UPDATE
    # per row — no mutation row, no event. One snapshot mutation lands on
    # the `core.DocType` definition row per completed run (the ETag
    # rotation). See `Facet::Doctype::Reproject` for the full contract.
    #
    # The producer + workers need `workers + 1` pooled connections (one for
    # the producer's keyset cursor, one per worker). The CLI sizes the pool
    # explicitly via the `max_pool_size` / `initial_pool_size` query
    # parameters on `DATABASE_URL` — crystal-db defaults to the CPU count,
    # which is usually too small.
    module ReprojectCLI
      def self.run(args : Array(String)) : Int32
        workers = Reproject::DEFAULT_WORKERS
        batch_size = Reproject::DEFAULT_BATCH_SIZE
        channel_cap = Reproject::DEFAULT_CHANNEL_CAP
        limit : Int32? = nil
        dry_run = false

        positional = Facet::CLI.parse_options(args) do |parser|
          parser.banner = banner

          parser.on("--workers N", "Number of parallel worker fibers (default #{Reproject::DEFAULT_WORKERS})") do |n|
            workers = n.to_i
            if workers < 1
              abort "Error: --workers must be >= 1\n#{banner}"
            end
          end

          parser.on("--batch-size N", "Producer keyset page size (default #{Reproject::DEFAULT_BATCH_SIZE})") do |n|
            batch_size = n.to_i
            if batch_size < 1
              abort "Error: --batch-size must be >= 1\n#{banner}"
            end
          end

          parser.on("--channel-cap N", "Bounded channel capacity (default #{Reproject::DEFAULT_CHANNEL_CAP})") do |n|
            channel_cap = n.to_i
            if channel_cap < 1
              abort "Error: --channel-cap must be >= 1\n#{banner}"
            end
          end

          parser.on("--limit N", "Cap the number of documents re-projected (smoke test)") do |n|
            value = n.to_i
            if value < 1
              abort "Error: --limit must be >= 1\n#{banner}"
            end
            limit = value
          end

          parser.on("--dry-run", "Resolve the doctype and count its live documents without writing") do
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

        # `--dry-run` resolves the doctype and counts the live documents the
        # full run would re-project, then stops. It writes nothing: no
        # snapshot mutation, no projection row touched, no audit row added.
        if dry_run
          return dry_run_count(qualified_doctype, limit)
        end

        # Size the pool for the producer + workers. The producer runs on the
        # main fiber's pinned connection; each worker checks out its own.
        # We need at least `workers + 1` connections.
        Facet::Database.init(pool_size_url(Facet::Database.url_from_env, workers + 1))

        Facet::Database.with_db do |db|
          result = Reproject.call(
            db, qualified_doctype,
            batch_size: batch_size,
            workers: workers,
            channel_cap: channel_cap,
            limit: limit,
          ) { |_r| }
          case result
          in Reproject::Result
            stats = result.stats
            puts
            puts "Reproject #{qualified_doctype} (#{result.total} live document(s)):"
            if result.aborted
              puts "  aborted:    true (a newer run owns the cancel key, or the definition changed mid-run)"
            end
            puts "  processed:  #{stats.processed.get}"
            puts "  superseded: #{stats.superseded.get} (changed between enqueue and run — already re-projected)"
            puts "  skipped:    #{stats.skipped.get} (migration_error marker)"
            puts "  failed:     #{stats.failed.get}"
            unless stats.failed_ids.empty?
              puts "  failed ids:"
              stats.failed_ids.each { |id| puts "    - #{id}" }
            end
            stats.failed.get.zero? ? 0 : 1
          in Facet::ServiceError
            STDERR.puts "Error: #{result.message}"
            result.status
          end
        end
      end

      # Prints the live-document count for *qualified_doctype* and returns
      # the exit code: 0 on success, the service error status when the name
      # is malformed (400) or the doctype is unknown (404). Resolves the
      # doctype exactly as the real run does, so a dry run also answers
      # "would this command work?". Uses the default pool — a count needs
      # one connection, not the producer/worker fan-out.
      private def self.dry_run_count(qualified_doctype : String, limit : Int32?) : Int32
        Facet::Database.init

        Facet::Database.with_db do |db|
          result = Reproject.count(db, qualified_doctype, limit: limit)
          case result
          in Reproject::Count
            puts "Dry-run: #{qualified_doctype} — #{result.total} live document(s) would be re-projected."
            0
          in Facet::ServiceError
            STDERR.puts "Error: #{result.message}"
            result.status
          end
        end
      end

      # Returns *url* with `initial_pool_size` and `max_pool_size` query params
      # set so the singleton pool holds at least *min_size* connections. This
      # avoids pool starvation when the producer + workers each need their
      # own connection. (Session settings — the UTC pin, the statement
      # timeout — travel through connection hooks inside `Database.init`,
      # never through URL parameters.)
      private def self.pool_size_url(url : String, min_size : Int32) : String
        uri = URI.parse(url)
        params = URI::Params.parse(uri.query || "")
        # Use the same value for initial and max so the pool is pre-warmed
        # at startup. crystal-db lazily creates connections on demand, but
        # pre-warming avoids a thundering-herd of checkouts at run start.
        params["initial_pool_size"] = min_size.to_s
        params["max_pool_size"] = min_size.to_s
        uri.query = params.to_s
        uri.to_s
      end

      private def self.banner : String
        "Usage: facet doctype:reproject <qualified_doctype> [options]"
      end
    end
  end
end
