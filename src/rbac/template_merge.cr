# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "./permission"
require "./visible_tags"

module Facet
  module RBAC
    # Pure merge of role templates into a composed role's materialized
    # rights.
    #
    # A composed role follows one or more templates; its `permissions` and
    # `visible_tags` are the union of its templates'. The merge is a pure
    # function of the template contents, in `template_refs` order:
    #
    # - **permissions** — concatenate the lines, then fold. Lines with the
    #   same `action` / `on` / `except` fold their scopes into one line
    #   (OR semantics — the enforcer ORs every matching line of the active
    #   role). An unrestricted line (`$all` / absent scope) collapses the
    #   folded line to unrestricted. Exact duplicates collapse to one line.
    # - **visible_tags** — per-key set union.
    #
    # The frontend ports the same function to `rbacModel.ts`
    # (`mergeTemplates()`); both are specced against the shared fixture set
    # in `spec/fixtures/rbac/template_merge/`.
    module TemplateMerge
      # The merged rights of a set of templates.
      struct Merged
        getter permissions : Array(Permission)
        getter visible_tags : Hash(String, Set(String))

        def initialize(@permissions : Array(Permission), @visible_tags : Hash(String, Set(String)))
        end

        # The merged permission lines as wire JSON.
        def permissions_json : Array(JSON::Any)
          @permissions.map { |p| JSON::Any.new(p.to_h) }
        end

        # The merged visible tags as wire JSON (keys and tags sorted).
        def visible_tags_json : Hash(String, JSON::Any)
          h = {} of String => JSON::Any
          @visible_tags.each do |key, tags|
            h[key] = JSON::Any.new(tags.to_a.sort.map { |t| JSON::Any.new(t) })
          end
          h
        end
      end

      # Merges template contents (each a parsed `iam.RoleTemplate` content
      # object) in the given order. Malformed permission lines are skipped
      # — authoring-time validation rejects them before a template is
      # stored.
      def self.merge(templates : Array(JSON::Any)) : Merged
        lines = [] of Permission
        tags = {} of String => Set(String)

        templates.each do |content|
          h = content.as_h?
          next if h.nil?

          (h["permissions"]?.try(&.as_a?) || [] of JSON::Any).each do |raw|
            begin
              lines << Permission.from_json(raw)
            rescue ArgumentError
              # Malformed lines are rejected at authoring time; skip
              # defensively so one bad line never aborts a propagation.
            end
          end

          VisibleTags.from_json(h["visible_tags"]?).entries.each do |key, set|
            (tags[key] ||= Set(String).new).concat(set)
          end
        end

        # An empty union (no templates, or every template declares an empty
        # map) reads as the fail-closed default — the same shape an absent
        # `visible_tags` resolves to.
        if tags.empty?
          tags[VisibleTags::WILDCARD_KEY] = VisibleTags::DEFAULT_TAGS.dup
        end

        Merged.new(permissions: fold(lines), visible_tags: tags)
      end

      # Folds permission lines: same `action` / `on` / `except` share one
      # line whose scope is the union of the group's scopes. An
      # unrestricted member collapses the whole group to unrestricted.
      # First-seen order is preserved.
      private def self.fold(lines : Array(Permission)) : Array(Permission)
        groups = {} of String => {Permission, Set(String), Bool}
        order = [] of String

        lines.each do |p|
          key = group_key(p)
          if entry = groups[key]?
            base, scopes, unrestricted = entry
            if p.scope.empty?
              unrestricted = true
            else
              scopes = scopes.dup
              scopes.concat(p.scope)
            end
            groups[key] = {base, scopes, unrestricted}
          else
            groups[key] = {p, Set.new(p.scope), p.scope.empty?}
            order << key
          end
        end

        order.map do |key|
          base, scopes, unrestricted = groups[key]
          scope = unrestricted ? [] of String : scopes.to_a.sort
          Permission.new(
            action: base.action, domain: base.domain, path: base.path,
            scope: scope, except: base.except_paths,
          )
        end
      end

      # The fold key: action, `on`, and the sorted `except` list. Two lines
      # with the same key are OR-ed; a differing `except` keeps them apart.
      private def self.group_key(p : Permission) : String
        "#{p.action}\u0000#{p.domain}.#{p.path.join(".")}\u0000#{p.except_paths.sort.join(",")}"
      end
    end
  end
end
