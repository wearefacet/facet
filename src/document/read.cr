# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "pg"
require "opentelemetry"
require "../error"
require "../doctype/doctype_definition"
require "../doctype/validation"
require "../doctype/derived_operators"
require "../mutation/client"
require "../iam/helpers"
require "./migrate"
require "./display_name"
require "../rbac"

module Facet
  module Document
    # Service for reading a single document by its ID.
    #
    # Automatically performs lazy schema migration when the document's
    # stored schema_version is lower than the doctype definition's
    # current schema_version.
    module Read
      # Bounded attempts to authorize a projection whose state can change
      # between the fetch and the gate.
      MAX_AUTHORIZATION_ATTEMPTS = 3

      record Result,
        projection : Mutation::Client::Projection,
        migrated : Bool,
        # The doctype definition row's `state` — the second half of the
        # single-document ETag validator (`HTTP::Caching.document_tag`).
        # A derived-column back-fill touches the definition row, which
        # rotates this component and revalidates every cached document
        # GET of the doctype.
        definition_state : String?

      # Tag returned from inside the migration transaction when the migrated
      # row fails the authorization check. The tag commits the migration. The
      # caller writes the denial audit and returns 404 after the transaction
      # closes.
      private record ReadDenied

      # Reads a document, applying lazy migration if needed.
      #
      # Requires an `auth_context` for RBAC authorization. On denied access
      # returns 404 (non-disclosing). Applies field-level read mask.
      # Returns `Result` on success, `Error` on failure.
      def self.call(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
        skip_authorization : Bool = false,
        authorize_path : Array(String)? = nil,
        authorize_root_id : String? = nil,
      ) : Result | Facet::ServiceError
        Facet::Telemetry.trace "document.read" do |span|
          span["domain"] = domain
          span["doc_type"] = doc_type
          span["doc_id"] = doc_id

          # 0. The class gate runs before any target row read. Row authorization
          # follows the projection fetch so its target state is the state used
          # for the response. `skip_authorization` is set by callers that have
          # already enforced an equivalent gate at a higher layer. Field-level
          # read masking (`visible_tags`) is NOT skipped.
          if err = authorize_read_class(db, domain, doc_type, auth_context, skip_authorization, authorize_path, authorize_root_id)
            return Telemetry.record_error(span, err)
          end

          # 1. Fetch the doctype definition
          doctype_id = "#{domain}.#{doc_type}"
          definition = Doctype::DefinitionStore.fetch!(db, doctype_id)
          if definition.is_a?(Facet::ServiceError)
            if err = authorize_read_row(db, domain, doc_type, doc_id, auth_context, skip_authorization, authorize_path, authorize_root_id)
              return Telemetry.record_error(span, err)
            end
            return Telemetry.record_error(span, definition)
          end

          # 1a. Read the definition row's `state` before the projection. The
          # ETag pairs the projection `state` with this value; reading it
          # first means an overlapping reproject (which touches the
          # definition row but leaves the document `state` unchanged) can
          # never label old content with the new validator — the later GET
          # then sees a different ETag and revalidates instead of a stale
          # 304.
          definition_state = Doctype::DefinitionStore.fetch_state(db, doctype_id)

          # 2. Fetch the projection and authorize the exact target state read.
          proj = fetch_and_authorize_projection(
            db, domain, doc_type, doc_id, auth_context, skip_authorization, authorize_path, authorize_root_id
          )
          if proj.is_a?(Facet::ServiceError)
            return Telemetry.record_error(span, proj)
          end

          # 3. Check if document is deleted
          if deleted_at = proj.deleted_at
            return Telemetry.record_error(span, tombstone_error(
              db, doc_id, deleted_at, proj, definition.as(Doctype::DoctypeDefinition), auth_context
            ))
          end

          # 4+5. Run lazy migration (with the pre-flight re-check) when the
          # projection's schema_version lags the definition. The migration
          # block escalates as one unit: the row lock, the migration write,
          # and the follow-up read of the migrated row all run on a nested
          # rw connection (the read-only scope must never write). The transaction
          # holds the row lock until the snapshot write commits, so a concurrent
          # update or delete applies after the migration. A current document never
          # escalates — the check is an in-memory comparison.
          if Document::Migrate.migration_needed?(proj, definition)
            result = Database.with_db(:read_write) do |rw_db|
              migrated = Database.with_transaction(rw_db, ignore_if_set: true) do |txn|
                migrate_read(txn, span, domain, doc_type, doc_id, definition, proj, auth_context, definition_state, skip_authorization, authorize_path, authorize_root_id)
              end
              if migrated.is_a?(ReadDenied)
                # The transaction has committed the migration. Write the denial
                # audit on the pinned connection so the commit stays intact.
                err = read_denial(rw_db, domain, doc_type, doc_id, auth_context)
                Telemetry.record_error(span, err)
              elsif migrated.is_a?(Facet::ServiceError)
                Telemetry.record_error(span, migrated)
              else
                migrated
              end
            end
            result
          else
            result = build_read_result(proj, definition.as(Doctype::DoctypeDefinition), auth_context, false, definition_state)
            span["migrated"] = result.migrated
            result
          end
        end
      end

      # Re-fetches the projection under a row lock (another fiber may have
      # migrated it already), rejects tombstones, and re-checks row
      # authorization on the current row. Returns the fresh projection or the
      # error to surface.
      private def self.refetch_after_migration_lock(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        definition : Doctype::DoctypeDefinition,
        auth_context : RBAC::AuthContext,
        skip_authorization : Bool,
        authorize_path : Array(String)? = nil,
        authorize_root_id : String? = nil,
      ) : Mutation::Client::Projection | Facet::ServiceError
        db.exec("SELECT id FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 FOR UPDATE", domain, doc_type, doc_id)
        proj = fetch_projection(db, domain, doc_type, doc_id)
        return proj if proj.is_a?(Facet::ServiceError)
        unless skip_authorization
          unless authorized_row?(
                   db, domain, doc_type, doc_id, auth_context, authorize_path, authorize_root_id,
                   include_deleted: !proj.deleted_at.nil?, expected_state: proj.state
                 )
            return Facet::ServiceError.new(404, "Document #{doc_id} not found")
          end
        end
        if deleted_at = proj.deleted_at
          return tombstone_error(db, doc_id, deleted_at, proj, definition, auth_context)
        end
        proj
      end

      # Runs lazy migration for a read whose schema_version lags the
      # definition: re-checks the migration-blocked marker under the row
      # lock, then either serves stale data or replays the migrations.
      private def self.migrate_read(
        db : DB::Connection,
        span,
        domain : String,
        doc_type : String,
        doc_id : String,
        definition : Doctype::DoctypeDefinition,
        proj : Mutation::Client::Projection,
        auth_context : RBAC::AuthContext,
        definition_state : String?,
        skip_authorization : Bool,
        authorize_path : Array(String)? = nil,
        authorize_root_id : String? = nil,
      ) : Result | Facet::ServiceError | ReadDenied
        if Document::Migrate.migration_blocked?(proj)
          span["migration_blocked"] = true
        else
          proj = refetch_after_migration_lock(db, domain, doc_type, doc_id, definition, auth_context, skip_authorization, authorize_path, authorize_root_id)
          return proj if proj.is_a?(Facet::ServiceError)
        end

        if Document::Migrate.migration_blocked?(proj)
          # Previously blocked — serve stale data
          result = build_read_result(proj, definition, auth_context, false, definition_state)
          span["migrated"] = result.migrated
          return result
        end

        migrate_result = Document::Migrate.call(db, definition, proj)
        case migrate_result
        in Document::Migrate::Result
          migrated = migrate_result.projection
          unless skip_authorization
            unless authorized_row?(
                     db, domain, doc_type, doc_id, auth_context, authorize_path, authorize_root_id,
                     include_deleted: !migrated.deleted_at.nil?, expected_state: migrated.state
                   )
              # Return the tag so the transaction commits the migration. The
              # caller answers 404 after the commit.
              return ReadDenied.new
            end
          end
          result = build_read_result(migrated, definition, auth_context, !migrate_result.migration_ids.empty?, definition_state)
          span["migrated"] = result.migrated
          result
        in Facet::ServiceError
          # Mark the document so we don't retry on every read
          marked_proj = Document::Migrate.write_migration_error_marker(db, definition, proj, migrate_result.message, migrate_result.details)
          result = build_read_result(marked_proj, definition, auth_context, false, definition_state)
          span["migration_blocked"] = true
          span["migrated"] = false
          result
        end
      end

      # Checks relation and scope with the target state supplied by the caller.
      # Only a deleted target relaxes the live-row predicate for itself and its
      # ancestors; a live target always requires a live ancestor chain.
      private def self.authorized_row?(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
        authorize_path : Array(String)? = nil,
        authorize_root_id : String? = nil,
        *,
        include_deleted : Bool = false,
        expected_state : String? = nil,
      ) : Bool
        RBAC::ReadEnforcer.authorized?(
          db, domain, doc_type, doc_id, auth_context, authorize_path, authorize_root_id,
          include_deleted: include_deleted, expected_state: expected_state
        )
      end

      # Step-0 class read gate. A class denial answers 403 before any target
      # row is read. `skip_authorization` bypasses callers that already
      # enforced an equivalent gate at a higher layer.
      private def self.authorize_read_class(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        auth_context : RBAC::AuthContext,
        skip_authorization : Bool,
        authorize_path : Array(String)? = nil,
        authorize_root_id : String? = nil,
      ) : Facet::ServiceError?
        return nil if skip_authorization

        if RBAC::ReadEnforcer.read_denied?(domain, doc_type, auth_context, authorize_path, authorize_root_id)
          IAM::Helpers.write_layer1_denial(db, auth_context, "read", domain, authorize_path || [doc_type])
          return Facet::ServiceError.new(403, "Forbidden")
        end
        nil
      end

      # Fetches the projection and authorizes the exact fetched state. A
      # concurrent update can move the row into scope between the fetch and the
      # gate, so a failed gate refetches the state and retries while the state
      # moves. Only a stable denial writes one audit event and answers 404.
      private def self.fetch_and_authorize_projection(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
        skip_authorization : Bool,
        authorize_path : Array(String)? = nil,
        authorize_root_id : String? = nil,
      ) : Mutation::Client::Projection | Facet::ServiceError
        proj = fetch_projection(db, domain, doc_type, doc_id)
        if proj.is_a?(Facet::ServiceError)
          if err = authorize_read_row(db, domain, doc_type, doc_id, auth_context, skip_authorization, authorize_path, authorize_root_id)
            return err
          end
          return proj
        end
        return proj if skip_authorization

        attempt = 0
        loop do
          attempt += 1
          if authorized_row?(
               db, domain, doc_type, doc_id, auth_context, authorize_path, authorize_root_id,
               include_deleted: !proj.deleted_at.nil?, expected_state: proj.state
             )
            return proj
          end
          break if attempt >= MAX_AUTHORIZATION_ATTEMPTS

          refetched = fetch_projection(db, domain, doc_type, doc_id)
          if refetched.is_a?(Facet::ServiceError)
            break
          end
          break if refetched.state == proj.state
          proj = refetched
        end

        read_denial(db, domain, doc_type, doc_id, auth_context)
      end

      # Step-2 row gate. The projection is the same row used for the response;
      # a missing projection uses the live-row check and keeps the usual audit.
      private def self.authorize_read_row(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
        skip_authorization : Bool,
        authorize_path : Array(String)? = nil,
        authorize_root_id : String? = nil,
        projection : Mutation::Client::Projection? = nil,
      ) : Facet::ServiceError?
        return nil if skip_authorization

        include_deleted = !projection.try(&.deleted_at).nil?
        expected_state = projection.try(&.state)
        return nil if authorized_row?(
                        db, domain, doc_type, doc_id, auth_context, authorize_path, authorize_root_id,
                        include_deleted: include_deleted, expected_state: expected_state
                      )

        read_denial(db, domain, doc_type, doc_id, auth_context)
      end

      # Writes the single-document read denial audit and returns the
      # non-disclosing 404 response.
      private def self.read_denial(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError
        # An app-scoped denial is audited with app attribution. Ordinary
        # browser-session denials do not write this event.
        IAM::Helpers.write_layer1_denial(db, auth_context, "read", domain, [doc_type])
        Facet::ServiceError.new(404, "Document #{doc_id} not found")
      end

      # Builds a Read::Result with field-level read mask applied. The
      # definition state is read by the caller before the projection (see
      # `call` step 1a) so the ETag never pairs old content with a new
      # validator.
      private def self.build_read_result(
        projection : Mutation::Client::Projection,
        definition : Doctype::DoctypeDefinition,
        auth_context : RBAC::AuthContext,
        migrated : Bool,
        definition_state : String?,
      ) : Result
        masked_content = RBAC::ReadEnforcer.mask_content(projection.content, auth_context, definition)
        masked_projection = projection.with_content(masked_content)
        Result.new(projection: masked_projection, migrated: migrated, definition_state: definition_state)
      end

      # Fetches a projection by domain/doc_type/id, rescuing a missing row
      # to a `404` `ServiceError` with the bare doc id in the message.
      private def self.fetch_projection(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : Mutation::Client::Projection | Facet::ServiceError
        Mutation::Client.fetch_projection_or_404(db, domain, doc_type, doc_id, "Document #{doc_id} not found")
      end

      # Builds the tombstone error for a deleted document. The `410` body
      # carries the surviving label and deletion timestamp so clients (e.g.
      # the QuickView drawer) can render a "this has been deleted" state
      # without the content. Content is never included.
      private def self.tombstone_error(
        db : DB::Connection,
        doc_id : String,
        deleted_at : Time,
        projection : Mutation::Client::Projection,
        definition : Doctype::DoctypeDefinition,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError
        display_name = tombstone_label(db, projection, definition, auth_context)
        meta = {"deleted_at" => deleted_at.to_rfc3339} of String => String
        if (label = display_name) && !label.empty?
          meta["display_name"] = label
        end
        Facet::ServiceError.new(410, "Document #{doc_id} was deleted", nil, meta)
      end

      # The stored label is shown only when the current definition does not
      # hide its inputs AND those inputs can be verified from retained
      # content. A label computed under an older template, or kept after the
      # payload was pruned, is withheld from callers with restricted field
      # visibility.
      private def self.tombstone_label(
        db : DB::Connection,
        projection : Mutation::Client::Projection,
        definition : Doctype::DoctypeDefinition,
        auth_context : RBAC::AuthContext,
      ) : String?
        label = projection.display_name
        return nil if label.nil? || label.empty?

        visible_tags = RBAC::FieldVisibility.visible_tags_for(auth_context, definition)
        return label if visible_tags.nil? || visible_tags.includes?(RBAC::VisibleTags::WILDCARD_TAG)
        return nil if Doctype::Validation.shared_column_leaks(definition, visible_tags)[:display_name]
        return nil unless label_matches_content?(db, definition, projection.content, label)
        label
      end

      # True when the stored label is exactly what the current template renders
      # from the retained content. A pruned payload or a changed template fails
      # the check and hides the label.
      private def self.label_matches_content?(
        db : DB::Connection,
        definition : Doctype::DoctypeDefinition,
        content : JSON::Any,
        label : String,
      ) : Bool
        resolver = DisplayName::DatabaseReferenceResolver.new(db)
        DisplayName.compute(definition, content, resolver) == label
      rescue
        false
      end
    end
  end
end
