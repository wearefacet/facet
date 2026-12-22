# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "option_parser"
require "pg"
require "../cli/parse"
require "../database"
require "../doctype"
require "../index"

module Facet
  module Index
    # CLI subcommand for retrying failed index creations.
    #
    # Usage:
    #   facet index:retry
    #   facet index:retry --dry-run
    #   facet index:retry --domain hr
    #   facet index:retry --domain hr --doctype Employee
    module RetryCLI
      # A `pending` row younger than this is mid-flight in the server's
      # DDL fiber — retrying it would race the live CREATE under the DDL
      # gate. Only stale rows (left behind by a fiber that died before
      # completing its batch — pool closed, connection lost, process
      # killed) are picked up. The HTTP retry endpoint applies the same
      # rule; the constant lives in `Manager`.
      PENDING_STALE_MINUTES = Manager::PENDING_STALE_MINUTES

      # The `fetch_retryable_rows` projection: one retryable row of
      # `doctype_indexes`. A type alias (not a record) because
      # `query_all(as:)` reads it positionally and `recheck_indexes`
      # destructures it.
      alias RetryableRow = {String, String, String, String, String, String, String, String?, Bool}

      # Outcome of re-checking one errored row against the current doctype
      # definition: `retry` (the index is still desired), `missing` (the
      # field no longer exists — mark as dropped), `skip` (doctype not
      # found or could not be parsed).
      record RecheckResult,
        status : String,
        row_id : String,
        domain : String,
        doc_type : String,
        field_name : String,
        index_type : String,
        index_name : String,
        # The doctype's full desired index set — read for the `missing`
        # rows so the drop path can tell whether a sibling btree variant of
        # the same field still needs the shared statistics object.
        desired : Set(DesiredIndex) = Set(DesiredIndex).new

      # The tracking-row fields re-read under the DDL gate before a retry
      # executes.
      record TrackingTarget,
        row_id : String,
        domain : String,
        doc_type : String,
        field_name : String,
        index_type : String,
        index_name : String,
        disposal_pending : Bool,
        updated_at : Time

      # Public entry point for in-process callers (e.g. `Migrate.db_reset`)
      # that want to retry every errored index without going through the CLI
      # argument parser. Equivalent to `RetryCLI.run([])` but takes the
      # connection the caller already holds, so we don't open a second pool.
      #
      # The optional filters narrow the retryable set the same way the CLI's
      # `--domain` / `--doctype` options do: they AND onto the status
      # predicate and never qualify a row on their own. No dry-run.
      # Idempotent. With `quiet: true` the pass prints nothing when no row
      # is retryable — a seeding or transfer command must not print index
      # noise. The explicit CLI keeps its output.
      def self.retry_all(
        db : DB::Connection,
        domain_filter : String? = nil,
        doctype_filter : String? = nil,
        quiet : Bool = false,
      ) : Nil
        retry_failed(db, domain_filter, doctype_filter, false, quiet)
      end

      # Runs the command against the live database and returns the process
      # exit code (0 on success, 1 when any row failed). Initialises the
      # database pool itself. Options are parsed first, so `--help` works
      # without a reachable database — the same contract as `migrate:down`.
      def self.run(args : Array(String)) : Int32
        dry_run = false
        domain_filter = nil
        doctype_filter = nil

        Facet::CLI.parse_options(args) do |parser|
          parser.banner = "Usage: facet index:retry [options]"

          parser.on("--dry-run", "Print what would be done without executing DDL") do
            dry_run = true
          end

          parser.on("--domain DOMAIN", "Only retry indexes for this domain") do |d|
            domain_filter = d
          end

          parser.on("--doctype DOCTYPE", "Only retry indexes for this doctype") do |d|
            doctype_filter = d
          end

          parser.on("-h", "--help", "Show help") do
            puts parser
            exit 0
          end
        end

        Database.init
        exit_code = 0
        begin
          Database.with_db(:read_write) do |db|
            exit_code = retry_failed(db, domain_filter, doctype_filter, dry_run)
          end
        ensure
          Database.close
        end
        exit_code
      end

      # Fetches every retryable row: `error` rows always, `pending` rows
      # once stale beyond `PENDING_STALE_MINUTES` (a fresh `pending` row
      # belongs to a live DDL fiber and must not be touched). The optional
      # filters narrow this set — they AND onto the status predicate, they
      # never qualify a row on their own.
      private def self.fetch_retryable_rows(
        db : DB::Connection,
        domain_filter : String?,
        doctype_filter : String?,
      ) : Array(RetryableRow)
        # Status predicate — the only way a row becomes retryable. The
        # filters below narrow this set; they must not widen it (B-50: an
        # OR-join let any filter qualify a row regardless of status).
        status_conditions = [
          "status = 'error'",
          "(status = 'pending' AND updated_at < now() - make_interval(mins => #{PENDING_STALE_MINUTES}))",
          "disposal_pending = true",
        ]
        where_clause = "(#{status_conditions.join(" OR ")})"

        params = [] of String
        filter_conditions = [] of String

        if domain_filter
          filter_conditions << "domain = $#{params.size + 1}"
          params << domain_filter
        end

        if doctype_filter
          filter_conditions << "doc_type = $#{params.size + 1}"
          params << doctype_filter
        end

        where_clause += " AND #{filter_conditions.join(" AND ")}" unless filter_conditions.empty?

        # One query; the empty filter list binds zero params.
        db.query_all(
          <<-SQL,
            SELECT id, domain, doc_type, field_name, index_type, index_name, status, error_message, disposal_pending
            FROM doctype_indexes
            WHERE #{where_clause}
            ORDER BY domain, doc_type
          SQL


          args: params,
          as: {String, String, String, String, String, String, String, String?, Bool},
        )
      end

      # Prints the retryable rows before any DDL runs, one block per row.
      private def self.print_error_rows(rows)
        rows.each do |_id, domain, doc_type, field_name, index_type, index_name, status, error_message, _disposal_pending|
          puts "  #{index_name}"
          puts "    domain:    #{domain}"
          puts "    doc_type:  #{doc_type}"
          puts "    field:     #{field_name}"
          puts "    type:      #{index_type}"
          puts "    status:    #{status}"
          if error_msg = error_message
            first_line = error_msg.lines.first
            puts "    error:     #{first_line}"
          end
          puts
        end
      end

      # Prints what the retry would do without running any DDL.
      private def self.execute_dry_run(recheck_results : Array(RecheckResult))
        puts "Dry-run mode — no DDL executed."
        recheck_results.each do |r|
          case r.status
          when "retry"
            puts "  Would CREATE INDEX CONCURRENTLY #{r.index_name}"
          when "missing"
            puts "  Would DROP INDEX CONCURRENTLY #{r.index_name} and mark as dropped"
          when "dispose"
            puts "  Would DROP INDEX CONCURRENTLY #{r.index_name} and finish domain disposal"
          end
        end
      end

      # Runs one DDL action per retryable row. Rows are attempted
      # independently — one failure is reported and counted, it does not
      # stop the remaining rows. Returns the process exit code: 0 when
      # every attempt succeeded, 1 when at least one failed.
      private def self.execute_recheck_results(
        db : DB::Connection,
        recheck_results : Array(RecheckResult),
      ) : Int32
        retried = 0
        dropped = 0
        disposed = 0
        failed = 0

        recheck_results.each do |r|
          case r.status
          when "retry"
            print "  Creating #{r.index_name}... "
            begin
              if execute_retry(db, r)
                puts "done"
                retried += 1
              else
                puts "skipped (state changed)"
              end
            rescue ex
              puts "FAILED (#{ex.class}: #{ex.message})"
              failed += 1
            end
          when "missing"
            print "  Dropping #{r.index_name} (field removed)... "
            begin
              if execute_drop(db, r)
                puts "done"
                dropped += 1
              else
                puts "skipped (state changed)"
              end
            rescue ex
              puts "FAILED (#{ex.class}: #{ex.message})"
              failed += 1
            end
          when "dispose"
            print "  Dropping #{r.index_name} (domain disposal)... "
            begin
              if execute_dispose(db, r)
                puts "done"
                disposed += 1
              else
                puts "skipped (state changed)"
              end
            rescue ex
              puts "FAILED (#{ex.class}: #{ex.message})"
              failed += 1
            end
          end
        end

        skipped_count = recheck_results.count { |r| r.status == "skip" }
        puts "\nFinished: #{retried} retried, #{dropped} dropped, #{disposed} disposed, #{skipped_count} skipped, #{failed} failed."
        failed.zero? ? 0 : 1
      end

      # Runs one retry pass and returns the process exit code (0 on
      # success, 1 when any row failed). `quiet` drops only the empty-set
      # line — a pass that finds rows still prints, so a teardown reports
      # the DDL it ran.
      private def self.retry_failed(
        db : DB::Connection,
        domain_filter : String?,
        doctype_filter : String?,
        dry_run : Bool,
        quiet : Bool = false,
      ) : Int32
        rows = fetch_retryable_rows(db, domain_filter, doctype_filter)

        if rows.empty?
          puts "No failed or stale-pending indexes found." unless quiet
          return 0
        end

        puts "Found #{rows.size} retryable index(es):\n\n"
        print_error_rows(rows)

        recheck_results = recheck_indexes(db, rows)

        retry_count = recheck_results.count { |r| r.status == "retry" }
        missing_count = recheck_results.count { |r| r.status == "missing" }
        dispose_count = recheck_results.count { |r| r.status == "dispose" }
        failed_count = recheck_results.count { |r| r.status == "skip" }

        puts "After re-checking against current doctype definitions:"
        puts "  #{retry_count} to retry"
        puts "  #{missing_count} field no longer exists — will mark as dropped"
        puts "  #{dispose_count} pending domain disposal — will drop the index"
        puts "  #{failed_count} doctype not found or could not be parsed — skipped"
        puts

        if dry_run
          execute_dry_run(recheck_results)
          return 0
        end

        execute_recheck_results(db, recheck_results)
      end

      # For each retryable row, fetch the current doctype definition and
      # check whether the index is still desired.
      private def self.recheck_indexes(
        db : DB::Connection,
        rows : Array(RetryableRow),
      ) : Array(RecheckResult)
        results = [] of RecheckResult

        rows.each do |row_id, domain, doc_type, field_name, index_type, index_name, _status, _error_message, disposal_pending|
          doctype_id = "#{domain}.#{doc_type}"

          lookup = Doctype::DefinitionStore.lookup_uncached(db, doctype_id)
          if lookup.unreadable?
            # A failed read is not proof that the definition is gone. Report
            # it as skipped and run no DDL.
            add_result(results, "skip", row_id, domain, doc_type, field_name, index_type, index_name)
            next
          end
          defn = lookup.definition

          if disposal_pending
            if defn.nil?
              add_result(results, "dispose", row_id, domain, doc_type, field_name, index_type, index_name)
              next
            end

            desired = Planner.compute_desired(defn)
            still_desired = desired.any? { |d| d.field_name == field_name && d.index_type == index_type }
            add_result(results, still_desired ? "retry" : "dispose", row_id,
              domain, doc_type, field_name, index_type, index_name, desired)
            next
          end

          if defn.nil?
            add_result(results, "skip", row_id, domain, doc_type, field_name, index_type, index_name)
            next
          end

          desired = Planner.compute_desired(defn)
          still_desired = desired.any? { |d| d.field_name == field_name && d.index_type == index_type }

          add_result(results, still_desired ? "retry" : "missing", row_id,
            domain, doc_type, field_name, index_type, index_name, desired)
        end

        results
      end

      # Appends one re-check outcome. `desired` carries the doctype's
      # desired index set for the drop path; the `skip` rows pass the
      # default empty set (they run no DDL).
      private def self.add_result(
        results : Array(RecheckResult),
        status : String,
        row_id : String,
        domain : String,
        doc_type : String,
        field_name : String,
        index_type : String,
        index_name : String,
        desired : Set(DesiredIndex) = Set(DesiredIndex).new,
      ) : Nil
        results << RecheckResult.new(
          status: status,
          row_id: row_id,
          domain: domain,
          doc_type: doc_type,
          field_name: field_name,
          index_type: index_type,
          index_name: index_name,
          desired: desired,
        )
      end

      # Executes a retry under the DDL gate: re-read the tracking row and the
      # uncached definition, claim the row conditionally, rebuild the index,
      # then settle the row against the claim. A changed row or definition
      # skips the action without touching the index or a newer claim.
      private def self.execute_retry(db : DB::Connection, r : RecheckResult) : Bool
        Manager.with_ddl_gate(db) do
          target = read_tracking_target(db, r.row_id)
          next false unless target

          desired = desired_for_definition(db, target)
          next false if desired.nil?
          wanted = DesiredIndex.new(target.domain, target.doc_type, target.field_name, target.index_type)
          next false unless desired.includes?(wanted)

          claim = Manager.claim_verified_row(
            db, r.row_id, target.updated_at, disposal_pending: target.disposal_pending)
          next false unless claim

          sql = Naming.create_index_sql(target.domain, target.doc_type, target.field_name, target.index_type)
          begin
            # The gate, the leftover removal, the deadlock-retried CREATE and
            # the statistics object live in `Manager.rebuild_index` — the
            # same code the server's HTTP retry endpoint runs.
            Manager.rebuild_index(db, target.domain, target.doc_type, target.field_name, target.index_type)

            db.exec(
              "UPDATE doctype_indexes SET status = 'active', disposal_pending = false, updated_at = now() " \
              "WHERE id = $1 AND updated_at = $2 AND status = 'pending' AND NOT disposal_pending",
              claim.id, claim.updated_at,
            )
            true
          rescue ex
            error_message = "#{ex.class}: #{ex.message || "(no message)"}"

            Manager::Log.error(exception: ex) do
              "Index retry failed for #{target.domain}.#{target.doc_type}.#{target.field_name} " \
              "(#{target.index_type}, index_name=#{target.index_name}): #{error_message} | SQL: #{sql}"
            end

            db.exec(
              "UPDATE doctype_indexes SET status = 'error', error_message = $1, disposal_pending = false, " \
              "updated_at = now() WHERE id = $2 AND updated_at = $3 AND status = 'pending' AND NOT disposal_pending",
              error_message, claim.id, claim.updated_at,
            )
            raise ex
          end
        end
      end

      # Drops an index under the DDL gate after re-reading the tracking row
      # and uncached definition. The claim and status update are conditional
      # so a newer disposal claim is never overwritten.
      private def self.execute_drop(db : DB::Connection, r : RecheckResult) : Bool
        Manager.with_ddl_gate(db) do
          target = read_tracking_target(db, r.row_id)
          next false unless target
          next false if target.disposal_pending

          desired = desired_for_definition(db, target)
          next false if desired.nil?
          wanted = DesiredIndex.new(target.domain, target.doc_type, target.field_name, target.index_type)
          next false if desired.includes?(wanted)

          claim = Manager.claim_verified_row(
            db, r.row_id, target.updated_at, disposal_pending: false)
          next false unless claim

          begin
            # The DDL runs under the DDL gate (`Manager.remove_index`), so it
            # cannot deadlock against the server's index DDL. The field's
            # statistics object goes with the last btree variant of the
            # field: `desired` carries the current definition's remaining set.
            Manager.remove_index(db, target.domain, target.doc_type, target.field_name, target.index_type, desired)
          rescue ex
            Manager::Log.warn(exception: ex) do
              "Index retry DROP failed for #{target.domain}.#{target.doc_type}.#{target.field_name}: #{ex.class}: #{ex.message}"
            end
          end

          db.exec(
            "UPDATE doctype_indexes SET status = 'dropped', disposal_pending = false, updated_at = now() " \
            "WHERE id = $1 AND updated_at = $2 AND status = 'pending' AND NOT disposal_pending",
            claim.id, claim.updated_at,
          )
          true
        end
      end

      # Reads one tracking row under the DDL gate, including a pending
      # disposal so a revived definition can take the row over.
      private def self.read_tracking_target(db : DB::Connection, row_id : String) : TrackingTarget?
        row = db.query_one?(
          <<-SQL,
            SELECT domain, doc_type, field_name, index_type, index_name,
                   disposal_pending, updated_at
            FROM doctype_indexes WHERE id = $1
          SQL
          row_id,
          as: {String, String, String, String, String, Bool, Time},
        )
        return nil unless row
        TrackingTarget.new(row_id, row[0], row[1], row[2], row[3], row[4], row[5], row[6])
      end

      # Computes the current desired indexes from the uncached definition.
      # Returns nil when the definition is missing or unreadable.
      private def self.desired_for_definition(
        db : DB::Connection,
        target : TrackingTarget,
      ) : Set(DesiredIndex)?
        lookup = Doctype::DefinitionStore.lookup_uncached(db, "#{target.domain}.#{target.doc_type}")
        if defn = lookup.definition
          Planner.compute_desired(defn)
        else
          nil
        end
      end

      # Finishes a pending domain disposal: drops the physical index under
      # the DDL gate and removes its tracking row. Re-checks the definition
      # under the gate first, so a definition re-created after the re-check
      # keeps its index. Raises on failure so the retry reports it; a revived
      # row is left alone.
      private def self.execute_dispose(db : DB::Connection, r : RecheckResult) : Bool
        Manager.with_ddl_gate(db) do
          target = read_tracking_target(db, r.row_id)
          next false unless target
          next false unless target.disposal_pending

          lookup = Doctype::DefinitionStore.lookup_uncached(db, "#{target.domain}.#{target.doc_type}")
          if lookup.unreadable?
            raise Manager::DefinitionUnreadable.new(
              "doctype definition unreadable for #{target.domain}.#{target.doc_type}: #{lookup.error || "unknown error"}"
            )
          end
          if defn = lookup.definition
            desired = Planner.compute_desired(defn)
            wanted = DesiredIndex.new(target.domain, target.doc_type, target.field_name, target.index_type)
            next false if desired.includes?(wanted)
          end

          row = Manager::DisposalRow.new(r.row_id, r.domain, r.doc_type, r.field_name, r.index_type, r.index_name)
          if failure = Manager.dispose_pending_row(db, row)
            raise failure
          end
          true
        end
      end
    end
  end
end
