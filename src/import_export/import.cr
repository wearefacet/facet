# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "csv"
require "json"
require "log"
require "opentelemetry"
require "../config"
require "../database"
require "../error"
require "../rbac"
require "../event/publisher"
require "../doctype/definition_store"
require "../mutation/client"
require "../document/money_currency_check"
require "../index/naming"
require "../util/pg_error"
require "./csv_serializer"
require "./manifest"

module Facet
  module Document
    # Import service for the document import/export concern: file rows in,
    # documents out. The transactional core of the import side.
    #
    # Decodes the rows of one CSV or JSON file and upserts them by the
    # manifest ids inside one `Database.with_transaction` — the whole file
    # lands or nothing does. The first failing row aborts the transaction:
    # zero rows persist, and the failure report names that row.
    #
    # Per row, by manifest id (the id fix-up point — the manifest resolved
    # absent file ids to generated ULIDs at enqueue time):
    #
    # - live non-deleted id → `Document::Update.call` (the full update path:
    #   validation, Lua update hook, computed fields, `updated` event);
    # - tombstoned id → `skipped` — import never resurrects a deleted
    #   document, the same rule the delete-rollback gate enforces;
    # - absent id → `Document::Create.create_from_parsed` (the full create
    #   path: validation, Lua create hook, computed fields, `created` event).
    #
    # Both write paths run with the per-row RBAC of the caller's auth
    # context and `actioner_id: "import"` — audit and hooks can tell a bulk
    # import from a hand edit. An upsert import therefore needs create AND
    # update permission on the doctype; the first row the caller may not
    # write fails the file, loud and terminal.
    #
    # A row whose content equals the stored content takes the update path
    # and counts as updated — `Document::Update` turns an empty diff into a
    # no-op (no new mutation), which is what makes a re-execution after a
    # crash absorb what the first attempt already committed.
    #
    # A database-level unique-index violation on a row write (the pre-check
    # cannot see every managed unique index — a leftover index from an
    # earlier definition, or a field shape it skips) joins the same
    # structured failure path: the field resolves from the live definition,
    # the index tracking row, or the database catalog, and the raw server
    # message never reaches the job status.
    #
    # After the commit: one `Event::Publisher.flush` — every `created` /
    # `updated` event of the file goes out in one burst. Nothing publishes
    # before the commit.
    #
    # The service layer knows nothing about jobs, artifacts, or routes: it
    # takes an input IO, a positional manifest reader, and a connection.
    #
    # NOTE: this path applies every row in one transaction on purpose (the
    # caller's job semantics). A file so large the single-transaction
    # window becomes the problem should move to the two-phase chunked
    # writer the portable-domain bulk import uses —
    # `Domain::Portable::BulkDocuments` (Phase B) — which commits per
    # chunk and folds the projection GUCs into the insert. The per-row
    # unique-violation mapping below is the pattern to carry over.
    module Import
      Log = ::Log.for("facet.import_export.import")

      # The per-row mutation actor, constant for the whole file. Differs
      # from the portable-domain import's `system:import` — this is the
      # user-triggered bulk import, not a domain bundle apply.
      ACTIONER_ID = "import"

      # Accepted input formats.
      FORMATS = Set{"csv", "json"}

      # SQLSTATE of a unique-constraint violation (`unique_violation`).
      # The row write raises it when the value collides on a managed
      # unique index the Crystal pre-check did not cover.
      UNIQUE_VIOLATION_SQLSTATE = "23505"

      # The upsert report the caller surfaces on success.
      record Result,
        row_count : Int32,
        created : Int32,
        updated : Int32,
        skipped : Int32

      # Decodes and applies the rows of one file inside the transaction —
      # the whole file lands or nothing does. Returns the upsert report on
      # success, the structured failure of the first failing row otherwise
      # (a write-path refusal, or a database-level unique-index violation
      # the pre-check could not see). Re-raises `MalformedInput` for a
      # structural mismatch. A crash-class failure (a connection error, a
      # non-unique server error) propagates to the worker untouched.
      private def self.apply_file(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        definition : Doctype::DoctypeDefinition,
        format : String,
        file : IO,
        manifest : ImportExport::Manifest::Reader,
        auth_context : RBAC::AuthContext,
      ) : Result | RowFailure
        created = 0
        updated = 0
        skipped = 0
        row_count = 0

        # Decode and apply row by row inside the transaction. The whole file
        # still lands or nothing does (one transaction, atomicity
        # unchanged), but only the current row's content is live at a time:
        # the previous whole-file `Array(ParsedRow)` decode is gone, so the
        # process no longer holds every row's `JSON::Any` tree for the run.
        # A decode failure on row N aborts the transaction exactly as before
        # — rows 1..N-1 roll back and the report names row N.
        #
        # The loop runs with span creation suppressed: without it every
        # row's SQL statements, transaction and mutation spans would be
        # retained in the `document.import` trace until the whole import
        # ended, growing the heap ~10 KB per row. The outer span and its
        # `row_count`/count attributes stay on the trace.
        begin
          Facet::Telemetry.suppress do
            Database.with_transaction(db) do
              each_row(format, file, definition) do |content, i|
                row_count += 1
                # A file with more rows than the manifest is a structural
                # mismatch — refuse it inside the transaction so nothing
                # commits (a mid-loop raise rolls the whole file back).
                entry = manifest.next_entry
                if entry.nil?
                  raise MalformedInput.new("File carries more rows than the manifest lists #{manifest.row_count} ids")
                end
                row = ParsedRow.new(content: content)
                outcome = apply_row_guarded(db, domain, doc_type, definition, row, entry.id, entry.supplied, auth_context, i + 1)
                if outcome.is_a?(RowFailure)
                  # The first failing row aborts the transaction — zero rows
                  # persist. Stamp the 1-based data-row number the decode
                  # stage cannot know.
                  raise Failure.new(RowFailure.new(row: i + 1, field: outcome.field, message: outcome.message))
                end
                case outcome
                when RowOutcome::Create then created += 1
                when RowOutcome::Update then updated += 1
                when RowOutcome::Skip   then skipped += 1
                end
              end

              # A file with fewer rows than the manifest is the same mismatch.
              # Checked inside the transaction so the partial file rolls back
              # instead of committing the rows it did carry.
              if row_count != manifest.row_count || !manifest.next_entry.nil?
                raise MalformedInput.new("File carries #{row_count} rows but the manifest lists #{manifest.row_count} ids")
              end
            end
          end
        rescue ex : UniqueViolation
          # The transaction rolled back — zero rows persist — and the
          # events the earlier rows buffered must not ride a later flush
          # on this (worker) fiber. The field mapping runs here, after the
          # rollback: the mapping queries need a usable connection.
          Event::Publisher.discard
          return unique_violation_outcome(db, domain, doc_type, definition, ex)
        rescue ex : Failure
          # Zero rows persisted, so nothing the rows buffered may ride a
          # later flush on this (worker) fiber — discard the burst.
          Event::Publisher.discard
          return ex.report
        end

        # The commit landed. Every created/updated event of the file goes
        # out in one burst — nothing published before this point. The flush
        # runs under span suppression: one Redis command span per event
        # (xadd + fanout publishes) would otherwise be retained in this
        # trace until the root span ended, re-introducing the per-row
        # retention the loop above just avoided.
        Facet::Telemetry.suppress do
          Event::Publisher.flush
        end

        Result.new(row_count: row_count, created: created, updated: updated, skipped: skipped)
      end

      # The first failing row. `field` is `nil` for failures no single
      # field owns (an RBAC denial, a Lua script rejection, a unique
      # index the field mapping cannot resolve). `details`
      # carries every structured `ValidationError` of the refusal, so the
      # job status names all the broken fields, not only the first.
      record RowFailure,
        row : Int32,
        field : String?,
        message : String,
        details : Array(Facet::ValidationError)? = nil

      # Raised inside the write transaction on the first failing row so the
      # ROLLBACK runs — returning the failure normally would commit the
      # rows already persisted. Caught one frame outside the transaction.
      class Failure < ::Exception
        getter report : RowFailure

        def initialize(@report : RowFailure)
          super("row #{@report.row}: #{@report.message}")
        end
      end

      # Raised on a structurally unusable input that no single row owns and
      # the route's synchronous parse should have rejected — a defect or a
      # race, never a data problem the caller fixes by editing row N. The
      # handler converts this to a crash-class failure.
      class MalformedInput < ::Exception
      end

      # Raised inside the write transaction when a row write hits a unique
      # index the Crystal pre-check could not see — a leftover managed
      # index, a competing committed write, or a field shape the pre-check
      # skips (a money object). Carries the row number and the constraint
      # name so the failure maps to the structured row shape after the
      # rollback. The raw server message never reaches the job status.
      class UniqueViolation < ::Exception
        getter row : Int32
        getter constraint : String?

        def initialize(@row : Int32, @constraint : String?)
          super("row #{@row}: unique constraint #{constraint.inspect}")
        end
      end

      private enum RowOutcome
        Create
        Update
        Skip
      end

      # Imports the rows of one file.
      #
      # `file` is the raw CSV or JSON upload. `manifest` pulls one document
      # id and provenance flag per data row. `definition` is the live doctype
      # definition. `auth_context` is the requesting caller's execution-time
      # context; every row writes under its own RBAC (`WriteEnforcer`).
      def self.call(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        definition : Doctype::DoctypeDefinition,
        format : String,
        file : IO,
        manifest : ImportExport::Manifest::Reader,
        auth_context : RBAC::AuthContext,
      ) : Result | RowFailure
        unless FORMATS.includes?(format)
          raise MalformedInput.new("Unknown format: #{format}")
        end

        # Row-count guard (B-272) — before any decode and before the
        # transaction opens. The whole file applies as one transaction, so
        # an unbounded file could pin a WAL-sized write and exhaust the
        # database volume from one API call. The manifest entries pair
        # positionally with the data rows, so `manifest.row_count` is the row
        # count the file carries (the service itself fails loud on a mismatch
        # below). A refusal is a caller-fixable failure — the `RowFailure`
        # shape, row 0 because no single row owns it, zero rows written.
        limit = Config.instance.import_export.max_import_rows
        if manifest.row_count > limit
          return RowFailure.new(
            row: 0,
            field: nil,
            message: "the file carries #{manifest.row_count} rows; the configured import limit is #{limit} rows (import_export.max_import_rows)",
          )
        end

        Facet::Telemetry.trace("document.import") do |span|
          span["domain"] = domain
          span["doc_type"] = doc_type

          if error = manifest.pairing_error
            raise MalformedInput.new(error)
          end

          outcome = apply_file(db, domain, doc_type, definition, format, file, manifest, auth_context)
          case outcome
          when RowFailure
            span["failed_row"] = outcome.row.to_s
          when Result
            span["row_count"] = outcome.row_count.to_s
            span["created"] = outcome.created.to_s
            span["updated"] = outcome.updated.to_s
            span["skipped"] = outcome.skipped.to_s
          end
          outcome
        end
      end

      # Compatibility form for callers that already hold the upload and the
      # legacy manifest arrays. New jobs use the IO/reader form above.
      def self.call(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        definition : Doctype::DoctypeDefinition,
        format : String,
        file_text : String,
        ids : Array(String),
        supplied : Array(Bool),
        auth_context : RBAC::AuthContext,
      ) : Result | RowFailure
        call(db, domain, doc_type, definition, format, IO::Memory.new(file_text),
          ImportExport::Manifest::ArrayReader.new(ids, supplied), auth_context)
      end

      # ── Row decoding ─────────────────────────────────────────────────

      # One decoded row: the content the write path will receive, already
      # free of server-managed fields. The id rides separately in the
      # manifest's positional entry.
      private record ParsedRow, content : JSON::Any

      # Yields one decoded row at a time (its content, then its 0-based data
      # row index). Streaming keeps only the current row live: the caller
      # applies it inside the transaction and discards it before the next is
      # decoded, so a large file never holds every row's `JSON::Any` tree at
      # once. A cell-level decode failure (`RowError` — money grammar,
      # boolean text, broken JSON in a cell, wrong cell count) raises a
      # `Failure` for that row; the transaction has already opened, so the
      # caller's rollback removes the rows already applied.
      private def self.each_row(
        format : String,
        file : IO,
        definition : Doctype::DoctypeDefinition,
        & : JSON::Any, Int32 ->
      ) : Nil
        if format == "csv"
          each_csv_row(file, definition) { |content, i| yield content, i }
        else
          each_json_row(file, definition) { |content, i| yield content, i }
        end
      end

      # Streams the CSV rows through the pull parser: the header row first,
      # then one decoded row per `next_row`. Only the current row's cell
      # array and decoded content are live at a time.
      private def self.each_csv_row(
        file : IO,
        definition : Doctype::DoctypeDefinition,
        & : JSON::Any, Int32 ->
      ) : Nil
        parser = CSV::Parser.new(file)
        headers = parser.next_row
        raise MalformedInput.new("CSV file carries no header row") if headers.nil?

        i = 0
        while cells = parser.next_row
          content = begin
            Facet::ImportExport::CsvSerializer.decode_row(headers, cells, definition)[:content]
          rescue ex : Facet::ImportExport::CsvSerializer::RowError
            raise Failure.new(RowFailure.new(row: i + 1, field: ex.field, message: ex.message.to_s))
          end
          yield JSON::Any.new(content), i
          i += 1
        end
      end

      # Streams the JSON rows through the pull parser: one array element at a
      # time, each decoded and yielded before the next is read. Only the
      # current element's parsed tree is live at a time.
      private def self.each_json_row(
        file : IO,
        definition : Doctype::DoctypeDefinition,
        & : JSON::Any, Int32 ->
      ) : Nil
        pull = JSON::PullParser.new(file)
        pull.read_begin_array
        i = 0
        until pull.kind.end_array?
          element = JSON::Any.new(pull)
          obj = element.as_h?
          raise Failure.new(RowFailure.new(row: i + 1, field: nil, message: "row must be a JSON object")) if obj.nil?
          raw_content = obj["content"]?
          raise Failure.new(RowFailure.new(row: i + 1, field: nil, message: "row carries no content object")) if raw_content.nil?
          content = Facet::ImportExport::CsvSerializer.strip_server_managed(raw_content, definition)
          yield JSON::Any.new(content), i
          i += 1
        end
        pull.read_end_array
      rescue ex : JSON::ParseException
        raise MalformedInput.new("JSON file must be an array of rows: #{ex.message}")
      end

      # ── Upsert by manifest id ────────────────────────────────────────

      # Applies one row by its manifest id: update when a live document
      # with that id exists, skip when it is tombstoned, create when absent.
      # Returns the path taken, or the `RowFailure` of the first row the
      # write path rejected.
      private def self.apply_row(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        definition : Doctype::DoctypeDefinition,
        row : ParsedRow,
        id : String,
        supplied_id : Bool?,
        auth_context : RBAC::AuthContext,
      ) : RowOutcome | RowFailure
        deleted = db.query_one?(
          "SELECT deleted_at IS NOT NULL FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3",
          domain, doc_type, id,
          as: Bool,
        )

        if deleted.nil? # no row at all — create with the manifest id
          return write_create(db, domain, doc_type, definition, row, id, supplied_id, auth_context)
        end
        return RowOutcome::Skip if deleted # tombstoned — import never resurrects

        write_update(db, domain, doc_type, row, id, auth_context)
      end

      # Applies one row, converting a database-level unique-index violation
      # into the structured failure path. The pre-check covers only the
      # live definition's unique-flagged scalar fields, so a leftover
      # managed index (or a field shape it skips) reaches the database —
      # the INSERT raises SQLSTATE 23505 and the transaction aborts. The
      # violation carries the row number and the constraint name; the
      # mapping runs one frame out, after the rollback re-opens the
      # connection. Any other server error stays a crash-class failure.
      private def self.apply_row_guarded(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        definition : Doctype::DoctypeDefinition,
        row : ParsedRow,
        id : String,
        supplied_id : Bool?,
        auth_context : RBAC::AuthContext,
        row_number : Int32,
      ) : RowOutcome | RowFailure
        apply_row(db, domain, doc_type, definition, row, id, supplied_id, auth_context)
      rescue ex : PQ::PQError
        raise ex unless Util::PgError.sqlstate(ex) == UNIQUE_VIOLATION_SQLSTATE
        raise UniqueViolation.new(row_number, Util::PgError.constraint_name(ex))
      end

      private def self.write_create(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        definition : Doctype::DoctypeDefinition,
        row : ParsedRow,
        id : String,
        supplied_id : Bool?,
        auth_context : RBAC::AuthContext,
      ) : RowOutcome | RowFailure
        # genonly guard: a doctype whose identifier is system-generated
        # never materializes a caller-supplied id as a new document.
        # Id-less rows import with the manifest's generated id (a crash
        # re-submission stays idempotent); an id that names an existing
        # document takes the update path and generates nothing.
        if supplied_id && definition.identifier.try(&.genonly?)
          return RowFailure.new(
            row: 0,
            field: "id",
            message: "The doctype's identifier is system-generated (genonly) — an import row cannot create a document with a caller-supplied id; omit the id column or target an existing id to update",
          )
        end

        # Import-mode currency check: a stored-but-deactivated ticker still
        # imports (the decode path only requires the ticker to be
        # registered). A hand edit on the normal write paths keeps the full
        # active-only rule — see `MoneyCurrencyCheck::Mode`.
        result = Document::Create.create_from_parsed(
          db, domain, doc_type, row.content, auth_context, ACTIONER_ID, doc_id: id,
          currency_check_mode: MoneyCurrencyCheck::Mode::Import)
        case result
        in Facet::ServiceError
          row_failure(result)
        in Document::Create::Result
          RowOutcome::Create
        end
      end

      private def self.write_update(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        row : ParsedRow,
        id : String,
        auth_context : RBAC::AuthContext,
      ) : RowOutcome | RowFailure
        result = Document::Update.call(
          db, domain, doc_type, id,
          row.content.to_json,
          auth_context, actioner_id: ACTIONER_ID,
          currency_check_mode: MoneyCurrencyCheck::Mode::Import)
        case result
        in Facet::ServiceError
          row_failure(result)
        in Document::Update::Result
          RowOutcome::Update
        end
      end

      # Collapses a write-path `ServiceError` into the failure report: the
      # first structured validation detail names the field, and the whole
      # list rides `details`. An RBAC denial or a script rejection has no
      # field — the service-level message stands alone. The caller stamps
      # the 1-based row number (the write path cannot know it).
      private def self.row_failure(error : Facet::ServiceError) : RowFailure
        details = error.details
        first = details.try(&.first?)
        if first
          RowFailure.new(row: 0, field: first.field, message: first.message, details: details)
        else
          RowFailure.new(row: 0, field: nil, message: error.message, details: details)
        end
      end

      # ── Unique-violation mapping ─────────────────────────────────────

      # Message for a mapped violation: the same contract the pre-check
      # serves, without the value (the stored and compared forms of a
      # non-scalar value are not worth reproducing here).
      UNIQUE_ROW_MESSAGE = "must be unique — a stored document already holds this value"

      # Message for a violation whose constraint maps to no field: still
      # structured, never the raw server text.
      UNMAPPED_UNIQUE_MESSAGE = "conflicts with a stored document on a unique index that the " \
                                "current doctype definition does not declare"

      # Converts a database-level unique-index violation into the
      # structured row failure. The transaction already rolled back and
      # discarded the buffered events; the constraint name maps back to
      # the field in three steps (live definition, tracking row, catalog);
      # when no step resolves it the failure stays structured with no
      # field, and the raw constraint name rides the process log only —
      # never the job status the status route answers with.
      private def self.unique_violation_outcome(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        definition : Doctype::DoctypeDefinition,
        violation : UniqueViolation,
      ) : RowFailure
        constraint = violation.constraint || "(unnamed)"
        Log.warn do
          "Import row #{violation.row} hit unique index #{constraint} at the database level " \
          "— the pre-check did not cover it"
        end

        field = violation.constraint.try { |c| unique_violation_field(db, domain, doc_type, definition, c) }
        if field
          RowFailure.new(row: violation.row, field: field, message: UNIQUE_ROW_MESSAGE)
        else
          RowFailure.new(row: violation.row, field: nil, message: UNMAPPED_UNIQUE_MESSAGE)
        end
      end

      # Resolves the field a unique index enforces. The live definition
      # answers first (the common case — the index matches a `unique: true`
      # field); the tracking row answers for a leftover index whose flag
      # the definition no longer carries; the catalog answers for an index
      # with no tracking row.
      private def self.unique_violation_field(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        definition : Doctype::DoctypeDefinition,
        constraint : String,
      ) : String?
        unique_index_field_from_definition(domain, doc_type, definition, constraint) ||
          unique_index_field_from_tracking(db, constraint) ||
          unique_index_field_from_catalog(db, constraint)
      end

      # Derives the index name of every `unique: true` field of the live
      # definition and matches it against the reported constraint. The
      # derivation repeats the planner's rule: a `unique_btree` index
      # hashes the (domain, doctype, field path, type) tuple, and the walk
      # descends into object properties with the dotted path the planner
      # uses.
      private def self.unique_index_field_from_definition(
        domain : String,
        doc_type : String,
        definition : Doctype::DoctypeDefinition,
        constraint : String,
      ) : String?
        unique_field_paths(definition).each do |path|
          return path if Index::Naming.index_name(domain, doc_type, path, "unique_btree") == constraint
        end
        nil
      end

      # Collects the dotted path of every `unique: true` field — top-level
      # fields, then object sub-fields (the only nesting the planner
      # descends into).
      private def self.unique_field_paths(definition : Doctype::DoctypeDefinition) : Array(String)
        paths = [] of String
        collect_unique_paths(definition.fields, nil, paths)
        paths
      end

      private def self.collect_unique_paths(
        fields : Hash(String, Doctype::FieldDefinition),
        prefix : String?,
        paths : Array(String),
      ) : Nil
        fields.each do |name, field|
          path = prefix ? "#{prefix}.#{name}" : name
          paths << path if field.unique
          next unless field.type.try(&.type_name) == "object"
          if props = field.properties
            collect_unique_paths(props, path, paths)
          end
        end
      end

      # A managed index that outlived its definition keeps its tracking
      # row: a failed removal marks it `dropped` while the physical index
      # stays in place, so the live definition has no flag to match. The
      # row still names the field the index was built for.
      private def self.unique_index_field_from_tracking(db : DB::Connection, constraint : String) : String?
        db.query_one?(
          "SELECT field_name FROM doctype_indexes WHERE index_name = $1 LIMIT 1",
          constraint,
          as: String,
        )
      end

      # An index with no tracking row (operator-created) is read from the
      # catalog: the index definition embeds the content expression it
      # enforces. Only the managed shapes parse — the text extract
      # (`content ->> 'field'`) and the nested path extract
      # (`content #>> '{parent,child}'`), key expressions only, so a
      # content extract in the WHERE clause cannot name a wrong field.
      private def self.unique_index_field_from_catalog(db : DB::Connection, constraint : String) : String?
        indexdef = db.query_one?(
          "SELECT indexdef FROM pg_indexes WHERE schemaname = current_schema() AND indexname = $1",
          constraint,
          as: String,
        )
        return nil unless indexdef

        key_expression = indexdef.split(" WHERE ").first
        if match = key_expression.match(/content\s*->>\s*'([^']+)'/)
          match[1]
        elsif match = key_expression.match(/content\s*#>>\s*'\{([^}]+)\}'/)
          match[1].split(',').map(&.strip).join('.')
        end
      end
    end
  end
end
