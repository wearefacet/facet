# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../database"
require "../doctype/definition_store"
require "../doctype/schema_json"
require "../iam/helpers"
require "../agent_tools"
require "./errors"
require "./caps"
require "./metadata_pagination"

module Facet
  module AgentTools
    # Discover tool group: schema discovery for an external agent.
    #
    # - `list_domains` — the live (non-draft) domains.
    # - `list_doctypes` — the doctypes of one domain, with descriptions.
    # - `get_schema` — the full definition of one doctype: fields, actions
    #   (with typed args), children, and named scopes. This is the agent's
    #   map of what it can touch; `call_action` discovery flows through the
    #   `actions` map here.
    #
    # Read-only. RBAC: the listing tools are visible to any role with at
    # least one read permission; per-domain row visibility is not filtered
    # here (schema metadata is not user data), but every subsequent
    # `list_documents` / `get_document` call runs through `ReadEnforcer`
    # exactly as on REST.
    module Discover
      def self.entries : Array(Registry::Entry)
        [
          Registry::Entry.new(
            name: "list_domains",
            description: "List the live domains (bounded contexts) available in Facet. Draft domains are excluded. Use limit and cursor to walk bounded pages; next_cursor and has_more describe continuation.",
            input_schema: JSON.parse(%({
              "type": "object",
              "properties": {
                "limit": {"type": "integer", "minimum": 1, "maximum": 100},
                "cursor": {"type": "string"}
              },
              "required": []
            })),
            requires: :read,
            handler: ->(ctx : Registry::Context, args : JSON::Any) { list_domains(ctx, args) },
          ),
          Registry::Entry.new(
            name: "list_doctypes",
            description: "List the document types of one domain. Pass the domain name from list_domains. Each row carries the bare `doctype` name — pass that (not a qualified `domain.Doctype` id) to get_schema, list_documents, and aggregate_documents.",
            input_schema: JSON.parse(%({
              "type": "object",
              "properties": {
                "domain": {"type": "string"},
                "limit": {"type": "integer", "minimum": 1, "maximum": 100},
                "cursor": {"type": "string"}
              },
              "required": ["domain"]
            })),
            requires: :read,
            handler: ->(ctx : Registry::Context, args : JSON::Any) { list_doctypes(ctx, args) },
          ),
          Registry::Entry.new(
            name: "get_schema",
            description: "Get the full schema of one doctype: fields (types, required, constraints), named actions with their typed arguments, child doctypes, the parent doctype (member_of, on a child), sidecar segments (host-scoped record types attached through the nested routes — e.g. comments or attachments, via create_sidecar/list_sidecars), and named scopes. Read this before creating or updating documents.",
            input_schema: JSON.parse(%({
              "type": "object",
              "properties": {
                "domain":  {"type": "string"},
                "doctype": {"type": "string"}
              },
              "required": ["domain", "doctype"]
            })),
            requires: :read,
            handler: ->(ctx : Registry::Context, args : JSON::Any) { get_schema(ctx, args) },
          ),
          Registry::Entry.new(
            name: "whoami",
            description: "Takes no arguments — call it with an empty object. Read your own identity and access: the account you act as, the mounted role, its permission manifest (doctype -> actions and scope aliases), and the role's visible tags. Fields whose 'view' tags fall outside visible_tags are omitted from ALL results — a field you do not see is access-controlled, not missing data. Read this before probing permissions by trial and error.",
            input_schema: JSON.parse(%({"type": "object", "properties": {}, "required": []})),
            requires: :none,
            handler: ->(ctx : Registry::Context, _args : JSON::Any) { whoami(ctx) },
          ),
        ]
      end

      # ── Handlers ────────────────────────────────────────────────────────

      private def self.list_domains(ctx : Registry::Context, args : JSON::Any) : JSON::Any
        limit, cursor = pagination_args(args)
        query = MetadataPagination.build_query(
          select_sql: "id, content->>'description' AS description",
          where_sql: "domain = 'core' AND doc_type = 'Domain' AND deleted_at IS NULL " \
                     "AND (content->>'draft' IS NULL OR content->>'draft' != 'true')",
          params: [] of ::DB::Any,
          limit: limit,
          cursor: cursor,
        )
        rows = ctx.db.query_all(query.sql, args: query.params, as: {String, String?})
        items = rows.map do |(id, description)|
          h = {"name" => JSON::Any.new(id)}
          h["description"] = JSON::Any.new(description) if description
          JSON::Any.new(h)
        end
        page = MetadataPagination.page(items, rows.map { |row| row[0] }, query.limit, query.cursor)
        payload = {"domains" => JSON::Any.new(page.items)}
        payload.merge!(MetadataPagination.pagination_fields(page))
        JSON::Any.new(Caps.enforce_response_cap(payload))
      end

      private def self.list_doctypes(ctx : Registry::Context, args : JSON::Any) : JSON::Any
        domain = string_arg(args, "domain")
        limit, cursor = pagination_args(args)

        exists = ctx.db.query_one?(
          "SELECT 1 FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = $1 AND deleted_at IS NULL",
          domain,
          as: Int32,
        )
        raise NotFound.new("Unknown domain: #{domain}", data: JSON.parse(%({"reason": "not_found"}))) unless exists

        query = MetadataPagination.build_query(
          select_sql: "id, content->>'doctype' AS doctype, content->>'description' AS description, " \
                      "content->>'member_of' AS member_of",
          where_sql: "domain = 'core' AND doc_type = 'DocType' AND deleted_at IS NULL " \
                     "AND content->>'domain' = $1",
          params: [domain] of ::DB::Any,
          limit: limit,
          cursor: cursor,
        )
        rows = ctx.db.query_all(query.sql, args: query.params, as: {String, String, String?, String?})
        # Each row carries the bare `doctype` name — the exact value the
        # sibling tools (`get_schema`, `list_documents`, `aggregate_documents`)
        # take as their `doctype` argument. The qualified `domain.Doctype` id
        # is never returned here: a caller that passed it back as `doctype`
        # would double the domain prefix (`crm.crm.Deal`).
        items = rows.map do |(id, doctype, description, member_of)|
          h = {
            "doctype" => JSON::Any.new(doctype),
            "domain"  => JSON::Any.new(domain),
            "member"  => JSON::Any.new(member_of.nil?),
          }
          h["description"] = JSON::Any.new(description) if description
          h["member_of"] = JSON::Any.new(member_of) if member_of
          JSON::Any.new(h)
        end
        page = MetadataPagination.page(items, rows.map { |row| row[0] }, query.limit, query.cursor)
        payload = {
          "domain"   => JSON::Any.new(domain),
          "doctypes" => JSON::Any.new(page.items),
        } of String => JSON::Any
        payload.merge!(MetadataPagination.pagination_fields(page))
        JSON::Any.new(Caps.enforce_response_cap(payload))
      end

      private def self.pagination_args(args : JSON::Any) : Tuple(Int32, String?)
        {MetadataPagination.limit_arg(args), MetadataPagination.cursor_arg(args)}
      rescue ex : MetadataPagination::Error
        raise InvalidParams.new(
          ex.message || "Invalid metadata pagination",
          data: AgentTools.invalid_params_data(ex.argument),
        )
      end

      private def self.get_schema(ctx : Registry::Context, args : JSON::Any) : JSON::Any
        domain = string_arg(args, "domain")
        doctype = string_arg(args, "doctype")
        doctype_id = "#{domain}.#{doctype}"

        definition = Doctype::DefinitionStore.fetch(ctx.db, doctype_id)
        raise NotFound.new("Unknown doctype: #{doctype_id}", data: JSON.parse(%({"reason": "not_found"}))) unless definition

        parts = Doctype::SchemaJson.build(definition)
        payload = {
          "doctype"        => JSON::Any.new(definition.doctype),
          "domain"         => JSON::Any.new(definition.domain),
          "schema_version" => JSON::Any.new(definition.schema_version.to_i64),
          "aggregate_root" => JSON::Any.new(definition.aggregate_root),
          "fields"         => parts.fields,
          "actions"        => parts.actions,
          "children"       => parts.children,
          "scopes"         => parts.scopes,
        } of String => JSON::Any
        # The child side of the composition link: a doctype with member_of
        # hangs off that parent and lists through parent_id.
        if member_of = parts.member_of
          payload["member_of"] = JSON::Any.new(member_of)
        end
        # The host side of the sidecar link: each segment names a
        # cross-doctype record type attached through the host's nested
        # routes (e.g. comments → create_sidecar / list_sidecars).
        unless definition.sidecars.empty?
          payload["sidecars"] = parts.sidecars
        end
        JSON::Any.new(Caps.enforce_response_cap(payload))
      end

      # ── Schema serialization ────────────────────────────────────────────
      #
      # Moved to `Doctype::SchemaJson` (`src/doctype/schema_json.cr`) so the
      # app discovery endpoint serializes definitions through the same code.
      # MCP stays unfiltered by decision — `build` with no filters reproduces
      # the exact pre-extraction output.

      # ── whoami: the caller's own access manifest ─────────────────────

      # Reports the mounted identity: account, role, the permission manifest
      # (the same data /Api/iam/me serves), and the role's visible tags.
      # An agent reads its grants here instead of inferring them by trial
      # and error. The role content loads through the same qualified-id
      # lookup `find_role_content` serves everywhere — the projection id of
      # a role IS `iam.Roles.<name>` — so the manifest matches every other
      # surface. A missing role projection fails closed with an empty
      # manifest (the listing tools would refuse the call anyway).
      private def self.whoami(ctx : Registry::Context) : JSON::Any
        return JSON::Any.new({} of String => JSON::Any) unless ctx.auth_context.principal.is_a?(RBAC::Principal::Real)
        principal = ctx.auth_context.principal.as(RBAC::Principal::Real)
        active_role = principal.active_role

        account = IAM::Helpers.find_account_by_id(ctx.db, ctx.auth_context.account_id)

        role_content = IAM::Helpers.find_role_content(ctx.db, "iam.Roles.#{active_role.role_id}")
        manifest = role_content ? IAM::Helpers.build_permission_manifest(role_content) : {permissions: nil, scopes: nil}

        payload = {
          "account" => JSON::Any.new({
            "id"           => JSON::Any.new(ctx.auth_context.account_id),
            "display_name" => account ? JSON::Any.new(account[:display_name]) : JSON::Any.new(nil),
          } of String => JSON::Any),
          "role"         => JSON::Any.new(active_role.role_id),
          "visible_tags" => JSON::Any.new(
            active_role.visible_tags.to_h.transform_values { |tags| JSON::Any.new(tags.map { |t| JSON::Any.new(t) }) }
          ),
        } of String => JSON::Any
        if perms = manifest[:permissions]
          perms_h = {} of String => JSON::Any
          perms.each do |dt, actions|
            perms_h[dt] = JSON::Any.new(actions.map { |a| JSON::Any.new(a) })
          end
          payload["permissions"] = JSON::Any.new(perms_h)
        end
        if scopes = manifest[:scopes]
          scopes_h = {} of String => JSON::Any
          scopes.each do |dt, by_action|
            by_action_h = {} of String => JSON::Any
            by_action.each do |action, aliases|
              by_action_h[action] = JSON::Any.new(aliases.map { |a| JSON::Any.new(a) })
            end
            scopes_h[dt] = JSON::Any.new(by_action_h)
          end
          payload["scopes"] = JSON::Any.new(scopes_h)
        end
        JSON::Any.new(Caps.enforce_response_cap(payload))
      end

      # ── Shared arg helpers ──────────────────────────────────────────────

      # Extracts a required string argument, raising `InvalidParams` with a
      # message that names the offending argument.
      def self.string_arg(args : JSON::Any, key : String) : String
        value = args.as_h?.try(&.[key]?)
        str = value.try(&.as_s?)
        if str.nil? || str.empty?
          raise InvalidParams.new("Missing or invalid argument '#{key}' (expected a non-empty string)",
            data: AgentTools.invalid_params_data(key))
        end
        str
      end

      # Extracts a required argument that must be a JSON object. Names the
      # offending argument when missing. Shared by the write tools
      # (`create_document` content / `update_document` patch) and
      # `create_sidecar`.
      def self.object_arg(args : JSON::Any, key : String) : JSON::Any
        value = args.as_h?.try(&.[key]?)
        unless value && value.as_h?
          raise InvalidParams.new("Missing or invalid argument '#{key}' (expected an object)",
            data: AgentTools.invalid_params_data(key))
        end
        value
      end
    end
  end
end
