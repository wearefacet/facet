# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "yaml"
require "pg"
require "file_utils"

require "../../database"
require "../../doctype/definition_store"
require "../../doctype/doctype_definition"
require "../../error"
require "../../util/qualified_ref"
require "./archive"
require "./batch_budget"
require "./spool_document_source"
require "./secret_stripper"

# Facet's own version, embedded at compile time from `shard.yml` at the
# repo root. Used to stamp `bundle.yml`'s `facet_version` so an operator
# can tell which Facet release produced a bundle.
FACET_VERSION = begin
  parsed = YAML.parse({{ read_file("#{__DIR__}/../../../shard.yml") }})
  parsed["version"]?.try(&.as_s?) || "unknown"
rescue
  "unknown"
end

module Facet
  module Domain
    module Portable
      # Service that builds an `Archive::Bundle` from a live domain in the
      # database. Definition entries stay eager. Document rows stay behind a
      # lazy source when the caller requests them.
      #
      # The definition section carries the `core.Domain` document, every
      # `core.DocType` definition in the domain, every owned
      # `core.DocumentView` template, and every **general** (shared,
      # owner-less) `core.CollectionView`. Personal collection views are not
      # exported.
      #
      # Drafts are refused: the export of a `draft = true` domain returns
      # a `ServiceError` so scratch data never lands in a bundle.
      module Export
        # Result of a successful export. The CLI prints the bundle path
        # and counts. The bundle carries eager definitions and a lazy
        # document source.
        record Result,
          bundle : Archive::Bundle,
          doctype_count : Int32,
          document_view_count : Int32,
          collection_view_count : Int32,
          document_count : Int32,
          role_template_count : Int32 = 0

        # Builds a bundle from the domain named `source_domain`. Refuses
        # draft domains (defense-in-depth — scratch data must not be
        # portable). Raises `Archive::Error` is not used here: every
        # recoverable condition returns a `ServiceError`.
        #
        # When `with_documents` is true, every non-deleted document of
        # every user doctype in the source domain is also captured into
        # `bundle.documents`. Definition doctypes (`core.Domain`,
        # `core.DocType`, `core.DocumentView`, `core.CollectionView`)
        # are NEVER captured as documents — they are already carried as
        # definition entries (the `core` domain is excluded entirely
        # from the document set).
        #
        # When `omit_secrets` is true, every `secret` marker in a captured
        # document is replaced with `null` (see `SecretStripper`). The
        # secret state is lost: the fields import unset, because a marker
        # names a slot row that does not exist on the importing instance
        # and the import's secret-leaf gate refuses it.
        #
        # A document-carrying direct call writes a temporary spool through
        # the snapshot stream. The caller closes the returned bundle after
        # its last read; close removes the spool.
        def self.call(
          db : DB::Connection,
          source_domain : String,
          *,
          with_documents : Bool = false,
          omit_secrets : Bool = false,
          batch_size : Int32? = nil,
          batch_bytes : Int64? = nil,
          max_row_bytes : Int64? = nil,
        ) : Result | Facet::ServiceError
          if with_documents
            limits = BatchBudget.export_limits(batch_size, batch_bytes, max_row_bytes)
            return call_with_documents(db, source_domain, omit_secrets, limits)
          end

          domain_entry, draft = fetch_domain(db, source_domain)
          return domain_entry if domain_entry.is_a?(Facet::ServiceError)
          if draft
            return Facet::ServiceError.new(
              422,
              "Domain '#{source_domain}' is a draft — scratch data is not portable. " \
              "Publish it first.",
            )
          end

          doctypes = fetch_doctypes(db, source_domain)
          document_views = {} of String => Array({kind: String, entry: Archive::Entry})
          collection_views = {} of String => Array(Archive::CollectionView)
          role_templates = fetch_role_templates(db, source_domain)

          doctypes.each do |entry|
            qualified = entry[:doctype]
            document_views[qualified] = fetch_document_views(db, qualified)
            cvs = fetch_collection_views(db, qualified)
            collection_views[qualified] = cvs unless cvs.empty?
          end

          bundle = Archive::Bundle.new(
            source_domain: source_domain,
            exported_at: Time.utc.to_rfc3339,
            facet_version: FACET_VERSION,
            domain: domain_entry,
            doctypes: doctypes,
            document_views: document_views,
            collection_views: collection_views,
            role_templates: role_templates,
          )

          Result.new(
            bundle: bundle,
            doctype_count: doctypes.size,
            document_view_count: document_views.values.sum(&.size),
            collection_view_count: collection_views.values.sum(&.size),
            document_count: 0,
            role_template_count: role_templates.size,
          )
        end

        # Keeps the direct-call `Result` API without retaining its document
        # set. The snapshot stream writes a temporary bundle; the returned
        # source streams that spool and removes it when the bundle closes.
        private def self.call_with_documents(
          db : DB::Connection,
          source_domain : String,
          omit_secrets : Bool,
          limits : BatchBudget::Limits,
        ) : Result | Facet::ServiceError
          spool = File.tempname("facet-portable-direct-export")
          writer = Archive::StreamWriter.new(spool)
          begin
            outcome = stream(
              db, source_domain,
              omit_secrets: omit_secrets,
              writer: writer,
              limits: limits,
            )
            if outcome.is_a?(Facet::ServiceError)
              SpoolDocumentSource.discard_spool(writer, spool)
              return outcome
            end

            writer.close
            source = SpoolDocumentSource.new(File.join(spool, "documents"), spool)
            original = outcome.bundle
            bundle = Archive::Bundle.new(
              source_domain: original.source_domain,
              exported_at: original.exported_at,
              facet_version: original.facet_version,
              domain: original.domain,
              doctypes: original.doctypes,
              document_views: original.document_views,
              collection_views: original.collection_views,
              documents: source,
              role_templates: original.role_templates,
            )
            Result.new(
              bundle: bundle,
              doctype_count: outcome.doctype_count,
              document_view_count: outcome.document_view_count,
              collection_view_count: outcome.collection_view_count,
              document_count: outcome.document_count,
              role_template_count: outcome.role_template_count,
            )
          rescue ex
            SpoolDocumentSource.discard_spool(writer, spool)
            raise ex
          end
        end

        # Legacy row-cap constant. `BatchBudget.export_batch_rows` holds the
        # active default and the byte budgets beside it.
        STREAM_BATCH_SIZE = 1_000

        # ── Streaming export ──────────────────────────────────────

        # Streams the domain into `writer` — the `--with-documents` export
        # path. One `REPEATABLE READ, READ ONLY` transaction holds the
        # whole bundle to a single point-in-time snapshot (a definition
        # read and a document read can never disagree about a row). Bounded
        # cursor batches flow to the writer's shard sink under row and byte
        # budgets. `omit_secrets` strips each row's secret markers as it passes.
        #
        # The definitions section is written first; a refusal before the
        # first row (a draft domain, a missing domain) leaves the writer
        # untouched, so the caller's `discard` removes nothing. The caller
        # owns the writer's lifecycle: `close` on success (finalizes the
        # container), `discard` on any failure.
        def self.stream(
          db : DB::Connection,
          source_domain : String,
          *,
          omit_secrets : Bool = false,
          writer : Archive::StreamWriter,
          batch_size : Int32? = nil,
          batch_bytes : Int64? = nil,
          max_row_bytes : Int64? = nil,
          limits : BatchBudget::Limits? = nil,
        ) : Result | Facet::ServiceError
          limits ||= BatchBudget.export_limits(batch_size, batch_bytes, max_row_bytes)
          domain_entry, draft = fetch_domain(db, source_domain)
          return domain_entry if domain_entry.is_a?(Facet::ServiceError)
          if draft
            return Facet::ServiceError.new(
              422,
              "Domain '#{source_domain}' is a draft — scratch data is not portable. " \
              "Publish it first.",
            )
          end

          document_count = 0
          Database.with_transaction(db, isolation: "ISOLATION LEVEL REPEATABLE READ, READ ONLY") do |txn|
            doctypes = fetch_doctypes(txn, source_domain)
            document_views = {} of String => Array({kind: String, entry: Archive::Entry})
            collection_views = {} of String => Array(Archive::CollectionView)
            role_templates = fetch_role_templates(txn, source_domain)

            doctypes.each do |entry|
              qualified = entry[:doctype]
              document_views[qualified] = fetch_document_views(txn, qualified)
              cvs = fetch_collection_views(txn, qualified)
              collection_views[qualified] = cvs unless cvs.empty?
            end

            bundle = Archive::Bundle.new(
              source_domain: source_domain,
              exported_at: Time.utc.to_rfc3339,
              facet_version: FACET_VERSION,
              domain: domain_entry,
              doctypes: doctypes,
              document_views: document_views,
              collection_views: collection_views,
              documents: Archive::DocumentSource::Empty.new,
              role_templates: role_templates,
            )
            writer.write_definitions(bundle)

            doctypes.each do |entry|
              qualified = entry[:doctype]
              next unless captures_documents?(qualified)
              # The stripper needs the live definition; a doctype whose
              # definition cannot resolve streams unstripped rows — the
              # same tolerance the in-memory export shows.
              defn = omit_secrets ? Doctype::DefinitionStore.fetch(txn, qualified) : nil
              writer.each_doctype_sink(qualified) do |sink|
                stream_documents(txn, qualified, limits) do |documents|
                  documents.each do |doc|
                    SecretStripper.strip!(defn, doc.entry.content) if defn
                    sink.write(doc)
                    document_count += 1
                  end
                end
              end
            end

            Result.new(
              bundle: bundle,
              doctype_count: doctypes.size,
              document_view_count: document_views.values.sum(&.size),
              collection_view_count: collection_views.values.sum(&.size),
              document_count: document_count,
              role_template_count: role_templates.size,
            )
          end
        rescue ex : BatchBudget::RowTooLarge
          Facet::ServiceError.new(422, ex.message.to_s)
        end

        # True when the qualified doctype's rows travel as documents —
        # never for `core.*` (the definition doctypes already ride the
        # definition section) and never for `iam.RoleTemplate` (the
        # dedicated `role_templates/` section carries the governing
        # templates — the same double-ship rule the document reader applies).
        private def self.captures_documents?(qualified_doctype : String) : Bool
          domain_segment, _ = Util::QualifiedRef.split_doctype(qualified_doctype)
          return false if domain_segment == "core"
          return false if qualified_doctype == "iam.RoleTemplate"
          true
        end

        # Reads one doctype's non-deleted documents through one SQL cursor.
        # A row that crosses the row or byte budget starts the next batch. The
        # cursor stays open across yields, so every source row is decoded once.
        # The global row order is id ascending — the order the shard writer
        # preserves on disk.
        private def self.stream_documents(
          db : DB::Connection,
          qualified_doctype : String,
          limits : BatchBudget::Limits,
          & : Array(Archive::DocumentEntry) ->
        ) : Nil
          domain_segment, doctype_segment = Util::QualifiedRef.split_doctype(qualified_doctype)
          params = [domain_segment, doctype_segment] of ::DB::Any
          rows = [] of Archive::DocumentEntry
          accumulator = limits.accumulator("portable export")

          db.query(<<-SQL, args: params) do |rs|
            SELECT id, content, meta FROM projections
            WHERE domain = $1 AND doc_type = $2
              AND deleted_at IS NULL
            ORDER BY id ASC
          SQL
            rs.each do
              id, content, meta = read_row(rs)
              document = Archive::DocumentEntry.new(id, Archive::Entry.new(content, meta))
              label = "documents/#{qualified_doctype}/#{id}.yml"
              amount = BatchBudget.document_bytes(document)
              unless accumulator.add?(amount, label)
                yield rows
                rows = [] of Archive::DocumentEntry
                accumulator = limits.accumulator("portable export")
                accumulator.add!(amount, label)
              end
              rows << document
            end
          end
          yield rows unless rows.empty?
        end

        # Reads one positioned row from the cursor SELECT.
        private def self.read_row(rs)
          id = rs.read(String)
          content = rs.read(JSON::Any)
          meta = rs.read(JSON::Any)
          {id, content, meta}
        end

        # ── Private ──────────────────────────────────────────────────────

        # Fetches the `core.Domain` projection row for `source_domain`.
        # Returns the entry and the parsed `draft` flag (treats any
        # missing or non-`true` value as `false` — fail-closed, matching
        # `Doctype::Create#draft_domain?`).
        private def self.fetch_domain(
          db : DB::Connection,
          source_domain : String,
        ) : {Archive::Entry | Facet::ServiceError, Bool}
          row = db.query_one?(
            <<-SQL,
              SELECT content, meta FROM projections
              WHERE domain = 'core' AND doc_type = 'Domain' AND id = $1
                AND deleted_at IS NULL
            SQL
            source_domain,
          ) do |rs|
            content = rs.read(JSON::Any)
            meta = rs.read(JSON::Any)
            {content, meta}
          end

          if row.nil?
            return {
              Facet::ServiceError.new(404, "Domain '#{source_domain}' not found"),
              false,
            }
          end

          content, meta = row
          draft = content.as_h? && content["draft"]? && content["draft"].raw == true
          {Archive::Entry.new(content, meta), draft || false}
        end

        # Fetches every non-deleted `core.DocType` whose `domain` field
        # equals `source_domain`, ordered by id for deterministic output.
        # Each row is wrapped in an `Archive::Entry` so the import can
        # reproduce `meta.parent_id` (the domain name).
        private def self.fetch_doctypes(
          db : DB::Connection,
          source_domain : String,
        ) : Array({doctype: String, entry: Archive::Entry})
          rows = db.query_all(
            <<-SQL,
              SELECT id, content, meta FROM projections
              WHERE domain = 'core' AND doc_type = 'DocType'
                AND content->>'domain' = $1
                AND deleted_at IS NULL
              ORDER BY id ASC
            SQL
            source_domain,
          ) do |rs|
            {rs.read(String), rs.read(JSON::Any), rs.read(JSON::Any)}
          end

          rows.map do |_id, content, meta|
            {doctype: _id, entry: Archive::Entry.new(content, meta)}
          end
        end

        # Fetches the live `core.DocumentView` children of the doctype
        # whose qualified id is `qualified_doctype`. Mirrors the child
        # traversal that `Document::Copy.copy_children_of` walks —
        # `meta.parent_id` carries the parent linkage. Ordered by `kind`
        # so the bundle is stable.
        private def self.fetch_document_views(
          db : DB::Connection,
          qualified_doctype : String,
        ) : Array({kind: String, entry: Archive::Entry})
          rows = db.query_all(
            <<-SQL,
              SELECT id, content, meta FROM projections
              WHERE domain = 'core' AND doc_type = 'DocumentView'
                AND meta->>'parent_id' = $1
                AND deleted_at IS NULL
              ORDER BY id ASC
            SQL
            qualified_doctype,
          ) do |rs|
            {rs.read(String), rs.read(JSON::Any), rs.read(JSON::Any)}
          end

          rows.map do |_id, content, meta|
            kind = content.as_h? && content["kind"]?.try(&.as_s?) || "view"
            {kind: kind, entry: Archive::Entry.new(content, meta)}
          end
        end

        # Fetches **general** `core.CollectionView` rows for the given
        # doctype — those whose `owner_id` is null/absent. Personal
        # (owner-bound) views are user data and excluded by design (see
        # `doc/backend/collection-view.md` → the General-vs-Personal
        # distinction).
        #
        # The `owner_id IS NULL OR … IN ('', 'null')` predicate mirrors
        # the `$null` named-scope `where: { owner_id: '$null' }` and
        # tolerates both JSON null and a text-empty string.
        private def self.fetch_collection_views(
          db : DB::Connection,
          qualified_doctype : String,
        ) : Array(Archive::CollectionView)
          rows = db.query_all(
            <<-SQL,
              SELECT id, content, meta FROM projections
              WHERE domain = 'core' AND doc_type = 'CollectionView'
                AND meta->>'parent_id' = $1
                AND deleted_at IS NULL
                AND (content->>'owner_id' IS NULL
                     OR content->>'owner_id' = ''
                     OR content->>'owner_id' = 'null')
              ORDER BY id ASC
            SQL
            qualified_doctype,
          ) do |rs|
            {rs.read(String), rs.read(JSON::Any), rs.read(JSON::Any)}
          end

          rows.map do |id, content, meta|
            name = content.as_h? && content["name"]?.try(&.as_s?)
            slug = Archive.collection_view_slug(id, name)
            Archive::CollectionView.new(slug, Archive::Entry.new(content, meta))
          end
        end

        # Fetches every `iam.RoleTemplate` whose permission lines govern
        # the source domain: at least one `permissions[].on` path names
        # the domain — a leading-segment match, the same path grammar
        # `Domain::Check.check_template_paths` walks (`crm.Deal`,
        # `crm.Deal.Child`, `crm.*`). A template whose only lines are
        # `*.*` does not qualify: an `*.*` line is instance-level (an
        # admin template), not a right that governs one domain, so an
        # `*.*`-only template does not travel.
        #
        # Rows come back ordered by id for a stable bundle and keep
        # their stored `content` verbatim — including any existing
        # `source` stamp (the importer on the far side decides what to
        # do with it). `meta` is carried but `parent_id` is dropped:
        # aggregate roots have none.
        private def self.fetch_role_templates(
          db : DB::Connection,
          source_domain : String,
        ) : Array(Archive::RoleTemplateEntry)
          rows = db.query_all(
            <<-SQL
              SELECT id, content, meta FROM projections
              WHERE domain = 'iam' AND doc_type = 'RoleTemplate'
                AND deleted_at IS NULL
              ORDER BY id ASC
            SQL
          ) do |rs|
            {rs.read(String), rs.read(JSON::Any), rs.read(JSON::Any)}
          end

          rows.compact_map do |id, content, meta|
            name = id.lchop("iam.RoleTemplate.")
            next if name.empty?
            next unless governs_domain?(content, source_domain)
            Archive::RoleTemplateEntry.new(name, Archive::Entry.new(content, drop_template_parent_id(meta)))
          end
        end

        # True when at least one `permissions[].on` path names
        # `source_domain` — the leading segment of the path equals the
        # domain. A missing or malformed `permissions` array never
        # qualifies.
        private def self.governs_domain?(content : JSON::Any, source_domain : String) : Bool
          perms = content.as_h?.try(&.dig?("permissions"))
          lines = perms.try(&.as_a?) || return false
          lines.any? do |line|
            on_path = line.as_h?.try(&.["on"]?).try(&.as_s?)
            next false unless on_path
            Util::QualifiedRef.domain_of(on_path) == source_domain
          end
        end

        # Returns `meta` with `parent_id` removed — `iam.RoleTemplate` is
        # an aggregate root, so the parent link is at best stale.
        private def self.drop_template_parent_id(meta : JSON::Any) : JSON::Any
          h = meta.as_h?
          return meta unless h && h.has_key?("parent_id")
          stripped = h.dup
          stripped.delete("parent_id")
          JSON::Any.new(stripped)
        end
      end
    end
  end
end
