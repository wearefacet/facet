# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../database"
require "../notifications"
require "../rbac"
require "../iam/helpers"
require "../doctype/doctype_definition"
require "../mutation/provenance"

module Facet
  module Document
    # Account mentions for every longtext field — the engine-agnostic
    # `comment_mention` producer.
    #
    # A mention is plain markdown: an account URN (`urn:facet:iam.Account.`
    # plus the id segment) in link or bare form, anywhere in a longtext
    # value. `Document::Links` already extracts that URN on save; this
    # module turns the same text into notifications, so every surface that
    # stores markdown — comments, tickets, notes — notifies the mentioned
    # accounts. No Lua code is involved: the write pipeline calls this
    # module directly, which keeps the contract identical for the UI, the
    # REST API, the agent tools, and automation.
    #
    # Rules:
    #
    # - **Create** notifies every mention in the stored longtext fields.
    #   **Update** notifies net-new ids only, on a real text change — a
    #   mention kept through an edit stays silent; a removed and re-added
    #   one notifies again (the diff is per field).
    # - The **actor is skipped** — a self-mention never notifies.
    # - **System contexts never notify** (seeding, sweeps, imports).
    # - The **host label** is the first non-empty conventional name field
    #   of the mentioning document; the **actor label** is the caller's
    #   `iam.Account` name. Both degrade silently: a missing or unreadable
    #   label drops the title suffix, never the notification.
    # - **Routing:** `doc_ref = nil` — the notification points at the
    #   document being mutated, resolved at drain time.
    # - A **non-readable recipient** gets nothing. The recipient's own read
    #   gate runs before the enqueue, so a mention never discloses a
    #   document the mentioned account cannot open. On a create the row is
    #   not visible yet, so the same gate runs at drain time instead (see
    #   `drain_gate`).
    # - A missing account fails the enqueue check and is dropped.
    # - Every notification carries its **origin**: the `notifications.app_id`
    #   column names the `app.App` that wrote it, and `NULL` means Facet
    #   itself. An app write also stages `data.origin` (`{app_id, app_name}`)
    #   for the frontend chip. The column is indexed, so an app lists its own
    #   notifications with a plain filter.
    #
    # The producer only enqueues: the owning flow drains the queue after
    # its mutation persists (see `Notification::Queue.drain`).
    module Mention
      Log = ::Log.for("facet.mentions")

      # Fields probed, in order, for the host document label.
      private LABEL_FIELDS = {"display_name", "title", "name"}

      # Label cap. The `notifications.title` column holds 256 chars; two
      # clipped labels plus the fixed words always fit.
      private LABEL_CHARS = 80

      # Marks a `Pending` this module enqueued for a create, so the
      # drain-time recipient gate can find it again without a second scan.
      private GATE_DATA_KEY = "__mention_gate"

      # The `data` key carrying an app notification's origin — the app that
      # wrote it. Absent on a Facet write. The authoritative, queryable signal
      # is the `app_id` column; this key only feeds the frontend chip.
      ORIGIN_DATA_KEY = "origin"

      # Emits the mention notifications for a created document. `content`
      # is the document as it is about to be persisted.
      def self.notify_create(
        db : DB::Connection,
        definition : Doctype::DoctypeDefinition,
        domain : String,
        doc_type : String,
        content : JSON::Any,
        queue : Array(Notification::Pending),
        auth_context : RBAC::AuthContext?,
        authorize_path : Array(String)? = nil,
        provenance : Mutation::Provenance? = nil,
      ) : Nil
        return unless notifying?(auth_context)
        mentioned = scan_fields(definition, content, nil)
        return if mentioned.empty?

        emit(db, domain, doc_type, nil, content, mentioned, queue,
          auth_context.as(RBAC::AuthContext), authorize_path, provenance)
      end

      # Emits the mention notifications net-new in an update. `before` is
      # the stored content, `after` the merged content the mutation lands.
      def self.notify_update(
        db : DB::Connection,
        definition : Doctype::DoctypeDefinition,
        domain : String,
        doc_type : String,
        doc_id : String,
        before : JSON::Any,
        after : JSON::Any,
        queue : Array(Notification::Pending),
        auth_context : RBAC::AuthContext?,
        authorize_path : Array(String)? = nil,
        provenance : Mutation::Provenance? = nil,
      ) : Nil
        return unless notifying?(auth_context)
        fresh = scan_fields(definition, after, before)
        return if fresh.empty?

        emit(db, domain, doc_type, doc_id, after, fresh, queue,
          auth_context.as(RBAC::AuthContext), authorize_path, provenance)
      end

      # True when a `Pending` this module enqueued on a create carries the
      # drain-time recipient gate marker. The queue drain runs
      # `Mention.drain_gate` for such entries once the row is visible.
      def self.gated?(entry : Notification::Pending) : Bool
        entry.data[GATE_DATA_KEY]?.try(&.as_bool?) == true
      end

      # Drain-time recipient gate for a `Pending` this module enqueued on a
      # create: the mentioned account must be able to read the document it
      # is about. Returns `false` when the row is absent (tombstoned, never
      # created) or the recipient's gate refuses — the drain drops it.
      def self.drain_gate(
        db : DB::Connection,
        account_id : String,
        domain : String,
        doc_type : String,
        doc_id : String,
      ) : Bool
        auth = account_context(db, account_id)
        return false if auth.nil?
        RBAC::ReadEnforcer.authorized?(db, domain, doc_type, doc_id, auth)
      rescue
        false
      end

      # Returns the deduplicated account ids mentioned in `text`, in link or
      # bare form.
      #
      # Account ids are the account's email, lowercased (named-id create),
      # so the scan accepts the practical email charset (`@ . _ + -` beside
      # the alphanumerics) and trims a trailing `.` or `-` — bare-form
      # sentence punctuation, and no real id ends with either. The scan
      # stays a heuristic: the enqueue-time account existence check is the
      # validator.
      def self.mentioned_accounts(text : String) : Array(String)
        found = [] of String
        seen = Set(String).new
        text.scan(/urn:facet:iam\.Account\.([\w@.%+\-]+)/) do |match|
          id = match[1].gsub(/[.\-]+\z/, "")
          next if id.empty? || seen.includes?(id)
          seen << id
          found << id
        end
        found
      end

      # ── Private ──────────────────────────────────────────────────────

      # A real, non-system principal is the only notifier.
      private def self.notifying?(auth_context : RBAC::AuthContext?) : Bool
        return false if auth_context.nil?
        !auth_context.as(RBAC::AuthContext).system?
      end

      # Scans every longtext field of `content` for mentions. With `before`
      # nil every mention is returned (create); otherwise only the ids
      # absent from the same field's `before` text are returned (update),
      # so a field the patch did not touch contributes nothing.
      private def self.scan_fields(
        definition : Doctype::DoctypeDefinition,
        content : JSON::Any,
        before : JSON::Any?,
      ) : Array(String)
        after_h = content.as_h?
        return [] of String if after_h.nil?
        before_h = before.try(&.as_h?)

        found = [] of String
        seen = Set(String).new
        definition.fields.each do |name, field|
          next unless field.type.try(&.type_name) == "longtext"
          text = after_h[name]?.try(&.as_s?)
          next if text.nil? || text.empty?

          old_text = before_h.try(&.[name]?).try(&.as_s?)
          next if before_h && old_text == text

          old_ids = old_text.nil? ? Set(String).new : Set.new(mentioned_accounts(old_text))
          mentioned_accounts(text).each do |id|
            next if old_ids.includes?(id) || seen.includes?(id)
            seen << id
            found << id
          end
        end
        found
      end

      # Builds and enqueues one notification per mentioned account, the
      # actor excepted. Every fetch and every enqueue is guarded: a failed
      # label lookup degrades the title, a failed send drops one mention,
      # and neither can fail the document write.
      private def self.emit(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String?,
        content : JSON::Any,
        mentioned : Array(String),
        queue : Array(Notification::Pending),
        auth : RBAC::AuthContext,
        authorize_path : Array(String)?,
        provenance : Mutation::Provenance?,
      ) : Nil
        actor = auth.account_id
        actor_name = account_label(db, actor) || "Someone"
        title = "#{actor_name} mentioned you"
        if host_name = host_label(content)
          title = "#{title} on #{host_name}"
        end
        origin_app = (provenance || Mutation::Provenance.from(auth)).app
        origin = origin_app.try { |app_id| origin_data(db, app_id) }

        mentioned.each do |account_id|
          next if account_id == actor
          next if doc_id && !recipient_can_read?(db, account_id, domain, doc_type, doc_id, authorize_path)

          enqueue_mention(db, queue, account_id, title, origin_app, origin, drain_gated: doc_id.nil?)
        end
      end

      private def self.enqueue_mention(
        db : DB::Connection,
        queue : Array(Notification::Pending),
        account_id : String,
        title : String,
        app_id : String?,
        origin : JSON::Any?,
        drain_gated : Bool,
      ) : Nil
        fields = {} of String => JSON::Any
        fields[GATE_DATA_KEY] = JSON::Any.new(true) if drain_gated
        fields[ORIGIN_DATA_KEY] = origin if origin
        data = JSON::Any.new(fields)
        Notification::Queue.enqueue(
          queue, db, account_id, "comment_mention", title,
          icon: "at-sign",
          data: data,
          app_id: app_id,
        )
      rescue ex : Exception
        Log.warn do
          "mention notification dropped for account #{account_id.inspect}: #{ex.message}"
        end
      end

      # The recipient's own read gate, run against the live document on an
      # update (the row is visible inside the transaction).
      private def self.recipient_can_read?(
        db : DB::Connection,
        account_id : String,
        domain : String,
        doc_type : String,
        doc_id : String,
        authorize_path : Array(String)?,
      ) : Bool
        auth = account_context(db, account_id)
        return false if auth.nil?
        RBAC::ReadEnforcer.authorized?(db, domain, doc_type, doc_id, auth, authorize_path)
      rescue
        false
      end

      # Loads the recipient's real principal: the account's elected role
      # (highest-level held role), mirroring login election. A missing
      # account or an account with no role reads nothing.
      private def self.account_context(db : DB::Connection, account_id : String) : RBAC::AuthContext?
        role_ids = db.query_all(
          <<-SQL,
            SELECT jsonb_array_elements_text(content->'roles') AS role
            FROM projections
            WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1 AND deleted_at IS NULL
          SQL
          account_id, as: String)

        best_role : RBAC::ActiveRole? = nil
        role_ids.each do |role_id|
          role_content = IAM::Helpers.find_role_content(db, role_id)
          next if role_content.nil?
          role = RBAC::ActiveRole.from_projection_content(role_content)
          best_role = role if best_role.nil? || (role.level || 0) > (best_role.as(RBAC::ActiveRole).level || 0)
        end
        return nil if best_role.nil?

        RBAC::AuthContext.authenticated(account_id, best_role.as(RBAC::ActiveRole))
      rescue
        nil
      end

      # The origin object staged on an app-written notification: the
      # `app.App` id plus its label. Facet's own writes stage none — a
      # missing origin reads as Facet itself, the same signal as a `NULL`
      # `app_id` column.
      private def self.origin_data(db : DB::Connection, app_id : String) : JSON::Any
        fields = {"app_id" => JSON::Any.new(app_id)}
        if app_name = app_label(db, app_id)
          fields["app_name"] = JSON::Any.new(app_name)
        end
        JSON::Any.new(fields)
      end

      # The `app.App` display name — its `name` field. Degrades to nil, so a
      # failed lookup drops the label and keeps the id.
      private def self.app_label(db : DB::Connection, app_id : String) : String?
        label = db.query_one?(
          "SELECT NULLIF(content->>'name', '') FROM projections " \
          "WHERE domain = 'app' AND doc_type = 'App' AND id = $1 AND deleted_at IS NULL",
          app_id, as: String?)
        return nil if label.nil? || label.empty?
        clip_label(label)
      rescue
        nil
      end

      # The actor's display label — the `iam.Account` name, with the stored
      # display_name as a fallback. Read from the projection content so it
      # works for rows written outside the template pipeline too.
      private def self.account_label(db : DB::Connection, account_id : String) : String?
        label = db.query_one?(
          "SELECT COALESCE(NULLIF(content->>'name', ''), NULLIF(display_name, '')) " \
          "FROM projections WHERE domain = 'iam' AND doc_type = 'Account' " \
          "AND id = $1 AND deleted_at IS NULL",
          account_id, as: String?)
        return nil if label.nil? || label.empty?
        clip_label(label)
      rescue
        nil
      end

      # The host document label: the first non-empty conventional name
      # field on the stored content.
      private def self.host_label(content : JSON::Any) : String?
        h = content.as_h?
        return nil if h.nil?
        LABEL_FIELDS.each do |field|
          value = h[field]?.try(&.as_s?)
          next if value.nil? || value.empty?
          return clip_label(value)
        end
        nil
      end

      # Clips to `LABEL_CHARS` characters without splitting a code point.
      private def self.clip_label(value : String) : String
        return value if value.size <= LABEL_CHARS
        clipped = value[0, LABEL_CHARS]
        clipped.valid_encoding? ? clipped : value[0, LABEL_CHARS - 1]
      end
    end
  end
end
