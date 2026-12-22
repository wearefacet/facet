# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "kemal"
require "../database"
require "../event"
require "../http/helpers"
require "../http/nested_path_resolver"
require "../document/sidecar_handler"
require "../rbac"
require "../rbac/read_enforcer"
require "../document/create"
require "../document/row_access"
require "../document/read"
require "../document/update"
require "../document/delete"
require "../document/action"
require "../document/list"
require "../mutation/client"

module Facet
  module HTTP
    # REST catch-all routes for nested document paths.
    #
    # These handle paths like `/Api/:domain/:doctype/:id/contacts` (list children)
    # and `/Api/:domain/:doctype/:id/contacts/:child_id` (read/write a child).
    #
    # Registered by `HTTP::Server.routes`.
    module RestRoutes
      # First path segments that host no document doctypes — virtual or
      # operator namespaces. `DomainGate::RESERVED_SEGMENTS` owns the
      # full reservation list; `iam`, `search` and `assistant` are left
      # out here because real documents live (or may live) under them,
      # and their nested children stay served by this catch-all.
      VIRTUAL_NAMESPACES = %w[Audit Indexes Artifacts SystemSettings openapi.json]

      def self.register : Nil
        {% for m in %w[get post patch delete] %}
          {{m.id}} "/Api/:domain/:doctype/:id/*rest" do |env|
            handle_rest(env, env.params.url["domain"], env.params.url["doctype"], env.params.url["id"], env.params.url["rest"], "{{m.id}}")
          end
        {% end %}
      end

      # ── Rest route dispatch ─────────────────────────────────────────────

      # Entry point — parses the rest path and delegates to method-specific handlers.
      private def self.handle_rest(env, domain, root_doctype, root_id, rest_raw, method)
        segments = rest_raw.split('/').reject(&.empty?)
        env.response.content_type = "application/json"

        # A deep path under a virtual namespace matched no dedicated route.
        # The segment must not read as a document domain — the machinery
        # answered "Unknown doctype: Audit.<id>" for /Api/Audit/... URLs.
        # The 404 body mirrors the gate's answer for reserved segments.
        if VIRTUAL_NAMESPACES.includes?(domain)
          return Helpers.write_json_error(env, 404, "Not found")
        end

        if segments.empty?
          return Helpers.write_json_error(env, 400, "Nested path is empty")
        end

        # Read routes resolve a qualified root id before dispatch. Write
        # services resolve it after their class gate.
        root_id = Helpers.canonical_doc_id(domain, root_doctype, root_id) if method == "get"

        case method
        when "get"   then rest_get(env, domain, root_doctype, root_id, segments)
        when "post"  then rest_post(env, domain, root_doctype, root_id, segments)
        when "patch" then rest_patch(env, domain, root_doctype, root_id, segments)
        else              rest_delete(env, domain, root_doctype, root_id, segments)
        end
      end

      # GET: sidecar dispatch first (1 segment → list, 2 segments → read a
      # sidecar document), then odd segments → list children, even segments →
      # read a child document.
      private def self.rest_get(env, domain, root_doctype, root_id, segments)
        # Per-document sidecar read: dispatched BEFORE the child parent
        # resolution — a 2-segment sidecar path is not a child walk, and
        # `resolve_immediate_parent` would 404 it as an unknown child. A
        # segment cannot be both a sidecar and a child (publish-time
        # validation), so there is no ambiguity. Deeper paths fall through —
        # a sidecar never hosts anything.
        if segments.size == 2
          rendered = render_sidecar_read(env, domain, root_doctype, root_id, segments[0], segments[1])
          return rendered unless rendered.nil?
        end

        parent_defn, immediate_parent_id, parent_err =
          resolve_immediate_parent(domain, root_doctype, root_id, segments)
        if parent_err
          Helpers.write_json_error(env, parent_err[:status], parent_err[:message])
          return
        end

        if reject_wrong_domain_doctype?(env, domain, root_doctype, root_id, segments)
          return
        end

        auth_ctx = Helpers.auth_context(env)

        # RBAC parent gate. Runs before ANY response — including an ETag 304 —
        # so a caller without access always gets an authorization answer,
        # never a cache short-circuit. A caller with no read grant on the
        # parent doctype at all answers 403 — the class-level denial the
        # write side gives. A grant holder that cannot see this parent
        # gets the non-disclosing 404 below: for them a missing and an
        # out-of-scope parent are indistinguishable. For a single-segment
        # path the immediate parent IS the root document, so this gate
        # also covers the sidecar list branch below
        # (`Document::SidecarHandler.list` re-checks its gates
        # defensively).
        if Facet::RBAC::ReadEnforcer.read_denied?(domain, parent_defn.as(Facet::Doctype::DoctypeDefinition).doctype, auth_ctx)
          Helpers.write_json_error(env, 403, "Forbidden")
          return
        end
        parent_authorized = Database.with_db(:read_only) do |db|
          Facet::RBAC::ReadEnforcer.parent_authorized?(
            db, domain, parent_defn.as(Facet::Doctype::DoctypeDefinition).doctype,
            immediate_parent_id.as(String), auth_ctx
          )
        end
        unless parent_authorized
          Helpers.write_json_error(env, 404, "Not found")
          return
        end

        # Sidecar collection: the segment must be a key in the host's
        # `sidecars` map. Checked before the child resolution — a segment
        # cannot be both a sidecar and a child (publish-time validation), so
        # there is no ambiguity. Only the single-segment form is a sidecar
        # collection; the 2-segment form was handled above as a per-document
        # sidecar read; deeper paths fall through to the child resolver.
        if segments.size == 1
          rendered = render_sidecar_list(env, domain, root_doctype, root_id, segments[0], auth_ctx)
          return rendered unless rendered.nil?
        end

        if segments.size.odd?
          render_child_list(env, auth_ctx, domain, root_doctype, root_id, segments, immediate_parent_id.as(String))
        else
          render_child_read(env, auth_ctx, domain, root_doctype, root_id, segments)
        end
      end

      # Renders the child collection for the odd rest segments at any depth.
      # `parent_id` is the resolved immediate parent's document id — the ETag
      # version and the list query are both scoped to it.
      private def self.render_child_list(
        env,
        auth_ctx : Facet::RBAC::AuthContext,
        domain : String,
        root_doctype : String,
        root_id : String,
        segments : Array(String),
        parent_id : String,
      )
        _, doctype, _, err = resolve_child_target(domain, root_doctype, root_id, segments)
        if err
          Helpers.write_json_error(env, err[:status], err[:message])
          return
        end
        doctype = doctype.as(String)

        # The child doctype's own definition must resolve before the strict
        # parameter parse (B-366): the list-mode resolver checks the
        # relationship on the parent, not the child's definition row, and
        # an unknown child doctype must answer the list service's 404 —
        # never the grammar's 422.
        child_defn = Database.with_db(:read_only) { |db| Helpers.fetch_doctype_defn(db, "#{domain}.#{doctype}") }
        if child_defn.nil?
          Helpers.write_json_error(env, 404, "Unknown doctype: #{domain}.#{doctype}")
          return
        end

        # The child list serves the full list grammar (page, items, sort,
        # filters, select, aggregate, field, scope, deleted) — the same
        # contract as the flat route, scoped to one parent. `aggregate`,
        # `field`, and `filters` mirror the top-level list route so a client
        # can count, run a field aggregate (`sum` / `avg` / `min` / `max`),
        # or filter the children of a parent without fetching them. Filters
        # ride the same grammar and the same validation as the flat route —
        # a malformed filter answers 422, never a silent unfiltered result
        # (B-20/B-41). Unknown parameters answer 422 the same way (the B-169
        # remainder). `select` is validated against the child doctype's
        # definition before the ETag short-circuit, so an unknown key
        # answers the same 422 the flat route gives.
        child_req = HTTP::ListRequest.from_query(env.params.query, strict: true)
        if child_req.is_a?(Facet::ServiceError)
          Helpers.write_json_error(env, child_req.status, child_req.message)
          return
        end
        return unless Document::Routes.validate_list_select(env, child_defn.as(Facet::Doctype::DoctypeDefinition), child_req.select)

        # Authorize the child list before the ETag short-circuit: `*` matches
        # unconditionally, so an unauthorized caller must never reach a 304.
        authorize_path = composition_path(domain, root_doctype, root_id, segments)
        authorize_root = resolved_authorize_root_id(domain, authorize_path, root_id, segments)
        return unless authorize_child_list(env, auth_ctx, domain, doctype.as(String), authorize_path, authorize_root)

        # ETag short-circuit — after the RBAC parent and child-list gates,
        # before the items query. The version is scoped to THIS parent's
        # children (`meta->>'parent_id'`), so two parents of the same doctype
        # never share a validator. The fingerprint carries the full request
        # (the flat route's rule): page, items, and sort are always
        # serialized, so two different pages or orders never share an ETag,
        # and two aggregates over different fields never alias.
        version, scope_digest = Database.with_db(:read_only) do |db|
          {
            Facet::Document::List.child_collection_version(db, domain, doctype.as(String), parent_id),
            Helpers.scope_fingerprint(db, auth_ctx, domain),
          }
        end
        version_tag = version.try(&.to_rfc3339(fraction_digits: 6)) || "empty"
        collection_tag = "#{Helpers.role_fingerprint(auth_ctx)}:#{scope_digest}:#{Helpers.list_request_fingerprint(child_req)}:#{version_tag}"
        if Helpers.not_modified?(env, collection_tag)
          Helpers.write_not_modified(env, collection_tag)
          return
        end

        list_result = begin
          Database.with_db(:read_only) { |db| Facet::Document::List.call(db, domain, doctype.as(String), filters: child_req.filters, sort: child_req.sort, page: child_req.page, items_per_page: child_req.items, auth_context: auth_ctx, parent_id: parent_id, aggregate: child_req.aggregate, field: child_req.field, include_deleted: child_req.include_deleted?, named_scope: child_req.scope, authorize_path: authorize_path, authorize_root_id: authorize_root) }
        rescue ex : PQ::PQError
          # Same contract as the top-level list route: aggregate requests
          # run uncapped, so a statement_timeout cancellation maps to 503.
          raise ex unless child_req.aggregate && Helpers.statement_timeout?(ex)
          Helpers.write_json_error(env, 503, "The request exceeded the server's statement timeout — narrow the filters and retry")
          return
        end
        case list_result
        in Facet::Document::List::Result
          write_child_list_result(env, list_result, collection_tag, select_fields: child_req.select)
        in Facet::Document::List::AggregateResult
          # Aggregate payload over the parent's children — same contract as
          # the top-level list route (`more` is always false; `count` is the
          # contributing-row count from the same statement).
          env.response.status_code = 200
          env.response.content_type = "application/json"
          Helpers.set_etag_header(env, collection_tag)
          {data: {value: list_result.value}, meta: {count: list_result.count, more: false, has_next_page: false}}.to_json
        in Facet::ServiceError
          Helpers.write_json_error(env, list_result.status, list_result.message)
        end
      end

      # Writes the class-level 403 and returns false when the caller holds no
      # read grant on the child list path (role denial or app-grant ceiling).
      # Returns true when the list may proceed to the ETag short-circuit.
      private def self.authorize_child_list(
        env,
        auth_ctx : Facet::RBAC::AuthContext,
        domain : String,
        doctype : String,
        authorize_path : Array(String)?,
        root_id : String,
      ) : Bool
        return true unless Facet::RBAC::ReadEnforcer.list_denied?(domain, doctype, auth_ctx, authorize_path, root_id)

        Database.with_db(:read_only) do |db|
          Facet::IAM::Helpers.write_layer1_denial(db, auth_ctx, "read", domain, authorize_path || [doctype])
        end
        Helpers.error_response(env, 403, "Forbidden")
        false
      end

      # Renders a single child document read for the even rest segments at
      # any depth. The single-document ETag (304 short-circuit included) is
      # emitted by the `Document::Read::Result` branch of `Helpers.write_result`.
      private def self.render_child_read(
        env,
        auth_ctx : Facet::RBAC::AuthContext,
        domain : String,
        root_doctype : String,
        root_id : String,
        segments : Array(String),
      )
        t_domain, t_doctype, t_id, err = resolve_child_target(domain, root_doctype, root_id, segments)
        if err
          Helpers.write_json_error(env, err[:status], err[:message])
          return
        end

        expected_parent_id = resolve_expected_parent_id(domain, root_doctype, root_id, segments)
        if expected_parent_id && !child_belongs_to_parent?(t_domain.as(String), t_doctype.as(String), t_id.as(String), expected_parent_id)
          Helpers.write_json_error(env, 404, "Not found")
          return
        end

        path = composition_path(domain, root_doctype, root_id, segments)
        authorize_root = resolved_authorize_root_id(domain, path, root_id, segments)
        result = Database.with_db(:read_only) { |db| Facet::Document::Read.call(db, t_domain.as(String), t_doctype.as(String), t_id.as(String), auth_ctx, authorize_path: path, authorize_root_id: authorize_root) }
        Helpers.write_result(env, result)
      end

      # Renders a sidecar list response when `segment` matches a key in the
      # host's `sidecars` map. Returns the JSON response string on success or
      # error, or `nil` when the segment is not a sidecar (so the caller falls
      # through to the child resolver). The host must be a single-segment
      # collection path — deeper paths are not sidecar collections.
      #
      # Authorization gates run before any response — including an ETag 304 —
      # so a caller without access gets the non-disclosing 404, never a cache
      # short-circuit. The host gate checks a live host row and the full host
      # ancestor chain before the ETag is evaluated. `Document::SidecarHandler.list`
      # re-runs the same gates before its query.
      private def self.render_sidecar_list(
        env,
        domain : String,
        root_doctype : String,
        root_id : String,
        segment : String,
        auth_ctx : Facet::RBAC::AuthContext,
      ) : String?
        host_defn = Database.with_db(:read_only) { |db| Helpers.fetch_doctype_defn(db, "#{domain}.#{root_doctype}") }
        return nil unless host_defn
        sidecar_ref = host_defn.sidecars[segment]?
        return nil unless sidecar_ref

        sidecar_domain, sidecar_doctype = Document::SidecarHandler.split_qualified(sidecar_ref.doctype)
        host_gate = Database.with_db(:read_only) do |db|
          host_result = Document::SidecarHandler.authorize_host_read(db, domain, root_doctype, root_id, auth_ctx)
          if host_result.is_a?(Facet::ServiceError)
            host_result
          elsif !Facet::RBAC::ReadEnforcer.sidecar_authorized?(db, domain, root_doctype, sidecar_domain, sidecar_doctype, auth_ctx)
            Facet::ServiceError.new(404, "Not found")
          else
            host_result.as(String)
          end
        end
        if host_gate.is_a?(Facet::ServiceError)
          Helpers.error_response(env, host_gate.status, host_gate.message)
          return ""
        end
        root_id = host_gate.as(String)

        sidecar_req = HTTP::ListRequest.from_query(
          env.params.query,
          strict: true,
          admitted_keys: Set{"page", "items"},
        )
        if sidecar_req.is_a?(Facet::ServiceError)
          Helpers.write_json_error(env, sidecar_req.status, sidecar_req.message)
          return ""
        end

        # ETag short-circuit — after the gates and strict parse, before the
        # items query. The path fixes the `target` filter to the host URN. The
        # request digest carries the effective page and page size, and the
        # `sidecar` marker keeps child and sidecar validators distinct. The
        # version is scoped to the host's rows. Tombstones of the sidecar
        # doctype enter the version WITHOUT the
        # target filter — delete clears `content`, so a tombstoned sidecar can
        # no longer be matched to its host (see
        # `Document::List.sidecar_collection_version`).
        version, scope_digest = Database.with_db(:read_only) do |db|
          {
            Facet::Document::List.sidecar_collection_version(db, sidecar_domain, sidecar_doctype, sidecar_ref.column, "#{domain}.#{root_doctype}.#{root_id}"),
            Helpers.scope_fingerprint(db, auth_ctx, domain),
          }
        end
        version_tag = version.try(&.to_rfc3339(fraction_digits: 6)) || "empty"
        collection_tag = "#{Helpers.role_fingerprint(auth_ctx)}:#{scope_digest}:sidecar:#{Helpers.list_request_fingerprint(sidecar_req)}:#{version_tag}"
        if Helpers.not_modified?(env, collection_tag)
          Helpers.write_not_modified(env, collection_tag)
          return ""
        end

        sidecar_result = Database.with_db(:read_only) do |db|
          Document::SidecarHandler.list(
            db, domain, root_doctype, root_id, segment, auth_ctx,
            page: sidecar_req.page,
            items_per_page: sidecar_req.items,
          )
        end
        case sidecar_result
        in Facet::Document::List::Result
          write_list_result(env, sidecar_result, collection_tag)
        in Facet::ServiceError
          Helpers.error_response(env, sidecar_result.status, sidecar_result.message)
        end
      end

      # Renders a single sidecar document read when `segment` matches a key
      # in the host's `sidecars` map and the path is exactly two segments.
      # Returns the JSON response string on success or error, or `nil` when
      # the segment is not a sidecar (so the caller falls through to the
      # child resolver).
      #
      # Both authorization gates (host read + nested sidecar grant) run
      # inside `Document::SidecarHandler.read` before any response — there is no ETag
      # short-circuit on this path before the handler, so a caller without
      # access always gets the non-disclosing 404, never a cache
      # short-circuit. The single-document ETag (304 short-circuit included)
      # is emitted by the `Document::Read::Result` branch of
      # `Helpers.write_result`, after the gates passed.
      private def self.render_sidecar_read(
        env,
        domain : String,
        root_doctype : String,
        root_id : String,
        segment : String,
        sidecar_id : String,
      ) : String?
        _sidecar_domain, sidecar_doctype = resolve_sidecar_doctype(domain, root_doctype, segment)
        return nil unless sidecar_doctype

        result = Database.with_db(:read_only) do |db|
          Document::SidecarHandler.read(db, domain, root_doctype, root_id, segment, sidecar_id, Helpers.auth_context(env))
        end
        Helpers.write_result(env, result)
      end

      # PATCH/DELETE dispatch for a per-document sidecar write. Returns the
      # response body string when the request was handled (the body was
      # written to the response — Kemal routes echo this return value), or
      # `nil` when the segment is not a sidecar (caller falls through to the
      # child resolver).
      private def self.render_sidecar_write(
        env,
        domain : String,
        root_doctype : String,
        root_id : String,
        segments : Array(String),
        method : String,
        body : String,
      ) : String?
        return nil unless segments.size == 2

        _sidecar_domain, sidecar_doctype = resolve_sidecar_doctype(domain, root_doctype, segments[0])
        return nil unless sidecar_doctype

        auth_ctx = Helpers.auth_context(env)
        result = Database.with_transaction do |db|
          sidecar_id = segments[1]
          case method
          when "patch"
            Document::SidecarHandler.update(db, domain, root_doctype, root_id, segments[0], sidecar_id, body, auth_ctx)
          else
            Document::SidecarHandler.delete(db, domain, root_doctype, root_id, segments[0], sidecar_id, auth_ctx)
          end
        end
        Event::Publisher.flush
        Helpers.write_result(env, result)
      end

      # Resolves the qualified sidecar doctype for a host segment through
      # the shared `Document::SidecarHandler.resolve_sidecar_ref` path. Returns
      # `{sidecar_domain, sidecar_doctype}` when the segment is a key in the
      # host's `sidecars` map, or `{nil, nil}` when it is not (caller falls
      # through) — also when the host doctype itself is unknown, or the
      # segment miss is surfaced as an error by the resolver.
      private def self.resolve_sidecar_doctype(domain : String, root_doctype : String, segment : String) : {String?, String?}
        sidecar_ref, err = Database.with_db { |db| Document::SidecarHandler.resolve_sidecar_ref(db, domain, root_doctype, segment) }
        return {nil, nil} if err || sidecar_ref.nil?

        Document::SidecarHandler.split_qualified(sidecar_ref.doctype)
      end

      # POST: single segment → action or child create; multi → nested child create.
      private def self.rest_post(env, domain, root_doctype, root_id, segments)
        return unless Helpers.require_csrf(env)

        body = Helpers.parse_body(env)
        if body.nil? || body.empty?
          Helpers.write_json_error(env, 422, "Request body is required")
          return
        end
        return if reject_unsupported_body(env, body)

        if segments.size == 1
          rest_post_root_child_or_action(env, domain, root_doctype, root_id, segments[0], body)
        else
          rest_post_deep_child(env, domain, root_doctype, root_id, segments, body)
        end
      end

      # ── Request media-type gate (B-113) ─────────────────────────────

      # The documented file intake for a multipart body is the standalone
      # artifact upload; a sidecar record is then created with a JSON
      # sidecar create. A multipart body on a nested document route is a
      # caller error, not a server fault.
      MULTIPART_REFUSAL = "multipart/form-data is not accepted on nested document routes — " \
                          "upload files through POST /Api/core/artifacts and send this route a JSON body " \
                          "(a sidecar record is created with a JSON sidecar create)"

      # Media-type gate for the nested POST/PATCH entry points, before any
      # body parse. A `multipart/form-data` body and any other declared
      # non-JSON media type answer `415`; a malformed body under a JSON
      # media type answers `400` here, at the earliest parse point — never
      # the 5xx an unguarded parse raised. A body with no Content-Type at
      # all keeps the flat document routes' tolerance: the body itself must
      # parse, and a wrong declared type is the caller error 415 answers.
      # Returns true when the error was written.
      private def self.reject_unsupported_body(env, body : String) : Bool
        header = env.request.headers["Content-Type"]?
        if header && header.downcase.starts_with?("multipart/form-data")
          Helpers.write_json_error(env, 415, MULTIPART_REFUSAL)
          return true
        end
        if header && !Helpers.json_content_type?(header)
          Helpers.write_json_error(env, 415, "Unsupported media type — nested document routes accept application/json")
          return true
        end
        begin
          JSON.parse(body)
        rescue ex : JSON::ParseException
          Helpers.write_json_error(env, 400, "Invalid JSON body: #{ex.message}")
          return true
        end
        false
      end

      # POST at a single depth: either an action invocation or a child create.
      private def self.rest_post_root_child_or_action(env, domain, root_doctype, root_id, rel_or_action, body)
        is_action = false
        result = Database.with_transaction do |db|
          defn = Helpers.fetch_doctype_defn(db, "#{domain}.#{root_doctype}")
          if defn
            # Sidecar create takes precedence over actions and children —
            # a segment cannot be both a sidecar and an action/child
            # (publish-time validation), so there is no ambiguity.
            if defn.sidecars.has_key?(rel_or_action)
              next Document::SidecarHandler.create(db, domain, root_doctype, root_id, rel_or_action, JSON.parse(body), Helpers.auth_context(env))
            end
            if defn.actions.has_key?(rel_or_action)
              is_action = true
              Facet::Document::Action.call(
                db, domain, root_doctype, root_id, rel_or_action, body, Helpers.auth_context(env),
                authorize_path: [root_doctype],
              )
            else
              child = defn.children[rel_or_action]?
              next unknown_relation_or_action_error(rel_or_action, defn) if child.nil?
              parent_meta = {"parent_id" => JSON::Any.new(root_id)}
              auth = Helpers.auth_context(env)
              authorize_path = [root_doctype, child.doctype]
              expected_parents = [Facet::Document::RowAccess::ParentRef.new(root_doctype, root_id)]
              Facet::Document::Create.call(
                db, domain, child.doctype, body, auth,
                meta_overrides: parent_meta, authorize_path: authorize_path,
                expected_parents: expected_parents,
              )
            end
          else
            Facet::ServiceError.new(404, "Unknown doctype: #{domain}.#{root_doctype}")
          end
        end
        Event::Publisher.flush
        Helpers.write_result(env, result, is_action ? 200 : 201)
      end

      # POST at a deeper level: create a child of a resolved target.
      private def self.rest_post_deep_child(env, domain, root_doctype, root_id, segments, body)
        if segments[0]? == "actions"
          # POST /Api/:domain/:doctype/:id/actions/:action lands here. Named
          # actions run at the single-segment route; name that route instead
          # of a 400 about child documents.
          action_name = segments[1]?
          route = action_name ? "/Api/#{domain}/#{root_doctype}/#{root_id}/#{action_name}" : "/Api/#{domain}/#{root_doctype}/#{root_id}/<action>"
          Helpers.write_json_error(
            env, 400,
            "Named actions run at 'POST #{route}' — the action name is one path segment; drop the 'actions/' prefix"
          )
          return
        end
        if segments.size.even?
          collection_path = "/Api/#{domain}/#{root_doctype}/#{root_id}/#{segments[0...-1].join('/')}"
          Helpers.write_json_error(
            env, 400,
            "POST targets a specific child document ('#{segments.last}'); to create a new child, POST to '#{collection_path}'"
          )
          return
        end

        t_domain, t_doctype, t_id, err = resolve_child_target(domain, root_doctype, root_id, segments[0...-1])
        if err
          Helpers.write_json_error(env, err[:status], err[:message])
          return
        end

        rel = segments.last
        result = Database.with_transaction do |db|
          defn = Helpers.fetch_doctype_defn(db, "#{t_domain}.#{t_doctype}")
          next Facet::ServiceError.new(404, "Unknown doctype: #{t_domain}.#{t_doctype}") unless defn
          child_rel = defn.children[rel]?
          next unknown_relation_error(rel, defn) if child_rel.nil?
          t_domain_s = t_domain.as(String)
          t_id_s = t_id.as(String)
          path = composition_path(domain, root_doctype, root_id, segments)
          next Facet::ServiceError.new(404, "Not found") if path.nil?
          expected_parents = build_expected_parents(path, root_id, segments)
          if expected_parents.nil? || expected_parents.last.id != t_id_s
            next Facet::ServiceError.new(404, "Not found")
          end

          parent_meta = {"parent_id" => JSON::Any.new(t_id_s)}
          auth = Helpers.auth_context(env)
          Facet::Document::Create.call(
            db, t_domain_s, child_rel.doctype, body, auth,
            meta_overrides: parent_meta, authorize_path: path,
            expected_parents: expected_parents,
          )
        end
        Event::Publisher.flush
        Helpers.write_result(env, result, 201)
      end

      # Builds the expected parent refs of a deep create from the resolved
      # composition path and the URL ids: root first, then each ancestor id.
      # Returns nil when the URL and path lengths do not agree.
      private def self.build_expected_parents(
        path : Array(String),
        root_id : String,
        segments : Array(String),
      ) : Array(Facet::Document::RowAccess::ParentRef)?
        parent_types = path[0...-1]
        ids = [root_id]
        idx = 1
        while idx < segments.size - 1
          ids << segments[idx]
          idx += 2
        end
        return nil unless parent_types.size == ids.size

        refs = [] of Facet::Document::RowAccess::ParentRef
        parent_types.each_with_index do |doc_type, index|
          refs << Facet::Document::RowAccess::ParentRef.new(doc_type, ids[index])
        end
        refs
      end

      # Renders the non-disclosing 404 for an unknown nested relation. The
      # message names the relations the resolved definition accepts, so a
      # caller can correct the path without probing. A relation is a child
      # or a sidecar — the two segments a nested route resolves.
      private def self.unknown_relation_error(
        relation : String,
        defn : Facet::Doctype::DoctypeDefinition,
        include_sidecars : Bool = false,
      ) : Facet::ServiceError
        relations = defn.children.keys
        relations += defn.sidecars.keys if include_sidecars
        relations = relations.uniq.sort!
        detail = relations.empty? ? "none" : relations.join(", ")
        Facet::ServiceError.new(404, "Unknown relation '#{relation}' — valid relations: #{detail}")
      end

      # Renders the 404 for a single-segment POST whose name matches neither
      # a child, a sidecar, nor an action. The dispatcher tried all three, so
      # the message keeps the two vocabularies apart: relations (children and
      # sidecars) and actions each get their own list. A typo in an action
      # name is then answered with action names, never child names.
      private def self.unknown_relation_or_action_error(
        segment : String,
        defn : Facet::Doctype::DoctypeDefinition,
      ) : Facet::ServiceError
        actions = defn.actions.keys.sort!
        action_detail = actions.empty? ? "none" : actions.join(", ")
        Facet::ServiceError.new(
          404,
          "Unknown relation '#{segment}' — valid relations: #{relation_list(defn)}; " \
          "unknown action '#{segment}' — valid actions: #{action_detail}"
        )
      end

      private def self.relation_list(defn : Facet::Doctype::DoctypeDefinition) : String
        relations = (defn.children.keys + defn.sidecars.keys).uniq!.sort!
        relations.empty? ? "none" : relations.join(", ")
      end

      # PATCH: update a specific child document (even segments = specific target).
      private def self.rest_patch(env, domain, root_doctype, root_id, segments)
        return unless Helpers.require_csrf(env)

        body = Helpers.parse_body(env)
        if body.nil? || body.empty?
          Helpers.write_json_error(env, 422, "Request body is required")
          return
        end
        return if reject_unsupported_body(env, body)
        if segments.size.odd?
          Helpers.write_json_error(env, 400, "PATCH requires a specific child document id (got a collection path)")
          return
        end

        handled = render_sidecar_write(env, domain, root_doctype, root_id, segments, "patch", body)
        return handled if handled

        target = resolve_child_for_write(env, domain, root_doctype, root_id, segments)
        return if target.nil?
        t_domain, t_doctype, t_id = target

        path = composition_path(domain, root_doctype, root_id, segments)
        unless path
          Helpers.write_json_error(env, 404, "Not found")
          return
        end
        expected_parents = build_expected_parents(path, root_id, segments)
        result = Database.with_transaction do |db|
          Facet::Document::Update.call(
            db, t_domain, t_doctype, t_id, body, Helpers.auth_context(env),
            authorize_path: path, expected_parents: expected_parents,
          )
        end
        Event::Publisher.flush
        Helpers.write_result(env, result)
      end

      # DELETE: soft-delete a specific child document (even segments = specific target).
      private def self.rest_delete(env, domain, root_doctype, root_id, segments)
        return unless Helpers.require_csrf(env)

        if segments.size.odd?
          Helpers.write_json_error(env, 400, "DELETE requires a specific child document id (got a collection path)")
          return
        end

        handled = render_sidecar_write(env, domain, root_doctype, root_id, segments, "delete", "")
        return handled if handled

        target = resolve_child_for_write(env, domain, root_doctype, root_id, segments)
        return if target.nil?
        t_domain, t_doctype, t_id = target

        path = composition_path(domain, root_doctype, root_id, segments)
        unless path
          Helpers.write_json_error(env, 404, "Not found")
          return
        end
        expected_parents = build_expected_parents(path, root_id, segments)
        result = Database.with_transaction do |db|
          Facet::Document::Delete.call(
            db, t_domain, t_doctype, t_id, Helpers.auth_context(env),
            authorize_path: path, expected_parents: expected_parents,
          )
        end
        Event::Publisher.flush
        Helpers.write_result(env, result)
      end

      # Writes one non-sidecar child list page. `has_next_page` comes from
      # the document list service's independent one-row probe. `more` keeps
      # its count-cap meaning.
      private def self.write_child_list_result(env, result : Facet::Document::List::Result, etag : String, select_fields : Array(String)? = nil) : String
        env.response.status_code = 200
        env.response.content_type = "application/json"
        Helpers.set_etag_header(env, etag)
        count, _ = Helpers.capped_count(result.total, 0)
        {
          data: Helpers.projection_list(result.items, select_fields: select_fields),
          meta: {count: count, more: result.more, has_next_page: result.has_next_page},
        }.to_json
      end

      # Writes the 200 list response tail kept for the sidecar list render.
      # Like the child writer, this exposes the service's one-row probe as
      # `has_next_page`; `more` keeps its count-cap meaning. The writer keeps
      # the ETag header and the projection list. `Result.total` is already
      # counted from the page offset, so the caller passes offset 0.
      # Returns the response body string (the body is already on the
      # response, same convention as `Helpers.write_json`).
      private def self.write_list_result(env, result : Facet::Document::List::Result, etag : String, select_fields : Array(String)? = nil) : String
        env.response.status_code = 200
        env.response.content_type = "application/json"
        Helpers.set_etag_header(env, etag)
        count, _ = Helpers.capped_count(result.total, 0)
        {
          data: Helpers.projection_list(result.items, select_fields: select_fields),
          meta: {count: count, more: result.more, has_next_page: result.has_next_page},
        }.to_json
      end

      # ── Resolver helpers ────────────────────────────────────────────────

      # Resolves the child target coordinates for a write. The service checks
      # the URL parents again under the chain lock.
      private def self.resolve_child_for_write(env, domain, root_doctype, root_id, segments) : {String, String, String}?
        t_domain, t_doctype, t_id, err = resolve_child_target(domain, root_doctype, root_id, segments)
        if err
          Helpers.write_json_error(env, err[:status], err[:message])
          return nil
        end

        {t_domain.as(String), t_doctype.as(String), t_id.as(String)}
      end

      private def self.resolve_immediate_parent(domain, root_doctype, root_id, segments)
        if segments.size <= 1
          doctype_id = "#{domain}.#{root_doctype}"
          defn = Database.with_db(:read_only) { |db| Helpers.fetch_doctype_defn(db, doctype_id) }
          if defn.nil?
            return {nil, nil, {status: 404, message: "Unknown doctype: #{doctype_id}"}}
          end
          return {defn, root_id, nil}
        end

        parent_segments = segments[0...-1]
        result = Database.with_db(:read_only) { |db| NestedPathResolver.resolve(db, domain, root_doctype, root_id, parent_segments) }
        case result
        in NestedPathResolver::Resolved
          {result.parent_defn, result.parent_id, nil}
        in Facet::ServiceError
          {nil, nil, {status: result.status, message: result.message}}
        end
      end

      private def self.resolve_child_target(domain, root_doctype, root_id, rest_segments)
        result = Database.with_db(:read_only) { |db| NestedPathResolver.resolve(db, domain, root_doctype, root_id, rest_segments) }
        case result
        in NestedPathResolver::Resolved then {result.target.domain, result.target.doc_type, result.target.doc_id, nil}
        in Facet::ServiceError          then {nil, nil, nil, {status: result.status, message: result.message}}
        end
      end

      # A nested Domain -> DocType URL must name the DocType's stored
      # Domain parent. Checked before the metadata exception and before any
      # ETag validator, so a wrong Domain answers 404 without a 304.
      private def self.reject_wrong_domain_doctype?(env, domain, root_doctype, root_id, segments) : Bool
        return false unless domain == "core" && root_doctype == "Domain"
        return false unless segments[0]? == "doctypes" && segments.size >= 2

        doctype_id = segments[1]?
        return false if doctype_id && domain_doctype_matches?(doctype_id, root_id)

        Helpers.write_json_error(env, 404, "Not found")
        true
      end

      # True when the stored Domain parent of `doctype_id` is `domain_id`.
      # The row access helper applies the legacy qualified-id fallback.
      private def self.domain_doctype_matches?(doctype_id : String, domain_id : String) : Bool
        Database.with_db(:read_only) do |db|
          canonical_id = Facet::Document::RowAccess.canonical_doc_id(db, "core", "DocType", doctype_id)
          Facet::Document::RowAccess.stored_parent_id(db, "core", "DocType", canonical_id) == domain_id
        end
      end

      # Resolves the `core.DocType` row id that definition-child authorization
      # addresses. A nested Domain -> DocType URL carries the Domain slug as
      # `root_id`; the metadata gate expects the described doctype row id.
      private def self.resolved_authorize_root_id(
        domain : String,
        authorize_path : Array(String)?,
        root_id : String,
        segments : Array(String),
      ) : String
        return root_id unless domain == "core"
        return root_id unless authorize_path.try { |p| p.size >= 2 && p[0] == "Domain" && p[1] == "DocType" }
        segments[1]? || root_id
      end

      # The composition path of a nested child target, from the aggregate
      # root: `[root_doctype, child_doctype, ...]` — one doctype per
      # relationship segment. This is the path the RBAC gate checks on the
      # nested routes (the flat route keeps the bare child path). The
      # segments alternate relationship/id, so every even segment names a
      # relationship; the doctype chain re-walks the definitions in one
      # read-only pass. Returns `nil` on an unresolvable path (the caller
      # surfaces the resolution error separately).
      private def self.composition_path(domain, root_doctype, root_id, rest_segments) : Array(String)?
        Database.with_db(:read_only) do |db|
          path = [root_doctype]
          current_doctype = root_doctype
          idx = 0
          while idx < rest_segments.size
            defn = Helpers.fetch_doctype_defn(db, "#{domain}.#{current_doctype}")
            return nil if defn.nil?
            child = defn.children[rest_segments[idx]]?
            return nil if child.nil?
            path << child.doctype
            current_doctype = child.doctype
            idx += 2
          end
          path
        end
      end

      private def self.resolve_expected_parent_id(domain, root_doctype, root_id, segments) : String?
        return nil if segments.empty?
        return nil unless segments.size.even?

        if segments.size == 2
          return root_id
        end

        segments[-3]
      end

      private def self.child_belongs_to_parent?(domain, doc_type, doc_id, expected_parent_id) : Bool
        Database.with_db(:read_only) do |db|
          proj = Facet::Mutation::Client.fetch_projection(db, domain, doc_type, doc_id)
          meta_h = proj.meta.as_h?
          if meta_h && (pid = meta_h["parent_id"]?)
            pid.raw == expected_parent_id
          else
            false
          end
        rescue
          false
        end
      end
    end
  end
end
