# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../database"
require "./send"
require "../util/pagination"

module Facet
  module Notification
    # One row of a notification list response.
    #
    # `actions` is the parsed `Action` descriptor array — the same shape
    # `Send` validated at write time, so consumers never touch raw JSON.
    record Item,
      id : String,
      account_id : String,
      domain : String,
      doc_type : String,
      doc_id : String,
      kind : String,
      icon : String?,
      title : String,
      body : String,
      data : JSON::Any,
      actions : Array(Action),
      read_at : Time?,
      actioned_at : Time?,
      created_at : Time,
      app_id : String?

    # Read paths for notifications: the paginated list and the unread
    # badge count. Both are scoped to a single account — there is no
    # cross-account read path.
    module List
      DEFAULT_PER_PAGE =  20
      MAX_PER_PAGE     = 100

      # Paginated list for one account.
      #
      # Ordering is always `created_at DESC, id DESC` (newest first),
      # regardless of filters. The `id` tiebreaker makes pagination
      # deterministic for rows that share the same `created_at`
      # millisecond (`id` is a ULID — time-sortable, monotonically
      # increasing). This is an invariant of the API — no `sort`
      # parameter is accepted. Callers that need a different order sort
      # client-side.
      #
      # `only_unread: true` filters on `read_at IS NULL`.
      # `kind: "..."` filters by kind (optional).
      # `app_id: "..."` filters by the producing `app.App` (optional) — an
      # app lists its own notifications with its own id. Facet's own rows
      # carry `NULL` and are not matched by an `app_id` filter.
      # `per_page` defaults to 20, clamped to 1..100.
      #
      # Returns the released `{items, count, more}` tuple. `count` keeps
      # its capped-count meaning from the page offset, and `more` reports
      # count-cap truncation. Use `list_with_next_page` when the caller
      # needs the explicit continuation flag.
      def self.list(
        db : DB::Connection,
        account_id : String,
        only_unread : Bool = false,
        kind : String? = nil,
        page : Int32 = 1,
        per_page : Int32 = DEFAULT_PER_PAGE,
        app_id : String? = nil,
      ) : {Array(Item), Int32, Bool}
        items, count, more, _next_page = list_with_next_page(
          db, account_id, only_unread: only_unread, kind: kind,
          page: page, per_page: per_page, app_id: app_id,
        )
        {items, count, more}
      end

      # Returns `{items, count, more, next_page}` for the HTTP envelope.
      # `count` is the released capped count from the page offset, not the
      # page size or an exact global total. `more` keeps its released
      # meaning: the capped count exceeded `COUNT_CAP`. `next_page` comes
      # from the existing row probe and reports whether this page has a
      # continuation. The two flags are independent.
      def self.list_with_next_page(
        db : DB::Connection,
        account_id : String,
        only_unread : Bool = false,
        kind : String? = nil,
        page : Int32 = 1,
        per_page : Int32 = DEFAULT_PER_PAGE,
        app_id : String? = nil,
      ) : {Array(Item), Int32, Bool, Bool}
        raise ArgumentError.new("Notification list account_id is required") if account_id.blank?
        raise ArgumentError.new("Notification list page must be positive") if page < 1

        per_page = per_page.clamp(1, MAX_PER_PAGE)
        offset = Facet::Util::Pagination.offset(page, per_page)
        raise ArgumentError.new("Notification list page is too large") if offset.nil?

        conditions = ["account_id = $1"]
        params = [account_id] of ::DB::Any
        conditions << "read_at IS NULL" if only_unread
        if kind
          params << kind
          conditions << "kind = $#{params.size}"
        end
        if app_id
          params << app_id
          conditions << "app_id = $#{params.size}"
        end

        # Capped count from the page offset: the caller learns the real
        # number of matching notifications up to the shared cap, not the
        # page size plus a probe row.
        count_params = params
        total = db.query_one(
          <<-SQL,
            SELECT COUNT(*) FROM (
              SELECT 1 FROM notifications
              WHERE #{conditions.join(" AND ")}
              ORDER BY created_at DESC, id DESC
              LIMIT #{HTTP::Responders::COUNT_CAP + 1} OFFSET #{offset}
            ) AS sub
          SQL


          args: count_params,
          as: Int64,
        )

        # One row beyond the page decides the `next_page` flag.
        params << per_page + 1
        params << offset

        rows = db.query_all(
          "SELECT id, account_id, domain, doc_type, doc_id, kind, icon, title, body,
                  data, actions, read_at, actioned_at, created_at, app_id
           FROM notifications
           WHERE #{conditions.join(" AND ")}
           ORDER BY created_at DESC, id DESC
           LIMIT $#{params.size - 1} OFFSET $#{params.size}",
          args: params,
        ) do |rs|
          id = rs.read(String)
          row_account_id = rs.read(String)
          domain = rs.read(String)
          doc_type = rs.read(String)
          doc_id = rs.read(String)
          row_kind = rs.read(String)
          icon = rs.read(String?)
          title = rs.read(String)
          body = rs.read(String)
          data = rs.read(JSON::Any)
          actions = parse_actions(rs.read(JSON::Any))
          read_at = rs.read(Time?)
          actioned_at = rs.read(Time?)
          created_at = rs.read(Time)
          row_app_id = rs.read(String?)
          Item.new(
            id, row_account_id, domain, doc_type, doc_id, row_kind, icon,
            title, body, data, actions, read_at, actioned_at, created_at, row_app_id,
          )
        end

        next_page = rows.size > per_page
        items = rows.first(per_page)
        {items, total.to_i32, total > HTTP::Responders::COUNT_CAP, next_page}
      end

      # Unread count for the account — cheap query for the badge,
      # served by the partial unread index.
      def self.unread_count(db : DB::Connection, account_id : String, app_id : String? = nil) : Int32
        raise ArgumentError.new("Notification unread_count account_id is required") if account_id.blank?

        if app_id
          return db.scalar(
            "SELECT count(*) FROM notifications WHERE account_id = $1 AND read_at IS NULL AND app_id = $2",
            account_id, app_id,
          ).as(Int64).to_i32
        end

        db.scalar(
          "SELECT count(*) FROM notifications WHERE account_id = $1 AND read_at IS NULL",
          account_id,
        ).as(Int64).to_i32
      end

      private def self.parse_actions(json : JSON::Any) : Array(Action)
        json.as_a.map do |entry|
          Action.new(
            key: entry["key"].as_s,
            label: entry["label"].as_s,
            variant: entry["variant"]?.try(&.as_s),
            confirm: entry["confirm"]?.try(&.as_s),
          )
        end
      end
    end
  end
end
