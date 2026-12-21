# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "pg"
require "../database"
require "../error"
require "../iam/helpers"
require "../rbac"
require "../rbac/metadata_gate"
require "../doctype/definition_store"
require "../doctype/doctype_definition"

module Facet
  module Document
    # Shared composition resolver for child creates, compound creates, and
    # cascade deletes.
    #
    # The resolver owns the complete `member_of` chain: it resolves every
    # ancestor doctype, verifies each actual `meta->>'parent_id'` link on the
    # parent rows, requires a live parent chain, checks ancestor read access
    # and row scope, checks the create/delete grant at every level, and
    # applies the app-grant ceiling at every level. Creates lock the parent
    # rows root-first in one consistent order.
    #
    # Structural metadata (`core.DocType`, `core.Domain`) and the
    # definition-plane children of `core.DocType` keep the existing metadata
    # gate carve-outs and do not require document-plane ancestor grants.
    module RelationResolver
      MAX_CHAIN_DEPTH = 8

      # One expected parent row in the composition chain, ordered root-first.
      record ParentRef, doc_type : String, id : String

      # Structured access request shared by every child-create transport.
      record Request,
        domain : String,
        doc_type : String,
        parent_id : String,
        auth_context : RBAC::AuthContext,
        authorize_path : Array(String)? = nil,
        expected_parents : Array(ParentRef)? = nil,
        skip_authorization : Bool = false

      # Resolved create composition. `authorize_path` is the composition path
      # for a document-plane child, or the caller path preserved for metadata
      # carve-outs.
      record Composition,
        domain : String,
        doc_type : String,
        parent_refs : Array(ParentRef),
        authorize_path : Array(String)?,
        metadata_exempt : Bool

      # Resolved existing row composition. `path` runs from the aggregate root
      # (or the metadata carve-out root) through the target row.
      record ExistingComposition,
        domain : String,
        doc_type : String,
        refs : Array(ParentRef),
        path : Array(String),
        metadata_exempt : Bool

      # Resolves and authorizes a child create.
      #
      # The caller holds a transaction. Every parent row is locked FOR UPDATE
      # root-first before authorization, so the links cannot change and the
      # lock stays held until commit.
      def self.resolve_create(
        db : DB::Connection,
        definition : Doctype::DoctypeDefinition,
        request : Request,
      ) : Composition | Facet::ServiceError
        domain = request.domain
        doc_type = request.doc_type

        if structural_metadata?(domain, doc_type)
          return authorize_metadata_create(db, domain, doc_type, request)
        end

        if definition_child?(domain, doc_type, definition.member_of)
          return resolve_definition_child_create(db, domain, doc_type, request)
        end

        refs = resolve_create_refs(db, domain, definition, request)
        return refs if refs.is_a?(Facet::ServiceError)

        locked = lock_parent_refs(db, domain, refs)
        return locked if locked.is_a?(Facet::ServiceError)

        path = refs.map(&.doc_type) + [doc_type]

        unless request.skip_authorization
          auth_error = authorize_create_access(db, domain, doc_type, refs, path, request.auth_context)
          return auth_error if auth_error
        end

        Composition.new(
          domain: domain,
          doc_type: doc_type,
          parent_refs: refs,
          authorize_path: path,
          metadata_exempt: false,
        )
      end

      # Authorizes read access to a freshly inserted compound parent before
      # its children are created. The parent row and every ancestor must be
      # live, linked, and readable in the caller's row scope.
      def self.authorize_parent_read(
        db : DB::Connection,
        domain : String,
        parent_doctype : String,
        parent_id : String,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        composition = existing_composition(db, domain, parent_doctype, parent_id)
        if composition.is_a?(Facet::ServiceError)
          return parent_unavailable(domain, parent_doctype, parent_id)
        end

        return nil if composition.metadata_exempt

        authorize_read_refs(db, domain, composition.refs, auth_context)
      end

      # Authorizes a cascade-deleted owned child with the same composition
      # model as a direct nested delete: verify the complete live parent chain,
      # apply the per-level app ceiling and delete grant, then evaluate the
      # row scope (which includes ancestor read and scope).
      def self.authorize_delete_composition(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        composition = existing_composition(db, domain, doc_type, doc_id)
        return composition if composition.is_a?(Facet::ServiceError)

        path = composition.path

        unless composition.metadata_exempt
          path.each do |level|
            unless auth_context.app_grant_permits?("delete", domain, [level])
              return forbidden(db, auth_context, "delete", domain, path)
            end
          end
        end

        if RBAC::WriteEnforcer.action_denied?("delete", domain, doc_type, auth_context, path)
          return forbidden(db, auth_context, "delete", domain, path)
        end

        unless RBAC::WriteEnforcer.authorize_delete(db, domain, doc_type, doc_id, auth_context, path)
          IAM::Helpers.write_layer1_denial(db, auth_context, "delete", domain, path)
          return Facet::ServiceError.new(404, "Document #{doc_id} not found")
        end

        nil
      end

      # Resolves the complete live composition of an existing row and verifies
      # every actual `meta->>'parent_id'` link. Read-only: the caller owns any
      # needed row locks.
      def self.existing_composition(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : ExistingComposition | Facet::ServiceError
        definition = Doctype::DefinitionStore.fetch(db, "#{domain}.#{doc_type}")
        return unknown_doctype(domain, doc_type) if definition.nil?
        return existing_structural_composition(db, domain, doc_type, doc_id) if structural_metadata?(domain, doc_type)
        if definition_child?(domain, doc_type, definition.member_of)
          return existing_definition_child_composition(db, domain, doc_type, doc_id)
        end

        ancestors = ancestor_doctypes(db, domain, definition)
        found, parent_id = fetch_row_parent(db, domain, doc_type, doc_id)
        return document_not_found(domain, doc_type, doc_id) unless found

        if ancestors.empty?
          return single_existing_composition(domain, doc_type, doc_id, metadata_exempt: false)
        end
        return document_not_found(domain, doc_type, doc_id) if parent_id.nil? || parent_id.empty?

        refs = build_existing_refs(db, domain, ancestors, parent_id, doc_type, doc_id)
        return refs if refs.is_a?(Facet::ServiceError)

        ExistingComposition.new(
          domain: domain,
          doc_type: doc_type,
          refs: refs,
          path: refs.map(&.doc_type),
          metadata_exempt: false,
        )
      end

      private def self.single_existing_composition(
        domain : String,
        doc_type : String,
        doc_id : String,
        *,
        metadata_exempt : Bool,
      ) : ExistingComposition
        ExistingComposition.new(
          domain: domain,
          doc_type: doc_type,
          refs: [ParentRef.new(doc_type, doc_id)],
          path: [doc_type],
          metadata_exempt: metadata_exempt,
        )
      end

      private def self.existing_structural_composition(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : ExistingComposition | Facet::ServiceError
        found, _ = fetch_row_parent(db, domain, doc_type, doc_id)
        return document_not_found(domain, doc_type, doc_id) unless found
        single_existing_composition(domain, doc_type, doc_id, metadata_exempt: true)
      end

      private def self.existing_definition_child_composition(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : ExistingComposition | Facet::ServiceError
        found, parent_id = fetch_row_parent(db, domain, doc_type, doc_id)
        return document_not_found(domain, doc_type, doc_id) unless found
        return document_not_found(domain, doc_type, doc_id) if parent_id.nil? || parent_id.empty?

        parent_found, _ = fetch_row_parent(db, domain, "DocType", parent_id)
        return document_not_found(domain, doc_type, doc_id) unless parent_found

        ExistingComposition.new(
          domain: domain,
          doc_type: doc_type,
          refs: [ParentRef.new("DocType", parent_id), ParentRef.new(doc_type, doc_id)],
          path: ["DocType", doc_type],
          metadata_exempt: true,
        )
      end

      # Returns the ancestor doctypes of `definition` in root-first order
      # (root down to immediate parent). Returns an empty array for a root.
      def self.ancestor_doctypes(
        db : DB::Connection,
        domain : String,
        definition : Doctype::DoctypeDefinition,
      ) : Array(String)
        chain = [] of String
        current = definition.member_of
        depth = 0

        while current && depth < MAX_CHAIN_DEPTH
          chain.unshift(current)
          parent = Doctype::DefinitionStore.fetch(db, "#{domain}.#{current}")
          break if parent.nil?
          current = parent.member_of
          depth += 1
        end

        chain
      end

      def self.structural_metadata?(domain : String, doc_type : String) : Bool
        RBAC::MetadataGate.metadata_doctype?(domain, doc_type)
      end

      def self.definition_child?(domain : String, doc_type : String, member_of : String?) : Bool
        return false unless domain == "core" && member_of == "DocType"
        RBAC::MetadataGate::DEFINITION_CHILDREN.includes?(doc_type)
      end

      # True when a composition path targets a structural metadata doctype or
      # a definition-plane child of `core.DocType` — the routes that keep the
      # metadata-gate carve-outs instead of per-level document grants.
      def self.metadata_carveout_path?(domain : String, path : Array(String)) : Bool
        return false if path.empty?
        return true if structural_metadata?(domain, path.last)
        domain == "core" && path.size == 2 && path[0] == "DocType" &&
          RBAC::MetadataGate::DEFINITION_CHILDREN.includes?(path[1])
      end

      # ── Resolution internals ───────────────────────────────────────────

      private def self.authorize_metadata_create(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        request : Request,
      ) : Composition | Facet::ServiceError
        unless request.skip_authorization
          path = request.authorize_path
          unless RBAC::WriteEnforcer.authorize_create(db, domain, doc_type, request.auth_context, path)
            return forbidden(db, request.auth_context, "create", domain, path || [doc_type])
          end
        end

        Composition.new(
          domain: domain,
          doc_type: doc_type,
          parent_refs: [] of ParentRef,
          authorize_path: request.authorize_path,
          metadata_exempt: true,
        )
      end

      private def self.resolve_definition_child_create(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        request : Request,
      ) : Composition | Facet::ServiceError
        if expected = request.expected_parents
          if expected.size != 1 || expected.first.doc_type != "DocType" || expected.first.id != request.parent_id
            return parent_unavailable(domain, "DocType", request.parent_id)
          end
        end

        parent_refs = [] of ParentRef
        unless request.skip_authorization
          found, _ = fetch_row_parent(db, domain, "DocType", request.parent_id, lock: true)
          return parent_unavailable(domain, "DocType", request.parent_id) unless found
          parent_refs << ParentRef.new("DocType", request.parent_id)

          path = request.authorize_path
          unless RBAC::WriteEnforcer.authorize_create(db, domain, doc_type, request.auth_context, path)
            return forbidden(db, request.auth_context, "create", domain, path || [doc_type])
          end
        end

        Composition.new(
          domain: domain,
          doc_type: doc_type,
          parent_refs: parent_refs,
          authorize_path: request.authorize_path,
          metadata_exempt: true,
        )
      end

      private def self.resolve_create_refs(
        db : DB::Connection,
        domain : String,
        definition : Doctype::DoctypeDefinition,
        request : Request,
      ) : Array(ParentRef) | Facet::ServiceError
        parent_id = request.parent_id
        ancestors = ancestor_doctypes(db, domain, definition)

        if member_of = definition.member_of
          if expected = request.expected_parents
            return validate_expected_parents(domain, member_of, parent_id, ancestors, expected)
          end
          return parent_unavailable(domain, member_of, parent_id) if ancestors.empty?
          return build_create_refs(db, domain, ancestors, parent_id)
        end

        if expected = request.expected_parents
          if expected.empty? || expected.last.id != parent_id
            return parent_unavailable(domain, expected.last?.try(&.doc_type) || definition.doctype, parent_id)
          end
          return expected
        end

        parent_unavailable(domain, definition.doctype, parent_id)
      end

      private def self.validate_expected_parents(
        domain : String,
        member_of : String,
        parent_id : String,
        ancestors : Array(String),
        expected : Array(ParentRef),
      ) : Array(ParentRef) | Facet::ServiceError
        if expected.empty? || expected.last.doc_type != member_of || expected.last.id != parent_id
          return parent_unavailable(domain, member_of, parent_id)
        end
        unless expected.map(&.doc_type) == ancestors
          return parent_unavailable(domain, member_of, parent_id)
        end
        expected
      end

      private def self.build_create_refs(
        db : DB::Connection,
        domain : String,
        ancestors : Array(String),
        parent_id : String,
      ) : Array(ParentRef) | Facet::ServiceError
        ids = walk_ancestor_ids(db, domain, ancestors, parent_id)
        if ids.is_a?(Tuple(String, String))
          return parent_unavailable(domain, ids[0], ids[1])
        end
        ancestors.map_with_index { |ancestor_doctype, index| ParentRef.new(ancestor_doctype, ids[index]) }
      end

      # Walks the stored `meta->>'parent_id'` links from the given parent up
      # to the root ancestor. Returns the ancestor ids root-first, or the
      # `{doctype, id}` pair of the broken hop.
      private def self.walk_ancestor_ids(
        db : DB::Connection,
        domain : String,
        ancestors : Array(String),
        parent_id : String,
      ) : Array(String) | {String, String}
        ids = Array(String).new(ancestors.size, "")
        current_parent_id = parent_id

        (ancestors.size - 1).downto(0) do |level|
          ancestor_doctype = ancestors[level]
          found, ancestor_parent = fetch_row_parent(db, domain, ancestor_doctype, current_parent_id)
          return {ancestor_doctype, current_parent_id} unless found

          ids[level] = current_parent_id
          next if level == 0

          if ancestor_parent.nil? || ancestor_parent.empty?
            return {ancestors[level - 1], current_parent_id}
          end
          current_parent_id = ancestor_parent
        end

        ids
      end

      private def self.build_existing_refs(
        db : DB::Connection,
        domain : String,
        ancestors : Array(String),
        parent_id : String,
        doc_type : String,
        doc_id : String,
      ) : Array(ParentRef) | Facet::ServiceError
        ids = walk_ancestor_ids(db, domain, ancestors, parent_id)
        if ids.is_a?(Tuple(String, String))
          return document_not_found(domain, ids[0], ids[1])
        end

        refs = ancestors.map_with_index { |ancestor_doctype, index| ParentRef.new(ancestor_doctype, ids[index]) }
        refs << ParentRef.new(doc_type, doc_id)
        refs
      end

      private def self.lock_parent_refs(
        db : DB::Connection,
        domain : String,
        refs : Array(ParentRef),
      ) : Facet::ServiceError?
        refs.each_with_index do |ref, index|
          found, meta_parent = fetch_row_parent(db, domain, ref.doc_type, ref.id, lock: true)
          return parent_unavailable(domain, ref.doc_type, ref.id) unless found

          if index > 0
            expected_parent_id = refs[index - 1].id
            if meta_parent.nil? || meta_parent != expected_parent_id
              return parent_unavailable(domain, ref.doc_type, ref.id)
            end
          end
        end

        nil
      end

      private def self.authorize_create_access(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        refs : Array(ParentRef),
        path : Array(String),
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        if read_error = authorize_read_refs(db, domain, refs, auth_context)
          return read_error
        end

        path.each do |level|
          unless auth_context.app_grant_permits?("create", domain, [level])
            return forbidden(db, auth_context, "create", domain, path)
          end
        end

        unless RBAC::WriteEnforcer.authorize_create(db, domain, doc_type, auth_context, path)
          return forbidden(db, auth_context, "create", domain, path)
        end

        nil
      end

      # Requires per-level read access on every ancestor row: the app-grant
      # read ceiling, the class-level read grant, and the row scope.
      private def self.authorize_read_refs(
        db : DB::Connection,
        domain : String,
        refs : Array(ParentRef),
        auth_context : RBAC::AuthContext,
      ) : Facet::ServiceError?
        refs.each do |ref|
          unless auth_context.app_grant_permits?("read", domain, [ref.doc_type])
            return forbidden(db, auth_context, "read", domain, [ref.doc_type])
          end
          if RBAC::ReadEnforcer.read_denied?(domain, ref.doc_type, auth_context)
            return forbidden(db, auth_context, "read", domain, [ref.doc_type])
          end
          unless RBAC::ReadEnforcer.authorized?(db, domain, ref.doc_type, ref.id, auth_context, nil)
            return parent_unavailable(domain, ref.doc_type, ref.id)
          end
        end

        nil
      end

      private def self.fetch_row_parent(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        *,
        lock : Bool = false,
      ) : {Bool, String?}
        sql = "SELECT 1, meta->>'parent_id' FROM projections " \
              "WHERE domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NULL"
        sql += " FOR UPDATE" if lock

        row = db.query_one?(sql, domain, doc_type, doc_id) do |rs|
          {rs.read(Int32), rs.read(String?)}
        end

        return {false, nil} if row.nil?
        {true, row[1]}
      end

      private def self.forbidden(
        db : DB::Connection,
        auth_context : RBAC::AuthContext,
        action : String,
        domain : String,
        path : Array(String),
      ) : Facet::ServiceError
        IAM::Helpers.write_layer1_denial(db, auth_context, action, domain, path)
        Facet::ServiceError.new(403, "Forbidden")
      end

      private def self.parent_unavailable(domain : String, doc_type : String, doc_id : String) : Facet::ServiceError
        Facet::ServiceError.new(404, "Parent document #{domain}.#{doc_type}##{doc_id} is not available")
      end

      private def self.document_not_found(domain : String, doc_type : String, doc_id : String) : Facet::ServiceError
        Facet::ServiceError.new(404, "Document #{domain}.#{doc_type}##{doc_id} not found")
      end

      private def self.unknown_doctype(domain : String, doc_type : String) : Facet::ServiceError
        Facet::ServiceError.new(404, "Unknown doctype: #{domain}.#{doc_type}")
      end
    end
  end
end
