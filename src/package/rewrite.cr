# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"

require "../domain/portable/rewrite"

module Facet
  module Package
    # Rename rewriting for the surfaces a package adds on top of its
    # domain bundles (plan §4.3). The bundles themselves rewrite inside
    # `Portable::Import` exactly as `facet domain:import` does; this
    # module covers the envelope's own sections, which the import never
    # sees:
    #
    # | Surface            | Fields rewritten                                  |
    # |--------------------|---------------------------------------------------|
    # | Role template      | delegated to `Portable::Rewrite.template_content` |
    # | App                | `grants[].target` only                            |
    # | Seed document      | qualified id, `content`, `meta` (the document walk) |
    # | Suggested role     | nothing — template refs are bare names            |
    #
    # `grants[].target` is the only app field a rename can break: a grant
    # naming `crm.Contact` must follow the domain it installed under, or
    # the app's ceiling points at a doctype that no longer exists.
    # `assistant_prompt` is free text addressed to the LLM — never
    # rewritten. The rewrite is by domain segment through the shared
    # single-pass `Portable::Rewrite` primitives, never by string prefix.
    module Rewrite
      # Rewrites an `app.App` content's `grants[].target` paths per `map`.
      # Every other field passes through untouched. A non-mapping
      # `grants` or a non-string `target` is left for the create
      # validation to refuse with its own named error.
      def self.app_content(content : JSON::Any, map : Hash(String, String)) : JSON::Any
        return content if map.empty?
        h = content.as_h? || return content
        return content unless h["grants"]?

        rewritten = h.dup
        rewritten["grants"] = app_grants(h["grants"], map)
        JSON::Any.new(rewritten)
      end

      # Rewrites the `grants` array itself: one entry per grant, whose
      # `target` follows the domain it installed under.
      def self.app_grants(grants : JSON::Any, map : Hash(String, String)) : JSON::Any
        return grants if map.empty?
        entries = grants.as_a? || return grants
        JSON::Any.new(entries.map do |grant|
          g = grant.as_h?
          next grant unless g
          target = g["target"]?.try(&.as_s?)
          next grant unless target

          rewritten = g.dup
          rewritten["target"] = JSON::Any.new(Domain::Portable::Rewrite.leading_segment(target, map))
          JSON::Any.new(rewritten)
        end)
      end

      # Rewrites a seed document's qualified id per `map`
      # (`crm.Contact.x` → `sales.Contact.x`). Free-form ids without a
      # mapped leading segment pass through untouched.
      def self.seed_document_id(doc_id : String, map : Hash(String, String)) : String
        Portable::Rewrite.leading_segment(doc_id, map)
      end

      # Rewrites a seed document's `content` per `map` — the same walk a
      # bundle row takes: every string leaf whose leading segment is
      # mapped (`crm.Company.x` → `sales.Company.x`).
      def self.seed_content(content : JSON::Any, map : Hash(String, String)) : JSON::Any
        Portable::Rewrite.any_strings(content, map)
      end

      # Rewrites a seed document's `meta` per `map` — same walk as the
      # content.
      def self.seed_meta(meta : JSON::Any, map : Hash(String, String)) : JSON::Any
        Portable::Rewrite.any_strings(meta, map)
      end
    end
  end
end
