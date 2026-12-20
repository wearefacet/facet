# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "kemal"
require "../http/helpers"
require "../util/keyset_cursor"
require "./query"

module Facet
  module Search
    # HTTP routes of the cross-doctype search.
    #
    # - `GET|QUERY /Api/:domain/search` — one domain.
    # - `GET|QUERY /Api/search` — the whole application.
    #
    # GET merges the query string with a JSON body; query-string values win.
    # QUERY is body-only. Both transports accept `q` and an opaque `cursor`.
    # Responses carry labels only, never document `content`.
    module Routes
      def self.register : Nil
        get "/Api/:domain/search" do |env|
          handle_get(env, app_wide: false)
        end

        query "/Api/:domain/search" do |env|
          handle_query(env, app_wide: false)
        end

        get "/Api/search" do |env|
          handle_get(env, app_wide: true)
        end

        query "/Api/search" do |env|
          handle_query(env, app_wide: true)
        end
      end

      # ── Handlers ────────────────────────────────────────────────────────

      private def self.handle_get(env, app_wide : Bool)
        body : JSON::Any? = nil
        raw = HTTP::Helpers.parse_body(env)
        unless raw.nil? || raw.empty?
          body = parse_get_body(env, raw) || return
        end

        query_term = env.params.query["q"]?
        term = query_term.nil? ? body.try(&.["q"]?.try(&.as_s?)) || "" : query_term
        cursor = env.params.query["cursor"]?
        cursor = cursor_from_json(body.try(&.["cursor"]?)) if cursor.nil? && body
        render(env, term, cursor, app_wide)
      rescue Util::KeysetCursor::InvalidCursor
        HTTP::Helpers.error_response(env, 422, "Invalid cursor")
      end

      private def self.handle_query(env, app_wide : Bool)
        body = HTTP::Helpers.query_body_json(env) || return
        term = body["q"]?.try(&.as_s?) || ""
        cursor = cursor_from_json(body["cursor"]?)
        render(env, term, cursor, app_wide)
      rescue Util::KeysetCursor::InvalidCursor
        HTTP::Helpers.error_response(env, 422, "Invalid cursor")
      end

      private def self.cursor_from_json(raw : JSON::Any?) : String?
        return nil if raw.nil? || raw.raw.nil?
        raw.as_s? || raise Util::KeysetCursor::InvalidCursor.new("Invalid cursor")
      end

      # Parses a GET request body that must be a JSON object. Returns nil
      # after writing the 422 error response.
      private def self.parse_get_body(env, raw : String) : JSON::Any?
        parsed = begin
          JSON.parse(raw)
        rescue
          HTTP::Helpers.error_response(env, 422, "Invalid JSON body")
          return nil
        end
        unless parsed.as_h?
          HTTP::Helpers.error_response(env, 422, "Invalid JSON body — the request body must be a JSON object")
          return nil
        end
        parsed
      end

      private def self.render(env, raw_term : String, cursor : String?, app_wide : Bool)
        HTTP::Helpers.accept_query(env)
        term = raw_term.strip
        page = fetch_page(env, term, cursor, app_wide)
        return HTTP::Helpers.error_response(env, 404, "Not found") if page.nil?
        write_response(env, term, page, app_wide ? "app" : "domain")
      end

      # Returns nil only when the domain-scoped route named an unknown domain.
      private def self.fetch_page(
        env,
        term : String,
        cursor : String?,
        app_wide : Bool,
      ) : Search::Query::Page?
        if term.size < Search::MIN_TERM_LENGTH
          return Search::Query::Page.new(hits: [] of Search::Hit, next_cursor: nil)
        end
        auth_context = HTTP::Helpers.auth_context(env)
        if app_wide
          Search::Query.app_page(term, auth_context, cursor)
        else
          Search::Query.domain_page(term, env.params.url["domain"], auth_context, cursor)
        end
      end

      # ── Response ────────────────────────────────────────────────────────

      private def self.write_response(
        env,
        term : String,
        page : Search::Query::Page,
        scope : String,
      )
        hits = page.hits
        body = JSON.build do |json|
          json.object do
            json.field "data" do
              json.array do
                each_group(hits) do |domain, doctype, group_hits|
                  json.object do
                    json.field "domain", domain
                    json.field "doctype", doctype
                    json.field "hits" do
                      json.array do
                        group_hits.each { |hit| hit_json(json, hit) }
                      end
                    end
                  end
                end
              end
            end
            json.field "meta" do
              json.object do
                json.field "q", term
                json.field "count", hits.size
                json.field "scope", scope
                json.field "next_cursor", page.next_cursor
              end
            end
          end
        end
        HTTP::Helpers.write_json(env, 200, body)
      end

      private def self.hit_json(json : JSON::Builder, hit : Search::Hit)
        json.object do
          json.field "id", hit.id
          json.field "display_name", hit.display_name
          json.field "rank", hit.rank
          json.field "root_doctype", hit.root_doctype
          json.field "root_id", hit.root_id
          json.field "root_display_name", hit.root_display_name
          json.field "child_label", hit.child_label
        end
      end

      # Walks hit groups in first-hit order. The global hit order fixes each
      # group's position; a separate key array keeps that order deterministic.
      private def self.each_group(hits : Array(Search::Hit), & : (String, String, Array(Search::Hit)) -> Nil)
        keys = [] of Tuple(String, String)
        grouped = {} of Tuple(String, String) => Array(Search::Hit)
        hits.each do |hit|
          key = {hit.domain, hit.doc_type}
          group = grouped[key]?
          if group.nil?
            group = [] of Search::Hit
            grouped[key] = group
            keys << key
          end
          group << hit
        end
        keys.each { |key| yield key[0], key[1], grouped[key] }
      end
    end
  end
end
