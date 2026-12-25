# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "digest"
require "pg"

require "../../database"
require "../../doctype/definition_store"
require "../../doctype/doctype_definition"
require "../../doctype/structure"
require "../../doctype/composition"
require "../../doctype/validation"
require "../../doctype/script_validator"
require "../../doctype/draft_target_check"
require "../../doctype/seed"
require "../../mutation/client"
require "../../mutation/json_diff"
require "../../grants/publish_tickets"
require "../../hooks/definition"
require "../../index"
require "../../rbac"
require "../../iam/roles"
require "../../event"
require "../../error"
require "../../util/script_helpers"
require "../../util/qualified_ref"
require "../../document/projection_gucs"
require "../../document/display_name"
require "../../document/unique_constraint"
require "../../currency"
require "../../document/validation"
require "../../document/apply_defaults"
require "../../document/normalize"
require "../../replication/sync_pull"
require "../../util/projections"
require "../publish_gate"
require "../copy"
require "../view_reconciler"
require "./rewrite"
require "./archive"
require "./import/rewrite"
require "./import/canonical_json"
require "./import/authoring"

module Facet
  module Domain
    module Portable
      # Service that applies an `Archive::Bundle` to the database.
      #
      # Import is **definition-only** — it carries the same structural set
      # as `Export` produces (domain document, doctypes, document views,
      # general collection views) and never touches live document data.
      #
      # ## Merge rules
      #
      # Without `--merge`, the import refuses when the target domain
      # already exists (`409`). With `--merge`, every doctype in the
      # bundle is upserted under the version-gate contract that
      # `Doctype::Update` enforces:
      #
      # - Bundle doctype missing in target → create via
      #   `Domain::Copy.upsert_doctype_definition` (shared with publish).
      # - Bundled and target content identical (SHA-256 match) → no-op.
      # - Different content at `schema_version == current + 1` with a
      #   matching migration chain → update via JsonDiff.
      # - Anything else → reject with a named, actionable error.
      #
      # `core.DocumentView` rows are reconciled to match the bundle
      # (definition-owned): bundle-only kinds create, target-only kinds
      # delete, common kinds update. `core.CollectionView` rows are
      # **not** deleted on merge — they are live-authored (mirrors the
      # publish action: "CollectionView rows are never touched by
      # publish"). Bundle-only general views are created; general views
      # matched by `name` are updated in place.
      #
      # ## Atomicity
      #
      # The whole import runs inside **one** outer transaction. Any
      # rejection rolls every prior mutation back, so a partial import
      # is impossible: the database is either untouched or fully converged
      # to the bundle.
      module Import
        Log = ::Log.for("facet.domain.portable.import")

        # Result of a successful import. Counts let the CLI print a summary
        # without re-querying the database. `grant_tickets` carries the
        # tickets filed or merged for outbound cross-domain edges (B-10).
        record Result,
          domain : String,
          created : Bool,
          doctypes_created : Int32,
          doctypes_updated : Int32,
          doctypes_unchanged : Int32,
          document_views_created : Int32,
          document_views_updated : Int32,
          document_views_deleted : Int32,
          collection_views_created : Int32,
          collection_views_updated : Int32,
          documents_created : Int32,
          role_templates_created : Int32 = 0,
          role_templates_updated : Int32 = 0,
          role_templates_unchanged : Int32 = 0,
          roles_remerged : Int32 = 0,
          grant_tickets : Array(Grants::PublishTickets::Ticket) = [] of Grants::PublishTickets::Ticket,
          # Package mode only (plan §4.4, F4): whether the merge
          # reconciled the target's `core.Domain` document (hooks /
          # context sets) from the bundle. Always false elsewhere.
          domain_document_updated : Bool = false

        # The package identity a caller can pin on the import — the
        # lineage the bundle's role templates are stamped and gated
        # with. The future marketplace package installer passes the
        # manifest identity here; every other caller leaves it `nil`, and
        # the identity derives from the bundle: the package is the
        # bundle's `source_domain` (read before `--into` renaming — the
        # lineage is the bundle, not the landing name), the version the
        # per-template content hash. One gate, one stamper.
        record PackageIdentity,
          package : String,
          version : String

        # What one stamped role-template pass did to the target row.
        # `fingerprint` is the canonical-JSON content hash of the
        # normalized (pre-stamp) template — the value the package
        # installer records on its surfaces list.
        enum TemplateOutcomeKind
          Created
          Updated
          Unchanged
        end

        record TemplateOutcome,
          kind : TemplateOutcomeKind,
          fingerprint : String,
          roles_remerged : Int32

        # Actioner id stamped on every mutation produced by the import.
        # The `system:import` prefix makes import-authored mutations
        # distinguishable from `system:publish` and `system:migration`
        # in the audit log.
        ACTIONER_ID = "system:import"

        # Applies `bundle` to the database.
        #
        # - `merge`: when `false` (default), the target domain must not
        #   exist; the import creates it from scratch. When `true`, an
        #   existing target is upserted under the version gate and a
        #   missing target is created fresh — `--merge` never fails on
        #   the target's existence.
        # - `into`: optional rename of the bundle's source domain to a
        #   different target name. Useful for cloning a domain into a
        #   fresh slot under a different name (still subject to the
        #   `merge` flag).
        # - `identity`: optional explicit package identity for the role
        #   templates (see `PackageIdentity`). `nil` derives it from the
        #   bundle.
        # - `override_drift`: when true, the role-template drift
        #   self-check (`422 template_modified`) is overridden — the dev
        #   watcher's sync passes it, because in the dev loop the folder
        #   is the authority. The CLI and HTTP paths keep it strict.
        # - `package_mode`: the package-upgrade shape (plan §4.4). Two
        #   relaxations apply on the merge branch, both mandated by the
        #   plan and both off elsewhere: the version gate accepts
        #   `schema_version > live + 1` when every intermediate migration
        #   exists (the editor and publish doors keep the strict +1 rule),
        #   and the `core.Domain` document reconciles hooks and
        #   `context_sets` from the bundle (F4 — the plain merge leaves
        #   the target's domain document untouched).
        # - `bulk_documents`: route the bundled documents through the
        #   two-phase bulk path (`BulkDocuments`) instead of the single
        #   transaction. Used by the CLI's `--with-documents` import: a
        #   fresh target takes the chunked write path, a merge with
        #   documents stays on the per-row path under the merge cap.
        # - `resume`: continue a failed bulk import — the definitions
        #   already stand and Phase B skips the ids that committed.
        # - `chunk_size`: row cap per committed chunk of the bulk path.
        # - `chunk_bytes`: byte cap per committed chunk of the bulk path.
        # - `max_row_bytes`: hard byte limit for one source or prepared row.
        # - `merge_document_cap`: overrides the merge branch's document
        #   cap (default `import_export.max_import_rows`) — a merge
        #   import above the cap refuses with a pointer to a fresh
        #   import, because the merge's one-transaction write volume must
        #   stay bounded.
        # - `actioner_id`: the audit stamp on every mutation and event
        #   the import writes. Defaults to `system:import`; the package
        #   installer and upgrade pass `system:package` so their writes
        #   stay distinguishable from a plain import in the audit log
        #   (see packages.md → Install service).
        def self.call(
          db : DB::Connection,
          bundle : Archive::Bundle,
          *,
          merge : Bool = false,
          into : String? = nil,
          identity : PackageIdentity? = nil,
          override_drift : Bool = false,
          package_mode : Bool = false,
          bulk_documents : Bool = false,
          resume : Bool = false,
          chunk_size : Int32? = nil,
          chunk_bytes : Int64? = nil,
          max_row_bytes : Int64? = nil,
          merge_document_cap : Int32? = nil,
          actioner_id : String = ACTIONER_ID,
        ) : Result | Facet::ServiceError
          target_domain = into || bundle.source_domain
          target_exists = Util::Projections.exists?(db, "core", "Domain", target_domain)

          if refusal = precondition_refusal(bundle, target_domain, target_exists, merge, resume)
            return refusal
          end

          has_documents = bundle.documents.present?

          # 0.5 Bulk routing. A fresh target with documents takes the
          #     two-phase chunked path; a resume of one re-runs Phase A
          #     against the standing definitions and skips the committed
          #     ids in Phase B. A plain merge with documents stays on the
          #     per-row path, capped — its write volume lives in one
          #     transaction, so it must stay bounded.
          bulk_taken = bulk_documents && has_documents
          if outcome = bulk_route(
               db, bundle, target_domain, target_exists, resume,
               chunk_size, chunk_bytes, max_row_bytes, bulk_taken
             )
            return outcome
          end

          if refusal = merge_cap_refusal(bundle, target_exists, has_documents, merge_document_cap)
            return refusal
          end

          # A fresh import makes the bundle the whole initial state, so the
          # composition graph must close inside the bundle: every `children`
          # entry reciprocated by a `member_of` on its target and vice
          # versa. A one-sided edge would import a half-owned relationship
          # (no cascade, no copy) — reject the bundle instead. Merge is a
          # partial sync (the other half of an edge may already live on the
          # target), so the graph cannot be closed bundle-only there; live
          # diagnostics (`Doctype::Check`) cover it. The bulk path runs the
          # same gate inside its own Phase A.
          if !target_exists && !bulk_taken
            if refusal = fresh_composition_refusal(bundle)
              return refusal
            end
          end

          stats = Stats.new
          if error = apply_error(db, bundle, target_domain, stats, target_exists, identity, override_drift, package_mode, actioner_id)
            return error.to_service_error
          end

          # Post-commit display_name backfill. Only runs when documents
          # were created: a definition-only import has no document rows
          # whose `display_name` could have drifted. A doctype whose `display_name` template contains a `$<field>`
          # reference token may have stored the type label fallback when
          # the referenced doctype was seeded later (alphabetical
          # ordering on the source side never matters here because the
          # source already had every row resolved, but a bundle exported
          # mid-seed on a fresh instance could carry stale values).
          if stats.documents_created > 0
            backfill_display_names(db, bundle.doctypes.map(&.[:doctype]), bundle.source_domain, target_domain)
          end

          # Post-commit side effects: index sync runs in background
          # fibers (mirror `Domain::Copy.upsert_doctype_definition`).
          # Events are flushed by the CLI.
          Result.new(
            domain: target_domain,
            created: !target_exists,
            doctypes_created: stats.doctypes_created,
            doctypes_updated: stats.doctypes_updated,
            doctypes_unchanged: stats.doctypes_unchanged,
            document_views_created: stats.document_views_created,
            document_views_updated: stats.document_views_updated,
            document_views_deleted: stats.document_views_deleted,
            collection_views_created: stats.collection_views_created,
            collection_views_updated: stats.collection_views_updated,
            documents_created: stats.documents_created,
            role_templates_created: stats.role_templates_created,
            role_templates_updated: stats.role_templates_updated,
            role_templates_unchanged: stats.role_templates_unchanged,
            roles_remerged: stats.roles_remerged,
            grant_tickets: stats.grant_tickets,
            domain_document_updated: stats.domain_document_updated?,
          )
        end

        # Preflights the caller's write permissions for every surface the
        # import writes, and the role-authority ceiling for every role
        # template. Returns `nil` when the caller may run the import, or the
        # first `403` refusal. `merge_onto_existing` selects the update and
        # delete checks on the standing definitions; a fresh import requires
        # create on every new surface.
        def self.authorization_error(
          db : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          merge_onto_existing : Bool,
          caller : RBAC::AuthContext,
        ) : Facet::ServiceError?
          bundle.doctypes.each do |entry|
            source_qualified = entry[:doctype]
            target_qualified = target_qualified_name(source_qualified, bundle.source_domain, target_domain)
            if merge_onto_existing && Util::Projections.exists?(db, "core", "DocType", target_qualified)
              unless RBAC::WriteEnforcer.authorize_update(db, "core", "DocType", target_qualified, caller)
                return Facet::ServiceError.new(403, "Forbidden — missing update on core.DocType")
              end
            else
              unless RBAC::WriteEnforcer.authorize_create(db, "core", "DocType", caller)
                return Facet::ServiceError.new(403, "Forbidden — missing create on core.DocType")
              end
            end

            if err = document_views_authorization_error(
                 db, bundle, source_qualified, target_qualified, merge_onto_existing, caller
               )
              return err
            end
            if err = collection_views_authorization_error(
                 db, bundle, source_qualified, target_qualified, merge_onto_existing, caller
               )
              return err
            end
          end

          if err = documents_authorization_error(
               db, bundle.documents, {bundle.source_domain => target_domain}, caller
             )
            return err
          end

          role_templates_authorization_error(db, bundle, target_domain, caller)
        end

        # Preflights the create permission of every bundled document that is
        # not yet live on the target. `documents` is keyed by the source
        # qualified doctype and `rewrite_map` maps the source domain to the
        # target identity. Existing rows are skipped by the import, so they
        # need no create permission.
        def self.documents_authorization_error(
          db : DB::Connection,
          documents : Hash(String, Array(Archive::DocumentEntry)),
          rewrite_map : Hash(String, String),
          caller : RBAC::AuthContext,
        ) : Facet::ServiceError?
          documents_authorization_error(
            db, Archive::DocumentSource::Memory.new(documents), rewrite_map, caller
          )
        end

        # Streaming form used by portable bundles. Only the set of doctypes
        # already authorized stays in memory; document rows do not.
        def self.documents_authorization_error(
          db : DB::Connection,
          documents : Archive::DocumentSource,
          rewrite_map : Hash(String, String),
          caller : RBAC::AuthContext,
        ) : Facet::ServiceError?
          checked = Set(String).new
          documents.each_doctype do |source_qualified|
            target_qualified = Portable::Rewrite.leading_segment(source_qualified, rewrite_map)
            domain_segment, doctype_segment = Util::QualifiedRef.split_doctype(target_qualified)
            documents.each_document(source_qualified) do |doc|
              target_id = Portable::Rewrite.leading_segment(doc.id, rewrite_map)
              anonymous_row = IAM.anonymous_role_row?(target_qualified, target_id, doc.entry.content)
              next if checked.includes?(target_qualified) && !anonymous_row
              next if document_exists?(db, target_qualified, target_id)
              unless checked.includes?(target_qualified)
                unless RBAC::WriteEnforcer.authorize_create(db, domain_segment, doctype_segment, caller)
                  return Facet::ServiceError.new(403, "Forbidden — missing create on #{target_qualified}")
                end
                checked << target_qualified
              end
              if anonymous_row
                if err = RBAC::RoleAuthority.anonymous_write_denial(caller)
                  return err
                end
              end
            end
          end
          nil
        end

        # Preflights the document-view writes for one doctype. The import
        # leaves the live set untouched when the bundle carries no view
        # section for the doctype; a non-empty section creates, updates, or
        # deletes to converge to the bundle.
        private def self.document_views_authorization_error(
          db : DB::Connection,
          bundle : Archive::Bundle,
          source_qualified : String,
          target_qualified : String,
          merge_onto_existing : Bool,
          caller : RBAC::AuthContext,
        ) : Facet::ServiceError?
          bundled = bundle.document_views[source_qualified]?
          return nil if bundled.nil? || bundled.empty?

          live = merge_onto_existing ? fetch_live_document_views(db, target_qualified) : [] of ViewReconciler::Live
          desired_kinds = bundled.map { |bv| bv[:kind] }

          desired_kinds.each do |kind|
            existing = live.find { |row| row.kind == kind }
            if existing
              unless RBAC::WriteEnforcer.authorize_update(db, "core", "DocumentView", existing.id, caller)
                return Facet::ServiceError.new(403, "Forbidden — missing update on core.DocumentView")
              end
            else
              unless RBAC::WriteEnforcer.authorize_create(db, "core", "DocumentView", caller)
                return Facet::ServiceError.new(403, "Forbidden — missing create on core.DocumentView")
              end
            end
          end

          return nil unless merge_onto_existing

          live.each do |row|
            next if row.kind && desired_kinds.includes?(row.kind)
            unless RBAC::WriteEnforcer.authorize_delete(db, "core", "DocumentView", row.id, caller)
              return Facet::ServiceError.new(403, "Forbidden — missing delete on core.DocumentView")
            end
          end
          nil
        end

        # Preflights the general collection-view writes for one doctype. The
        # import matches general views by name and never deletes one.
        private def self.collection_views_authorization_error(
          db : DB::Connection,
          bundle : Archive::Bundle,
          source_qualified : String,
          target_qualified : String,
          merge_onto_existing : Bool,
          caller : RBAC::AuthContext,
        ) : Facet::ServiceError?
          bundled = bundle.collection_views[source_qualified]?
          return nil if bundled.nil? || bundled.empty?

          target_views = merge_onto_existing ? fetch_general_collection_views(db, target_qualified) : {} of String => String
          bundled.each do |cv|
            name = view_name(cv.entry.content)
            target_id = name.empty? ? nil : target_views[name]?
            if target_id
              unless RBAC::WriteEnforcer.authorize_update(db, "core", "CollectionView", target_id, caller)
                return Facet::ServiceError.new(403, "Forbidden — missing update on core.CollectionView")
              end
            else
              unless RBAC::WriteEnforcer.authorize_create(db, "core", "CollectionView", caller)
                return Facet::ServiceError.new(403, "Forbidden — missing create on core.CollectionView")
              end
            end
          end
          nil
        end

        # Preflights the role-template writes and enforces the role-authority
        # ceiling on every bundled template.
        private def self.role_templates_authorization_error(
          db : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          caller : RBAC::AuthContext,
        ) : Facet::ServiceError?
          bundle.role_templates.each do |rt|
            bare = strip_source(rt.entry.content)
            bare = rewrite_template_content(bare, bundle.source_domain, target_domain)
            id = "iam.RoleTemplate.#{rt.name}"
            previous = fetch_role_template_content(db, id)
            operation = previous ? "update" : "create"
            authorized = if previous
                           RBAC::WriteEnforcer.authorize_update(db, "iam", "RoleTemplate", id, caller)
                         else
                           RBAC::WriteEnforcer.authorize_create(db, "iam", "RoleTemplate", caller)
                         end
            unless authorized
              return Facet::ServiceError.new(403, "Forbidden — missing #{operation} on iam.RoleTemplate")
            end
            if err = RBAC::RoleAuthority.authorize_transition(db, operation, "iam", "RoleTemplate", previous, bare, caller)
              return err
            end
          end
          nil
        end

        # The gates every import passes before touching the target: a
        # draft bundle is rejected outright (defense-in-depth — `Export`
        # also refuses draft exports, but a hand-crafted bundle could
        # bypass that), and a plain import refuses an existing target
        # (`--merge` or a bulk `--resume` may overwrite one).
        private def self.precondition_refusal(
          bundle : Archive::Bundle,
          target_domain : String,
          target_exists : Bool,
          merge : Bool,
          resume : Bool,
        ) : Facet::ServiceError?
          if bundle_domain_draft?(bundle)
            return Facet::ServiceError.new(
              422,
              "Bundle's core.Domain has draft=true — scratch data is not portable.",
            )
          end
          if target_exists && !merge && !resume
            return Facet::ServiceError.new(
              409,
              "Domain '#{target_domain}' already exists; pass --merge to overwrite.",
            )
          end
          nil
        end

        # Dispatches a document bundle onto the two-phase bulk path when it
        # applies — a fresh target, or the resume of one. Returns nil when
        # the caller falls through to the single-transaction path (a merge
        # with documents, or a bulk request the routing does not cover).
        private def self.bulk_route(
          db : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          target_exists : Bool,
          resume : Bool,
          chunk_size : Int32?,
          chunk_bytes : Int64?,
          max_row_bytes : Int64?,
          bulk_taken : Bool,
        ) : Result | Facet::ServiceError?
          return nil unless bulk_taken
          if !target_exists
            return BulkDocuments.call(db, bundle, target_domain,
              resume: resume, existing: false, chunk_size: chunk_size,
              chunk_bytes: chunk_bytes, max_row_bytes: max_row_bytes)
          elsif resume
            return BulkDocuments.call(db, bundle, target_domain,
              resume: true, existing: true, chunk_size: chunk_size,
              chunk_bytes: chunk_bytes, max_row_bytes: max_row_bytes)
          end
          nil
        end

        # A merge import carries its whole write volume inside one
        # transaction, so its document count stays bounded: above the cap
        # (default `import_export.max_import_rows`) the import refuses and
        # points at a fresh import.
        private def self.merge_cap_refusal(
          bundle : Archive::Bundle,
          target_exists : Bool,
          has_documents : Bool,
          merge_document_cap : Int32?,
        ) : Facet::ServiceError?
          return nil unless target_exists && has_documents
          cap = merge_document_cap || Config.instance.import_export.max_import_rows
          total = bundle.documents.size
          return nil if total <= cap
          Facet::ServiceError.new(
            422,
            "The bundle carries #{total} documents; a merge import is capped at #{cap} " \
            "(import_export.max_import_rows) — use a fresh import to land this bundle.",
          )
        end

        # The fresh-import composition gate: every `children` entry must be
        # reciprocated by a `member_of` on its target and vice versa — the
        # bundle is the whole initial state, so a one-sided edge would
        # import a half-owned relationship. Returns the refusal, or nil
        # when the graph closes.
        private def self.fresh_composition_refusal(bundle : Archive::Bundle) : Facet::ServiceError?
          bundled_definitions = bundle.doctypes.map do |entry|
            begin
              parse_definition(entry[:entry].content, entry[:doctype], DefinitionSource::Bundle)
            rescue ex : ImportError
              return ex.to_service_error
            end
          end
          composition_problems = Doctype::Composition.validate(bundled_definitions)
          return nil if composition_problems.empty?
          Facet::ServiceError.new(
            422,
            "Bundle has an inconsistent composition graph: #{composition_problems.first.message}",
          )
        end

        # Applies the bundle — merge on a standing target, fresh-create
        # otherwise — inside one transaction. Returns the `ImportError` the
        # transaction rolled back with, or nil when it committed.
        private def self.apply_error(
          db : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          stats : Stats,
          target_exists : Bool,
          identity : PackageIdentity?,
          override_drift : Bool,
          package_mode : Bool,
          actioner_id : String,
        ) : ImportError?
          Database.with_transaction(db, ignore_if_set: true) do |txn|
            if target_exists
              apply_merge(txn, bundle, target_domain, stats, identity, override_drift, package_mode, actioner_id)
            else
              apply_fresh(txn, bundle, target_domain, stats, identity, override_drift, actioner_id)
            end
          end
          nil
        rescue ex : ImportError
          ex
        end

        # Applies the documents of one bundle onto `target_domain` inside
        # the caller's transaction. Shared by `Import.call` and
        # `Domain::Publish` — the two flows that carry rows from one domain
        # into another. The caller owns the transaction, so a refused row
        # rolls back everything the caller wrote.
        #
        # `bundle.source_domain` is the identity the rows were read under;
        # ids, reference tokens, and `meta.parent_id` are rewritten from it
        # to `target_domain`. `actioner_id` is stamped on every mutation, so
        # a publish-imported row is distinguishable from a CLI import.
        #
        # Returns the number of rows created. Raises `ImportError` on a
        # refused row (authoring gate, secret gate, unique collision).
        def self.import_documents(
          db : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          actioner_id : String = ACTIONER_ID,
        ) : Int32
          import_documents(db, bundle.documents, {bundle.source_domain => target_domain},
            actioner_id, source_section: "documents")
        end

        # The map-based core the bundle form above delegates to — the
        # package installer drives it directly with a multi-domain
        # rewrite map (`{package_domain => installed_name}`), so seed rows
        # that reference sibling package domains rewrite in one pass.
        # `documents` is keyed by the source qualified doctype
        # (`{source_domain}.{Doctype}`) and every key's leading segment
        # must be mapped — a key outside the map would land under its
        # source identity. `source_section` names the package/bundle
        # section in refusal messages (`documents/…`, `seed/…`).
        def self.import_documents(
          db : DB::Connection,
          documents : Hash(String, Array(Archive::DocumentEntry)),
          rewrite_map : Hash(String, String),
          actioner_id : String = ACTIONER_ID,
          *,
          source_section : String = "documents",
        ) : Int32
          import_documents(
            db, Archive::DocumentSource::Memory.new(documents), rewrite_map,
            actioner_id, source_section: source_section)
        end

        # Streaming core for bundle and publish imports. The hash overload
        # remains for package callers that already hold a bounded row set.
        def self.import_documents(
          db : DB::Connection,
          documents : Archive::DocumentSource,
          rewrite_map : Hash(String, String),
          actioner_id : String = ACTIONER_ID,
          *,
          source_section : String = "documents",
        ) : Int32
          created = 0
          documents.each_doctype do |source_qualified|
            target_qualified = Portable::Rewrite.leading_segment(source_qualified, rewrite_map)

            documents.each_document(source_qualified) do |doc|
              target_id = Portable::Rewrite.leading_segment(doc.id, rewrite_map)
              next if document_exists?(db, target_qualified, target_id)

              rewritten_content = Portable::Rewrite.any_strings(doc.entry.content, rewrite_map)
              rewritten_meta = Portable::Rewrite.any_strings(doc.entry.meta, rewrite_map)
              # The section-relative file the row came from — named in
              # the unique-constraint error so the operator can fix the
              # package or bundle.
              source_file = "#{source_section}/#{source_qualified}/#{doc.id}.yml"
              create_document(
                db, target_qualified, target_id, rewritten_content, rewritten_meta,
                source_file, actioner_id,
              )
              created += 1
            end
          end
          created
        end

        # Post-commit `display_name` backfill for the documents of
        # `source_qualified_doctypes` now living under `target_domain`.
        # `Import.call` and `Domain::Publish` both call it after commit, so
        # a reference-token template resolves against rows that landed
        # later in the same batch.
        def self.backfill_display_names(
          db : DB::Connection,
          source_qualified_doctypes : Array(String),
          source_domain : String,
          target_domain : String,
        ) : Nil
          source_qualified_doctypes.each do |source_qualified|
            refresh_reference_display_names(db, source_qualified, source_domain, target_domain)
          end
        end

        # ── Stats accumulator ────────────────────────────────────────

        # Mutable counters shared with the persistence helpers. Lives only
        # for the duration of a single import call. Public so the bulk
        # documents path (`BulkDocuments`) shares the same accumulator and
        # reports the definition pass's counters in its own result.
        class Stats
          property doctypes_created : Int32 = 0
          property doctypes_updated : Int32 = 0
          property doctypes_unchanged : Int32 = 0
          property document_views_created : Int32 = 0
          property document_views_updated : Int32 = 0
          property document_views_deleted : Int32 = 0
          property collection_views_created : Int32 = 0
          property collection_views_updated : Int32 = 0
          property documents_created : Int32 = 0
          property role_templates_created : Int32 = 0
          property role_templates_updated : Int32 = 0
          property role_templates_unchanged : Int32 = 0
          property roles_remerged : Int32 = 0
          property grant_tickets : Array(Grants::PublishTickets::Ticket) = [] of Grants::PublishTickets::Ticket
          property? domain_document_updated : Bool = false
        end

        # ── Fresh-import branch ─────────────────────────────────────

        # Creates the target domain and every bundled doctype from
        # scratch — the definition half of the fresh branch, without the
        # documents. No version gate — the bundle is the initial state.
        # Public so the bulk documents path runs it as its Phase A
        # (definitions and document validation share one transaction).
        def self.apply_fresh_definitions(
          txn : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          stats : Stats,
          identity : PackageIdentity?,
          override_drift : Bool,
          actioner_id : String = ACTIONER_ID,
        ) : Nil
          # 1. Create the core.Domain document. The bundled content is
          #    rewritten so `id` (the implicit projection id) and any
          #    `draft` flag match the target identity; everything else
          #    (description, color, grants, context_sets) is copied
          #    verbatim.
          create_domain(txn, bundle, target_domain, actioner_id)

          # 2. Create every doctype and its owned views.
          definitions = apply_doctypes(txn, bundle, target_domain, stats, fresh: true, actioner_id: actioner_id)

          # 2.5 File the grant tickets for outbound cross-domain edges
          #    (replicate fields + foreign-source hooks) — the same scan
          #    the publish flow runs (B-10). The import is a system actor,
          #    so tickets file inactive.
          grant_tickets = file_grant_tickets(txn, target_domain, definitions, actioner_id)
          stats.grant_tickets = grant_tickets

          # 2.7 Land the bundle's role templates. Templates are
          #    instance-global, so the branch split that governs doctypes
          #    does not apply — both branches run the same gate. The pass
          #    runs after the doctypes (the authoring gate resolves scope
          #    aliases against registered doctypes) and before the
          #    documents.
          apply_role_templates(txn, bundle, target_domain, stats, identity, override_drift, actioner_id)
        end

        # The full fresh branch: definitions, then the bundled documents
        # through the per-row import path.
        private def self.apply_fresh(
          txn : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          stats : Stats,
          identity : PackageIdentity?,
          override_drift : Bool,
          actioner_id : String,
        ) : Nil
          apply_fresh_definitions(txn, bundle, target_domain, stats, identity, override_drift, actioner_id)

          # 3. Create every bundled document. Doctypes are now registered,
          #    so `DefinitionStore.fetch` resolves for every one of them.
          #    Runs in its own pass so a composition child can rely on the
          #    parent doctype being present even when the bundle orders
          #    them differently. The parent_id linkage is stored on
          #    `meta.parent_id`, not enforced by an FK, so children may be
          #    written before their parent row without raising.
          reconcile_documents(txn, bundle, target_domain, stats, actioner_id)
        end

        # ── Merge branch ─────────────────────────────────────────────

        # Applies the bundle on top of an existing target domain — the
        # definition half, without the documents. Every doctype goes
        # through the version gate. Public for the same reason
        # `apply_fresh_definitions` is.
        def self.apply_merge_definitions(
          txn : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          stats : Stats,
          identity : PackageIdentity?,
          override_drift : Bool,
          package_mode : Bool,
          actioner_id : String = ACTIONER_ID,
        ) : Nil
          # Reconcile doctypes: bundled, plus target-only ones become
          # orphan detection (we do NOT delete target-only doctypes —
          # they may carry live data the bundle does not know about; the
          # operator must delete them explicitly).
          definitions = apply_doctypes(txn, bundle, target_domain, stats, fresh: false, package_mode: package_mode, actioner_id: actioner_id)

          # Package mode only (plan §4.4, F4): bring the target's
          # `core.Domain` document hooks and context sets in line with the
          # bundle. The plain merge keeps the target's document as it is.
          if package_mode
            stats.domain_document_updated = true if reconcile_domain_document(txn, bundle, target_domain, actioner_id)
          end

          # File the grant tickets for the merged definitions' outbound
          # cross-domain edges (B-10). The scan is idempotent: an edge the
          # target already carries widens nothing and touches no grant.
          grant_tickets = file_grant_tickets(txn, target_domain, definitions, actioner_id)
          stats.grant_tickets = grant_tickets

          # Role templates: the same gate both branches run (above).
          apply_role_templates(txn, bundle, target_domain, stats, identity, override_drift, actioner_id)
        end

        # The full merge branch: definitions, then the bundled documents
        # idempotently created (re-running an import on top of an existing
        # target is a no-op for created rows). Document updates on merge
        # are explicitly out of scope; the operator should `db_reset` and
        # re-import to refresh data.
        private def self.apply_merge(
          txn : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          stats : Stats,
          identity : PackageIdentity?,
          override_drift : Bool,
          package_mode : Bool,
          actioner_id : String,
        ) : Nil
          apply_merge_definitions(txn, bundle, target_domain, stats, identity, override_drift, package_mode, actioner_id)
          reconcile_documents(txn, bundle, target_domain, stats, actioner_id)
        end

        # Shared per-doctype loop behind both import branches. `fresh`
        # selects the persistence path (blind create vs gated upsert) and
        # is passed through to the view reconciliation. Both branches run
        # inside the caller's transaction, so the fresh-vs-merge
        # atomicity contract is unchanged. Returns the landed definitions
        # (rewritten to the target identity) — the grant-ticket scan's
        # input.
        private def self.apply_doctypes(
          txn : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          stats : Stats,
          *,
          fresh : Bool,
          package_mode : Bool = false,
          actioner_id : String = ACTIONER_ID,
        ) : Array(Doctype::DoctypeDefinition)
          landed = [] of Doctype::DoctypeDefinition

          bundle.doctypes.each do |entry|
            source_qualified = entry[:doctype]
            target_qualified = target_qualified_name(source_qualified, bundle.source_domain, target_domain)

            # `$force` is read from the raw bundled content root (mirrors
            # `Doctype::Update#parse_body`) and stripped before anything is
            # persisted — the flag is per-operation, never stored.
            force = entry[:entry].content["$force"]?.try(&.as_bool) || false
            rewritten = PublishGate.domained_content(strip_force(entry[:entry].content), target_domain)

            # Stamp the derived per-field `operators` surface before the
            # create/merge dispatch — both branches must see the same
            # canonical content, or the merge path's identity check would
            # fight the stamp (every re-import would "update" each doctype).
            # See `Domain::Copy.with_derived_operators` for why the member
            # must exist on raw-persisted definitions.
            rewritten = Copy.with_derived_operators(rewritten)

            definition = parse_definition(rewritten, target_qualified, DefinitionSource::Bundle)

            # The file name is the identity; the content must agree. Both
            # the fresh and the merge branch key the landed row on
            # `target_qualified`, so a disagreeing definition would land
            # the inconsistent state the REST door cannot re-save.
            validate_bundle_identity!(definition, target_qualified)

            # The seed corpus owns seeded/system doctype definitions. A
            # bundle may re-declare one only with content that matches the
            # canonical seed definition.
            validate_seeded_doctype_unchanged!(target_qualified, rewritten)

            if fresh
              # Authoring gate before the first persist (B-302) — the same
              # battery `Doctype::Create` runs on the REST door.
              validate_authoring_gate!(txn, definition, target_qualified)
              create_doctype(txn, target_qualified, rewritten, target_domain, actioner_id)
              stats.doctypes_created += 1
            else
              upsert_doctype_merge(txn, target_qualified, rewritten, target_domain, stats, force: force, package_mode: package_mode, actioner_id: actioner_id)
            end
            landed << definition

            reconcile_document_views(txn, target_qualified, target_domain,
              bundle.document_views[source_qualified]?, stats, fresh: fresh,
              source_domain: bundle.source_domain, actioner_id: actioner_id)
            reconcile_collection_views(txn, target_qualified, target_domain,
              bundle.collection_views[source_qualified]?, stats, fresh: fresh, actioner_id: actioner_id)
          end

          # Hard replication invariants — the same gate `Doctype::Create`
          # and `Doctype::Update` run before persist (B-164). Runs after
          # the whole loop, not per doctype: a bundle may order the
          # consumer before its producer, and a per-doctype check would
          # silently skip a source that has not landed yet. `$force` does
          # not relax the gate — the authoring door runs the invariants
          # regardless. The raise rolls back the caller's transaction, so
          # the import stays all-or-nothing.
          landed.each do |definition|
            rep_errors = Replication::Validator.validate_invariants(definition, txn)
            next if rep_errors.empty?
            raise ImportError.new(422, "#{definition.qualified_name}: #{rep_errors.first}")
          end

          landed
        end

        # Files the grant tickets for the landed definitions' outbound
        # cross-domain edges — the same `PublishTickets` scan the publish
        # flow runs (B-10). Without it an imported replicate edge is
        # inert: the producer never hears about the consumer. The import
        # is a system actor, so tickets file inactive — the producer's
        # acceptance stays an explicit act, exactly like a publish without
        # the acceptance right. Tickets file only into live producer
        # domains; a draft producer keeps surfacing as a `/check` warning.
        private def self.file_grant_tickets(
          txn : DB::Connection,
          target_domain : String,
          definitions : Array(Doctype::DoctypeDefinition),
          actioner_id : String,
        ) : Array(Grants::PublishTickets::Ticket)
          hooks = fetch_target_hooks(txn, target_domain)
          Grants::PublishTickets.file(txn, target_domain, definitions, hooks, false, actioner_id)
        end

        # ── Role templates ──────────────────────────────────────────────

        # Applies the bundle's `role_templates/` section. Called by BOTH
        # import branches — templates are instance-global, so the branch
        # split that governs doctypes does not apply. The pass runs after
        # the doctypes land (the authoring gate resolves scope aliases
        # against registered doctypes — the same ordering constraint the
        # iam fixture bundle documents: `production` before `iam`) and
        # before the documents pass.
        #
        # The package-lineage merge rule, per `role_templates/{name}.yml`:
        #
        # | Target `iam.RoleTemplate.<name>` | Behaviour |
        # |---|---|
        # | Absent | Create. Stamp `source`. |
        # | Same `source.package`, content identical | No-op. No mutation, no event. |
        # | Same package, content differs, drifted | Refuse `422 template_modified` — the template was hand-edited in the app since the last import. |
        # | Same package, content differs (no drift) | Merge. Update content, refresh `source.version`, propagate. |
        # | No `source` (authored in the app) | Refuse `422` — the name is held by a hand-authored template. |
        # | Different `source.package` | Refuse `422` — forked or colliding lineage. |
        #
        # Never deletes: a template that leaves the bundle stays on the
        # target; deletion stays manual and `409 template_in_use` keeps
        # protecting referenced rows.
        private def self.apply_role_templates(
          txn : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          stats : Stats,
          identity : PackageIdentity?,
          override_drift : Bool,
          actioner_id : String,
        ) : Nil
          return if bundle.role_templates.empty?

          bundle.role_templates.each do |rt|
            apply_role_template(txn, bundle, target_domain, rt, stats, identity, override_drift, actioner_id)
          end
        end

        # Runs the lineage gate for one bundled role template. Thin
        # adapter: strips the bundled `source`, rewrites the content to
        # the target identity, then delegates to the shared
        # `apply_stamped_role_template` and translates the outcome into
        # the import stats.
        private def self.apply_role_template(
          txn : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          rt : Archive::RoleTemplateEntry,
          stats : Stats,
          identity : PackageIdentity?,
          override_drift : Bool,
          actioner_id : String,
        ) : Nil
          # A `source` carried inside the bundle is always ignored —
          # stripped before the hash and the compare, never written.
          # Lineage is decided by the bundle that lands the row, never by
          # a value riding in it.
          bare = strip_source(rt.entry.content)

          # Under `--into`, every permission line and visible-tags key
          # naming the source domain is rewritten to the target — without
          # it the imported templates govern a domain name that no longer
          # exists and every line goes dangling.
          bare = rewrite_template_content(bare, bundle.source_domain, target_domain)

          label = "Bundle document 'iam.RoleTemplate.#{rt.name}' from role_templates/#{rt.name}.yml"
          outcome = apply_stamped_role_template(txn, rt.name, bare, rt.entry.meta, identity,
            bundle.source_domain, override_drift, label, "role_templates/#{rt.name}.yml",
            actioner_id: actioner_id)

          case outcome.kind
          when .created?   then stats.role_templates_created += 1
          when .updated?   then stats.role_templates_updated += 1
          when .unchanged? then stats.role_templates_unchanged += 1
          end
          stats.roles_remerged += outcome.roles_remerged
        end

        # The shared role-template lineage gate — one entry point for the
        # bundle import (above) and the package installer. `bare` arrives
        # pre-stripped (no `source`) and pre-rewritten to the target
        # identity; the gate normalizes it through the live
        # `iam.RoleTemplate` definition, decides create / no-op / merge
        # against the stored row's `source` lineage, and stamps the
        # winner. `source_label` prefixes the gate refusals — the
        # caller's identity for the row ("Bundle document … from
        # role_templates/x.yml", "Package document …"). `source_file`
        # rides to `create_document` for its unique-constraint
        # attribution (bundle: the same role_templates path).
        #
        # The merge rule, per `role_templates/{name}.yml`:
        #
        # | Target `iam.RoleTemplate.<name>` | Behaviour |
        # |---|---|
        # | Absent | Create. Stamp `source`. |
        # | Same `source.package`, content identical | No-op. No mutation, no event. |
        # | Same package, content differs, drifted | Refuse `422 template_modified` — the template was hand-edited in the app since the last import. |
        # | Same package, content differs (no drift) | Merge. Update content, refresh `source.version`, propagate. |
        # | No `source` (authored in the app) | Refuse `422` — the name is held by a hand-authored template. |
        # | Different `source.package` | Refuse `422` — forked or colliding lineage. |
        #
        # Never deletes: a template that leaves the bundle stays on the
        # target; deletion stays manual and `409 template_in_use` keeps
        # protecting referenced rows.
        def self.apply_stamped_role_template(
          txn : DB::Connection,
          name : String,
          bare : JSON::Any,
          meta : JSON::Any,
          identity : PackageIdentity?,
          default_package : String,
          override_drift : Bool,
          source_label : String,
          source_file : String? = nil,
          *,
          actioner_id : String = ACTIONER_ID,
        ) : TemplateOutcome
          target_id = "iam.RoleTemplate.#{name}"

          # Normalize through the live `iam.RoleTemplate` definition so
          # the content that lands — and the version hash computed from
          # it — matches what the document pipeline would have stored. A
          # re-import of the same bundle is then a content no-op.
          defn = Doctype::DefinitionStore.fetch(txn, "iam.RoleTemplate")
          normalized = defn ? normalize_role_template(bare, defn) : bare

          fingerprint = role_template_version_hash(normalized)
          package = identity ? identity.package : default_package
          stamped_version = identity ? identity.version : fingerprint

          existing = fetch_role_template_content(txn, target_id)
          if existing.nil?
            create_role_template(txn, target_id, source_file, defn, normalized, meta,
              package, stamped_version, actioner_id)
            return TemplateOutcome.new(TemplateOutcomeKind::Created, fingerprint, 0)
          end

          if err = template_lineage_refusal(existing, package, source_label)
            raise ImportError.new(err.status, err.message, err.details)
          end

          stored_bare = strip_source(existing)
          if content_identical?(stored_bare, normalized)
            return TemplateOutcome.new(TemplateOutcomeKind::Unchanged, fingerprint, 0)
          end

          # Drift self-check: the stored hash version is the content
          # fingerprint of the last import. A mismatch means the template
          # was hand-edited in the app since then; a merge would silently
          # overwrite the edit. A non-hash version (a future package
          # semver stamp) skips the self-check — that path owns its drift
          # through its own fingerprints. The watcher sync overrides the
          # refusal: in the dev loop the folder is the authority.
          stored_version = source_field(existing, "version")
          if !override_drift && hash_shaped_version?(stored_version) &&
             stored_version != role_template_version_hash(stored_bare)
            raise ImportError.new(
              422,
              "#{source_label}: the template was modified " \
              "after the last import (template_modified); discard the edit, or detach and " \
              "delete the template by hand.",
            )
          end

          roles_remerged = merge_role_template(txn, target_id, source_label, defn, normalized,
            package, stamped_version, actioner_id)
          if roles_remerged.nil?
            return TemplateOutcome.new(TemplateOutcomeKind::Unchanged, fingerprint, 0)
          end
          TemplateOutcome.new(TemplateOutcomeKind::Updated, fingerprint, roles_remerged)
        end

        # Creates the template row through the same battery a bundled
        # document row goes through (`create_document`'s pipeline: the
        # authoring gate's `iam.RoleTemplate` branch, the schema pass,
        # the unique-constraint check, the projection-GUC staging), then
        # stamps `source` and enqueues the `created` event.
        private def self.create_role_template(
          txn : DB::Connection,
          target_id : String,
          source_file : String?,
          defn : Doctype::DoctypeDefinition?,
          normalized : JSON::Any,
          bundled_meta : JSON::Any,
          package : String,
          version : String,
          actioner_id : String,
        ) : Nil
          content = stamp_role_template_source(normalized, package, version)
          # `iam.RoleTemplate` is an aggregate root — drop a stale
          # bundled `meta.parent_id`.
          meta = drop_parent_id(bundled_meta)
          mut_id = create_document(txn, "iam.RoleTemplate", target_id, content, meta, source_file, actioner_id)
          Event::Publisher.enqueue(
            domain: "iam", doc_type: "RoleTemplate",
            doc_id: target_id, event: "created",
            mutation_id: mut_id, actioner_id: actioner_id,
            connection: txn,
          )
        end

        # Updates the template row in place (JsonDiff over the full
        # content — permission lines and the refreshed `source.version`),
        # then re-merges every composed role that references it inside
        # the import transaction. Each propagated role write carries
        # `cause_parent` → the template mutation → the import, so the
        # audit chain reads "this role changed because the bundle
        # landed". The System context is the bypass tier the CLI already
        # operates under — an import-driven re-merge must not fail on
        # the operator's own level being below the template ceiling.
        # Returns the number of roles re-merged, or `nil` when the diff
        # was empty and nothing was written (the caller counts the row
        # as unchanged).
        private def self.merge_role_template(
          txn : DB::Connection,
          target_id : String,
          source_label : String,
          defn : Doctype::DoctypeDefinition?,
          normalized : JSON::Any,
          package : String,
          version : String,
          actioner_id : String,
        ) : Int32?
          content = stamp_role_template_source(normalized, package, version)
          current = fetch_role_template_content(txn, target_id)
          raise ImportError.new(422, "#{source_label}: the row vanished mid-import") unless current

          diff = Mutation::JsonDiff.diff(current, content)
          if diff.empty?
            return nil
          end

          # Stage the projection GUCs from the new content before the raw
          # update — the trigger recomputes the row's derived columns from
          # them, and the raw mutation path stages nothing on its own
          # (B-78: the template carries a `search` template, so an
          # unstaged GUC keeps a stale corpus).
          if defn
            Document::ProjectionGucs.set_all(txn, defn, content)
          else
            Document::ProjectionGucs.clear_all(txn)
          end

          mut_id = Mutation::Client.update(
            txn, "iam", "RoleTemplate", target_id,
            diff_json: diff.to_json,
            actioner_id: actioner_id,
            cause: Mutation::Cause.root(Mutation::CauseKind::Request,
              name: "role_template_import", source: package),
          )
          Event::Publisher.enqueue(
            domain: "iam", doc_type: "RoleTemplate",
            doc_id: target_id, event: "updated",
            mutation_id: mut_id, actioner_id: actioner_id,
            connection: txn,
          )

          template_name = target_id.lchop("iam.RoleTemplate.")
          remerged = RBAC::RoleComposition.referencing_roles(txn, template_name).size
          # The propagation rides the import's actioner (a bypass-tier
          # system context), so the re-merged role writes stay inside the
          # caller's audit stamp instead of the bare `system` default.
          propagation_error = Document::RoleTemplatePropagation.call(txn, target_id, mut_id, nil, RBAC::AuthContext.system(actioner_id))
          if propagation_error.is_a?(Facet::ServiceError)
            raise ImportError.new(
              propagation_error.status,
              "#{source_label}: role propagation failed: #{propagation_error.message}",
            )
          end
          remerged
        end

        # Parses the target domain document's `hooks` array — the second
        # edge source for the ticket scan (event hooks whose source domain
        # is foreign). A malformed hook is skipped with a warning, the same
        # leniency the publish flow applies.
        private def self.fetch_target_hooks(txn : DB::Connection, target_domain : String) : Array(Hooks::Definition::Hook)
          content = txn.query_one?("SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = $1 AND deleted_at IS NULL", target_domain) { |rs| rs.read(JSON::Any) }
          return [] of Hooks::Definition::Hook if content.nil?

          hooks, errors = Hooks::Definition.parse(content)
          errors.each { |e| Log.warn { "Import ticket scan skips malformed hook: #{e.message}" } }
          hooks
        end

        # Upserts a single doctype during a `--merge` import. Enforces
        # the same version gate `Doctype::Update` enforces, then writes
        # via `Mutation::Client.update` (existing) or
        # `Mutation::Client.create` (missing). `force` is the bundled
        # `$force` flag — it relaxes the same-version destructive-edit
        # rejections, exactly as an editor-driven `$force` update does.
        private def self.upsert_doctype_merge(
          txn : DB::Connection,
          qualified : String,
          new_content : JSON::Any,
          target_domain : String,
          stats : Stats,
          *,
          force : Bool = false,
          package_mode : Bool = false,
          actioner_id : String = ACTIONER_ID,
        ) : Nil
          existing = fetch_existing_doctype(txn, qualified)

          if existing.nil?
            # Authoring gate before the first persist (B-302) — the merge
            # path skips `validate_version_gate!` when the row is missing,
            # so the create door must not skip it either.
            validate_authoring_gate!(txn, parse_definition(new_content, qualified, DefinitionSource::Bundle), qualified)
            create_doctype(txn, qualified, new_content, target_domain, actioner_id)
            stats.doctypes_created += 1
            return
          end

          current_content = existing
          if content_identical?(current_content, new_content)
            stats.doctypes_unchanged += 1
            return
          end

          # Validate version gate before writing. Raises a service error
          # surfaced as a `ServiceError` via the caller's `case ... in`
          # dispatch.
          validate_version_gate!(txn, current_content, new_content, qualified, target_domain, force: force, package_mode: package_mode)

          diff = Mutation::JsonDiff.diff(current_content, new_content)
          if diff.empty?
            stats.doctypes_unchanged += 1
            return
          end

          # Stage the projection GUCs from the NEW content before the raw
          # update — the trigger recomputes the row's derived columns from
          # them, and the raw mutation path stages nothing on its own
          # (B-78: an unstaged GUC keeps the old corpus or stores NULL).
          stage_projection_gucs(txn, "core.DocType", new_content)

          mut_id = Mutation::Client.update(
            txn, "core", "DocType", qualified,
            diff_json: diff.to_json,
            actioner_id: actioner_id,
          )

          fire_doctype_side_effects(txn, qualified, new_content, event: "updated", mutation_id: mut_id, actioner_id: actioner_id)
          stats.doctypes_updated += 1
        end

        # ── Document-view reconciliation ─────────────────────────────────

        # Reconciles `core.DocumentView` rows for the doctype `qualified`
        # against the bundle through the shared `ViewReconciler`.
        #
        # A bundle that carries no views for the doctype states nothing
        # about its views: the live set stays untouched. A bundle may
        # re-declare a doctype without owning its views — for example the
        # `iam` fixture bundle re-declares the seed doctypes, whose views
        # the core seed owns. This mirrors the CollectionView
        # reconciliation below.
        #
        # When the bundle carries at least one view, it is the source of
        # truth for the set:
        #
        # - Bundle `kind` exists in target → update in place (JsonDiff).
        # - Bundle-only `kind` → create.
        # - Target-only `kind` → soft-delete (same as the publish action).
        #
        # In `fresh` mode the live set is empty and nothing is deleted —
        # every bundled view is created.
        private def self.reconcile_document_views(
          txn : DB::Connection,
          qualified : String,
          target_domain : String,
          bundled_views : Array({kind: String, entry: Archive::Entry})?,
          stats : Stats,
          *,
          fresh : Bool,
          source_domain : String,
          actioner_id : String = ACTIONER_ID,
        ) : Nil
          bundled = bundled_views || [] of {kind: String, entry: Archive::Entry}
          return if bundled.empty?

          live = fresh ? [] of ViewReconciler::Live : fetch_live_document_views(txn, qualified)

          desired = bundled.map do |bv|
            ViewReconciler::Desired.new(
              bv[:kind],
              rewrite_document_view(bv[:entry].content, target_domain, bv[:kind], qualified, source_domain),
              remap_parent_id(bv[:entry].meta, qualified),
            )
          end

          created, updated, deleted = ViewReconciler.converge(
            live, desired,
            ViewReconciler::Ops.new(
              equal: ->(live_content : JSON::Any, want_content : JSON::Any) { content_identical?(live_content, want_content) },
              create: ->(_kind : String, content : JSON::Any, meta : JSON::Any) {
                create_view_child(txn, "DocumentView", content, meta, actioner_id)
              },
              update: ->(id : String, current_content : JSON::Any, new_content : JSON::Any) {
                upsert_view_child(txn, "DocumentView", id, current_content, new_content, actioner_id)
              },
              delete: ->(id : String) {
                Mutation::Client.delete(txn, "core", "DocumentView", id, actioner_id: actioner_id)
              },
            ),
            delete_unmatched: !fresh,
          )

          stats.document_views_created += created
          stats.document_views_updated += updated
          stats.document_views_deleted += deleted
        end

        # ── Collection-view reconciliation ────────────────────────────────

        # Reconciles general `core.CollectionView` rows. Unlike
        # DocumentView, CollectionViews are **live-authored** — the
        # bundle never deletes a target-only general view (mirrors the
        # publish action: "CollectionView rows are never touched by
        # publish — they are live-authored and out of scope for the
        # domain definition").
        #
        # Reconciliation matches by `content.name` (the human-readable tab
        # label) rather than by id — general views are slug-stable only
        # when authored consistently.
        private def self.reconcile_collection_views(
          txn : DB::Connection,
          qualified : String,
          target_domain : String,
          bundled_views : Array(Archive::CollectionView)?,
          stats : Stats,
          *,
          fresh : Bool,
          actioner_id : String = ACTIONER_ID,
        ) : Nil
          bundled = bundled_views || [] of Archive::CollectionView
          return if bundled.empty? && fresh
          return if bundled.empty?

          # Build a name → target id map for the doctype's general views.
          target_views = fetch_general_collection_views(txn, qualified)

          bundled.each do |cv|
            name = view_name(cv.entry.content)
            target_id = name.empty? ? nil : target_views[name]?

            # Rewrite parent_id linkage on the bundle content so the new
            # view attaches to the target doctype rather than the source.
            meta = remap_parent_id(cv.entry.meta, qualified)

            if target_id.nil?
              stats.collection_views_created += 1
              create_view_child(txn, "CollectionView", cv.entry.content, meta, actioner_id)
            else
              tid = target_id
              next unless tc = fetch_view_content(txn, "CollectionView", tid)
              if upsert_view_child(txn, "CollectionView", tid, tc, cv.entry.content, actioner_id)
                stats.collection_views_updated += 1
              end
            end
          end
        end

        # ── Documents ──────────────────────────────────────────────────────

        # Creates every bundled document under the target domain. Skips
        # rows that already exist (idempotent — re-running an import is
        # a no-op). When `--into` renamed the target domain, the document
        # id, every `reference`-shaped string inside the content that
        # starts with `{source}.`, and `meta.parent_id` (when it starts
        # with `{source}.`) are rewritten to the target identity.
        #
        # The `core` domain is never encountered here — the export document
        # reader already excludes definition doctypes, and
        # `bundle.documents` only carries user-doctype rows.
        private def self.reconcile_documents(
          txn : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          stats : Stats,
          actioner_id : String,
        ) : Nil
          stats.documents_created += import_documents(txn, bundle, target_domain, actioner_id)
        end

        # Writes one document via `Mutation::Client.create`. Stages the
        # search/links/display_name GUCs the projection trigger reads —
        # same as `Document::Create`. Without
        # this, the seeded row would land with `display_name = NULL` and
        # broken link/search columns.
        #
        # Replicated fields are pulled from their source documents before
        # persist (same semantics as `Document::Create`'s SyncPull hook) —
        # otherwise every bundled row would land with a null replica until
        # the next source mutation. The pull is a best-effort read within
        # the same transaction: a source document that has not landed yet
        # (e.g. a cross-bundle reference) leaves the replica null, exactly
        # like the create path on a missing source.
        #
        # Returns the mutation ULID, so a caller that enqueues the row's
        # `created` event can bind it to the mutation.
        private def self.create_document(
          txn : DB::Connection,
          target_qualified : String,
          doc_id : String,
          content : JSON::Any,
          meta : JSON::Any,
          source_file : String? = nil,
          actioner_id : String = ACTIONER_ID,
        ) : String
          domain_segment, doctype_segment = Util::QualifiedRef.split_doctype(target_qualified)
          # Authoring gate (B-277) — the same validators the document
          # pipeline runs on the RBAC-relevant doctypes. Runs before the
          # unique-constraint check, the same order `Document::Create`
          # uses. Raises `ImportError`, so the caller's transaction rolls
          # the whole import back.
          validate_document_authoring!(txn, target_qualified, doc_id, content, meta, source_file)
          defn = Doctype::DefinitionStore.fetch(txn, target_qualified)
          if defn
            # Schema gate (F09-01) — the write door's structural pass, minus
            # the reference-existence check. A bundled row skipped
            # `Document::Validation` entirely, so an enum value outside the
            # set, an undeclared field, or a missing default landed in a
            # live domain. Reference existence stays unenforced on purpose:
            # a domain may be imported in several parts, so a row may point
            # at a target that lands in a later bundle (the documented
            # cross-domain tolerance). Returns the normalized content the
            # rest of the row pipeline consumes.
            content = validate_document_schema!(txn, defn, target_qualified, doc_id, content, source_file)
            # Secret-leaf gate (B-370) — the write door's type-layer check
            # and adoption step. A bundled row skips the document pipeline,
            # so without this a plaintext string or a forged marker in a
            # `secret` field lands verbatim in the projection, the event
            # log, and export. Raises `ImportError` on any refusal; the
            # payload is never rewritten — `mutations` is the replay
            # source.
            content = validate_secret_gate!(
              txn, defn, target_qualified, doc_id, content, source_file, actioner_id,
            )
            # Enforce the same `unique: true` constraints the REST create
            # path enforces (B-32) — the portable import writes through
            # `Mutation::Client` directly, so without this a colliding
            # bundle would land duplicate rows. Checked inside the import
            # transaction, so an earlier row of the same batch also counts.
            unique_errors = Document::UniqueConstraint.check(txn, domain_segment, doctype_segment, content, defn)
            unless unique_errors.empty?
              where = source_file ? " from #{source_file}" : ""
              raise ImportError.new(
                422,
                "Bundle document '#{target_qualified}##{doc_id}'#{where} violates a unique constraint: #{unique_errors.first.field || "unknown field"}: #{unique_errors.first.message}",
                details: unique_errors,
              )
            end
            content = Replication::SyncPull.call(txn, defn, content)
            Document::ProjectionGucs.set_all(txn, defn, content)
          else
            Document::ProjectionGucs.clear_all(txn)
          end
          Mutation::Client.create(
            txn,
            domain_segment,
            doctype_segment,
            doc_id: doc_id,
            content: content.to_json,
            meta: meta.to_json,
            actioner_id: actioner_id,
          )
        end

        # Runs the write door's structural validation on one bundled row
        # (F09-01): defaults, normalization, then `Document::Validation`
        # (required, unknown, server-owned, read-only and type checks).
        #
        # The reference-existence check (`Document::ReferenceCheck`) is
        # deliberately absent. A domain may be imported in several parts,
        # and a bundle may order a consumer before its producer, so a row
        # that names a target landing later in another bundle is legal.
        # `doc/backend/portable-domains.md` states the same rule for
        # cross-domain references. The money-currency lifecycle check is
        # skipped too: a bundle is a snapshot, so a stored-but-deactivated
        # ticker must still land.
        #
        # `allow_system_writes: true` — the import actioner is `system:*`,
        # so the read-only and replicated field gates the caller-write path
        # applies do not reject a snapshot that carries them.
        #
        # Public: the bulk documents path runs the same gate in both of
        # its phases (Phase A validates the raw row, Phase B re-derives
        # the normalized content it writes).
        def self.validate_document_schema!(
          txn : DB::Connection,
          defn : Doctype::DoctypeDefinition,
          target_qualified : String,
          doc_id : String,
          content : JSON::Any,
          source_file : String?,
        ) : JSON::Any
          # Hydrate the currency registry before validation: the money type's
          # `registered?` rule reads the in-process snapshot, and a CLI
          # import process never warmed it (the REST write door does this in
          # `Create.validate_and_prepare_document`). Without it every bundled
          # money value fails with "must be a registered currency".
          Currency::Registry.ensure_fresh(txn)
          document = Document::ApplyDefaults.call(content, defn)
          document = Document::Normalize.call(document, defn)
          errors = Document::Validation.validate(document, defn, allow_system_writes: true)
          raise_row_error!(target_qualified, doc_id, source_file, "Schema validation failed", errors)
          document
        end

        # ── Helpers — persistence ────────────────────────────────────────

        # Creates the target `core.Domain` document from the bundle.
        # Rewrites the bundled content so it cannot carry the source
        # identity or a `draft` flag forward.
        private def self.create_domain(
          txn : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          actioner_id : String,
        ) : Nil
          content = rewrite_domain(bundle.domain.content, target_domain)
          # Authoring gate (B-277) — the same checks a domain save runs
          # (`Document::Update#validate_rbac_definitions?`): context sets
          # and declared hooks. Raises `ImportError`, so the caller's
          # transaction rolls the whole import back.
          validate_domain_authoring!(target_domain, content)
          # The source bundle's `meta.parent_id` (if present) is stale —
          # core.Domain is a top-level document. Drop it.
          meta = drop_parent_id(bundle.domain.meta)
          # core.Domain has no parseable definition — stage the empty GUC
          # set, the same branch Document::Create uses for domain creates.
          Document::ProjectionGucs.clear_all(txn)
          mut_id = Mutation::Client.create(
            txn, "core", "Domain",
            doc_id: target_domain,
            content: content.to_json,
            meta: meta.to_json,
            actioner_id: actioner_id,
          )
          Event::Publisher.enqueue(
            domain: "core", doc_type: "Domain",
            doc_id: target_domain, event: "created",
            mutation_id: mut_id, actioner_id: actioner_id,
            connection: txn,
          )
        end

        # Package mode only (plan §4.4, F4): brings the target's
        # `core.Domain` document hooks and `context_sets` in line with the
        # bundle. The plain merge branch deliberately leaves the target's
        # domain document alone; an upgrade that changes domain hooks or
        # context sets would otherwise be lost silently. Description,
        # color, grants, and every other field stay the target's — the
        # reconcile is limited to the two definition surfaces the package
        # owns. When both already match, no mutation is written.
        private def self.reconcile_domain_document(
          txn : DB::Connection,
          bundle : Archive::Bundle,
          target_domain : String,
          actioner_id : String,
        ) : Bool
          live = txn.query_one?("SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = $1 AND deleted_at IS NULL", target_domain, as: JSON::Any)
          return false unless live

          bundled = rewrite_domain(bundle.domain.content, target_domain)
          validate_domain_authoring!(target_domain, bundled)

          patch = {} of String => JSON::Any
          {"hooks" => "hooks", "context_sets" => "context_sets"}.each do |key, field|
            bundled_value = bundled.as_h?.try(&.[field]?)
            next if bundled_value.nil?
            next if live.as_h?.try(&.[field]?) == bundled_value
            patch[key] = bundled_value
          end
          return false if patch.empty?

          merged_h = live.as_h.dup
          patch.each { |key, value| merged_h[key] = value }
          merged = JSON.parse(merged_h.to_json)
          diff = Mutation::JsonDiff.diff(live, merged)
          return false if diff.empty?

          Document::ProjectionGucs.clear_all(txn)
          Mutation::Client.update(
            txn, "core", "Domain", target_domain,
            diff_json: diff.to_json,
            actioner_id: actioner_id,
          )
          true
        end

        # Creates a `core.DocType` row from rewritten bundle content.
        # Delegates to `Domain::Copy.upsert_doctype_definition` — its create
        # branch, since both callers guarantee the row is absent — so import
        # and publish share one persist-with-side-effects path: `registered`
        # event, index sync, cache invalidation.
        private def self.create_doctype(
          txn : DB::Connection,
          qualified : String,
          new_content : JSON::Any,
          target_domain : String,
          actioner_id : String,
        ) : Nil
          doctype_name = qualified.lchop("#{target_domain}.")
          Copy.upsert_doctype_definition(
            txn, new_content, doctype_name, target_domain, actioner_id,
            event: "registered",
          )
        end

        # Fires the post-persist side effects that `Domain::Copy` and
        # `Doctype::Create`/`Update` perform. Runs on the caller's
        # connection so index sync sees the just-committed row.
        private def self.fire_doctype_side_effects(
          db : DB::Connection,
          qualified : String,
          new_content : JSON::Any,
          *,
          event : String,
          mutation_id : String,
          actioner_id : String = ACTIONER_ID,
        ) : Nil
          Event::Publisher.enqueue(
            domain: "core", doc_type: "DocType",
            doc_id: qualified, event: event,
            mutation_id: mutation_id, actioner_id: actioner_id,
            connection: db,
          )
          defn = Doctype::DoctypeDefinition.from_json(new_content.to_json)
          Index::Manager.sync(db, defn)
          Doctype::DefinitionStore.invalidate(qualified)
        end

        # Creates a `core.DocumentView` or `core.CollectionView` child
        # row with a fresh ULID and enqueues the `created` event. The
        # `doc_type` argument selects between the two child doctypes both
        # helpers share.
        private def self.create_view_child(
          txn : DB::Connection,
          doc_type : String,
          content : JSON::Any,
          meta : JSON::Any,
          actioner_id : String,
        ) : Nil
          new_id = Util::ScriptHelpers.ulid
          # Stage the projection GUCs from the target doctype's stored
          # definition — the raw mutation path stages nothing, and an
          # unstaged GUC stores a NULL derived column (B-78). The view
          # doctypes carry a `search` template, so an unstaged child row
          # silently matches nothing.
          stage_projection_gucs(txn, "core.#{doc_type}", content)
          Mutation::Client.create(
            txn, "core", doc_type,
            doc_id: new_id,
            content: content.to_json,
            meta: meta.to_json,
            actioner_id: actioner_id,
          )
          Event::Publisher.enqueue(
            domain: "core", doc_type: doc_type,
            doc_id: new_id, event: "created",
            mutation_id: new_id, actioner_id: actioner_id,
            connection: txn,
          )
        end

        # Updates a child row in place when the bundled content differs.
        # Returns `true` when a mutation was written, `false` when the
        # contents were identical or the diff was empty.
        private def self.upsert_view_child(
          txn : DB::Connection,
          doc_type : String,
          target_id : String,
          current_content : JSON::Any,
          new_content : JSON::Any,
          actioner_id : String,
        ) : Bool
          return false if content_identical?(current_content, new_content)
          diff = Mutation::JsonDiff.diff(current_content, new_content)
          return false if diff.empty?
          stage_projection_gucs(txn, "core.#{doc_type}", new_content)
          mut_id = Mutation::Client.update(
            txn, "core", doc_type, target_id,
            diff_json: diff.to_json,
            actioner_id: actioner_id,
          )
          Event::Publisher.enqueue(
            domain: "core", doc_type: doc_type,
            doc_id: target_id, event: "updated",
            mutation_id: mut_id, actioner_id: actioner_id,
            connection: txn,
          )
          true
        end

        # Stages the projection GUCs (`harness.mutation_search` / `_links` /
        # `_display_name`) for a raw `core.*` mutation written outside the
        # document pipeline. `qualified_doctype` names the doctype the row
        # is written under; its stored definition supplies the templates.
        # A missing or corrupt definition takes the no-definition branch
        # (`clear_all`), exactly like the pipeline's fallback — the trigger
        # then stores NULL derived columns instead of guessing.
        private def self.stage_projection_gucs(
          txn : DB::Connection,
          qualified_doctype : String,
          content : JSON::Any,
        ) : Nil
          defn = Doctype::DefinitionStore.fetch(txn, qualified_doctype)
          if defn
            Document::ProjectionGucs.set_all(txn, defn, content)
          else
            Document::ProjectionGucs.clear_all(txn)
          end
        end

        # Extracts the `name` field from a view content object, returning
        # an empty string when absent. Used to match CollectionViews by
        # name during reconciliation.
        private def self.view_name(content : JSON::Any) : String
          h = content.as_h?
          return "" unless h
          h["name"]?.try(&.as_s?) || ""
        end

        # ── Helpers — validation ─────────────────────────────────────────

        # Enforces the version gate before a doctype update. Returns the
        # bundled definition parsed (used downstream for the index sync).
        # Raises `ImportError` on any rejection; the caller converts to a
        # `ServiceError` via `case ... in ImportError`.
        private def self.validate_version_gate!(
          txn : DB::Connection,
          current_content : JSON::Any,
          new_content : JSON::Any,
          qualified : String,
          target_domain : String,
          *,
          force : Bool = false,
          package_mode : Bool = false,
        ) : Nil
          current_def = parse_definition(current_content, "#{qualified} (stored)", DefinitionSource::Stored)
          new_def = parse_definition(new_content, qualified, DefinitionSource::Bundle)

          # Identity: doctype/domain cannot move. The qualified id stays
          # the same across import (the doc_id is the qualified name), so
          # we check the definition's own fields against the stored ones.
          unless new_def.doctype == current_def.doctype
            raise ImportError.new(
              422,
              "#{qualified}: doctype identity cannot change (#{current_def.doctype} → #{new_def.doctype})",
            )
          end
          unless new_def.domain == target_domain
            raise ImportError.new(
              422,
              "#{qualified}: domain field '#{new_def.domain}' does not match target '#{target_domain}'",
            )
          end

          current_version = current_def.schema_version
          new_version = new_def.schema_version

          # Same rules as `Doctype::Update#validate_version`, wording shared
          # via `Doctype::DefinitionGate`; the qualified id prefixes each
          # message.
          violations = Doctype::DefinitionGate.version_violations(current_version, new_version)

          # Package mode only (plan §4.4): a multi-gap bump
          # (`schema_version > live + 1`) is legal when every intermediate
          # migration exists — `validate_migrations` walks the whole range
          # from the live version, and the lazy migration then walks the
          # full chain on read. The editor and publish doors keep the
          # strict +1 rule.
          if package_mode && violations.size == 1 && new_version > current_version + 1
            gap_errors = [] of Facet::ValidationError
            Doctype::Validation.validate_migrations(new_def, gap_errors, current_version)
            violations.clear if gap_errors.empty?
          end

          violations.each do |violation|
            raise ImportError.new(422, "#{qualified}: #{violation}")
          end

          is_breaking = new_version > current_version

          check_same_version_guards(current_def, new_def, is_breaking, qualified, force: force)

          # Run the same full schema validation `Doctype::Update` runs,
          # passing the current version so the migration gap check fires
          # for breaking bumps.
          begin
            errors = Doctype::Validation.validate(new_def, current_version)
          rescue ex : ArgumentError
            raise ImportError.new(422, "#{qualified}: schema validation raised: #{ex.message}")
          end
          unless errors.empty?
            raise ImportError.new(422, "#{qualified}: schema validation failed", errors)
          end

          # Validate the script (compile + ScriptValidator). Mirrors
          # `Doctype::Update`'s implicit step. An empty script is "no
          # script" — `Doctype::Validation` skips it, so the gate must too.
          if (script = new_def.script) && !script.empty?
            script_errors = Doctype::ScriptValidator.validate(script, new_def)
            unless script_errors.empty?
              raise ImportError.new(422, "#{qualified}: script validation failed", script_errors)
            end
          end

          # Cross-doctype gates — the authoring-door checks the version
          # gate did not cover before (B-302): draft targets (B-287) and
          # named scopes against the target domain's context sets.
          validate_cross_doctype_gates!(txn, new_def, qualified)
        end

        # Bundle identity gate. The `{QualifiedDoctype}.yml` file name is
        # the doctype's identity — the import keys the landed row, its
        # views, and its documents on it — while the definition's own
        # `domain` and `doctype` fields ride in the content. A file
        # renamed without updating the content would land a row whose id
        # and content disagree: the REST door derives the id from the
        # content, so no re-save can reproduce the state, and every
        # content-keyed reader (doctype catalogue, doctype registry)
        # stops matching the id-keyed rows. Refuse instead — the same
        # stance the authoring gate takes (B-302): a bundle cannot land a
        # state the authoring API refuses. Raises `ImportError`; the
        # caller's transaction rolls the import back.
        private def self.validate_bundle_identity!(
          definition : Doctype::DoctypeDefinition,
          qualified : String,
        ) : Nil
          return if definition.qualified_name == qualified
          raise ImportError.new(422,
            "#{qualified}: the bundled definition declares '#{definition.qualified_name}' — " \
            "the doctype file name and the definition's domain and doctype fields must agree")
        end

        # Seed-ownership gate on bundled definitions. The embedded seed
        # corpus is the source of truth for seeded/system doctype
        # definitions (`Doctype::Seed.seeded_doctype?`). A bundle that
        # re-declares a seeded doctype must match the canonical seed
        # definition: content identical to the seed passes (the `iam`
        # fixture bundle re-declares `iam.Account`, `iam.LoginEvent`, and
        # `iam.Roles` unchanged), and a bundle that restores the seed over
        # drifted live data converges. Any other bundled definition is
        # rejected with 422. Raises `ImportError`; the caller's transaction
        # rolls the import back.
        private def self.validate_seeded_doctype_unchanged!(
          qualified : String,
          new_content : JSON::Any,
        ) : Nil
          canonical = Doctype::Seed.canonical_definition_for(qualified)
          return if canonical.nil?
          return if same_definition?(JSON.parse(canonical), new_content)

          raise ImportError.new(
            422,
            "#{qualified}: seeded/system doctype definitions are owned by the seed corpus and cannot be changed by import",
          )
        end

        # True when two doctype definition contents describe the same
        # definition. Canonical JSON equality is tried first (key order
        # ignored); when it fails, both sides are round-tripped through
        # `DoctypeDefinition` and compared canonically, so normalizable
        # shape noise (default booleans, field order) between the authored
        # seed shape and a bundle is ignored. An unparseable seed (e.g.
        # `core.Domain`) answers from the raw comparison only.
        private def self.same_definition?(a : JSON::Any, b : JSON::Any) : Bool
          return true if content_identical?(a, b)

          a_form = JSON.parse(Doctype::DoctypeDefinition.from_json(a.to_json).to_json)
          b_form = JSON.parse(Doctype::DoctypeDefinition.from_json(b.to_json).to_json)
          content_identical?(a_form, b_form)
        rescue ArgumentError
          false
        end

        # Authoring gate on the import door (B-302). Runs the checks a
        # `Doctype::Create` save runs before it persists — schema
        # validation, script validation, the draft-target gate, and
        # named-scope validation — so a bundled definition cannot land a
        # state the authoring API refuses to re-save. Imported domains are
        # never drafts (a draft bundle is rejected at the top of `call`),
        # so the strict validators run unconditionally, mirroring
        # `validate_version_gate!`'s stance on the merge path. Raises
        # `ImportError`; the caller's transaction rolls the import back.
        private def self.validate_authoring_gate!(
          txn : DB::Connection,
          definition : Doctype::DoctypeDefinition,
          qualified : String,
        ) : Nil
          begin
            errors = Doctype::Validation.validate(definition)
          rescue ex : ArgumentError
            raise ImportError.new(422, "#{qualified}: schema validation raised: #{ex.message}")
          end
          unless errors.empty?
            raise ImportError.new(422, "#{qualified}: schema validation failed", errors)
          end

          # Validate the script (compile + ScriptValidator). Mirrors the
          # REST door's implicit step. An empty script is "no script" —
          # `Doctype::Validation` skips it, so the gate must too.
          if (script = definition.script) && !script.empty?
            script_errors = Doctype::ScriptValidator.validate(script, definition)
            unless script_errors.empty?
              raise ImportError.new(422, "#{qualified}: script validation failed", script_errors)
            end
          end

          validate_cross_doctype_gates!(txn, definition, qualified)
        end

        # Draft-target gate (B-287) and named-scope validation — the
        # authoring-door checks that read other rows. Shared by the fresh
        # persist gate and the merge version gate. Raises `ImportError` on
        # the first failing gate.
        private def self.validate_cross_doctype_gates!(
          txn : DB::Connection,
          definition : Doctype::DoctypeDefinition,
          qualified : String,
        ) : Nil
          draft_errors = Doctype::DraftTargetCheck.validate(txn, definition)
          unless draft_errors.empty?
            raise ImportError.new(422, "#{qualified}: cross-domain reference targets a draft domain", draft_errors)
          end

          scope_errors = RBAC::Validator.validate_named_scopes_for(txn, definition)
          unless scope_errors.empty?
            raise ImportError.new(422, "#{qualified}: named scope validation failed", scope_errors)
          end
        end

        # Same-version guards — same rules as
        # `Doctype::Update#check_same_version_guards`, shared via
        # `Doctype::DefinitionGate`. `force` is the bundled `$force`
        # flag: it skips the same-version data-shape rejections exactly as
        # an editor-driven `$force` update does. It does NOT relax the
        # migrations guard here, and the version rules in
        # `validate_version_gate!` (no decrease, no jump past +1) stay
        # enforced. The migrations guard fires only on a key the stored map
        # lacks, so a bundle that echoes the stored map passes; a field
        # change renders ahead of the migrations note. Raises
        # `ImportError` on any rejection.
        private def self.check_same_version_guards(
          current_def : Doctype::DoctypeDefinition,
          new_def : Doctype::DoctypeDefinition,
          is_breaking : Bool,
          qualified : String,
          *,
          force : Bool = false,
        ) : Nil
          violations = Doctype::DefinitionGate.same_version_violations(current_def, new_def, is_breaking, force)
          return if violations.nil?

          message = Doctype::DefinitionGate.render(violations, Doctype::DefinitionGate::Style::Import).first?
          details = Doctype::DefinitionGate.details(violations)
          raise ImportError.new(422, "#{qualified}: #{message}", details) if message
        end

        # ── Helpers — role templates ─────────────────────────────────

        # Returns `content` with the `source` field removed. The carried
        # stamp is never read and never written — lineage is decided by
        # the bundle that lands the row.
        #
        # Public: the package installer strips the same `source` key from
        # its role-template files before the lineage gate sees them —
        # the rule ("a lineage value inside the artifact is never
        # authoritative") belongs here, next to the stamp.
        def self.strip_source(content : JSON::Any) : JSON::Any
          h = content.as_h?
          return content unless h && h.has_key?("source")
          stripped = h.dup
          stripped.delete("source")
          JSON::Any.new(stripped)
        end

        # Reads one field of the stored row's `source` object as a
        # string, or `nil` when the object or the field is absent.
        private def self.source_field(content : JSON::Any, field : String) : String?
          content.as_h?.try(&.["source"]?).try(&.as_h?).try(&.[field]?).try(&.as_s?)
        end

        # The template version: the first 12 hex chars of the SHA-256 of
        # the canonical JSON of the content minus `source`. Same content
        # ⇒ same version, so a re-import is idempotent with no
        # hand-bumping, and the stored hash doubles as the hand-edit
        # detector (the drift self-check).
        private def self.role_template_version_hash(content : JSON::Any) : String
          fingerprint(content)
        end

        # The canonical-JSON content fingerprint — the first 12 hex chars
        # of the SHA-256 of `canonical_json(content)`. The public face of
        # `role_template_version_hash`: the package installer records the
        # same 12-hex convention on its `core.InstalledPackage` surfaces
        # list, so an upgrade can recompute the hash of a stored surface
        # and compare it against what the package last installed.
        def self.fingerprint(content : JSON::Any) : String
          Digest::SHA256.hexdigest(canonical_json(content))[0, 12]
        end

        # The package fingerprint of a doctype definition surface — the
        # same 12-hex convention as `fingerprint`, over the
        # struct-canonical form. The install path stores the raw bundle
        # content and the publish path stores the `DoctypeDefinition`
        # re-serialization; both normalize to one form here, so a clean
        # draft round-trip never reads as drift (F12-N2).
        def self.doctype_fingerprint(content : JSON::Any) : String
          Digest::SHA256.hexdigest(canonical_doctype_json(content))[0, 12]
        end

        # The canonical form of a doctype definition: the
        # `DoctypeDefinition` struct writer's output — the form every
        # pipeline write persists — re-canonicalized to the sorted-key
        # JSON `fingerprint` hashes. Falls back to the raw canonical JSON
        # when the content does not parse as a definition, so a corrupt
        # row still fingerprints deterministically.
        private def self.canonical_doctype_json(content : JSON::Any) : String
          canonical_json(JSON.parse(Doctype::DoctypeDefinition.from_json(content).to_json))
        rescue JSON::ParseException | ArgumentError | TypeCastError
          canonical_json(content)
        end

        # True when `version` carries the 12-hex shape this import
        # stamps. A non-hash version (a future package semver stamp)
        # skips the drift self-check — that path owns its drift through
        # its own fingerprints.
        private def self.hash_shaped_version?(version : String?) : Bool
          return false if version.nil?
          version.matches?(/\A[0-9a-f]{12}\z/)
        end

        # Returns `content` with the `source` stamp set to
        # `{package, version}`.
        private def self.stamp_role_template_source(
          content : JSON::Any,
          package : String,
          version : String,
        ) : JSON::Any
          h = content.as_h? || {} of String => JSON::Any
          h = h.dup
          h["source"] = JSON::Any.new({
            "package" => JSON::Any.new(package),
            "version" => JSON::Any.new(version),
          } of String => JSON::Any)
          JSON::Any.new(h)
        end

        # Runs the bundled template content through the definition's
        # defaults + normalization — the same structural pass the write
        # door runs, so the stored form is canonical.
        private def self.normalize_role_template(
          content : JSON::Any,
          defn : Doctype::DoctypeDefinition,
        ) : JSON::Any
          document = Document::ApplyDefaults.call(content, defn)
          Document::Normalize.call(document, defn)
        end

        # The live `iam.RoleTemplate.<name>` projection content, or `nil`
        # when the row is absent or deleted.
        private def self.fetch_role_template_content(
          db : DB::Connection,
          target_id : String,
        ) : JSON::Any?
          db.query_one?(
            "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'RoleTemplate' AND id = $1 AND deleted_at IS NULL",
            target_id,
            as: JSON::Any,
          )
        end

        # The lineage gate for one packaged template name against the live
        # row, shared by the write-time stamp gate (above) and the package
        # plans' pre-flight (`Install.verify_template_names`): `nil` when
        # the row is absent or carries this package's lineage; otherwise
        # the `422` refusal the write gate raises and the plans answer
        # synchronously, so a deterministic refusal is worded in one place.
        def self.template_lineage_refusal(
          existing_content : JSON::Any?,
          package : String,
          source_label : String,
        ) : Facet::ServiceError?
          return nil if existing_content.nil?

          stored_package = source_field(existing_content, "package")
          if stored_package.nil?
            return Facet::ServiceError.new(
              422,
              "#{source_label}: the name is held by a " \
              "hand-authored template (no source lineage); detach, rename, or delete it first.",
            )
          end

          if stored_package != package
            return Facet::ServiceError.new(
              422,
              "#{source_label}: the name is held by package " \
              "'#{stored_package}', but this bundle's lineage is '#{package}' — a human decides.",
            )
          end

          nil
        end

        # ── Helpers — DB lookups ─────────────────────────────────────────

        private def self.fetch_existing_doctype(db : DB::Connection, qualified : String) : JSON::Any?
          db.query_one?(
            "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1 AND deleted_at IS NULL",
            qualified,
            as: JSON::Any,
          )
        end

        # True when a non-deleted document with `doc_id` already lives on
        # the target under the qualified doctype. Idempotency guard for the
        # document creation phase.
        private def self.document_exists?(
          db : DB::Connection,
          target_qualified : String,
          doc_id : String,
        ) : Bool
          domain_segment, doctype_segment = Util::QualifiedRef.split_doctype(target_qualified)
          Util::Projections.exists?(db, domain_segment, doctype_segment, doc_id)
        end

        # Returns the live DocumentView rows of a doctype as reconciler
        # input: one `{id, kind, content}` per row. A row without a kind
        # keeps `nil` — the reconciler treats it as never matching a
        # desired kind.
        private def self.fetch_live_document_views(
          db : DB::Connection,
          qualified : String,
        ) : Array(ViewReconciler::Live)
          db.query_all(
            <<-SQL,
              SELECT id, content->>'kind', content FROM projections
              WHERE domain = 'core' AND doc_type = 'DocumentView'
                AND meta->>'parent_id' = $1
                AND deleted_at IS NULL
              ORDER BY id ASC
            SQL
            qualified,
          ) do |rs|
            id = rs.read(String)
            kind = rs.read(String?)
            content = rs.read(JSON::Any)
            ViewReconciler::Live.new(id, kind, content)
          end
        end

        # Returns a `name → id` map for the **general** CollectionViews
        # of a doctype. Matches the export's general-view predicate so
        # import never touches personal views.
        private def self.fetch_general_collection_views(
          db : DB::Connection,
          qualified : String,
        ) : Hash(String, String)
          rows = db.query_all(
            <<-SQL,
              SELECT id, content->>'name' FROM projections
              WHERE domain = 'core' AND doc_type = 'CollectionView'
                AND meta->>'parent_id' = $1
                AND deleted_at IS NULL
                AND (content->>'owner_id' IS NULL
                     OR content->>'owner_id' = ''
                     OR content->>'owner_id' = 'null')
            SQL
            qualified,
          ) do |rs|
            {rs.read(String), rs.read(String?) || ""}
          end
          map = {} of String => String
          rows.each do |(id, name)|
            map[name] = id unless name.empty?
          end
          map
        end

        private def self.fetch_view_content(
          db : DB::Connection,
          doc_type : String,
          id : String,
        ) : JSON::Any?
          db.query_one?(
            "SELECT content FROM projections WHERE domain = 'core' AND doc_type = $1 AND id = $2 AND deleted_at IS NULL",
            doc_type, id,
            as: JSON::Any,
          )
        end

        # ── Helpers — parsing ────────────────────────────────────────

        # Which artifact a definition parse failure names. A bundle grammar
        # error points the operator at the bundle file; a stored-definition
        # failure points at the database row. Public: the bulk documents
        # path parses the same bundled definitions for its composition
        # gate.
        enum DefinitionSource
          Bundle
          Stored
        end

        def self.parse_definition(
          content : JSON::Any,
          label : String,
          source : DefinitionSource,
        ) : Doctype::DoctypeDefinition
          Doctype::DoctypeDefinition.from_json(content.to_json)
        rescue ex : JSON::ParseException
          artifact = source.stored? ? "stored doctype definition is corrupt" : "bundle doctype definition is invalid"
          raise ImportError.new(422, "#{label}: #{artifact}: #{ex.message}")
        end

        private def self.bundle_domain_draft?(bundle : Archive::Bundle) : Bool
          content = bundle.domain.content
          h = content.as_h?
          return false unless h
          d = h["draft"]?
          return false unless d
          d.raw == true
        end

        # Local exception type used to abort the import with a specific
        # `ServiceError`. Raised inside the transaction so the savepoint
        # rolls back the partial writes; recaught by the caller via
        # `case ... in ImportError`.
        class ImportError < ::Exception
          getter status : Int32
          getter error_message : String
          getter details : Array(Facet::ValidationError)?

          def initialize(@status : Int32, @error_message : String, @details : Array(Facet::ValidationError)? = nil)
            super(@error_message)
          end

          def to_service_error : Facet::ServiceError
            Facet::ServiceError.new(@status, @error_message, @details)
          end
        end
      end
    end
  end
end
