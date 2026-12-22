# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "pg"
require "json"
require "../util/projections"
require "../index"
require "../database"
require "../document/row_access"

module Facet
  module Domain
    # Fail-closed teardown of a draft domain.
    #
    # Soft-deletes a draft domain's doctype definitions, its `core.Domain`
    # document, its view rows, and all of its `projections` rows by setting
    # `deleted_at`. Used by `Domain::Publish` to dispose of the draft after
    # structure has been copied into the target.
    #
    # ## Mechanism and policy
    #
    # `Scratch` owns the **mechanism** — two disposal scopes:
    #
    # - `dispose_definitions!` — the definition surface only: `core.DocType`
    #   rows, the `core.Domain` row, the domain's view rows
    #   (`core.DocumentView` and **general** `core.CollectionView`, keyed by
    #   `meta.parent_id`), its `core.DomainEditor` rows (keyed by content
    #   domain), and its `doctype_indexes` rows. Data rows,
    #   personal (owner-bound) collection views, and artifact provenance
    #   are left untouched.
    # - `dispose!` — everything above, plus the domain's data rows
    #   (`projections WHERE domain = …`), its personal collection views,
    #   and its artifact provenance.
    #
    # The **policy** lives with the caller: `drop` is the publish path's
    # entry point and stays fail-closed (draft-only); the dev domain
    # watcher (`Facet::Dev::DomainWatcher`) owns the dev-mode policy and
    # is the only other caller.
    #
    # ## Fail-closed
    #
    # Refuses to run unless the named domain has `draft = true` on its
    # `core.Domain` projection row. This is the safety net behind the
    # state-machine guard: the publish path can only ever reach a draft
    # (the draft flag is set at create time and rejected in any document
    # update diff), and this drop is the only operation that soft-deletes
    # draft data wholesale. Soft-deleting a non-draft domain would be
    # catastrophic, so the guard is enforced here rather than relied on at
    # call sites.
    #
    # ## What is disposed
    #
    # The `mutations` table (append-only event log) is **never touched** —
    # the draft's history stays in the log for audit purposes. Only
    # `projections` (a materialised view) and `doctype_indexes` (index
    # tracking) are modified.
    #
    # Projections are soft-deleted (tombstoned via `deleted_at`), matching
    # the normal `Document::Delete` behaviour: all consumers already filter
    # `deleted_at IS NULL`, so the draft's documents disappear from every
    # query surface without breaking the append-only contract.
    #
    # - `doctype_indexes` rows for the domain (hard-deleted — orphan-free
    #   cleanup of index tracking rows).
    # - View rows under `domain = 'core'` — `core.DocumentView` and
    #   **general** `core.CollectionView` rows whose parent doctype belongs
    #   to the domain (the parent link is `meta.parent_id =
    #   '{domain}.{Doctype}'`, so the leading segment picks the domain).
    #   Views are definition surface and must die with the draft; a rebuild
    #   creates fresh rows, so stale live rows would pile up as duplicate
    #   views per kind. Personal collection views are user data — the
    #   definitions scope keeps them, the full scope tombstones them.
    # - `projections` rows where `domain = $1` — the draft's own documents.
    # - `projections` rows under `domain = 'core'` keyed by
    #   `content->>'domain' = $1` — the draft's `core.DocType` definition
    #   rows (stored under core, keyed by their content domain field).
    # - `projections` row for the draft's own `core.Domain` document.
    module Scratch
      class Error < ::Exception
      end

      # Soft-deletes everything owned by the draft `domain`. Raises
      # `Scratch::Error` if `domain` is not a draft, so a misuse cannot
      # silently destroy live data.
      def self.drop(db : DB::Connection, domain : String) : Nil
        # Treats a missing row, a missing field, or any non-`true` value
        # as "not a draft" — fail-closed.
        unless Util::Projections.draft_domain?(db, domain)
          raise Error.new(
            "Domain '#{domain}' is not a draft — refusing to drop. " \
            "Scratch.drop is only callable on draft domains."
          )
        end

        dispose!(db, domain)
      end

      # Full-scope disposal: the definition surface (see
      # `dispose_definitions!`) plus the domain's data rows, its personal
      # (owner-bound) collection views, and its artifact provenance.
      #
      # No guard lives here — the caller owns the policy. `drop` enforces
      # the draft-only rule for publish; the dev domain watcher enforces
      # the dev-mode rule for managed domains.
      def self.dispose!(db : DB::Connection, domain : String, *, locked : Bool = false) : Nil
        Database.with_transaction(db, ignore_if_set: true) do |txn|
          lock_disposal_surface!(txn, domain, full: true) unless locked
          tombstone_definitions(txn, domain)

          # Personal (owner-bound) CollectionView rows are user data — kept
          # by the definitions scope, disposed only in the full scope. The
          # general views were already tombstoned by `tombstone_definitions`;
          # the `deleted_at IS NULL` guard leaves them alone.
          txn.exec(
            <<-SQL,
              UPDATE projections
              SET deleted_at = now(),
                  meta = COALESCE(meta, '{}'::jsonb) || '{"payload_pruned": false}'::jsonb
              WHERE domain = 'core' AND doc_type = 'CollectionView'
                AND deleted_at IS NULL
                AND split_part(meta->>'parent_id', '.', 1) = $1
            SQL
            domain,
          )

          # Soft-delete the domain's own document data: any projection under
          # the domain string itself (e.g. documents of the domain's own
          # doctypes). The mutation log is left intact — the history stays
          # in the append-only log for audit.
          txn.exec(
            "UPDATE projections SET deleted_at = now(), " \
            "meta = COALESCE(meta, '{}'::jsonb) || '{\"payload_pruned\": false}'::jsonb " \
            "WHERE domain = $1 AND deleted_at IS NULL",
            domain,
          )

          # Clean artifact provenance for the domain. `artifact_owners` rows
          # are domain-scoped; deleting them cascades to `artifact_grants`
          # (FK `owner_id → artifact_owners` ON DELETE CASCADE).
          # `artifact_references` rows are domain-scoped too. The `artifacts`
          # rows themselves are left untouched — they fall out on the next
          # prune, whose eligibility is join-derived (see
          # `doc/backend/artifact.md` → Prune).
          txn.exec("DELETE FROM artifact_owners WHERE domain = $1", domain)
          txn.exec("DELETE FROM artifact_references WHERE domain = $1", domain)
        end
      end

      # Locks every row teardown will write in one root-first order. Runs
      # while definitions are still live, so every chain can be read and
      # locked before any tombstone changes the surface. `full` adds the
      # domain data rows and personal collection views through the bounded
      # data-row pass, so a large draft never materializes all keys.
      def self.lock_disposal_surface!(db : DB::Connection, domain : String, *, full : Bool) : Nil
        keys = definition_surface_keys(db, domain, full: full)
        if full
          Document::RowAccess.lock_disposal_rows(db, domain, keys.to_a)
        else
          locked = Document::RowAccess.lock_chains(db, keys.to_a)
          raise Error.new(locked.message) if locked.is_a?(Facet::ServiceError)
        end
      end

      private def self.definition_surface_keys(
        db : DB::Connection,
        domain : String,
        *,
        full : Bool,
      ) : Set(Tuple(String, String, String))
        keys = Set(Tuple(String, String, String)).new
        keys << {"core", "Domain", domain}

        db.query_all(
          "SELECT id FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
          "AND content->>'domain' = $1",
          domain, as: String
        ).each { |id| keys << {"core", "DocType", id} }

        view_scope = if full
                       ""
                     else
                       " AND (doc_type = 'DocumentView' OR content->>'owner_id' IS NULL " \
                       "OR content->>'owner_id' = '' OR content->>'owner_id' = 'null')"
                     end
        add_projection_keys(
          db, keys,
          "SELECT domain, doc_type, id FROM projections " \
          "WHERE domain = 'core' AND doc_type IN ('DocumentView', 'CollectionView') " \
          "AND deleted_at IS NULL AND split_part(meta->>'parent_id', '.', 1) = $1#{view_scope}",
          domain,
        )
        add_projection_keys(
          db, keys,
          "SELECT domain, doc_type, id FROM projections " \
          "WHERE domain = 'core' AND doc_type = 'DomainEditor' " \
          "AND content->>'domain' = $1 AND deleted_at IS NULL",
          domain,
        )
        keys
      end

      private def self.add_projection_keys(
        db : DB::Connection,
        keys : Set(Tuple(String, String, String)),
        sql : String,
        domain : String,
      ) : Nil
        db.query_all(sql, domain, as: {String, String, String}).each do |row|
          keys << {row[0], row[1], row[2]}
        end
      end

      # Definitions-only disposal: the definition surface of `domain`,
      # with no data touched. Data rows, personal (owner-bound) collection
      # views, and artifact provenance survive.
      def self.dispose_definitions!(db : DB::Connection, domain : String) : Nil
        Database.with_transaction(db, ignore_if_set: true) do |txn|
          lock_disposal_surface!(txn, domain, full: false)
          tombstone_definitions(txn, domain)
        end
      end

      # Writes the definition-surface tombstones after the caller has locked
      # the domain, its DocType rows, its views, and its DomainEditor rows.
      private def self.tombstone_definitions(db : DB::Connection, domain : String) : Nil
        # 1. Claim the domain's index tracking rows and defer the physical
        #    DDL until after commit. The managed indexes are partial indexes
        #    on the shared `projections` table, so the tracking rows alone
        #    are not enough. The drops wait for commit so the Domain and
        #    DocType locks are released before `DROP INDEX` takes its lock
        #    on `projections`. A failed drop keeps its tracking row in error
        #    status for a later retry.
        claimed = Index::Manager.claim_domain_disposal(db, domain)
        unless claimed.empty?
          Database.after_commit(db) do
            Index::Manager.dispose_claimed_indexes(db, claimed, concurrent: false)
          end
        end

        # 2. Soft-delete the domain's view rows: `core.DocumentView` and
        #    **general** `core.CollectionView` (owner_id absent) whose
        #    parent doctype belongs to the domain. The parent link is
        #    `meta.parent_id = '{domain}.{Doctype}'`, so the leading
        #    segment of `parent_id` picks the domain. The owner_id
        #    predicate mirrors the `$null` named-scope
        #    (`where: { owner_id: '$null' }`) and tolerates JSON null and
        #    a text-empty string (same shape as the export predicate).
        #    Personal collection views are user data and survive this
        #    scope.
        db.exec(
          <<-SQL,
            UPDATE projections
            SET deleted_at = now(),
                meta = COALESCE(meta, '{}'::jsonb) || '{"payload_pruned": false}'::jsonb
            WHERE domain = 'core'
              AND doc_type IN ('DocumentView', 'CollectionView')
              AND deleted_at IS NULL
              AND split_part(meta->>'parent_id', '.', 1) = $1
              AND (
                doc_type = 'DocumentView'
                OR content->>'owner_id' IS NULL
                OR content->>'owner_id' = ''
                OR content->>'owner_id' = 'null'
              )
          SQL
          domain,
        )

        # 3. Soft-delete the domain's `core.DocType` definition rows (they
        #    live under domain = 'core', keyed by their content domain
        #    field).
        db.exec(
          <<-SQL,
            UPDATE projections
            SET deleted_at = now(),
                meta = COALESCE(meta, '{}'::jsonb) || '{"payload_pruned": false}'::jsonb
            WHERE domain = 'core' AND doc_type = 'DocType'
              AND content->>'domain' = $1
              AND deleted_at IS NULL
          SQL
          domain,
        )

        # 4. Soft-delete the `core.Domain` document itself.
        db.exec(
          <<-SQL,
            UPDATE projections
            SET deleted_at = now(),
                meta = COALESCE(meta, '{}'::jsonb) || '{"payload_pruned": false}'::jsonb
            WHERE domain = 'core' AND doc_type = 'Domain' AND id = $1
              AND deleted_at IS NULL
          SQL
          domain,
        )

        # 5. Soft-delete the domain-editor rows pointing at the domain, so
        #    no grant ever references a dead slug. Covers publish-drop, draft
        #    discard, and `Domain::Drop` of a live domain — all three
        #    funnel through `dispose!` → `tombstone_definitions`. The rows
        #    live under domain 'core' keyed by their content domain field,
        #    like the DocType definitions above — the data-row sweep does
        #    not reach them.
        db.exec(
          <<-SQL,
            UPDATE projections
            SET deleted_at = now(),
                meta = COALESCE(meta, '{}'::jsonb) || '{"payload_pruned": false}'::jsonb
            WHERE domain = 'core' AND doc_type = 'DomainEditor'
              AND content->>'domain' = $1
              AND deleted_at IS NULL
          SQL
          domain,
        )
      end
    end
  end
end
