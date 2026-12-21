# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../database"
require "../error"
require "../util/projections"
require "../doctype/doctype_definition"
require "../doctype/definition_store"

module Facet
  module Document
    # Document id resolution and row locks. Callers hold the transaction.
    module RowAccess
      extend self

      MAX_CHAIN_DEPTH   = 8
      MAX_LOCK_ATTEMPTS = 3

      # One expected parent row, ordered root-first in a URL or create request.
      record ParentRef, doc_type : String, id : String

      # The stored state of one locked document row.
      record Row,
        doc_type : String,
        id : String,
        parent_id : String?,
        deleted : Bool do
        def live? : Bool
          !deleted
        end
      end

      # Target and root-first ancestors found before a broken chain stopped
      # the walk. Orphans remain lockable; create requires `live?`.
      record Chain,
        target : Row?,
        ancestors : Array(Row),
        complete : Bool do
        def rows : Array(Row)
          rows = ancestors.dup
          rows << target if target = self.target
          rows
        end

        def live? : Bool
          complete && target.try(&.live?) == true && ancestors.all?(&.live?)
        end

        def path : Array(String)
          rows.map(&.doc_type)
        end
      end

      private class ChainChanged < ::Exception
      end

      # Resolves a reference token. The exact stored id wins over the stripped form.
      def canonical_doc_id(domain : String, doc_type : String, raw_id : String) : String
        Database.with_db do |db|
          canonical_doc_id(db, domain, doc_type, raw_id)
        end
      end

      # Connection-scoped form for a write that has passed its class gate.
      def canonical_doc_id(db : DB::Connection, domain : String, doc_type : String, raw_id : String) : String
        prefix = "#{domain}.#{doc_type}."
        return raw_id unless raw_id.starts_with?(prefix)

        stripped = raw_id[prefix.size..]
        if Util::Projections.row_exists?(db, domain, doc_type, raw_id)
          raw_id
        elsif Util::Projections.row_exists?(db, domain, doc_type, stripped)
          stripped
        else
          raw_id
        end
      end

      # Locks ancestors root-first, then the target, all FOR UPDATE in any state.
      # Changed links retry in a fresh savepoint, leaving no stale locks.
      # The caller holds the outer transaction. Orphans return a partial chain.
      # Retry exhaustion answers 409.
      def lock_chain(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : Chain | Facet::ServiceError
        attempt = 0
        loop do
          attempt += 1
          begin
            chain = Database.with_transaction(db) do |txn|
              before = read_chain(txn, domain, doc_type, doc_id)
              before.rows.each do |row|
                fetch_row(txn, domain, row.doc_type, row.id, lock: true)
              end
              after = read_chain(txn, domain, doc_type, doc_id)
              raise ChainChanged.new unless before == after
              after
            end
            return chain
          rescue ChainChanged
            return Facet::ServiceError.new(409, "Document chain changed while locking — retry the request") if attempt >= MAX_LOCK_ATTEMPTS
          end
        end
      end

      # Matches expected refs against a suffix of the locked chain.
      # Create includes the target; existing-document writes compare ancestors only.
      def parents_match?(
        chain : Chain,
        expected : Array(ParentRef)?,
        *,
        include_target : Bool = false,
      ) : Bool
        return true if expected.nil?
        return false if expected.empty?

        actual = include_target ? chain.rows : chain.ancestors
        return false if expected.size > actual.size

        offset = actual.size - expected.size
        expected.each_with_index.all? do |expected_ref, index|
          actual_ref = actual[offset + index]
          actual_ref.doc_type == expected_ref.doc_type && actual_ref.id == expected_ref.id
        end
      end

      # Fetches a doctype definition by its qualified id.
      def fetch_doctype_defn(
        db : DB::Connection,
        doctype_id : String,
      ) : Doctype::DoctypeDefinition?
        Doctype::DefinitionStore.fetch(db, doctype_id)
      end

      private def read_chain(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : Chain
        target_to_root = [] of Row
        visited = Set(Tuple(String, String)).new
        current_type = doc_type
        current_id = doc_id
        complete = true

        MAX_CHAIN_DEPTH.times do |depth|
          key = {current_type, current_id}
          if visited.includes?(key)
            complete = false
            break
          end
          visited << key

          row = fetch_row(db, domain, current_type, current_id)
          unless row
            complete = false
            break
          end
          target_to_root << row

          parent_type, known_definition = parent_doctype(db, domain, current_type)
          unless known_definition
            complete = false
            break
          end
          break if parent_type.nil?

          parent_id = row.parent_id
          if parent_id.nil? || parent_id.empty? || depth + 1 >= MAX_CHAIN_DEPTH
            complete = false
            break
          end
          current_type = parent_type
          current_id = parent_id
        end

        ordered = target_to_root.reverse
        return Chain.new(target: nil, ancestors: [] of Row, complete: false) if ordered.empty?

        target = ordered[-1]
        ancestors = ordered[0...(ordered.size - 1)]
        Chain.new(target: target, ancestors: ancestors, complete: complete)
      end

      # Returns the parent doctype and whether the definition is known.
      # Structural metadata stops the chain, so views lock only their DocType parent.
      private def parent_doctype(
        db : DB::Connection,
        domain : String,
        doc_type : String,
      ) : {String?, Bool}
        return {nil, true} if domain == "core" && (doc_type == "DocType" || doc_type == "Domain")

        definition = Doctype::DefinitionStore.fetch(db, "#{domain}.#{doc_type}")
        return {nil, false} if definition.nil?
        {definition.member_of, true}
      end

      private def fetch_row(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        *,
        lock : Bool = false,
      ) : Row?
        sql = "SELECT meta->>'parent_id', deleted_at IS NOT NULL FROM projections " \
              "WHERE domain = $1 AND doc_type = $2 AND id = $3"
        sql += " FOR UPDATE" if lock

        db.query_one?(sql, domain, doc_type, doc_id) do |rs|
          Row.new(
            doc_type: doc_type,
            id: doc_id,
            parent_id: rs.read(String?),
            deleted: rs.read(Bool),
          )
        end
      end
    end
  end
end
