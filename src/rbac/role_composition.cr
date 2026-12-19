# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "time"
require "./auth_context"
require "./template_merge"
require "./visible_tags"
require "../validation_error"

module Facet
  module RBAC
    # Role composition: the write-time normalization that keeps a composed
    # role's rights derived from its templates, and the propagation that
    # re-merges every composed role when a template changes.
    #
    # A role is composed when its `template_refs` is non-empty; its
    # `permissions` and `visible_tags` are then the server's merge of the
    # templates. A client write of rights on a composed role turns it
    # custom (the role keeps its current rights and records provenance in
    # `derived_from`). See `doc/backend/rbac.md` → Role templates and
    # composition.
    module RoleComposition
      TEMPLATE_DOMAIN  = "iam"
      TEMPLATE_DOCTYPE = "RoleTemplate"
      ROLE_DOMAIN      = "iam"
      ROLE_DOCTYPE     = "Roles"

      # Normalizes an `iam.Roles` write before the authority boundary. The
      # `patch` is the raw caller write (the full document on create, the
      # patch on update); `merged` is the content that will land. Returns
      # the normalized content, or the `ServiceError` to surface.
      def self.normalize(
        db : DB::Connection,
        operation : String,
        previous : JSON::Any?,
        merged : JSON::Any,
        patch : JSON::Any?,
        auth_context : AuthContext,
      ) : JSON::Any | Facet::ServiceError
        merged_h = merged.as_h?
        return merged if merged_h.nil?

        write = patch.try(&.as_h?)
        intent = write_intent(write)

        # Composed: the server merges the templates into the role's rights.
        # A write cannot both name templates and carry rights — the intent
        # is ambiguous (compose vs. author by hand).
        if intent.has_refs && !intent.refs.empty?
          return error(422, "ambiguous_composition",
            "a write cannot set both template_refs and permissions/visible_tags") if intent.has_rights
          return compose(db, merged_h, unique_refs(intent.refs))
        end

        previous_refs = previous.try { |p| string_array(p.as_h?, "template_refs") } || [] of String

        # A composed role becomes custom when the client writes its rights,
        # or explicitly detaches (`template_refs: []`). It keeps its current
        # materialized rights and records provenance.
        if !previous_refs.empty? && ((intent.has_refs && intent.refs.empty?) || intent.has_rights)
          return detach(db, merged_h, previous_refs, auth_context)
        end

        # Mode unchanged. `derived_from` is server-written only — a client
        # value is ignored, the stored value stays.
        strip_client_derived_from(merged_h, previous, write)
      end

      # The intent of a raw caller write: whether it names templates, the
      # refs it names, and whether it carries rights.
      private record Intent, has_refs : Bool, refs : Array(String), has_rights : Bool

      private def self.write_intent(write : Hash(String, JSON::Any)?) : Intent
        has_refs = write.try(&.has_key?("template_refs")) || false
        refs = write ? string_array(write, "template_refs") : [] of String
        has_rights = write.try { |w| w.has_key?("permissions") || w.has_key?("visible_tags") } || false
        Intent.new(has_refs, refs, has_rights)
      end

      # Keeps the stored `derived_from` (server-written only): a client
      # value is ignored. A patch that mentions the key — a whole-document
      # echo, or an explicit `null` — restores the stored provenance, so a
      # mention-only patch stays a no-op. On create there is no stored
      # value; the client value is dropped.
      private def self.strip_client_derived_from(
        merged_h : Hash(String, JSON::Any),
        previous : JSON::Any?,
        write : Hash(String, JSON::Any)?,
      ) : JSON::Any
        return JSON::Any.new(merged_h) unless write.try(&.has_key?("derived_from")) || false

        result = merged_h.dup
        stored = previous.try(&.as_h?).try { |h| h["derived_from"]? }
        if stored
          result["derived_from"] = stored
        else
          result.delete("derived_from")
        end
        JSON::Any.new(result)
      end

      # The live roles whose `template_refs` contains the template (by bare
      # name). Used by the delete guard and the propagation.
      def self.referencing_roles(db : DB::Connection, template_name : String) : Array(String)
        db.query_all(
          <<-SQL,
            SELECT id FROM projections
            WHERE domain = $1 AND doc_type = $2 AND deleted_at IS NULL
              AND content->'template_refs' @> $3::jsonb
            ORDER BY id ASC
          SQL
          ROLE_DOMAIN, ROLE_DOCTYPE, [template_name].to_json,
          as: String,
        )
      end

      # The `409 template_in_use` a delete guard answers when a live role
      # still references the template, or `nil` when none does. Callers hold
      # `lock_template` so the answer cannot race a concurrent composition.
      def self.template_delete_conflict(db : DB::Connection, template_name : String) : Facet::ServiceError?
        roles = referencing_roles(db, template_name)
        return nil if roles.empty?
        Facet::ServiceError.new(
          409,
          "template is still referenced by #{roles.size} role(s)",
          details: roles.map { |r| ValidationError.new(r, code: "template_in_use") },
        )
      end

      # Takes the transaction-scoped advisory lock that serializes a
      # template's deletion against role composition. Both the delete guard
      # and the composition write take it, so a role cannot commit a
      # reference to a template a concurrent delete is removing (and a
      # delete cannot commit while a composition is reading the template).
      # The lock is released at commit/rollback.
      def self.lock_template(txn : DB::Connection, name : String) : Nil
        lock_key = "rbac:template:#{name}".hash.to_i64!
        txn.exec("SELECT pg_advisory_xact_lock($1)", lock_key)
      end

      # Locks every referenced template (sorted, so concurrent compositions
      # cannot deadlock on a shared pair) and verifies each still exists.
      # Returns the `422 unknown_template` when one is gone — the template
      # was deleted between the pre-transaction `normalize` and this write.
      def self.lock_and_verify_templates(txn : DB::Connection, refs : Array(String)) : Facet::ServiceError?
        names = refs.map(&.strip).reject(&.empty?).uniq!.sort!
        names.each { |name| lock_template(txn, name) }
        names.each do |name|
          return error(422, "unknown_template", "template '#{name}' does not exist") if load_template(txn, name).nil?
        end
        nil
      end

      # The `template_refs` of a role content payload (empty when absent or
      # malformed).
      def self.template_refs(content : JSON::Any) : Array(String)
        string_array(content.as_h?, "template_refs")
      end

      # The bare template name from a qualified template id
      # (`iam.RoleTemplate.sales_rep` → `sales_rep`). Template names match
      # `^[a-z][a-z0-9_]*$` (no dots), so the last segment is the name.
      def self.template_name(template_id : String) : String
        template_id.split('.').last
      end

      # The template refs of one role, or an empty array when the role is
      # missing or custom.
      def self.role_template_refs(db : DB::Connection, role_id : String) : Array(String)
        content = db.query_one?(
          "SELECT content FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NULL",
          ROLE_DOMAIN, ROLE_DOCTYPE, role_id,
          as: JSON::Any,
        )
        return [] of String if content.nil?
        string_array(content.as_h?, "template_refs")
      end

      # ── Private ─────────────────────────────────────────────────────────

      # Merges the named templates into the role's `permissions` and
      # `visible_tags`, clearing `derived_from`. An unknown ref is a 422.
      private def self.compose(db : DB::Connection, merged_h : Hash(String, JSON::Any), refs : Array(String)) : JSON::Any | Facet::ServiceError
        templates = [] of JSON::Any
        refs.each do |name|
          content = load_template(db, name)
          return error(422, "unknown_template", "template '#{name}' does not exist") if content.nil?
          templates << content
        end

        merged = TemplateMerge.merge(templates)
        result = merged_h.dup
        # Store the deduplicated refs so a client write cannot leave a repeated
        # ref in the projection (the role editor keys the strip by ref).
        result["template_refs"] = JSON::Any.new(refs.map { |ref| JSON::Any.new(ref) })
        result["permissions"] = JSON::Any.new(merged.permissions_json)
        result["visible_tags"] = JSON::Any.new(merged.visible_tags_json)
        result.delete("derived_from")
        JSON::Any.new(result)
      end

      # Turns a composed role custom: clears `template_refs` and records
      # the refs it came from, each template's revision, and the detach
      # actor/time.
      private def self.detach(
        db : DB::Connection,
        merged_h : Hash(String, JSON::Any),
        previous_refs : Array(String),
        auth_context : AuthContext,
      ) : JSON::Any
        result = merged_h.dup
        result["template_refs"] = JSON::Any.new([] of JSON::Any)
        result["derived_from"] = JSON::Any.new(derived_from(db, previous_refs, auth_context))
        JSON::Any.new(result)
      end

      private def self.derived_from(db : DB::Connection, refs : Array(String), auth_context : AuthContext) : Hash(String, JSON::Any)
        revisions = {} of String => JSON::Any
        refs.each do |name|
          rev = template_revision(db, name)
          revisions[name] = JSON::Any.new(rev) if rev
        end
        {
          "refs"        => JSON::Any.new(refs.map { |r| JSON::Any.new(r) }),
          "revisions"   => JSON::Any.new(revisions),
          "detached_at" => JSON::Any.new(Time.utc.to_rfc3339),
          "detached_by" => JSON::Any.new(auth_context.account_id),
        }
      end

      # The template's content, or `nil` when it does not exist or is
      # deleted.
      def self.load_template(db : DB::Connection, name : String) : JSON::Any?
        db.query_one?(
          "SELECT content FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NULL",
          TEMPLATE_DOMAIN, TEMPLATE_DOCTYPE, template_id(name),
          as: JSON::Any,
        )
      end

      # The template's last-mutation ULID (`projections.state`) — the
      # revision the UI compares to show "templates changed since".
      private def self.template_revision(db : DB::Connection, name : String) : String?
        db.query_one?(
          "SELECT state FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NULL",
          TEMPLATE_DOMAIN, TEMPLATE_DOCTYPE, template_id(name),
          as: String?,
        )
      end

      private def self.template_id(name : String) : String
        "iam.RoleTemplate.#{name}"
      end

      # Collapses repeated template refs while keeping first-occurrence order.
      private def self.unique_refs(refs : Array(String)) : Array(String)
        seen = Set(String).new
        out = [] of String
        refs.each do |ref|
          next unless seen.add?(ref)
          out << ref
        end
        out
      end

      private def self.string_array(h : Hash(String, JSON::Any)?, key : String) : Array(String)
        return [] of String if h.nil?
        h[key]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
      end

      private def self.error(status : Int32, code : String, message : String) : Facet::ServiceError
        Facet::ServiceError.new(status, message, details: [ValidationError.new(message, code: code)])
      end
    end
  end
end
