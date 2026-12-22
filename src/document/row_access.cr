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

      # Maximum ancestors. The target row is counted separately.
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

        # Permission path for definition-plane rows. The structural Domain
        # ancestor is a lock dependency and a URL parent, not a separate
        # permission level: views keep their `DocType` parent rule.
        def permission_path(domain : String) : Array(String)
          path = self.path
          return path unless domain == "core"
          return path unless path.size >= 2 && path[0] == "Domain" && path[1] == "DocType"

          path[1..]
        end
      end

      private class ChainChanged < ::Exception
      end

      # Resolves a reference token. The exact stored id wins over the stripped form.
      def canonical_doc_id(domain : String, doc_type : String, raw_id : String) : String
        return raw_id unless raw_id.starts_with?("#{domain}.#{doc_type}.")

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
      # The caller holds the outer transaction. Orphans return a partial chain.
      def lock_chain(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : Chain | Facet::ServiceError
        locked = lock_chains(db, [{domain, doc_type, doc_id}])
        return locked if locked.is_a?(Facet::ServiceError)
        locked.as(Array(Chain)).first
      end

      # Locks the deduplicated rows of several chains in one root-first order.
      # Every chain is read again under the locks. Changed links retry in a
      # fresh savepoint, leaving no stale locks. Retry exhaustion answers 409.
      def lock_chains(
        db : DB::Connection,
        keys : Array(Tuple(String, String, String)),
      ) : Array(Chain) | Facet::ServiceError
        attempt = 0
        loop do
          attempt += 1
          begin
            chains = Database.with_transaction(db) do |txn|
              before = keys.map { |key| read_chain(txn, key[0], key[1], key[2]) }
              rows = Set(Tuple(String, String, String)).new
              before.each_with_index do |chain, index|
                domain = keys[index][0]
                chain.rows.each { |row| rows << {domain, row.doc_type, row.id} }
              end

              depths = Hash(Tuple(String, String), Int32).new
              lock_order = rows.to_a.sort_by! do |key|
                {composition_depth(txn, key[0], key[1], depths), key[0], key[1], key[2]}
              end
              lock_order.each do |key|
                fetch_row(txn, key[0], key[1], key[2], lock: true)
              end

              after = keys.map { |key| read_chain(txn, key[0], key[1], key[2]) }
              raise ChainChanged.new unless before == after
              after
            end
            return chains
          rescue ChainChanged
            return Facet::ServiceError.new(409, "Document chain changed while locking — retry the request") if attempt >= MAX_LOCK_ATTEMPTS
          end
        end
      end

      # Composition depth gives every caller one root-first order. Unknown or
      # cyclic definitions stop the walk and use the stable document key next.
      def composition_depth(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        depths : Hash(Tuple(String, String), Int32),
      ) : Int32
        key = {domain, doc_type}
        if cached = depths[key]?
          return cached
        end

        current = doc_type
        depth = 0
        visited = Set(String).new
        while depth < MAX_CHAIN_DEPTH && !visited.includes?(current)
          visited << current
          break if domain == "core" && current == "Domain"

          if domain == "core" && current == "DocType"
            current = "Domain"
            depth += 1
            next
          end

          definition = Doctype::DefinitionStore.fetch(db, "#{domain}.#{current}")
          break if definition.nil?
          parent = definition.member_of
          break if parent.nil?
          current = parent
          depth += 1
        end
        depths[key] = depth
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
        target_to_root, complete = walk_chain(db, domain, doc_type, doc_id)
        ordered = target_to_root.reverse
        return Chain.new(target: nil, ancestors: [] of Row, complete: false) if ordered.empty?

        target = ordered[-1]
        ancestors = ordered[0...(ordered.size - 1)]
        Chain.new(target: target, ancestors: ancestors, complete: complete)
      end

      # Walks the stored parent links from target to root without locking.
      private def walk_chain(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : {Array(Row), Bool}
        target_to_root = [] of Row
        visited = Set(Tuple(String, String)).new
        current_type = doc_type
        current_id = doc_id
        complete = true

        (MAX_CHAIN_DEPTH + 1).times do |depth|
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

          parent_id = resolved_parent_id(domain, current_type, current_id, row.parent_id)
          if parent_id.nil? || parent_id.empty? || depth >= MAX_CHAIN_DEPTH
            complete = false
            break
          end
          current_type = parent_type
          current_id = parent_id
        end

        {target_to_root, complete}
      end

      # Legacy or raw core.DocType rows can miss `meta.parent_id`. The
      # qualified id still names the owning Domain (`domain.doctype`).
      private def resolved_parent_id(
        domain : String,
        doc_type : String,
        doc_id : String,
        parent_id : String?,
      ) : String?
        return parent_id unless domain == "core" && doc_type == "DocType"
        return parent_id unless parent_id.nil? || parent_id.empty?

        derived = doc_id.split('.', 2).first?
        derived if derived && !derived.empty? && doc_id.includes?('.')
      end

      # Returns the parent doctype and whether the definition is known.
      # Structural metadata stops the chain, so views lock only their DocType parent.
      private def parent_doctype(
        db : DB::Connection,
        domain : String,
        doc_type : String,
      ) : {String?, Bool}
        return {nil, true} if domain == "core" && doc_type == "Domain"
        return {"Domain", true} if domain == "core" && doc_type == "DocType"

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
