# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./row_access"
require "../doctype/doctype_definition"

module Facet
  module Document
    # Proves and locks the parent chain for a child create.
    # Authorization stays in the create service.
    module RelationResolver
      # Locks the parent and its ancestors in one consistent order.
      # The caller holds the transaction. A live and complete chain is required.
      # Expected parents must match the same suffix of the locked chain.
      def self.resolve_create(
        db : DB::Connection,
        definition : Doctype::DoctypeDefinition,
        domain : String,
        doc_type : String,
        parent_id : String,
        expected_parents : Array(RowAccess::ParentRef)? = nil,
      ) : RowAccess::Chain | Facet::ServiceError
        parent_type = definition.member_of || expected_parents.try(&.last?).try(&.doc_type)
        return parent_unavailable(domain, doc_type, parent_id) unless parent_type

        locked = RowAccess.lock_chain(db, domain, parent_type, parent_id)
        return locked if locked.is_a?(Facet::ServiceError)
        chain = locked.as(RowAccess::Chain)

        # The locked parent rows become the new child's ancestors.
        unless chain.live? && chain.rows.size <= RowAccess::MAX_CHAIN_DEPTH &&
               RowAccess.parents_match?(chain, expected_parents, include_target: true)
          return parent_unavailable(domain, parent_type, parent_id)
        end

        chain
      end

      # Canonicalizes expected parent refs without changing nil or empty arrays.
      def self.canonical_parents(
        db : DB::Connection,
        domain : String,
        expected : Array(RowAccess::ParentRef)?,
      ) : Array(RowAccess::ParentRef)?
        expected.try do |refs|
          refs.map do |ref|
            RowAccess::ParentRef.new(
              doc_type: ref.doc_type,
              id: RowAccess.canonical_doc_id(db, domain, ref.doc_type, ref.id),
            )
          end
        end
      end

      def self.parent_unavailable(_domain : String, _doc_type : String, _doc_id : String) : Facet::ServiceError
        Facet::ServiceError.new(404, "Parent document is not available")
      end
    end
  end
end
