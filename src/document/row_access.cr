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
      # Rows per set-based read or lock query.
      LOCK_BATCH_SIZE = 1000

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
      # Chains are read and locked in batches, then rebuilt from the locked
      # rows. A changed link retries in a fresh savepoint, leaving no stale
      # locks. Retry exhaustion answers 409.
      def lock_chains(
        db : DB::Connection,
        keys : Array(Tuple(String, String, String)),
      ) : Array(Chain) | Facet::ServiceError
        attempt = 0
        loop do
          attempt += 1
          begin
            chains = Database.with_transaction(db) do |txn|
              parents = Hash(Tuple(String, String), {String?, Bool}).new
              before = read_chains(txn, keys, parents)
              rows = Set(Tuple(String, String, String)).new
              before.each_with_index do |chain, index|
                domain = keys[index][0]
                chain.rows.each { |row| rows << {domain, row.doc_type, row.id} }
              end

              locked_rows = lock_rows(txn, rows.to_a)
              after = keys.map do |key|
                chain_from_rows(txn, key[0], key[1], key[2], locked_rows, parents)
              end
              raise ChainChanged.new unless before == after
              after
            end
            return chains
          rescue ChainChanged
            return Facet::ServiceError.new(409, "Document chain changed while locking — retry the request") if attempt >= MAX_LOCK_ATTEMPTS
          end
        end
      end

      # Reads the stored chain without locking. True when the target and every
      # ancestor exist and are live, and the chain is complete.
      def chain_live?(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : Bool
        parents = Hash(Tuple(String, String), {String?, Bool}).new
        read_chains(db, [{domain, doc_type, doc_id}], parents).first.live?
      end

      # The stored parent id of one row, including the legacy DocType
      # fallback. Read-only: callers that need a lock use `lock_chain`.
      def stored_parent_id(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : String?
        row = fetch_row(db, domain, doc_type, doc_id)
        return nil unless row
        resolved_parent_id(domain, doc_type, doc_id, row.parent_id)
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

          parent_type, known = parent_doctype(db, domain, current)
          break unless known
          break if parent_type.nil?
          current = parent_type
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

      # Reads several chains with batched row queries, one level at a time.
      private def read_chains(
        db : DB::Connection,
        keys : Array(Tuple(String, String, String)),
        parents : Hash(Tuple(String, String), {String?, Bool}),
      ) : Array(Chain)
        count = keys.size
        return [] of Chain if count == 0

        target_to_root = Array.new(count) { [] of Row }
        complete = Array.new(count, true)
        visited = Array.new(count) { Set(Tuple(String, String)).new }
        current_type = keys.map { |key| key[1] }
        current_id = keys.map { |key| key[2] }
        finished = Array.new(count, false)

        (MAX_CHAIN_DEPTH + 1).times do |depth|
          pending = [] of Int32
          refs = [] of Tuple(String, String, String)
          count.times do |index|
            next if finished[index]
            pending << index
            refs << {keys[index][0], current_type[index], current_id[index]}
          end
          break if pending.empty?

          rows = fetch_rows(db, refs)
          pending.each do |index|
            walk_step(
              db, keys[index][0], current_type, current_id, index, depth,
              visited, rows, parents, target_to_root, complete, finished,
            )
          end
        end

        Array(Chain).new(count) do |index|
          build_chain(target_to_root[index], complete[index])
        end
      end

      # Advances one chain by one stored parent link.
      private def walk_step(
        db : DB::Connection,
        domain : String,
        current_type : Array(String),
        current_id : Array(String),
        index : Int32,
        depth : Int32,
        visited : Array(Set(Tuple(String, String))),
        rows : Hash(Tuple(String, String, String), Row),
        parents : Hash(Tuple(String, String), {String?, Bool}),
        target_to_root : Array(Array(Row)),
        complete : Array(Bool),
        finished : Array(Bool),
      ) : Nil
        key = {current_type[index], current_id[index]}
        if visited[index].includes?(key)
          complete[index] = false
          finished[index] = true
          return
        end
        visited[index] << key

        row = rows[{domain, current_type[index], current_id[index]}]?
        unless row
          complete[index] = false
          finished[index] = true
          return
        end
        target_to_root[index] << row

        parent_type, known_definition = parent_doctype_cached(db, domain, current_type[index], parents)
        unless known_definition
          complete[index] = false
          finished[index] = true
          return
        end
        if parent_type.nil?
          finished[index] = true
          return
        end

        parent_id = resolved_parent_id(domain, current_type[index], current_id[index], row.parent_id)
        if parent_id.nil? || parent_id.empty? || depth >= MAX_CHAIN_DEPTH
          complete[index] = false
          finished[index] = true
          return
        end
        current_type[index] = parent_type
        current_id[index] = parent_id
      end

      # Rebuilds one chain from rows already locked in this attempt.
      private def chain_from_rows(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        rows : Hash(Tuple(String, String, String), Row),
        parents : Hash(Tuple(String, String), {String?, Bool}),
      ) : Chain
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

          row = rows[{domain, current_type, current_id}]?
          unless row
            complete = false
            break
          end
          target_to_root << row

          parent_type, known_definition = parent_doctype_cached(db, domain, current_type, parents)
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
        build_chain(target_to_root, complete)
      end

      private def build_chain(target_to_root : Array(Row), complete : Bool) : Chain
        ordered = target_to_root.reverse
        return Chain.new(target: nil, ancestors: [] of Row, complete: false) if ordered.empty?

        target = ordered[-1]
        ancestors = ordered[0...(ordered.size - 1)]
        Chain.new(target: target, ancestors: ancestors, complete: complete)
      end

      # Locks the definition surface and every live data row of one domain
      # in the shared root-first order without materializing the whole set.
      # Data rows stream through keyset batches, one composition depth at a
      # time; `core.Domain` rows keep their own first group.
      def lock_disposal_rows(
        db : DB::Connection,
        domain : String,
        keys : Array(Tuple(String, String, String)),
      ) : Nil
        depths = Hash(Tuple(String, String), Int32).new
        explicit = Hash(Int32, Array(Tuple(String, String, String))).new
        keys.uniq.each do |key|
          group = lock_group(db, key, depths)
          (explicit[group] ||= [] of Tuple(String, String, String)) << key
        end

        data = Hash(Int32, Array(String)).new
        db.query_all(
          "SELECT DISTINCT doc_type FROM projections WHERE domain = $1 AND deleted_at IS NULL",
          domain, as: String
        ).each do |doc_type|
          group = composition_depth(db, domain, doc_type, depths)
          (data[group] ||= [] of String) << doc_type
        end

        data_first = domain < "core"
        groups = (explicit.keys + data.keys).uniq.sort!
        groups.each do |group|
          if data_first
            lock_domain_data_group(db, domain, data[group]?)
            lock_explicit_group(db, explicit[group]?)
          else
            lock_explicit_group(db, explicit[group]?)
            lock_domain_data_group(db, domain, data[group]?)
          end
        end
      end

      # Locks every requested row in the shared root-first order. Rows are
      # grouped by composition depth, then chunked inside each depth group so
      # a single query never reorders two depths. `core.Domain` rows lead so
      # a draft's data rows never lock before their owning Domain row.
      private def lock_rows(
        db : DB::Connection,
        keys : Array(Tuple(String, String, String)),
      ) : Hash(Tuple(String, String, String), Row)
        locked = Hash(Tuple(String, String, String), Row).new
        return locked if keys.empty?

        depths = Hash(Tuple(String, String), Int32).new
        ordered = keys.map do |key|
          {group: lock_group(db, key, depths), key: key}
        end
        ordered.sort_by! { |item| {item[:group], item[:key][0], item[:key][1], item[:key][2]} }

        groups = Hash(Int32, Array(Tuple(String, String, String))).new
        ordered.each do |item|
          (groups[item[:group]] ||= [] of Tuple(String, String, String)) << item[:key]
        end
        groups.keys.sort!.each do |group|
          groups[group].each_slice(LOCK_BATCH_SIZE) do |slice|
            lock_row_batch(db, slice, locked)
          end
        end
        locked
      end

      # The lock order group of one key: `core.Domain` rows lead, every other
      # row follows its composition depth.
      private def lock_group(
        db : DB::Connection,
        key : Tuple(String, String, String),
        depths : Hash(Tuple(String, String), Int32),
      ) : Int32
        return -1 if key[0] == "core" && key[1] == "Domain"
        composition_depth(db, key[0], key[1], depths)
      end

      private def lock_explicit_group(
        db : DB::Connection,
        keys : Array(Tuple(String, String, String))?,
      ) : Nil
        return unless keys
        keys.sort_by { |key| {key[0], key[1], key[2]} }.each_slice(LOCK_BATCH_SIZE) do |slice|
          lock_key_batch(db, slice)
        end
      end

      private def lock_domain_data_group(
        db : DB::Connection,
        domain : String,
        doc_types : Array(String)?,
      ) : Nil
        types = doc_types
        return if types.nil? || types.empty?

        last_type : String? = nil
        last_id : String? = nil
        loop do
          page = lock_domain_data_page(db, domain, types, last_type, last_id)
          return if page.empty?
          last_type = page.last[0]
          last_id = page.last[1]
          return if page.size < LOCK_BATCH_SIZE
        end
      end

      # Locks one keyset page of live data rows in byte order. The caller
      # advances the cursor with the last returned key.
      private def lock_domain_data_page(
        db : DB::Connection,
        domain : String,
        types : Array(String),
        last_type : String?,
        last_id : String?,
      ) : Array({String, String})
        page = [] of {String, String}
        if (lt = last_type) && (lid = last_id)
          db.query(
            "SELECT doc_type, id FROM projections " \
            "WHERE domain = $1 AND deleted_at IS NULL AND doc_type = ANY($2::text[]) " \
            "AND (doc_type COLLATE \"C\", id COLLATE \"C\") > ($3 COLLATE \"C\", $4 COLLATE \"C\") " \
            "ORDER BY doc_type COLLATE \"C\", id COLLATE \"C\" " \
            "LIMIT #{LOCK_BATCH_SIZE} FOR UPDATE",
            domain, types, lt, lid,
          ) { |rs| read_lock_keys(rs, page) }
        else
          db.query(
            "SELECT doc_type, id FROM projections " \
            "WHERE domain = $1 AND deleted_at IS NULL AND doc_type = ANY($2::text[]) " \
            "ORDER BY doc_type COLLATE \"C\", id COLLATE \"C\" " \
            "LIMIT #{LOCK_BATCH_SIZE} FOR UPDATE",
            domain, types,
          ) { |rs| read_lock_keys(rs, page) }
        end
        page
      end

      private def read_lock_keys(rs, page : Array({String, String})) : Nil
        rs.each do
          page << {rs.read(String), rs.read(String)}
        end
      end

      # Locks a batch of explicit keys and discards the rows. Used by the
      # bounded disposal pass, which only needs the locks.
      private def lock_key_batch(
        db : DB::Connection,
        keys : Array(Tuple(String, String, String)),
      ) : Nil
        domains = keys.map { |key| key[0] }
        doc_types = keys.map { |key| key[1] }
        ids = keys.map { |key| key[2] }
        db.query(
          "SELECT 1 FROM projections " \
          "WHERE (domain, doc_type, id) IN " \
          "(SELECT * FROM unnest($1::text[], $2::text[], $3::text[])) " \
          "ORDER BY domain COLLATE \"C\", doc_type COLLATE \"C\", id COLLATE \"C\" FOR UPDATE",
          domains, doc_types, ids,
        ) do |rs|
          rs.each { rs.read(Int32) }
        end
      end

      private def lock_row_batch(
        db : DB::Connection,
        keys : Array(Tuple(String, String, String)),
        locked : Hash(Tuple(String, String, String), Row),
      ) : Nil
        domains = keys.map { |key| key[0] }
        doc_types = keys.map { |key| key[1] }
        ids = keys.map { |key| key[2] }
        db.query(
          "SELECT domain, doc_type, id, meta->>'parent_id', deleted_at IS NOT NULL " \
          "FROM projections " \
          "WHERE (domain, doc_type, id) IN " \
          "(SELECT * FROM unnest($1::text[], $2::text[], $3::text[])) " \
          "ORDER BY domain COLLATE \"C\", doc_type COLLATE \"C\", id COLLATE \"C\" FOR UPDATE",
          domains, doc_types, ids,
        ) do |rs|
          read_rows(rs) { |domain, row| locked[{domain, row.doc_type, row.id}] = row }
        end
      end

      # Reads rows by key in batches without locking.
      private def fetch_rows(
        db : DB::Connection,
        refs : Array(Tuple(String, String, String)),
      ) : Hash(Tuple(String, String, String), Row)
        rows = Hash(Tuple(String, String, String), Row).new
        refs.uniq.each_slice(LOCK_BATCH_SIZE) do |slice|
          domains = slice.map { |ref| ref[0] }
          doc_types = slice.map { |ref| ref[1] }
          ids = slice.map { |ref| ref[2] }
          db.query(
            "SELECT domain, doc_type, id, meta->>'parent_id', deleted_at IS NOT NULL " \
            "FROM projections " \
            "WHERE (domain, doc_type, id) IN " \
            "(SELECT * FROM unnest($1::text[], $2::text[], $3::text[]))",
            domains, doc_types, ids,
          ) do |rs|
            read_rows(rs) { |domain, row| rows[{domain, row.doc_type, row.id}] = row }
          end
        end
        rows
      end

      # Reads the selected columns into one row and yields it with its domain.
      private def read_rows(rs, & : String, Row ->) : Nil
        rs.each do
          domain = rs.read(String)
          doc_type = rs.read(String)
          id = rs.read(String)
          parent_id = rs.read(String?)
          deleted = rs.read(Bool)
          yield domain, Row.new(doc_type: doc_type, id: id, parent_id: parent_id, deleted: deleted)
        end
      end

      private def parent_doctype_cached(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        parents : Hash(Tuple(String, String), {String?, Bool}),
      ) : {String?, Bool}
        cache_key = {domain, doc_type}
        if cached = parents[cache_key]?
          return cached
        end
        value = parent_doctype(db, domain, doc_type)
        parents[cache_key] = value
        value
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
        return {"DocType", true} if domain == "core" &&
                                    (doc_type == "DocumentView" || doc_type == "CollectionView")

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
