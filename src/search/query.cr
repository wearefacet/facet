# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "pg"
require "../database"
require "../doctype/definition_store"
require "../doctype/validation"
require "../rbac"
require "../util/diacritic_fold"
require "../util/like_escape"
require "../util/keyset_cursor"

module Facet
  module Search
    # A term shorter than this (after strip) answers an empty result —
    # never an error. The client applies the same gate before calling.
    MIN_TERM_LENGTH = 2

    # Page caps. Each doctype reads one probe row beyond its five rows.
    PER_DOCTYPE_CAP =  5
    OVERALL_CAP     = 25

    # The raw candidate window also holds rows skipped by the per-doctype cap.
    # At most five such rows can precede a full 25-row page, plus one probe.
    PER_DOCTYPE_CANDIDATE_CAP = PER_DOCTYPE_CAP + 1
    CANDIDATE_CAP             = OVERALL_CAP + 1 + (OVERALL_CAP // PER_DOCTYPE_CAP)
    # One global position plus at most five per-doctype restarts.
    CURSOR_PROGRESS_CAP = OVERALL_CAP // PER_DOCTYPE_CAP
    # Wire v2 gives the search positions their bounded-progress meaning.
    CURSOR_VERSION = 2

    # Depth cap of the child → root composition walk. Composition chains
    # are shallow; the cap also stops a corrupt parent cycle.
    MAX_COMPOSITION_DEPTH = 8

    # One search hit. Labels only — the response never carries document
    # `content`, so no field-maskable value leaves the server. For a hit
    # on a composition child, the root anchor (`root_doctype`, `root_id`,
    # `root_display_name`) is the aggregate root the hit resolves to, and
    # `child_label` is the matched child's own label; for every other hit
    # the anchor is the hit itself and `child_label` is nil.
    record Hit,
      domain : String,
      doc_type : String,
      id : String,
      display_name : String?,
      rank : Float64,
      root_doctype : String,
      root_id : String,
      root_display_name : String?,
      child_label : String?

    # The cross-doctype search engine behind `GET|QUERY /Api/:domain/search`
    # and `GET|QUERY /Api/search`.
    #
    # A domain sits on one database, so domain-scoped statements read only
    # that database. The app-wide search has no cross-database SQL: the readable
    # domains are grouped by their routed database (`Database.group_by_database`),
    # the statement runs once per group, and the groups merge and re-rank here.
    #
    # One statement per database and contribution batch: for every contributing
    # doctype — the caller holds a read grant — one OR-joined branch over
    # `projections`, ranked by trigram similarity. The outer statement applies
    # the keyset and cap after root filtering. A doctype with
    # no `search` template contributes too: its staged corpus is the
    # folded display_name (the write-path fallback, B-115), the same rows
    # the bare `search` list filter matches. Composition children resolve
    # their aggregate root inside the same statement (a recursive CTE over
    # `meta->>'parent_id'`), and the root's own read scope is enforced
    # there: a root the caller cannot read, a deleted root, or a broken
    # chain drops the hit. Scope fragments come from
    # `RBAC::ReadEnforcer.list_where_clauses` with placeholder indices
    # threaded across branches and bind parameters.
    module Query
      record Page,
        hits : Array(Hit),
        next_cursor : String?

      private record Position,
        score : Float64,
        domain : String,
        doc_type : String,
        id : String

      private record Cursor,
        restart : Position,
        progress : Array(Position)

      # Internal batch seam for focused boundary specs. Production uses the
      # shared RBAC default; specs can force a small batch and restore it.
      class_property doctype_batch_size : Int32 = RBAC::ReadEnforcer::DOCTYPE_BATCH_SIZE

      # Compatibility reader for callers that need only the first page.
      def self.domain_search(term : String, domain : String, auth_context : RBAC::AuthContext) : Array(Hit)?
        domain_page(term, domain, auth_context).try(&.hits)
      end

      # Searches one domain. Returns nil when the URL domain does not exist.
      def self.domain_page(
        term : String,
        domain : String,
        auth_context : RBAC::AuthContext,
        cursor : String? = nil,
      ) : Page?
        scope = cursor_scope(term, domain)
        position = parse_cursor(cursor, scope)
        hits = [] of Hit
        exists = Database.with_resource_connection(:read_only, "core") do |core_db|
          domain_exists?(core_db, domain)
        end
        return nil unless exists
        each_contribution_batch(auth_context, domain: domain) do |batch|
          Database.with_resource_connection(:read_only, domain) do |data_db|
            statement = prepare_statement(data_db, batch, term, auth_context, position)
            hits = merge(hits + run_statement(data_db, statement))
          end
        end
        page_result(hits, scope, position)
      end

      # Compatibility reader for callers that need only the first app page.
      def self.app_search(term : String, auth_context : RBAC::AuthContext) : Array(Hit)
        app_page(term, auth_context).hits
      end

      # Searches every live domain. Every statement and merge retains at most
      # CANDIDATE_CAP hits, so the intermediate arrays stay bounded.
      def self.app_page(
        term : String,
        auth_context : RBAC::AuthContext,
        cursor : String? = nil,
      ) : Page
        scope = cursor_scope(term, nil)
        position = parse_cursor(cursor, scope)
        hits = [] of Hit
        each_contribution_batch(auth_context, live_domains_only: true) do |batch|
          domains = batch.contributions.map(&.domain).uniq!
          Database.group_by_database(domains).each do |group_domains|
            group_batch = PreloadedBatch.new(
              contributions: batch.contributions.select { |c| group_domains.includes?(c.domain) },
              metadata: batch.metadata,
              label_leaks: batch.label_leaks,
            )
            Database.with_resource_connection(:read_only, group_domains.first) do |data_db|
              statement = prepare_statement(data_db, group_batch, term, auth_context, position)
              hits = merge(hits + run_statement(data_db, statement))
            end
          end
        end
        page_result(hits, scope, position)
      end

      # Sorting on the full key keeps equal ranks deterministic.
      private def self.merge(hits : Array(Hit)) : Array(Hit)
        hits.sort_by { |h| {-h.rank, h.domain, h.doc_type, h.id} }.first(CANDIDATE_CAP)
      end

      # The global restart is an exclusive high-water mark. Cap-skipped rows
      # before it get an inclusive restart for their doctype. The page caps
      # bound these per-doctype restarts to CURSOR_PROGRESS_CAP.
      private def self.page_result(hits : Array(Hit), scope : String, cursor : Cursor? = nil) : Page
        items = [] of Hit
        unreturned = [] of Hit
        counts = Hash(Tuple(String, String), Int32).new(0)

        hits.each do |hit|
          key = {hit.domain, hit.doc_type}
          if items.size < OVERALL_CAP && counts[key] < PER_DOCTYPE_CAP
            items << hit
            counts[key] += 1
          else
            unreturned << hit
          end
        end

        return Page.new(hits: items, next_cursor: nil) if unreturned.empty?

        restart = later_position(cursor.try(&.restart), position(items.last))
        progress = {} of Tuple(String, String) => Position
        unreturned.each do |hit|
          next if position_key(restart) < position_key(hit)
          key = {hit.domain, hit.doc_type}
          progress[key] ||= position(hit)
        end

        positions = progress.values
        raise "Search cursor progress cap exceeded" if positions.size > CURSOR_PROGRESS_CAP
        Page.new(hits: items, next_cursor: encode_cursor(restart, positions, scope))
      end

      private def self.cursor_scope(term : String, domain : String?) : String
        "search:#{domain || "app"}:#{term}"
      end

      private def self.parse_cursor(raw : String?, scope : String) : Cursor?
        return nil if raw.nil?
        data = Util::KeysetCursor.decode_payload(raw, scope, ["restart", "exclude"], CURSOR_VERSION)
        restart = parse_position(data["restart"])
        raw_progress = data["exclude"].as_a?
        raise invalid_cursor unless raw_progress && raw_progress.size <= CURSOR_PROGRESS_CAP
        progress = raw_progress.map { |value| parse_position(value) }
        Cursor.new(restart: restart, progress: progress)
      end

      private def self.parse_position(raw : JSON::Any) : Position
        data = raw.as_h?
        raise invalid_cursor unless data && data.size == 4
        score = data["score"]?.try(&.as_f?)
        domain = data["domain"]?.try(&.as_s?)
        doc_type = data["doc_type"]?.try(&.as_s?)
        id = data["id"]?.try(&.as_s?)
        unless score && domain && doc_type && id && score >= 0.0 && score <= 1.0
          raise invalid_cursor
        end
        raise invalid_cursor if domain.empty? || doc_type.empty? || id.empty?
        Position.new(score: score, domain: domain, doc_type: doc_type, id: id)
      end

      private def self.encode_cursor(restart : Position, progress : Array(Position), scope : String) : String
        Util::KeysetCursor.encode_payload(scope, {
          "restart" => position_payload(restart),
          "exclude" => JSON::Any.new(progress.map { |position| position_payload(position) }),
        }, CURSOR_VERSION)
      end

      private def self.position(hit : Hit) : Position
        Position.new(score: hit.rank, domain: hit.domain, doc_type: hit.doc_type, id: hit.id)
      end

      private def self.position_key(position : Position) : Tuple(Float64, String, String, String)
        {-position.score, position.domain, position.doc_type, position.id}
      end

      private def self.position_key(hit : Hit) : Tuple(Float64, String, String, String)
        {-hit.rank, hit.domain, hit.doc_type, hit.id}
      end

      private def self.later_position(current : Position?, candidate : Position) : Position
        return candidate unless current
        if position_key(current) < position_key(candidate)
          candidate
        else
          current
        end
      end

      private def self.position_payload(position : Position) : JSON::Any
        JSON::Any.new({
          "score"    => JSON::Any.new(position.score),
          "domain"   => JSON::Any.new(position.domain),
          "doc_type" => JSON::Any.new(position.doc_type),
          "id"       => JSON::Any.new(position.id),
        } of String => JSON::Any)
      end

      private def self.invalid_cursor : Util::KeysetCursor::InvalidCursor
        Util::KeysetCursor::InvalidCursor.new("Invalid keyset cursor")
      end

      # True when the domain exists as a live `core.Domain` row.
      private def self.domain_exists?(db : DB::Connection, domain : String) : Bool
        exists = db.query_one?(
          "SELECT 1 FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = $1 AND deleted_at IS NULL",
          domain,
          as: Int32,
        )
        !exists.nil?
      end

      # True when the domain is live — a `core.Domain` row that is not a
      # draft. Draft domains publish nothing; their doctypes stay out of
      # the app-wide search.
      private def self.live_domain?(db : DB::Connection, domain : String) : Bool
        db.query_one?(
          <<-SQL,
            SELECT 1 FROM projections
            WHERE domain = 'core' AND doc_type = 'Domain' AND id = $1 AND deleted_at IS NULL
              AND (content->>'draft' IS NULL OR content->>'draft' != 'true')
          SQL
          domain,
          as: Int32,
        ) != nil
      end

      # ── Contributing doctypes ───────────────────────────────────────────

      # One (domain, doctype) pair that joins the statement.
      private record Contribution,
        domain : String,
        doctype : String,
        definition : Doctype::DoctypeDefinition

      alias LabelLeaks = NamedTuple(display_name: Bool, search: Bool)

      # One core-preloaded contribution batch. The metadata and label decisions
      # are immutable inputs to every routed group in the batch.
      private record PreloadedBatch,
        contributions : Array(Contribution),
        metadata : RBAC::MetadataPreload,
        label_leaks : Hash(Tuple(String, String), LabelLeaks)

      # A statement built from preloaded metadata and routed context values.
      private record PreparedStatement,
        sql : String,
        params : Array(::DB::Any),
        label_leaks : Hash(Tuple(String, String), LabelLeaks)

      # Reads and preloads one bounded batch on an independent core connection.
      # The connection is released before the block opens a routed connection.
      private def self.each_contribution_batch(
        auth_context : RBAC::AuthContext,
        domain : String? = nil,
        live_domains_only : Bool = false,
        &block : PreloadedBatch -> Nil
      ) : Nil
        batch_size = doctype_batch_size
        unless batch_size >= 1 && batch_size <= RBAC::ReadEnforcer::MAX_DOCTYPE_BATCH_SIZE
          raise ArgumentError.new("Doctype batch size must be between 1 and #{RBAC::ReadEnforcer::MAX_DOCTYPE_BATCH_SIZE}")
        end

        after_id : String? = nil
        loop do
          batch = Database.with_resource_connection(:read_only, "core") do |core_db|
            rows = read_metadata_batch(core_db, domain, live_domains_only, after_id, batch_size)
            contributions = build_contributions(core_db, rows, auth_context)
            {rows, contributions.empty? ? nil : preload_batch(core_db, contributions, auth_context)}
          end
          rows = batch[0]
          break if rows.empty?
          if preloaded = batch[1]
            block.call(preloaded)
          end
          after_id = rows.last.id
          break if rows.size < batch_size
        end
      end

      # The shared RBAC iterator yields while its connection is still checked
      # out. Search needs the rows back before it opens a routed connection, so
      # this keyset read mirrors `ReadEnforcer.doctype_batch` and returns one
      # bounded batch to the caller.
      private def self.read_metadata_batch(
        db : DB::Connection,
        domain : String?,
        live_domains_only : Bool,
        after_id : String?,
        batch_size : Int32,
      ) : Array(RBAC::ReadEnforcer::DoctypeRow)
        params = [] of ::DB::Any
        where_sql = "projections.domain = 'core' AND projections.doc_type = 'DocType' AND projections.deleted_at IS NULL"
        if domain
          params << domain
          where_sql += " AND projections.content->>'domain' = $#{params.size}"
        end
        if live_domains_only
          where_sql += " AND EXISTS (" \
                       "SELECT 1 FROM projections domain_row " \
                       "WHERE domain_row.domain = 'core' AND domain_row.doc_type = 'Domain' " \
                       "AND domain_row.id = projections.content->>'domain' " \
                       "AND domain_row.deleted_at IS NULL " \
                       "AND (domain_row.content->>'draft' IS NULL OR domain_row.content->>'draft' != 'true')" \
                       ")"
        end
        if after_id
          params << after_id
          where_sql += " AND projections.id > $#{params.size}"
        end
        params << batch_size

        rows = [] of RBAC::ReadEnforcer::DoctypeRow
        db.query_all(
          "SELECT projections.id, projections.content->>'domain' AS owner " \
          "FROM projections WHERE #{where_sql} " \
          "ORDER BY projections.id ASC LIMIT $#{params.size}",
          args: params,
        ) do |rs|
          rows << RBAC::ReadEnforcer::DoctypeRow.new(id: rs.read(String), domain: rs.read(String?))
        end
        rows
      end

      # An outer pin may have populated the request cache from another database.
      # Preload definitions directly from the independent core connection.
      private def self.fetch_core_definition(db : DB::Connection, qualified_id : String) : Doctype::DoctypeDefinition?
        Doctype::DefinitionStore.fetch_uncached(db, qualified_id)
      end

      private def self.build_contributions(
        db : DB::Connection,
        rows : Array(RBAC::ReadEnforcer::DoctypeRow),
        auth_context : RBAC::AuthContext,
      ) : Array(Contribution)
        contributions = [] of Contribution
        rows.each do |row|
          owner = row.domain
          next if owner.nil?
          parts = row.id.split('.', 2)
          next unless parts.size == 2
          doctype = parts[1]
          next unless readable?(auth_context, owner, doctype)
          definition = fetch_core_definition(db, row.id)
          next if definition.nil?
          # A corpus derived from a hidden tagged field cannot be matched
          # without leaking that field. Omit the doctype for callers whose
          # visible_tags do not cover the template's references.
          next if shared_column_leaks(definition, auth_context)[:search]
          contributions << Contribution.new(owner, doctype, definition)
        end
        contributions
      end

      # Preloads every metadata object needed by the routed phase. No connection
      # is retained in the returned batch.
      private def self.preload_batch(
        core_db : DB::Connection,
        contributions : Array(Contribution),
        auth_context : RBAC::AuthContext,
      ) : PreloadedBatch
        definitions = {} of String => Doctype::DoctypeDefinition
        label_leaks = {} of Tuple(String, String) => LabelLeaks

        contributions.each do |contribution|
          key = "#{contribution.domain}.#{contribution.doctype}"
          definitions[key] = contribution.definition
          label_leaks[{contribution.domain, contribution.doctype}] = shared_column_leaks(contribution.definition, auth_context)
          preload_definition_chain(core_db, contribution.domain, contribution.doctype, definitions, label_leaks, auth_context)
        end

        domains = {} of String => RBAC::DomainMetadata
        contributions.map(&.domain).uniq!.each do |domain|
          content = RBAC::ContextResolver.fetch_domain_content(core_db, domain)
          context_sets = RBAC::ContextResolver.extract_context_sets(content)
          context_sets.each_value do |context_set|
            preload_definition_chain(core_db, domain, context_set.from, definitions, label_leaks, auth_context)
          end
          domains[domain] = RBAC::DomainMetadata.new(content, context_sets)
        end

        scope_context = if auth_context.system? || auth_context.preview?
                          RBAC::ScopeContext.root(auth_context.account_id)
                        else
                          RBAC::ScopeContext.load(core_db, auth_context.account_id)
                        end
        metadata = RBAC::MetadataPreload.new(scope_context, domains, definitions)
        PreloadedBatch.new(
          contributions: contributions,
          metadata: metadata,
          label_leaks: label_leaks,
        )
      end

      # Loads one definition and its composition ancestors into the preload.
      # Missing definitions stay missing so the later walk fails closed.
      private def self.preload_definition_chain(
        core_db : DB::Connection,
        domain : String,
        doctype : String,
        definitions : Hash(String, Doctype::DoctypeDefinition),
        label_leaks : Hash(Tuple(String, String), LabelLeaks),
        auth_context : RBAC::AuthContext,
      ) : Nil
        key = "#{domain}.#{doctype}"
        definition = definitions[key]? || fetch_core_definition(core_db, key)
        return if definition.nil?
        definitions[key] = definition
        label_leaks[{domain, doctype}] = shared_column_leaks(definition, auth_context)

        parent = definition.member_of
        depth = 0
        while parent && depth < MAX_COMPOSITION_DEPTH
          parent_name = parent
          key = "#{domain}.#{parent_name}"
          parent_definition = definitions[key]? || fetch_core_definition(core_db, key)
          break if parent_definition.nil?
          definitions[key] = parent_definition
          label_leaks[{domain, parent_name}] = shared_column_leaks(parent_definition, auth_context)
          parent = parent_definition.member_of
          depth += 1
        end
      end

      # True when the caller holds a read grant — `can?` is not `Denied`.
      # A preview principal cannot call `can?` (it raises by contract);
      # its authorization is purely domain-scoped, so the bound draft
      # domain passes and the enforcer narrows rows at query time.
      private def self.readable?(auth_context : RBAC::AuthContext, domain : String, doctype : String) : Bool
        return true if auth_context.system?
        return domain == auth_context.preview_domain if auth_context.preview?
        !auth_context.can?("read", domain, [doctype]).is_a?(RBAC::CanResult::Denied)
      end

      # ── Statement build and run ─────────────────────────────────────────

      # Builds a statement in the routed phase from the immutable preload and
      # routed context-set values. No core connection is opened here.
      private def self.prepare_statement(
        data_db : DB::Connection,
        batch : PreloadedBatch,
        term : String,
        auth_context : RBAC::AuthContext,
        position : Cursor?,
      ) : PreparedStatement
        sql, params = build_statement(data_db, batch, term, auth_context, position)
        PreparedStatement.new(sql: sql, params: params, label_leaks: batch.label_leaks)
      end

      # Executes a prepared statement on the routed document database.
      private def self.run_statement(
        db : DB::Connection,
        statement : PreparedStatement,
      ) : Array(Hit)
        rows = db.query_all(
          statement.sql,
          args: statement.params,
          as: {String, String, String, String?, Float64, String, String, String?, String?},
        )
        rows.map do |(domain, doc_type, id, display_name, score, root_type, root_id, root_display_name, child_label)|
          own_leaks = statement.label_leaks[{domain, doc_type}]?
          root_leaks = statement.label_leaks[{domain, root_type}]?
          own_hidden = own_leaks ? own_leaks[:display_name] : false
          root_hidden = root_leaks ? root_leaks[:display_name] : false
          hit = Hit.new(domain, doc_type, id,
            own_hidden ? nil : display_name, score,
            root_type, root_id,
            root_hidden ? nil : root_display_name,
            own_hidden ? nil : child_label)
          hit
        end
      end

      # Builds the search statement for one routed database. Placeholder indices
      # thread across branches and bind parameters in one shared array.
      # The folded term binds once and is reused by every branch. The outer
      # statement applies the cursor and both candidate caps after root filtering.
      #
      # Scope fragments of one (domain, doctype) pair are compiled once
      # and cached: a composition root that is itself searchable reuses
      # its branch's fragment SQL and already-bound parameters in the
      # root scope check.
      private def self.build_statement(
        data_db : DB::Connection,
        batch : PreloadedBatch,
        term : String,
        auth_context : RBAC::AuthContext,
        position : Cursor?,
      ) : {String, Array(::DB::Any)}
        preload = batch.metadata
        contributions = batch.contributions
        params = [] of ::DB::Any
        params << Util::LikeEscape.escape(Util::DiacriticFold.fold(term))
        term_idx = params.size

        fragments = {} of Tuple(String, String) => Array(String)
        branches = [] of String
        chain_rows = [] of Tuple(String, String, String)
        root_pairs = [] of Tuple(String, String)

        contributions.each do |c|
          domain_idx = params.size + 1
          params << c.domain
          doctype_idx = params.size + 1
          params << c.doctype
          frag = scope_fragments(data_db, preload, c.domain, c.doctype, auth_context, params, fragments)
          branches << branch_sql(c, domain_idx, doctype_idx, term_idx, frag)

          member_of = c.definition.member_of
          next if member_of.nil?
          chain, root, root_def = walk_chain(c.domain, c.doctype, member_of, preload)
          chain_rows.concat(chain)
          root_pairs << {c.domain, root} if root && root_def
        end

        hits_sql = branches.join("\nUNION ALL\n")
        return plain_statement(hits_sql, params, position) if chain_rows.empty?
        root_statement(data_db, preload, hits_sql, chain_rows, root_pairs.uniq, auth_context, params, fragments, position)
      end

      # Compiles the read-scope fragments of one (domain, doctype) pair
      # once, threading their placeholder indices into the shared params.
      private def self.scope_fragments(
        data_db : DB::Connection,
        preload : RBAC::MetadataPreload,
        domain : String,
        doctype : String,
        auth_context : RBAC::AuthContext,
        params : Array(::DB::Any),
        cache : Hash(Tuple(String, String), Array(String)),
      ) : Array(String)
        cached = cache[{domain, doctype}]?
        return cached unless cached.nil?

        clauses, frag_params = RBAC::ReadEnforcer.list_where_clauses(
          data_db, domain, doctype, auth_context, start_idx: params.size + 1, preload: preload)
        params.concat(frag_params)
        cache[{domain, doctype}] = clauses
        clauses
      end

      # One per-doctype branch. The outer statement applies the cursor and
      # cap after RBAC and composition-root filtering.
      private def self.branch_sql(
        c : Contribution,
        domain_idx : Int32,
        doctype_idx : Int32,
        term_idx : Int32,
        fragments : Array(String),
      ) : String
        scope_sql = fragments.empty? ? "" : " AND (#{fragments.join(" OR ")})"
        is_child = !c.definition.member_of.nil?
        <<-SQL
          (SELECT id, domain, doc_type, display_name, meta->>'parent_id' AS parent_id,
                  #{is_child} AS is_child,
                  similarity(search, $#{term_idx})::float8 AS score
           FROM projections
           WHERE domain = $#{domain_idx} AND doc_type = $#{doctype_idx} AND deleted_at IS NULL
             AND search ILIKE '%' || $#{term_idx} || '%' ESCAPE '\\'#{scope_sql}
           ORDER BY score DESC, domain, doc_type, id)
        SQL
      end

      # Walks one doctype's `member_of` chain: the composition rows the
      # statement's recursive CTE may climb, plus the chain-end root when
      # the chain terminates at a doctype that declares no parent. Rows are
      # domain-scoped — composition is same-domain, and two domains may
      # declare same-named doctypes with different parents. A missing
      # definition or a cycle yields no root — the walk cannot prove a
      # readable terminal, so the hit drops (fail closed).
      private def self.walk_chain(
        domain : String,
        doctype : String,
        first_parent : String,
        preload : RBAC::MetadataPreload,
      ) : {Array(Tuple(String, String, String)), String?, Doctype::DoctypeDefinition?}
        chain = [] of Tuple(String, String, String)
        current = doctype
        parent = first_parent
        root_def = nil

        while chain.size < MAX_COMPOSITION_DEPTH
          parent_name = parent
          break if parent_name.nil?
          chain << {domain, current, parent_name}
          parent_def = preload.definition(domain, parent_name)
          current = parent_name
          return {chain, nil, nil} if parent_def.nil?
          parent = parent_def.member_of
          root_def = parent_def
        end

        root = parent.nil? ? current : nil
        {chain, root, root.nil? ? nil : root_def}
      end

      # Returns whether the doctype's shared `display_name` / `search` columns
      # expose hidden tagged fields to this caller.
      private def self.shared_column_leaks(
        definition : Doctype::DoctypeDefinition,
        auth_context : RBAC::AuthContext,
      ) : NamedTuple(display_name: Bool, search: Bool)
        Doctype::Validation.shared_column_leaks(definition, visible_tags_for(auth_context, definition))
      end

      # The caller's effective tag set for the doctype, or `nil` for a
      # bypass principal (System / Preview) that sees every field.
      private def self.visible_tags_for(
        auth_context : RBAC::AuthContext,
        definition : Doctype::DoctypeDefinition,
      ) : Set(String)?
        return nil if auth_context.system? || auth_context.preview?
        principal = auth_context.principal.as(RBAC::Principal::Real)
        principal.active_role.tags_for(definition.domain, [definition.doctype])
      end

      # ── Statement shapes ────────────────────────────────────────────────

      # The plain shape: every hit is its own root anchor.
      private def self.plain_statement(
        hits_sql : String,
        params : Array(::DB::Any),
        position : Cursor?,
      ) : {String, Array(::DB::Any)}
        cursor_sql = cursor_filter(params, position)
        where_sql = cursor_sql.empty? ? "" : "WHERE #{cursor_sql}"
        params << CANDIDATE_CAP
        candidate_idx = params.size
        sql = <<-SQL
          WITH hits AS (
            #{hits_sql}
          ),
          candidates AS (
            SELECT h.*,
                   ROW_NUMBER() OVER (
                     PARTITION BY h.domain, h.doc_type ORDER BY h.score DESC, h.id
                   ) AS pair_seq
            FROM hits h
            #{where_sql}
          )
          SELECT h.domain, h.doc_type, h.id, h.display_name, h.score,
                 h.doc_type AS root_type, h.id AS root_id,
                 h.display_name AS root_display_name,
                 NULL::text AS child_label
          FROM candidates h
          WHERE h.pair_seq <= #{PER_DOCTYPE_CANDIDATE_CAP}
          ORDER BY h.score DESC, h.domain, h.doc_type, h.id
          LIMIT $#{candidate_idx}
        SQL
        {sql, params}
      end

      # The root-resolving shape: composition children climb to their
      # aggregate root in a recursive CTE, and the root's own read scope
      # is enforced on the anchor. A child hit without a readable, live,
      # intact root falls out of the final WHERE — nothing reaches the
      # client.
      private def self.root_statement(
        data_db : DB::Connection,
        preload : RBAC::MetadataPreload,
        hits_sql : String,
        chain_rows : Array(Tuple(String, String, String)),
        root_pairs : Array(Tuple(String, String)),
        auth_context : RBAC::AuthContext,
        params : Array(::DB::Any),
        fragments : Hash(Tuple(String, String), Array(String)),
        position : Cursor?,
      ) : {String, Array(::DB::Any)}
        pm_values = chain_rows.map do |(domain, child_dt, parent_dt)|
          domain_idx = params.size + 1
          params << domain
          child_idx = params.size + 1
          params << child_dt
          parent_idx = params.size + 1
          params << parent_dt
          "($#{domain_idx}, $#{child_idx}, $#{parent_idx})"
        end.join(", ")

        root_scope = root_pairs.map do |(domain, doctype)|
          frag = scope_fragments(data_db, preload, domain, doctype, auth_context, params, fragments)
          domain_idx = params.size + 1
          params << domain
          doctype_idx = params.size + 1
          params << doctype
          root_branch(frag, domain_idx, doctype_idx)
        end.join("\n             OR ")

        # No provable root anywhere (every chain ended at a missing
        # definition): the child hits drop — fail closed — and only the
        # root-doctype hits answer.
        scope_filter = if root_scope.empty?
                         "h.is_child = FALSE"
                       else
                         "h.is_child = FALSE\n             OR (#{root_scope})"
                       end

        cursor_sql = cursor_filter(params, position)
        cursor_clause = cursor_sql.empty? ? "" : " AND #{cursor_sql}"
        params << CANDIDATE_CAP
        candidate_idx = params.size
        sql = <<-SQL
          WITH RECURSIVE
          pm(domain, child_dt, parent_dt) AS (VALUES #{pm_values}),
          hits AS (
            #{hits_sql}
          ),
          walk AS (
            SELECT h.id AS hit_id, h.domain AS hit_domain, h.doc_type AS hit_doc_type,
                   h.doc_type AS node_type, h.id AS node_id,
                   h.parent_id AS node_parent_id, h.display_name AS node_display_name,
                   0 AS depth
            FROM hits h
            WHERE h.is_child
            UNION ALL
            SELECT w.hit_id, w.hit_domain, w.hit_doc_type,
                   p.doc_type, p.id, p.meta->>'parent_id',
                   p.display_name, w.depth + 1
            FROM walk w
            JOIN pm ON pm.domain = w.hit_domain AND pm.child_dt = w.node_type
            JOIN projections p
              ON p.domain = w.hit_domain AND p.doc_type = pm.parent_dt
             AND p.id = w.node_parent_id AND p.deleted_at IS NULL
            WHERE w.depth < #{MAX_COMPOSITION_DEPTH}
          ),
          terminal AS (
            SELECT DISTINCT ON (w.hit_domain, w.hit_doc_type, w.hit_id)
                   w.hit_domain, w.hit_doc_type, w.hit_id,
                   w.hit_domain AS root_domain, w.node_type AS root_type,
                   w.node_id AS root_id, w.node_display_name AS root_display_name
            FROM walk w
            WHERE NOT EXISTS (
              SELECT 1 FROM pm
              WHERE pm.domain = w.hit_domain AND pm.child_dt = w.node_type
            )
            ORDER BY w.hit_domain, w.hit_doc_type, w.hit_id, w.depth DESC
          ),
          candidates AS (
            SELECT h.domain, h.doc_type, h.id, h.display_name, h.score,
                   COALESCE(t.root_type, h.doc_type) AS root_type,
                   COALESCE(t.root_id, h.id) AS root_id,
                   COALESCE(t.root_display_name, h.display_name) AS root_display_name,
                   CASE WHEN h.is_child THEN h.display_name END AS child_label,
                   ROW_NUMBER() OVER (
                     PARTITION BY h.domain, h.doc_type ORDER BY h.score DESC, h.id
                   ) AS pair_seq
            FROM hits h
            LEFT JOIN terminal t
              ON t.hit_domain = h.domain AND t.hit_doc_type = h.doc_type AND t.hit_id = h.id
            WHERE (#{scope_filter})#{cursor_clause}
          )
          SELECT h.domain, h.doc_type, h.id, h.display_name, h.score,
                 h.root_type, h.root_id, h.root_display_name, h.child_label
          FROM candidates h
          WHERE h.pair_seq <= #{PER_DOCTYPE_CANDIDATE_CAP}
          ORDER BY h.score DESC, h.domain, h.doc_type, h.id
          LIMIT $#{candidate_idx}
        SQL
        {sql, params}
      end

      # Restart and progress predicates run after row scopes and root gates.
      private def self.cursor_filter(params : Array(::DB::Any), cursor : Cursor?) : String
        return "" unless cursor
        restart = restart_filter(params, cursor.restart)
        return restart if cursor.progress.empty?
        "(#{restart} OR (#{progress_filter(params, cursor.progress)}))"
      end

      # The global high-water row was returned, so its restart is exclusive.
      private def self.restart_filter(params : Array(::DB::Any), position : Position) : String
        params << position.score
        score_idx = params.size
        params << position.domain
        domain_idx = params.size
        params << position.doc_type
        doctype_idx = params.size
        params << position.id
        id_idx = params.size
        <<-SQL
          (h.score < $#{score_idx} OR (
            h.score = $#{score_idx} AND (
              h.domain > $#{domain_idx} OR
              (h.domain = $#{domain_idx} AND h.doc_type > $#{doctype_idx}) OR
              (h.domain = $#{domain_idx} AND h.doc_type = $#{doctype_idx} AND h.id > $#{id_idx})
            )
          ))
        SQL
      end

      # Each progress row is an inclusive restart inside one doctype pair.
      private def self.progress_filter(params : Array(::DB::Any), positions : Array(Position)) : String
        comparisons = positions.map do |position|
          params << position.score
          score_idx = params.size
          params << position.domain
          domain_idx = params.size
          params << position.doc_type
          doctype_idx = params.size
          params << position.id
          id_idx = params.size
          <<-SQL
            (h.domain = $#{domain_idx} AND h.doc_type = $#{doctype_idx} AND (
              h.score < $#{score_idx} OR (
                h.score = $#{score_idx} AND h.id >= $#{id_idx}
              )
            ))
          SQL
        end
        comparisons.join(" OR ")
      end

      # One root-doctype scope branch of the final WHERE: the terminal
      # anchor must be a live row of that doctype that satisfies the root
      # doctype's read scope. The fragment SQL runs inside the EXISTS
      # subquery, where the bare `content` / `meta` / `id` references of
      # the enforcer's predicates resolve to the root row.
      private def self.root_branch(fragments : Array(String), domain_idx : Int32, doctype_idx : Int32) : String
        scope_sql = fragments.empty? ? "" : " AND (#{fragments.join(" OR ")})"
        <<-SQL
          (t.root_type = $#{doctype_idx} AND t.root_domain = $#{domain_idx} AND EXISTS (
             SELECT 1 FROM projections root
             WHERE root.id = t.root_id AND root.domain = t.root_domain
               AND root.doc_type = t.root_type#{scope_sql}
           ))
        SQL
      end
    end
  end
end
