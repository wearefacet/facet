# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"

module Facet
  module Assistant
    module DomainBuilder
      module Registrar
        # ── UI tools ─────────────────────────────────────────────────
        #
        # Tools whose real effect happens in the frontend chat UI, not on
        # the backend. The callback only validates the arguments and
        # returns an ack; the frontend intercepts the `tool_call` chunk
        # (which carries the raw `arguments` for these names — see
        # `Stream::ToolTraceHandler#argument_tools`) and renders the
        # matching surface or navigates.
        #
        # These tools are registered on every domain-builder conversation,
        # before the draft-domain check: the model may preview a template
        # it has not created yet, and navigation does not depend on the
        # draft being verified.
        UI_TOOL_NAMES = ["preview_view", "go_to_page"] of String

        # The complete key set `preview_view` accepts. The schema sets
        # `additionalProperties: false`, and the callback rejects unknown
        # keys explicitly: the agent loop does not enforce
        # `additionalProperties`, and a model that invents keys (for
        # example `template_ref` or `template_strategy`) must get an
        # actionable error instead of a vague missing-argument loop.
        PREVIEW_VIEW_KEYS = ["kind", "template", "view_doc_id", "surface", "config", "sample_data", "title"] of String

        # Shows a Document View Template (DVT) or a collection surface to
        # the user inside the chat, rendered with fake data. The frontend
        # owns rendering; the callback only validates the payload shape.
        private def self.register_preview_view(agent : Agent, context : Context) : Nil
          agent.register_tool(
            "preview_view",
            "Show the user a live preview of a document view template (DVT) or a collection listing surface, rendered inside the chat with fake data. Use after (or before) authoring a view so the user can see the result. Send ONLY the documented keys: kind, template, view_doc_id, surface, config, sample_data, title — never invent other keys such as template_ref or template_strategy. kind='document' REQUIRES either 'view_doc_id' (the doc_id of an existing core.DocumentView in the draft — preferred when the view exists) or 'template' (the inline node tree), not both. kind='collection' REQUIRES 'surface' ('table' or 'calendar'). Always send 'kind' and its companion argument in the same call.",
            schema_object(
              properties: {
                "kind"        => {"type" => "string", "enum" => ["document", "collection"], "description" => "Preview kind: 'document' (single-document DVT) or 'collection' (listing surface)"},
                "view_doc_id" => {"type" => "string", "description" => "Reference mode for kind='document': the doc_id of an existing core.DocumentView in the draft domain (from create_document_view or list_document_views). The preview resolves its template from that row. Send either 'view_doc_id' or 'template', not both."},
                "template"    => {"type" => "object", "description" => "Inline mode for kind='document': the template node tree object (same shape as a core.DocumentView template field). The root node MUST carry a 'type' (usually 'col'). When the view already exists, pass 'view_doc_id' instead of re-emitting the tree."},
                "surface"     => {"type" => "string", "enum" => ["table", "calendar"], "description" => "REQUIRED when kind='collection': the listing surface, 'table' or 'calendar'. 'kanban' and 'grid' are CollectionView surfaces, not preview surfaces."},
                "config"      => {"type" => "object", "description" => "Collection view config: {columns: [{key, label?, width?}]} for table; a CalendarViewConfig for calendar"},
                "sample_data" => {"type" => "object", "description" => "Optional plausible field values for the preview document (field key -> value). The frontend generates missing values"},
                "title"       => {"type" => "string", "description" => "Optional human title shown on the preview card"},
              },
              required: ["kind"],
              additional_properties: false,
            ),
          ) do |args|
            if err = validate_preview_view_args(args, context)
              next Tools.error(err)
            end
            Tools.ok({rendered: true, kind: args["kind"].as_s})
          end
        end

        # Validates a `preview_view` payload. Returns `nil` on success, an
        # error string otherwise. Kept out of the callback block so the block
        # stays a thin ack wrapper.
        private def self.validate_preview_view_args(args : Hash(String, JSON::Any), context : Context) : String?
          unknown = args.keys.reject { |key| PREVIEW_VIEW_KEYS.includes?(key) }
          unless unknown.empty?
            return "Unknown argument(s): #{unknown.sort.join(", ")}. Allowed keys: #{PREVIEW_VIEW_KEYS.join(", ")}. Send only these keys."
          end

          kind_any = args["kind"]?
          return "Missing 'kind' argument (received: #{received_keys(args)})" if kind_any.nil?
          kind = kind_any.as_s?
          return "Argument 'kind' must be a string" if kind.nil?
          kind == "document" ? validate_document_preview(args, context) : validate_collection_preview(args, kind)
        end

        # Document-kind branch of `preview_view`: accepts exactly one of the
        # inline `template` object or a draft `view_doc_id` reference.
        private def self.validate_document_preview(args : Hash(String, JSON::Any), context : Context) : String?
          has_template = args.has_key?("template")
          has_view_doc_id = args.has_key?("view_doc_id")
          return "Send either 'template' or 'view_doc_id' for kind='document', not both." if has_template && has_view_doc_id
          if has_view_doc_id
            view_doc_id = args["view_doc_id"].as_s?
            return "'view_doc_id' must be a non-empty string" if view_doc_id.nil? || view_doc_id.empty?
            return Database.with_db { |db| check_preview_view_reference(db, context, view_doc_id) }
          end
          if has_template
            return "'template' must be an object when kind='document'" unless args["template"].as_h?
            return nil
          end
          "Missing 'template' or 'view_doc_id' argument for kind='document' (received: #{received_keys(args)}). Re-emit the complete tool call with 'template' (the inline node tree) or 'view_doc_id' (an existing core.DocumentView doc_id). Allowed keys: #{PREVIEW_VIEW_KEYS.join(", ")}."
        end

        # Collection-kind branch of `preview_view`: validates the surface.
        private def self.validate_collection_preview(args : Hash(String, JSON::Any), kind : String) : String?
          return "Unknown kind '#{kind}' — expected 'document' or 'collection'" unless kind == "collection"
          surface_any = args["surface"]?
          return "Missing 'surface' argument (received: #{received_keys(args)})" if surface_any.nil?
          surface = surface_any.as_s?
          return "Argument 'surface' must be a string" if surface.nil?
          return nil if surface == "table" || surface == "calendar"
          "Unknown surface '#{surface}' — preview supports 'table' or 'calendar' only ('kanban'/'grid' exist as CollectionView surfaces, not previews)"
        end

        # Comma-separated keys the call actually carried, or `none`.
        private def self.received_keys(args : Hash(String, JSON::Any)) : String
          args.keys.empty? ? "none" : args.keys.join(", ")
        end

        # Verifies a `preview_view` reference target: the view exists in the
        # draft domain and holds a template object. Returns `nil` on success,
        # an error string otherwise.
        private def self.check_preview_view_reference(db : DB::Connection, context : Context, view_doc_id : String) : String?
          if err = ensure_view_in_draft!(db, context, view_doc_id)
            return err
          end
          content = fetch_core_content(db, "DocumentView", view_doc_id)
          template = content ? content["template"]? : nil
          return "DocumentView '#{view_doc_id}' has no template object" unless template.try(&.as_h?)
          nil
        end

        # Navigates the builder UI to a page. The frontend builds the URL
        # from the conversation's draft domain; the callback only validates
        # the target page.
        private def self.register_go_to_page(agent : Agent) : Nil
          agent.register_tool(
            "go_to_page",
            "Navigate the builder UI to a page. page: 'overview' | 'doctypes' | 'check' | 'grants' | 'doctype' (needs doctype_id, optional tab) | 'preview' (optional path array). Use to bring the user to what you are talking about.",
            schema_object(
              properties: {
                "page"       => {"type" => "string", "enum" => ["overview", "doctypes", "check", "grants", "doctype", "preview"], "description" => "Target page: overview, doctypes, check, grants, doctype, preview"},
                "doctype_id" => {"type" => "string", "description" => "Qualified doctype id (required for page='doctype')"},
                "tab"        => {"type" => "string", "description" => "Doctype editor tab to open (optional)"},
                "path"       => {"type" => "array", "description" => "Optional path segments for page='preview'", "items" => {"type" => "string"}},
              },
              required: ["page"],
            ),
          ) do |args|
            page = req_s("page")
            allowed = Set{"overview", "doctypes", "check", "grants", "doctype", "preview"}
            unless allowed.includes?(page)
              next Tools.error("Unknown page '#{page}' — expected one of #{allowed.to_a.sort.join(", ")}")
            end
            Tools.ok({navigated: true, page: page})
          end
        end

        def self.register_ui_tools(agent : Agent, context : Context) : Nil
          register_preview_view(agent, context)
          register_go_to_page(agent)
        end
      end
    end
  end
end
