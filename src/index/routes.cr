# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "kemal"
require "../database"
require "../http/helpers"
require "../http/list_request"
require "../rbac"
require "./list"
require "./manager"

module Facet
  module Index
    # HTTP route for the managed-index status surface.
    #
    # `GET /Api/Indexes` lists the `doctype_indexes` tracking rows — one
    # row per physical PostgreSQL partial index the `Index::Manager` owns,
    # with its lifecycle status. The path is a pseudo-doctype (one segment
    # after `/Api`, like `/Api/Audit`) because indexes span every domain;
    # `HTTP::DomainGate` passes the path through unchanged.
    #
    # Registered by `HTTP::Server.routes` next to the doctype routes.
    # Authorization mirrors the global audit log: the caller must hold an
    # unrestricted wildcard `read` permission (`*.*`) with no app-grant
    # ceiling — the operator gate. The list is
    # read-only; DDL stays with `Index::Manager`. The one mutation the
    # surface serves is `POST /Api/Indexes/:id/retry`, which enqueues an
    # asynchronous rebuild of one row through the same gated DDL path the
    # `index:retry` CLI runs. Both transports admit list parameters
    # strictly: a query parameter or body key outside the list grammar
    # answers `422`, and the filter map must match the served grammar
    # (`Index::List.validate_filters`).
    module Routes
      def self.register : Nil
        get "/Api/Indexes" do |env|
          handle_list(env)
        end

        query "/Api/Indexes" do |env|
          handle_query_list(env)
        end

        post "/Api/Indexes/:id/retry" do |env|
          handle_retry(env)
        end
      end

      # Strict admission: a query parameter (or merged body key) outside
      # the list grammar answers `422` naming it — the same contract the
      # document list and the audit list serve. The route reads no keys
      # beyond the grammar, so no extras are admitted.
      private def self.handle_list(env)
        list_req = HTTP::Helpers.get_list_request(env, strict: true) || return
        render_list(env, list_req)
      end

      # QUERY variant: the parameters ride the body only. The parse is
      # strict like the GET form — `Gates.query_body_json` holds the
      # body-only transport contract (query-string `422`, `415` media-type
      # gate, JSON-object gate) and `ListRequest.from_json` runs with
      # `strict: true`, the same shim the document list route runs.
      private def self.handle_query_list(env)
        parsed = HTTP::Helpers.query_body_json(env) || return
        result = HTTP::ListRequest.from_json(parsed, strict: true)
        if result.is_a?(Facet::ServiceError)
          HTTP::Helpers.error_response(env, result.status, result.message)
          return
        end
        render_list(env, result)
      end

      private def self.render_list(env, list_req)
        HTTP::Helpers.accept_query(env)
        result = Database.with_db(:read_only) do |db|
          Index::List.call(
            db,
            filters: list_req.filters,
            sort: list_req.sort,
            page: list_req.page,
            items_per_page: list_req.items,
            auth_context: HTTP::Helpers.auth_context(env),
          )
        end
        write_list_result(env, result)
      end

      # Writes the list result in the platform `{ data, meta }` shape. `count`
      # is the real total from the page offset, truncated at the shared cap;
      # `more` comes from the service and is true only when counting was
      # truncated (B-297).
      private def self.write_list_result(env, result)
        case result
        in Index::List::Result
          env.response.status_code = 200
          count, _ = HTTP::Helpers.capped_count(result.total, 0)
          {
            data: result.items.map { |row| row_hash(row) },
            meta: {count: count, more: result.more},
          }.to_json
        in Facet::ServiceError
          HTTP::Helpers.error_response(env, result.status, result.message)
        end
      end

      # Converts one tracking row to a JSON-safe hash. Timestamps are the
      # stored tz-naive UTC columns serialized verbatim (RFC-3339).
      private def self.row_hash(row : Index::List::Row) : NamedTuple
        {
          id:            row.id,
          domain:        row.domain,
          doc_type:      row.doc_type,
          field_name:    row.field_name,
          index_type:    row.index_type,
          index_name:    row.index_name,
          status:        row.status,
          error_message: row.error_message,
          created_at:    row.created_at.to_rfc3339,
          updated_at:    row.updated_at.to_rfc3339,
        }
      end

      # `POST /Api/Indexes/:id/retry` — enqueue an asynchronous rebuild of
      # one tracking row (the platform indexes page's Retry action). The
      # authorization mirrors the list route — an unrestricted wildcard
      # `read` on `*.*` with no app-grant ceiling, the operator gate that
      # already owns this surface; the action mutates platform DDL, never
      # document data.
      #
      # The synchronous part is cheap: the row read, the retryable-status
      # gate, the definition re-check, and the atomic claim (a racing
      # second request answers `409`). The DDL itself runs in a background
      # fiber under the DDL gate, so the response never blocks on it. The
      # `202` body carries the claimed row (`status = pending`) so the UI
      # can reflect the enqueue without a refetch. A body is neither read
      # nor required.
      private def self.handle_retry(env)
        return unless HTTP::Helpers.require_csrf(env)

        unless HTTP::Helpers.auth_context(env).operator_authorized?("read")
          HTTP::Helpers.error_response(env, 403, "Forbidden")
          return
        end

        row_id = env.params.url["id"]
        request = Database.with_db(:read_write) do |db|
          Index::Manager.enqueue_retry(db, row_id)
        end

        case request.outcome
        when .enqueued?
          row = Database.with_db(:read_only) { |db| fetch_row(db, row_id) }
          unless row
            HTTP::Helpers.error_response(env, 404, "Index tracking row not found")
            return
          end
          env.response.status_code = 202
          {data: row_hash(row)}.to_json
        when .not_found?
          HTTP::Helpers.error_response(env, 404, "Index tracking row not found")
        when .doctype_unreadable?
          HTTP::Helpers.error_response(
            env,
            409,
            "The index's doctype was not found or its definition is unreadable — " \
            "the index cannot be rebuilt; run facet index:retry to re-check"
          )
        else
          status = request.status || "unknown"
          HTTP::Helpers.error_response(
            env,
            409,
            "Index is not retryable in status '#{status}' — only error rows, and pending rows " \
            "stale beyond #{Manager::PENDING_STALE_MINUTES} minutes, can be retried"
          )
        end
      end

      # Reads the claimed row for the `202` response — the same JSON shape
      # the list serves, so the client can patch the row in place.
      private def self.fetch_row(db : DB::Connection, row_id : String) : List::Row?
        db.query_one?("SELECT id, domain, doc_type, field_name, index_type, index_name, status, error_message, created_at, updated_at " \
                      "FROM doctype_indexes WHERE id = $1", row_id) do |rs|
          List::Row.new(
            id: rs.read(String),
            domain: rs.read(String),
            doc_type: rs.read(String),
            field_name: rs.read(String),
            index_type: rs.read(String),
            index_name: rs.read(String),
            status: rs.read(String),
            error_message: rs.read(String?),
            created_at: rs.read(Time),
            updated_at: rs.read(Time),
          )
        end
      end
    end
  end
end
