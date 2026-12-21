# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "kemal"
require "../config"
require "../database"
require "../http/helpers"
require "../http/list_request"
require "../rbac/auth_context"
require "../util/script_helpers"
require "../util/pagination"
require "./conversation"
require "./access"
require "./route_gate"
require "./limits"
require "./language"
require "./title"
require "./usage"
require "../system_settings"
require "./stream/cancel_bus"
require "./stream/session"
require "./turn"
require "./domain_builder/context"
require "./domain_builder/tools"
require "./domain_builder/routes"
require "./app/context"
require "./app/gate"
require "./app/registrar"
require "./app/routes"

module Facet
  module Assistant
    # HTTP routes for the assistant conversation storage subsystem.
    #
    # All routes live under `/Api/assistant/...`. They are pure CRUD over the
    # persistence layer (`Conversation`, `Turn`) — they do **not** call live
    # LLMs. Higher-level orchestration that wraps `Agent#ask` and persists the
    # resulting turn is a separate concern and lives elsewhere.
    #
    # These routes are a virtual namespace (like `/Api/Audit`, `/Api/iam`)
    # — they are not domain-scoped and bypass `DomainGate` via the explicit
    # carve-out added in `HTTP::Server`.
    module Routes
      Log = ::Log.for("facet.assistant.routes")

      DEFAULT_ITEMS = 100

      # Upper bound for a client-supplied conversation title (the PATCH
      # rename door). The auto-title caps at 60; the rename door is wider so
      # a deliberate name never gets clipped.

      # Conversation kinds that own a dedicated creation route and carry an
      # owner in `context.created_by`. The generic create route rejects them
      # (allowing a client to forge the context would let a crafted payload
      # slip past the gate the dedicated route enforces), and the read
      # surfaces (get / stream / list) scope them to the owner. The map
      # value is the creation route the error message points at. The
      # workspace entry is the route the workspace surface registers; the
      # app entry is the chat package's route.
      RESERVED_CONTEXT_KINDS = {
        DomainBuilder::Context::KIND => DomainBuilder::Routes::CREATE_ROUTE,
        "workspace"                  => "/Api/assistant/workspace/conversations",
        App::Context::KIND           => App::Routes::CREATE_ROUTE,
      }

      MAX_TITLE_LENGTH = 120

      # Registers all assistant routes on the Kemal router.
      def self.register : Nil
        register_conversation_routes
        register_turn_routes
        register_stream_routes
        register_usage_route
      end

      # ── Usage route ────────────────────────────────────────────────

      private def self.register_usage_route : Nil
        get "/Api/assistant/usage" do |env|
          handle_usage(env)
        end
      end

      # Token-usage meter for the assistant window: the caller's
      # rolling-window total (`Limits::WINDOW_DAYS`), the estimated part of
      # it, and the effective budget (`Access.effective_budget`) from one
      # ledger query and one budget aggregation. `estimated_total` is the
      # part of `total` the provider never reported on (a character-count
      # guess), so the meter can mark the number as an estimate.
      # `budget: null` means unlimited — the frontend hides the meter.
      # Authenticated callers only: the system bypass and the anonymous
      # principal carry no billable account, so they answer 401 like any
      # authenticated-only surface.
      private def self.handle_usage(env) : Nil
        return unless RouteGate.require_authenticated(env)

        account_id = billable_account_id(Facet::HTTP::Helpers.auth_context(env))
        unless account_id
          Facet::HTTP::Helpers.error_response(env, 401, "Authentication required")
          return
        end

        window_start = Time.utc - Limits::WINDOW_DAYS.days
        result = Database.with_db(:read_only) do |db|
          {
            totals: Usage.total_for_account(db, account_id, since: window_start),
            budget: Access.effective_budget(db, account_id),
          }
        end

        Facet::HTTP::Helpers.write_json(env, 200, {
          total:           result[:totals].total,
          estimated_total: result[:totals].estimated_total,
          budget:          result[:budget],
          window_start:    window_start.to_rfc3339,
          window_days:     Limits::WINDOW_DAYS,
        })
      end

      # ── Conversation routes ───────────────────────────────────────────

      private def self.register_conversation_routes : Nil
        # Create a conversation: POST /Api/assistant/conversations
        post "/Api/assistant/conversations" do |env|
          handle_create_conversation(env)
        end

        get "/Api/assistant/conversations" do |env|
          handle_list_conversations(env)
        end

        query "/Api/assistant/conversations" do |env|
          handle_query_list_conversations(env)
        end

        # Fetch a conversation: GET /Api/assistant/conversations/:id
        get "/Api/assistant/conversations/:id" do |env|
          handle_get_conversation(env)
        end

        # Archive / unarchive a conversation: PATCH /Api/assistant/conversations/:id
        patch "/Api/assistant/conversations/:id" do |env|
          handle_update_conversation(env)
        end
      end

      # ── Conversation handlers ───────────────────────────────────────────

      private def self.handle_create_conversation(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env)
        return unless RouteGate.require_authenticated(env)

        body = Facet::HTTP::Helpers.require_body(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_body(env, body) || return

        # The backend owns the model, endpoint, and system prompt — they come
        # from the effective runtime settings. The prompt is captured at
        # create and stays on the conversation row; the connection resolves
        # live at every turn start. The tool set is server-owned too: the
        # frontend is a pure consumer and can only supply `context` and
        # `language`
        session_id = Util::ScriptHelpers.ulid
        cache_key = Util::ScriptHelpers.ulid

        context_json = field_as_json_string(parsed, "context") || "{}"

        # The tool set is server-owned: the kind decides it (the generic
        # kind mounts the shared catalogue), and a client that names its
        # own tools would only store names no registrar would honor. Reject
        # the field instead of silently ignoring it.
        if parsed["enabled_tools"]?
          Facet::HTTP::Helpers.error_response(env, 422,
            "The tool set is server-owned — 'enabled_tools' is not accepted on this route; the conversation kind mounts its own tools")
          return
        end

        # The user's current language tag, baked into the prompt as the
        # `## Language` directive after the setting text.
        language = parsed["language"]?.try(&.as_s?)

        # Reserved `kind` values (see `RESERVED_CONTEXT_KINDS`) correspond
        # to conversation surfaces with a dedicated creation route that
        # builds the surrounding state (e.g. `DomainBuilder::Routes`
        # creates a real draft `core.Domain` and enforces RBAC on
        # `write core.Domain` + `write core.DocType` before persisting the
        # conversation context). Allowing a client to forge a context with
        # these kinds via the generic route would let a
        # `(kind:"domain-builder", draft_domain:"hr")` payload slip past
        # CBAC, or a `(kind:"workspace", created_by:"someone-else")`
        # payload claim another account's identity. Reject the request up
        # front — the client must use the dedicated route.
        if kind = reserved_context_kind(context_json)
          Facet::HTTP::Helpers.error_response(env, 422,
            "Conversations with context.kind='#{kind}' must go through #{RESERVED_CONTEXT_KINDS[kind]}")
          return
        end

        result = Database.with_transaction do |db|
          system_prompt = Facet::SystemSettings.string_at(db, "assistant.system_prompt")
          if language_block = Language.block(language)
            system_prompt = system_prompt ? "#{system_prompt}\n\n#{language_block}" : language_block
          end
          Conversation.create(
            db,
            session_id: session_id,
            cache_key: cache_key,
            system_prompt: system_prompt,
            context: context_json,
            # The generic kind mounts the shared catalogue at stream time;
            # store its names so the read surface reports the live tool set
            # and `Agent#load` re-enables them on resume.
            enabled_tools: Catalogue.tool_names.to_json,
          )
        end

        case result
        in Conversation::Result::Created
          Facet::HTTP::Helpers.write_json(env, 201, {data: Conversation.api_hash(result.record)})
        in Facet::ServiceError
          Facet::HTTP::Helpers.error_response(env, result.status, result.message)
        end
      end

      private def self.handle_list_conversations(env) : Nil
        return unless RouteGate.require_authenticated(env)

        list_req = Facet::HTTP::Helpers.get_list_request(env) || return
        render_conversations(env, list_req)
      end

      private def self.handle_query_list_conversations(env) : Nil
        return unless RouteGate.require_authenticated(env)

        list_req = Facet::HTTP::Helpers.query_list_request(env) || return
        render_conversations(env, list_req)
      end

      private def self.render_conversations(env, list_req) : Nil
        Facet::HTTP::Helpers.accept_query(env)
        scope_list_to_owner(list_req.filters, Facet::HTTP::Helpers.auth_context(env))
        offset = Facet::Util::Pagination.offset(list_req.page, list_req.items)
        if offset.nil?
          Facet::HTTP::Helpers.error_response(env, 422, Facet::Util::Pagination::ERROR_MESSAGE)
          return
        end

        rows = Database.with_db(:read_only) do |db|
          Conversation.list(db, filters: list_req.filters, sort: list_req.sort, items: list_req.items, offset: offset)
        end

        total_capped = Database.with_db(:read_only) { |db| Conversation.count(db, list_req.filters, offset) }

        # One batch read backs every row's `active` flag. Only ids on this
        # page enter the query; an empty page performs no running-turn read.
        active_ids = Database.with_db(:read_only) do |db|
          Turn.running_conversation_ids(db, rows.map(&.id))
        end

        # `count` is the real number from this page's offset, truncated at
        # the shared cap; `more` is true only when counting was truncated.
        count = total_capped > Facet::HTTP::Responders::COUNT_CAP ? offset + Facet::HTTP::Responders::COUNT_CAP : offset + total_capped
        more = total_capped > Facet::HTTP::Responders::COUNT_CAP

        Facet::HTTP::Helpers.write_json(env, 200, {
          data: rows.map { |record| Conversation.api_hash(record, active_ids.includes?(record.id)) },
          meta: {count: count, more: more},
        })
      end

      private def self.handle_get_conversation(env) : Nil
        return unless RouteGate.require_authenticated(env)

        result = Database.with_db(:read_only) do |db|
          Conversation.find(db, env.params.url["id"])
        end

        if record = result
          return unless ownership_check(env, record)

          active = Database.with_db(:read_only) { |db| Turn.running?(db, record.id) }
          Facet::HTTP::Helpers.write_json(env, 200, {data: Conversation.api_hash(record, active)})
        else
          Facet::HTTP::Helpers.error_response(env, 404, "Conversation not found")
        end
      end

      # Archives/unarchives or renames a conversation. The body is
      # `{archived: true|false}` and/or `{title: string|null}` — both keys are
      # optional and independent; at least one must be present. `archived`
      # stamps/clears `archived_at`; a `title` string renames the
      # conversation (trimmed, capped at 120 characters), `null` clears the
      # auto-title. Archiving is a list-organisation state only: the
      # conversation stays readable and streamable, and its next turn clears
      # the flag. Renaming writes the same `context.title` member the
      # auto-title writes, so the two doors agree on one storage shape.
      # Owner-gated like every other single-conversation surface.
      private def self.handle_update_conversation(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env)
        return unless RouteGate.require_authenticated(env)

        id = env.params.url["id"]
        body = Facet::HTTP::Helpers.require_body(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_body(env, body) || return

        archived, archived_raw = parse_archived(env, parsed)
        title_raw = parsed["title"]?
        title_present = !title_raw.nil?
        title : String? = nil
        if title_raw
          title = parse_title(env, title_raw)
          return unless title || title_raw.raw.nil?
        end

        return if write_empty_update_error(env, archived, archived_raw, title_present)

        record = fetch_conversation(id)
        unless record
          Facet::HTTP::Helpers.error_response(env, 404, "Conversation not found")
          return
        end
        return unless ownership_check(env, record)

        updated = apply_conversation_update(id, archived, title_present, title)

        if updated
          active = Database.with_db(:read_only) { |db| Turn.running?(db, updated.id) }
          Facet::HTTP::Helpers.write_json(env, 200, {data: Conversation.api_hash(updated, active)})
        else
          Facet::HTTP::Helpers.error_response(env, 404, "Conversation not found")
        end
      end

      # Reads the optional `archived` member of the update body. Returns the
      # parsed boolean (or `nil` when absent or `null`) and the raw value so
      # the caller can tell an absent key from a rejected type.
      private def self.parse_archived(env, parsed : JSON::Any) : {Bool?, JSON::Any?}
        archived_raw = parsed["archived"]?
        {archived_raw.try(&.as_bool?), archived_raw}
      end

      # Reads one conversation on a read-only connection; `nil` when absent.
      private def self.fetch_conversation(id : String) : Conversation::Record?
        Database.with_db(:read_only) { |db| Conversation.find(db, id) }
      end

      # Answers 422 when `archived` is present but not a boolean, or when the
      # body carries neither `archived` nor `title`. Returns `true` when an
      # error was written.
      private def self.write_empty_update_error(env, archived : Bool?, archived_raw : JSON::Any?, title_present : Bool) : Bool
        if archived_raw && archived.nil?
          Facet::HTTP::Helpers.error_response(env, 422, "Field 'archived' must be a boolean")
          return true
        end
        return false if archived_raw || title_present

        Facet::HTTP::Helpers.error_response(
          env, 422, "Body must carry 'archived' (boolean) or 'title' (string|null)")
        true
      end

      # Applies the archive flag and/or the title in one transaction and
      # returns the refreshed record, or `nil` when the row vanished.
      private def self.apply_conversation_update(id : String, archived : Bool?, title_present : Bool, title : String?)
        Database.with_db do |db|
          next nil unless archived.nil? || Conversation.set_archived(db, id, archived)
          next nil if title_present && !Conversation.rename(db, id, title)
          Conversation.find(db, id)
        end
      end

      # Parses the `title` member of the update body. A JSON `null` and a
      # blank string both clear the title and answer `nil`; a string is
      # trimmed and capped at `MAX_TITLE_LENGTH`. On a rejected value (too
      # long, wrong type) the 422 response is written and `nil` is returned —
      # the caller tells the two `nil` cases apart with `title_raw.raw.nil?`.
      private def self.parse_title(env, title_raw : JSON::Any) : String?
        return nil if title_raw.raw.nil?

        value = title_raw.as_s?
        unless value
          Facet::HTTP::Helpers.error_response(env, 422, "Field 'title' must be a string or null")
          return nil
        end

        trimmed = value.strip
        return nil if trimmed.empty?

        if trimmed.size > MAX_TITLE_LENGTH
          Facet::HTTP::Helpers.error_response(
            env, 422, "Field 'title' must be at most #{MAX_TITLE_LENGTH} characters")
          return nil
        end

        trimmed
      end

      # ── Stream routes ─────────────────────────────────────────────────────

      private def self.register_stream_routes : Nil
        # SSE streaming endpoint: POST /Api/assistant/conversations/:id/stream
        post "/Api/assistant/conversations/:id/stream" do |env|
          handle_stream_request(env)
        end

        # Cancel an in-flight streaming turn: POST /Api/assistant/cancel/:turn_token
        post "/Api/assistant/cancel/:turn_token" do |env|
          handle_cancel(env)
        end
      end

      # ── Stream handlers ─────────────────────────────────────────────────────

      # Runs a streaming turn against `Agent`, writing SSE events to the
      # response. The response is flushed per-event and closed at the end.
      # Conversation existence is validated BEFORE setting SSE headers so a
      # 404 is a clean JSON response (once SSE headers are flushed we can't
      # switch to JSON).
      private def self.handle_stream_request(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env)
        return unless RouteGate.require_authenticated(env)

        handle_stream(env)
      end

      private def self.handle_stream(env) : Nil
        conversation_id = env.params.url["id"]
        body = Facet::HTTP::Helpers.require_body(env)
        return if body.nil?

        parsed = Facet::HTTP::Helpers.parse_json_body(env, body)
        return if parsed.nil?

        payload = extract_stream_payload(env, parsed)
        return unless payload
        content, attachments = payload

        db_context = Database.with_db do |db|
          Conversation.find(db, conversation_id)
        end
        unless db_context
          Facet::HTTP::Helpers.error_response(env, 404, "Conversation not found")
          return
        end

        # Ownership, context-kind, workspace-access, app-access, and
        # usage-limit gates. All run before the SSE headers so any denial
        # is a clean JSON response.
        gate = stream_context_gates(env, db_context)
        return unless gate

        # One running turn per conversation — enforced by the partial unique
        # index `idx_agent_turns_one_running`. The open runs before the SSE
        # headers so a conflicting request is a clean 409 JSON, not a stream
        # error. The inserted row also makes the turn observable for the
        # whole generation: the conversation `active` flag, the frontend
        # catch-up poll, and the stale-row sweep all read it. Returns nil
        # when the response was already written (conflict or database error).
        #
        # The cancel token is generated here — before the open — and shared
        # by the row and the session, so a client that reloads mid-turn can
        # read the token back from the turns API and still cancel.
        turn_token = Util::ScriptHelpers.ulid
        turn_id = open_stream_turn(env, conversation_id, content, turn_token)
        return unless turn_id

        # Auto-title: the first turn of a title-less conversation names it
        # after the user's message (collapsed whitespace, capped). Runs after
        # the open so a brand-new conversation cannot race its own title, and
        # the WHERE guard makes every later call a no-op. Best-effort — a
        # failure never blocks the stream.
        if turn_idx(turn_id) == 1
          title = Assistant::Title.from_content(content)
          if title
            begin
              Database.with_db do |db|
                Conversation.set_title(db, conversation_id, title)
              end
            rescue ex : PQ::PQError | DB::Error
              # Best-effort: a title write failure must never block the
              # stream or leave the turn stuck. The conversation simply
              # keeps no title (it is re-tried on no later turn).
              Log.warn(exception: ex) { "Assistant auto-title write failed" }
            end
          end
        end

        write_sse_headers(env)

        redis_url = Facet::Config.instance.event.url
        cancel_ttl = Facet::Config.instance.assistant.cancel_ttl_seconds

        session = Stream::Session.new(
          conversation_id: conversation_id,
          content: content,
          attachments: attachments,
          account_id: gate[:caller_id],
          tool_registrar: build_tool_registrar(gate[:builder_context], gate[:workspace_context], gate[:app_context], gate[:auth_ctx]),
          argument_tools: ui_tool_names(gate[:builder_context], gate[:workspace_context]),
          turn_token: turn_token,
        )
        session.run(env.response, redis_url, cancel_ttl, turn_id)

        # The socket can die after the last guarded write in the session.
        # The terminating chunk inside close then raises a raw `IO::Error`
        # — or, on a TLS-terminated listener, `OpenSSL::SSL::Error` from
        # `SSL_shutdown`/`SSL_write` (no `IO::Error` subclass, so the guard
        # names it too). A transport fact, not a turn failure (see
        # `guarded_write` in `Stream::Session`). The rescue logs at DEBUG
        # and sends no error response, so a normal tab close does not log
        # a 500.
        begin
          env.response.close
        rescue IO::Error | ::HTTP::Server::ClientError | OpenSSL::SSL::Error
          Log.debug { "Assistant SSE client disconnected during response close" }
        end
      end

      # Extracts the required `content` string and the optional
      # `attachments` array from a parsed stream body. Writes the 422
      # response and returns nil when `content` is missing or not a string.
      private def self.extract_stream_payload(env, parsed : JSON::Any) : {String, Array(String)?}?
        content_raw = required_field(env, parsed, "content")
        return if content_raw.nil?
        content = content_raw.as_s?
        unless content
          reject_missing_field(env, "content")
          return
        end

        attachments = parsed["attachments"]?.try do |arr|
          arr.as_a.map(&.as_s)
        end

        {content, attachments}
      end

      # Runs the pre-SSE gates for a stream request, in order: ownership,
      # domain-builder context verification and permission re-check,
      # workspace access, app access, and the usage-limit seam. Each gate
      # writes its own JSON error before the SSE headers are flushed, so a
      # denial stays a clean JSON response. Returns the gate outputs the
      # session setup needs, or nil when a gate rejected the request.
      private def self.stream_context_gates(env, db_context : Conversation::Record)
        return unless ownership_check(env, db_context)

        auth_ctx = Facet::HTTP::Helpers.auth_context(env)

        # Detect a domain-builder conversation via the `context` jsonb.
        # If it parses as a domain-builder `Context`, verify that its
        # `draft_domain` actually points at a draft `core.Domain` projection
        # before wiring the registrar. A forged context payload (e.g. one
        # persisted via the generic conversation-create route before that
        # route started rejecting `kind: "domain-builder"`) could name a
        # production domain as `draft_domain` and the system-tier assistant
        # tools would then mutate it. The verifier returns 403 from the
        # stream before SSE headers are written so the request fails as a
        # clean JSON error.
        builder_context = DomainBuilder::Context.from_conversation_context(db_context.context)
        return unless verify_builder_context(env, builder_context)

        # The domain-builder tools run under the system-tier RBAC bypass, so
        # the caller's own domain-builder permission is re-checked on every
        # streamed turn (a role change between turns applies on the next
        # message).
        return unless builder_permissions_allowed?(env, builder_context, auth_ctx)

        # Second kind: workspace. The conversation's context names the
        # owner (`created_by`, checked above); the caller must additionally
        # hold a role with `assistant_access`. The gate re-runs on every
        # stream, so a role flip between turns applies on the next message.
        workspace_context = builder_context ? nil : Workspace::Context.from_conversation_context(db_context.context)
        return unless workspace_access_allowed?(env, workspace_context)

        # Third kind: app. The conversation's context names the owner and
        # the app; the gate re-reads the app projection on every message
        # (a disable applies on the next message) and requires the caller's
        # token to name the same app, so every tool call inherits the app's
        # grant ceiling.
        app_context = (builder_context || workspace_context) ? nil : App::Context.from_conversation_context(db_context.context)
        return unless app_gate_allowed?(env, app_context)

        # Usage-limit seam. The system bypass and the anonymous fail-closed
        # principal carry no billable account — the check skips them.
        caller_id = billable_account_id(auth_ctx)
        if caller_id
          allowed = Database.with_db(:read_only) { |db| Limits.allow?(db, caller_id) }
          unless allowed
            Facet::HTTP::Helpers.error_response(env, 429, "Assistant usage limit reached")
            return
          end
        end

        {
          builder_context:   builder_context,
          workspace_context: workspace_context,
          app_context:       app_context,
          auth_ctx:          auth_ctx,
          caller_id:         caller_id,
        }
      end

      # Builds the tool registrar for the conversation kind: the builder,
      # the workspace, and the app surface each register their own tool
      # set, and the generic kind mounts the shared catalogue under the
      # caller's auth context — an assistant without tools is useless, and
      # the create route refuses a body `enabled_tools` (the set is
      # server-owned).
      private def self.build_tool_registrar(builder_context, workspace_context, app_context, auth_ctx)
        if builder_ctx = builder_context
          ->(agent : Agent) { DomainBuilder::Registrar.register(agent, builder_ctx) }
        elsif workspace_ctx = workspace_context
          ->(agent : Agent) { Workspace::Registrar.register(agent, workspace_ctx, auth_ctx) }
        elsif app_context
          ->(agent : Agent) { App::Registrar.register(agent, auth_ctx) }
        else
          ->(agent : Agent) { Catalogue.register(agent, auth_ctx) }
        end
      end

      # UI tools are registered per conversation kind, so their raw
      # arguments are only forwarded there: the builder surfaces
      # `preview_view` / `go_to_page`, the workspace surface
      # `navigate` / `show_documents`. The app and generic kinds mount no
      # UI tools — their sets stay empty (no chat UI renders the arguments).
      private def self.ui_tool_names(builder_context, workspace_context) : Set(String)
        if builder_context
          DomainBuilder::Registrar::UI_TOOL_NAMES.to_set
        elsif workspace_context
          Workspace::Registrar::UI_TOOL_NAMES.to_set
        else
          Set(String).new
        end
      end

      # One running turn per conversation — enforced by the partial unique
      # index `idx_agent_turns_one_running`. The open runs before the SSE
      # headers so a conflicting request is a clean 409 JSON, not a stream
      # error. The inserted row also makes the turn observable for the
      # whole generation: the conversation `active` flag, the frontend
      # catch-up poll, and the stale-row sweep all read it. Returns nil when
      # the response was already written (conflict or database error).
      private def self.open_stream_turn(env, conversation_id : String, content : String, turn_token : String) : String?
        open_result = Database.with_db do |db|
          Turn.open(db, conversation_id, Stream::Session.request_messages_json(content), turn_token)
        end

        case open_result
        when Turn::Result::Created
          open_result.record.id
        when Turn::Result::Conflict
          Facet::HTTP::Helpers.error_response(
            env, 409, "Another assistant turn is already running for this conversation")
          nil
        when Facet::ServiceError
          Facet::HTTP::Helpers.error_response(env, open_result.status, open_result.message)
          nil
        end
      end

      # Reads back the `idx` of an opened turn row — `1` marks the
      # conversation's first turn, the auto-title trigger. `nil` when the
      # row is gone (cannot happen between the open and this read) or the
      # query fails; the caller treats it as "not first".
      private def self.turn_idx(turn_id : String) : Int32?
        Database.with_db(:read_only) do |db|
          db.query_one?("SELECT idx FROM agent_turns WHERE id = $1", turn_id, as: Int32)
        end
      end

      private def self.handle_cancel(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env)
        return unless RouteGate.require_authenticated(env)

        turn_token = env.params.url["turn_token"]

        # Ownership gate: resolve the token to its turn row and apply the
        # conversation's owner check. An unknown token carries no live turn
        # to cancel and keeps the idempotent 200 contract.
        conversation_id = Database.with_db(:read_only) do |db|
          Turn.conversation_id_for_token(db, turn_token)
        end
        if conversation_id
          if record = fetch_conversation(conversation_id)
            return unless ownership_check(env, record)
          end
        end

        redis_url = Facet::Config.instance.event.url
        cancel_ttl = Facet::Config.instance.assistant.cancel_ttl_seconds

        Stream::CancelBus.publish(turn_token, redis_url, cancel_ttl)

        Facet::HTTP::Helpers.write_json(env, 200, {cancelled: true})
      end

      # Writes the SSE response headers. Must run before the first flush so
      # nginx (and the client) treat the connection as a streaming event
      # source. `X-Accel-Buffering: no` disables nginx proxy buffering.
      private def self.write_sse_headers(env) : Nil
        env.response.status_code = 200
        env.response.content_type = "text/event-stream"
        env.response.headers["Cache-Control"] = "no-cache"
        env.response.headers["Connection"] = "keep-alive"
        env.response.headers["X-Accel-Buffering"] = "no"
      end

      # ── Turn routes ──────────────────────────────────────────────────

      private def self.register_turn_routes : Nil
        # List turns of a conversation: GET /Api/assistant/conversations/:id/turns
        get "/Api/assistant/conversations/:id/turns" do |env|
          handle_list_turns(env)
        end

        # Latest turn summary for the catch-up poll:
        # GET /Api/assistant/conversations/:id/turns/latest
        get "/Api/assistant/conversations/:id/turns/latest" do |env|
          handle_latest_turn(env)
        end

        # Record a turn: POST /Api/assistant/conversations/:id/turns
        post "/Api/assistant/conversations/:id/turns" do |env|
          handle_create_turn(env)
        end
      end

      # ── Turn handlers ─────────────────────────────────────────────────

      private def self.handle_list_turns(env) : Nil
        return unless RouteGate.require_authenticated(env)

        conversation_id = env.params.url["id"]

        record = Database.with_db(:read_only) do |db|
          Conversation.find(db, conversation_id)
        end
        unless record
          Facet::HTTP::Helpers.error_response(env, 404, "Conversation not found")
          return
        end

        # Turns carry the conversation's replay context — the same owner
        # gate as the get / stream / list surfaces applies.
        return unless ownership_check(env, record)

        begin
          limit, cursor = turn_page_args(env)
          page = Database.with_db(:read_only) do |db|
            Turn.list(db, conversation_id, limit, cursor)
          end
        rescue ex : Turn::InvalidCursor | Turn::InvalidLimit
          Facet::HTTP::Helpers.error_response(env, 422, ex.message || "Invalid turn pagination")
          return
        end

        Facet::HTTP::Helpers.write_json(env, 200, {
          data: page.items.map { |row| turn_hash(row) },
          meta: {count: page.items.size, more: page.more, next_cursor: page.next_cursor},
        })
      end

      # Reads the optional keyset page arguments. `items` remains as an alias
      # for clients that use the shared list-parameter name.
      private def self.turn_page_args(env) : Tuple(Int32, String?)
        raw_limit = env.params.query["limit"]? || env.params.query["items"]?
        limit = raw_limit ? raw_limit.to_i32? : Turn::DEFAULT_PAGE_LIMIT
        unless limit && limit >= 1 && limit <= Turn::MAX_PAGE_LIMIT
          raise Turn::InvalidLimit.new("Turn limit must be between 1 and #{Turn::MAX_PAGE_LIMIT}")
        end
        {limit, env.params.query["cursor"]?}
      end

      # Latest turn summary — the catch-up poll's endpoint. Returns the
      # last row (by idx) with its message payloads, so a client whose
      # stream broke can learn whether the in-flight turn reached its
      # terminal state cheaply — one row, never the whole thread — and
      # render the running turn's checkpointed partial exchange while it
      # keeps generating. Same owner gate as the list surface; `data` is
      # null for a conversation that has no turns yet.
      private def self.handle_latest_turn(env) : Nil
        return unless RouteGate.require_authenticated(env)

        conversation_id = env.params.url["id"]

        record = Database.with_db(:read_only) do |db|
          Conversation.find(db, conversation_id)
        end
        unless record
          Facet::HTTP::Helpers.error_response(env, 404, "Conversation not found")
          return
        end

        return unless ownership_check(env, record)

        summary = Database.with_db(:read_only) do |db|
          Turn.latest(db, conversation_id)
        end

        Facet::HTTP::Helpers.write_json(env, 200, {data: summary.nil? ? nil : {
          id:                summary.id,
          idx:               summary.idx,
          status:            summary.status,
          finish_reason:     summary.finish_reason,
          error:             summary.error,
          turn_token:        summary.turn_token,
          created_at:        summary.created_at,
          request_messages:  summary.request_messages,
          response_messages: summary.response_messages,
        }})
      end

      private def self.handle_create_turn(env) : Nil
        return unless Facet::HTTP::Helpers.require_csrf(env)
        return unless RouteGate.require_authenticated(env)

        conversation_id = env.params.url["id"]
        body = Facet::HTTP::Helpers.require_body(env) || return
        parsed = Facet::HTTP::Helpers.parse_json_body(env, body) || return

        # Gates before payload validation: an unknown id is a clean 404,
        # a non-owner of a reserved-kind conversation gets the same 403
        # as on every other read/write surface. Without the gate a caller
        # could inject turns into another account's replay context.
        record = Database.with_db do |db|
          Conversation.find(db, conversation_id)
        end
        unless record
          Facet::HTTP::Helpers.error_response(env, 404, "Conversation not found")
          return
        end
        return unless ownership_check(env, record)

        request_messages = required_json_field(env, parsed, "request_messages") || return
        response_messages = required_json_field(env, parsed, "response_messages") || return
        usage_json = required_json_field(env, parsed, "usage") || return

        finish_reason = parsed["finish_reason"]?.try(&.as_s?)
        error = parsed["error"]?.try(&.as_s?)

        result = Database.with_transaction do |db|
          Turn.create(
            db,
            conversation_id: conversation_id,
            request_messages_json: request_messages,
            response_messages_json: response_messages,
            usage_json: usage_json,
            finish_reason: finish_reason,
            error: error,
          )
        end

        case result
        in Turn::Result::Created
          Facet::HTTP::Helpers.write_json(env, 201, {data: turn_hash(result.record)})
        in Facet::ServiceError
          Facet::HTTP::Helpers.error_response(env, result.status, result.message)
        end
      end

      # ── Helpers ──────────────────────────────────────────

      # The billable account of the request's auth context, or `nil` when
      # the usage ledger cannot attribute the caller: the system bypass,
      # the fail-closed anonymous principal, or an empty identity.
      private def self.billable_account_id(ac : RBAC::AuthContext) : String?
        return nil if ac.system?

        id = ac.account_id
        return nil if id.empty? || id == "anonymous"
        id
      end

      # Extracts a required field, writing a 422 error when the key is
      # absent. Callers narrow the value (`.as_s?`, `.to_json`) to keep
      # their own type contract.
      private def self.required_field(env, parsed : JSON::Any, key : String) : JSON::Any?
        value = parsed[key]?
        reject_missing_field(env, key) if value.nil?
        value
      end

      # Writes the standard missing/invalid-field 422 response.
      private def self.reject_missing_field(env, key : String) : Nil
        Facet::HTTP::Helpers.error_response(env, 422, "Missing or invalid '#{key}' field")
      end

      # Serialises an optional JSON object/array field to a JSON string.
      # Returns nil if the field is absent (caller supplies a default).
      private def self.field_as_json_string(parsed : JSON::Any, key : String) : String?
        value = parsed[key]?
        return nil if value.nil?
        value.to_json
      end

      # Returns the reserved kind carried by the given context JSON string,
      # or `nil` when the context is absent, malformed, or names a
      # non-reserved kind. Used by the generic conversation-create route to
      # reject forgery attempts (see `RESERVED_CONTEXT_KINDS`). Malformed
      # JSON returns `nil` — the conversation layer will surface its own
      # 422 later.
      private def self.reserved_context_kind(context_json : String) : String?
        kind = conversation_kind(JSON.parse(context_json))
        return nil unless kind
        RESERVED_CONTEXT_KINDS.has_key?(kind) ? kind : nil
      rescue JSON::Error
        nil
      end

      # The top-level `kind` of a conversation context JSON value, or `nil`
      # when it is not an object with a string `kind`.
      private def self.conversation_kind(context : JSON::Any) : String?
        return nil unless hash = context.as_h?
        hash["kind"]?.try(&.as_s?)
      end

      # The caller identity an ownership check applies to, or `nil` only
      # for the system bypass. Every other principal — including an
      # anonymous/denied caller — must match `context.created_by`; the
      # assistant routes refuse anonymous callers before this gate, and
      # returning their reserved id keeps the check fail-closed here too.
      private def self.owning_caller_id(ac : RBAC::AuthContext) : String?
        return nil if ac.system?
        ac.account_id
      end

      # Ownership gate for the read surfaces (get / stream / turns / cancel).
      # A conversation whose context names a reserved kind (see
      # `RESERVED_CONTEXT_KINDS`) carries an owner in `context.created_by` —
      # only that account (or the system bypass) may access it. A missing or
      # non-string owner fails closed: the caller is treated as not the owner.
      # Anonymous callers are refused with 401 (defense in depth — the route
      # gate already rejects them). Writes its own JSON error, so handlers do
      # `return unless ownership_check(env, record)`.
      private def self.ownership_check(env, record : Conversation::Record) : Bool
        auth_ctx = Facet::HTTP::Helpers.auth_context(env)
        if Access.anonymous?(auth_ctx)
          Facet::HTTP::Helpers.error_response(env, 401, "Authentication required")
          return false
        end

        kind = conversation_kind(record.context)
        return true unless kind && RESERVED_CONTEXT_KINDS.has_key?(kind)

        caller_id = owning_caller_id(auth_ctx)
        return true if caller_id.nil?

        owner = record.context.as_h?.try { |h| h["created_by"]?.try(&.as_s?) }
        return true if owner && owner == caller_id

        Facet::HTTP::Helpers.error_response(env, 403, "You do not have access to this conversation")
        false
      end

      # Scopes list requests of a real principal to the caller. Only the
      # system bypass lists unrestricted. Otherwise the caller reads only
      # rows it owns:
      #
      # - a list that names a reserved kind (`context.kind__eq`) is forced
      #   onto `context.created_by__eq` — the client
      #   cannot read another account's conversations by omitting or forging
      #   the owner filter —
      # - a list that names no kind is scoped the same way; unscoped, it
      #   would return every account's rows,
      # - a non-reserved kind stays shared (no forcing): such conversations
      #   carry no ACL, the kind filter is the contract.
      #
      # The kind filter and the forced owner filter AND-combine:
      # `Conversation.list` merges both into one jsonb containment clause.
      private def self.scope_list_to_owner(filters : Hash(String, JSON::Any), ac : RBAC::AuthContext) : Nil
        caller_id = owning_caller_id(ac)
        return if caller_id.nil?

        kind = filters["context.kind__eq"]?.try(&.as_s?)
        return if kind && !RESERVED_CONTEXT_KINDS.has_key?(kind)

        filters["context.created_by__eq"] = JSON::Any.new(caller_id)
      end

      # Extracts a required JSON object/array field and serialises it to a
      # JSON string. Writes 422 if the field is missing.
      private def self.required_json_field(env, parsed : JSON::Any, key : String) : String?
        required_field(env, parsed, key).try(&.to_json)
      end

      # Serialises a turn record to a JSON-ready NamedTuple. `turn_token`
      # reaches the client so a reloaded surface can re-arm the cancel
      # button against a still-running turn.
      private def self.turn_hash(record : Turn::Record)
        {
          id:                record.id,
          conversation_id:   record.conversation_id,
          idx:               record.idx,
          request_messages:  record.request_messages,
          response_messages: record.response_messages,
          status:            record.status,
          usage:             record.usage,
          finish_reason:     record.finish_reason,
          error:             record.error,
          turn_token:        record.turn_token,
          created_at:        record.created_at,
        }
      end

      # Verifies that the given domain-builder `Context`'s `draft_domain`
      # actually points at a draft `core.Domain` projection. Spelled as a
      # module-level helper so the `if ctx = builder_context` narrowing in
      # `handle_stream` survives the closure capture inside
      # `Database.with_db`.
      private def self.verify_draft_domain_with_db(ctx : DomainBuilder::Context) : Bool
        Database.with_db { |db| ctx.verify_draft_domain?(db) }
      end

      # Draft-domain gate for a domain-builder stream. Returns `true` when
      # the stream may continue; on denial writes the 403 JSON and returns
      # `false`. Non-domain-builder conversations pass untouched.
      private def self.verify_builder_context(env, builder_context : DomainBuilder::Context?) : Bool
        ctx = builder_context || return true
        return true if verify_draft_domain_with_db(ctx)

        Facet::HTTP::Helpers.error_response(
          env, 403,
          "Conversation context references a draft domain that does not exist or is not a draft")
        false
      end

      # Permission gate for a domain-builder stream: the caller must still
      # hold the domain-builder creation permissions, or a preview capability
      # bound to the conversation's draft. Re-checked on every streamed turn
      # because the tools run under the system-tier RBAC bypass. Non-domain-
      # builder conversations pass untouched.
      private def self.builder_permissions_allowed?(env, builder_context : DomainBuilder::Context?, auth_ctx : RBAC::AuthContext) : Bool
        ctx = builder_context || return true
        return true if DomainBuilder::Routes.authorized_for_draft?(auth_ctx, ctx.draft_domain)

        Facet::HTTP::Helpers.error_response(
          env, 403, "You do not have access to the domain-builder assistant")
        false
      end

      # Availability gate for a workspace stream: the caller must hold at
      # least one role with `assistant_access` (`Assistant::Access`). The
      # conversation's owner check already ran (`ownership_check`); this
      # gate answers the separate question of whether the account may use
      # the workspace assistant at all. Returns `true` when the stream may
      # continue; on denial writes the 403 JSON and returns `false`.
      # Non-workspace conversations pass untouched.
      private def self.workspace_access_allowed?(env, workspace_context : Workspace::Context?) : Bool
        return true if workspace_context.nil?

        allowed = Database.with_db(:read_only) { |db| Access.allowed?(db, Facet::HTTP::Helpers.auth_context(env)) }
        return true if allowed

        Facet::HTTP::Helpers.error_response(
          env, 403, "You do not have access to the workspace assistant")
        false
      end

      # Availability gate for an app stream: the caller's token must name
      # the conversation's app, the app must be live with the assistant
      # enabled, and the active role must hold `assistant_access`
      # (`App::Gate`). The conversation's owner check already ran
      # (`ownership_check`); this gate re-reads the app projection on every
      # message, so a disable applies on the next stream. Returns `true`
      # when the stream may continue; on denial writes the 403 JSON and
      # returns `false`. Non-app conversations pass untouched.
      private def self.app_gate_allowed?(env, app_context : App::Context?) : Bool
        return true if app_context.nil?

        allowed = Database.with_db(:read_only) do |db|
          App::Gate.allowed?(db, Facet::HTTP::Helpers.auth_context(env), app_context.app_id)
        end
        return true if allowed

        Facet::HTTP::Helpers.error_response(
          env, 403, "You do not have access to the app assistant")
        false
      end
    end
  end
end
