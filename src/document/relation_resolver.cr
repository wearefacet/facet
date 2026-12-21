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
    # Shared composition resolver for child and compound creates.
    #
    # The resolver owns the complete `member_of` chain: it resolves every
    # ancestor doctype, verifies each actual `meta->>'parent_id'` link on the
    # parent rows, requires a live parent chain, checks ancestor read access
    # and row scope, checks the create grant at every level, and applies the
    # app-grant ceiling at every level. Creates lock the parent rows root-first
    # in one consistent order.
    #
    # Structural metadata (`core.DocType`, `core.Domain`) and the
    # definition-plane children of `core.DocType` keep the existing metadata
    # gate carve-outs and do not require document-plane ancestor grants.
    module RelationResolver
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

      # Resolves and authorizes a child create.
      #
      # The caller holds a transaction. Every parent row is locked FOR UPDATE
      # root-first before authorization, so the links cannot change and the
      # lock stays held until commit.
      def self.resolve_create(
        db : DB::Connection,
        definition : Doctype::DoctypeDefinition,
        request : Request,
      ) : Array(String)? | Facet::ServiceError
        domain = request.domain
        doc_type = request.doc_type

        return authorize_metadata_create(db, domain, doc_type, request) if structural_metadata?(domain, doc_type)
        return resolve_definition_child_create(db, domain, doc_type, request) if definition_child?(domain, doc_type, definition.member_of)

        refs = resolve_create_refs(db, domain, definition, request)
        return refs if refs.is_a?(Facet::ServiceError)

        if error = lock_parent_refs(db, domain, refs)
          return error
        end

        path = refs.map(&.doc_type) + [doc_type]

        unless request.skip_authorization
          auth_error = authorize_create_access(db, domain, doc_type, refs, path, request.auth_context)
          return auth_error if auth_error
        end

        path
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
        refs = existing_composition(db, domain, parent_doctype, parent_id)
        return parent_unavailable(domain, parent_doctype, parent_id) if refs.is_a?(Facet::ServiceError)
        return nil if refs.nil?

        authorize_read_refs(db, domain, refs, auth_context)
      end

      # Resolves the live parent refs of an existing row. Metadata-exempt rows
      # return nil because compound create skips their document-plane read gate.
      private def self.existing_composition(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : Array(ParentRef)? | Facet::ServiceError
        definition = Doctype::DefinitionStore.fetch(db, "#{domain}.#{doc_type}")
        return unknown_doctype(domain, doc_type) if definition.nil?

        if structural_metadata?(domain, doc_type)
          found, _ = fetch_row_parent(db, domain, doc_type, doc_id)
          return document_not_found(domain, doc_type, doc_id) unless found
          return nil
        end

        return existing_definition_child_composition(db, domain, doc_type, doc_id) if definition_child?(domain, doc_type, definition.member_of)

        ancestors = RBAC::EnforcerSupport.parent_chain(db, domain, definition.doctype)
        found, parent_id = fetch_row_parent(db, domain, doc_type, doc_id)
        return document_not_found(domain, doc_type, doc_id) unless found
        return [ParentRef.new(doc_type, doc_id)] if ancestors.empty?
        return document_not_found(domain, doc_type, doc_id) if parent_id.nil? || parent_id.empty?

        refs = build_refs(db, domain, ancestors, parent_id, ParentRef.new(doc_type, doc_id))
        if refs.is_a?(Tuple(String, String))
          return document_not_found(domain, refs[0], refs[1])
        end
        refs
      end

      # Proves the DocType parent before the metadata gate replaces the
      # document-plane read check. Success returns nil like other exempt rows.
      private def self.existing_definition_child_composition(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : Array(ParentRef)? | Facet::ServiceError
        found, parent_id = fetch_row_parent(db, domain, doc_type, doc_id)
        return document_not_found(domain, doc_type, doc_id) unless found
        return document_not_found(domain, doc_type, doc_id) if parent_id.nil? || parent_id.empty?
        parent_found, _ = fetch_row_parent(db, domain, "DocType", parent_id)
        return document_not_found(domain, doc_type, doc_id) unless parent_found
        nil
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
      ) : Array(String)? | Facet::ServiceError
        unless request.skip_authorization
          path = request.authorize_path
          unless RBAC::WriteEnforcer.authorize_create(db, domain, doc_type, request.auth_context, path)
            return forbidden(db, request.auth_context, "create", domain, path || [doc_type])
          end
        end

        request.authorize_path
      end

      private def self.resolve_definition_child_create(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        request : Request,
      ) : Array(String)? | Facet::ServiceError
        if expected = request.expected_parents
          return parent_unavailable(domain, "DocType", request.parent_id) unless expected.size == 1 && expected.first.doc_type == "DocType" && expected.first.id == request.parent_id
        end

        found, _ = fetch_row_parent(db, domain, "DocType", request.parent_id, lock: true)
        return parent_unavailable(domain, "DocType", request.parent_id) unless found

        authorize_metadata_create(db, domain, doc_type, request)
      end

      private def self.resolve_create_refs(
        db : DB::Connection,
        domain : String,
        definition : Doctype::DoctypeDefinition,
        request : Request,
      ) : Array(ParentRef) | Facet::ServiceError
        parent_id = request.parent_id
        ancestors = RBAC::EnforcerSupport.parent_chain(db, domain, definition.doctype)

        if member_of = definition.member_of
          return parent_unavailable(domain, member_of, parent_id) if ancestors.empty?
          refs = build_refs(db, domain, ancestors, parent_id)
          if refs.is_a?(Tuple(String, String))
            return parent_unavailable(domain, refs[0], refs[1])
          end
          if expected = request.expected_parents
            return validate_expected_parents(domain, member_of, parent_id, refs, expected)
          end
          return refs
        end

        if expected = request.expected_parents
          return parent_unavailable(domain, expected.last?.try(&.doc_type) || definition.doctype, parent_id) if expected.empty? || expected.last.id != parent_id
          return expected
        end

        parent_unavailable(domain, definition.doctype, parent_id)
      end

      private def self.validate_expected_parents(
        domain : String,
        member_of : String,
        parent_id : String,
        refs : Array(ParentRef),
        expected : Array(ParentRef),
      ) : Array(ParentRef) | Facet::ServiceError
        if expected.empty? || expected.size > refs.size
          return parent_unavailable(domain, member_of, parent_id)
        end

        offset = refs.size - expected.size
        expected.each_with_index do |expected_ref, index|
          actual = refs[offset + index]
          unless actual.doc_type == expected_ref.doc_type && actual.id == expected_ref.id
            return parent_unavailable(domain, member_of, parent_id)
          end
        end
        refs
      end

      # Walks the stored parent links and builds root-first refs. A tuple
      # identifies the broken hop; the optional target appends the existing row.
      private def self.build_refs(
        db : DB::Connection,
        domain : String,
        ancestors : Array(String),
        parent_id : String,
        target : ParentRef? = nil,
      ) : Array(ParentRef) | {String, String}
        ids = Array(String).new(ancestors.size, "")
        current_parent_id = parent_id

        (ancestors.size - 1).downto(0) do |level|
          ancestor_doctype = ancestors[level]
          found, ancestor_parent = fetch_row_parent(db, domain, ancestor_doctype, current_parent_id)
          return {ancestor_doctype, current_parent_id} unless found

          ids[level] = current_parent_id
          next if level == 0
          return {ancestors[level - 1], current_parent_id} if ancestor_parent.nil? || ancestor_parent.empty?
          current_parent_id = ancestor_parent
        end

        refs = ancestors.map_with_index { |ancestor_doctype, index| ParentRef.new(ancestor_doctype, ids[index]) }
        refs << target if target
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

          if index > 0 && (meta_parent.nil? || meta_parent != refs[index - 1].id)
            return parent_unavailable(domain, ref.doc_type, ref.id)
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
          return forbidden(db, auth_context, "read", domain, [ref.doc_type]) if RBAC::ReadEnforcer.read_denied?(domain, ref.doc_type, auth_context)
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

      private def self.parent_unavailable(_domain : String, _doc_type : String, _doc_id : String) : Facet::ServiceError
        Facet::ServiceError.new(404, "Parent document is not available")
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
