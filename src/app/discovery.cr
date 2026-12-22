# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "pg"
require "set"
require "../rbac/app_scope"
require "../rbac/grant_resolver"
require "../rbac/active_role"
require "../rbac/enforcer_support"
require "../rbac/field_visibility"
require "../iam/helpers"
require "../doctype/definition_store"
require "../doctype/schema_json"

module Facet
  module App
    # The app discovery builder: one call returns the app's whole data
    # cross-section — the effective manifest (grant ∩ role), the declared
    # grants with their per-role activity, and the doctype definitions the
    # effective scope reaches, field-masked to the role's visible tags.
    #
    # The same builder serves an agent at build time (a user credential) and
    # the app at run time (an app credential). For the same role the two
    # answers are byte-identical — every input is a pure function of the app
    # content, the role content, and the definitions. That purity is what
    # lets `DiscoveryCache` key an entry on `(app_id, role_id)` alone: no
    # input depends on the account. The caller's row-level scope aliases
    # (`$mine`, named scopes) stay aliases in the payload — never resolved
    # to the caller's rows.
    #
    # Cross-section, not installation (plan D6): a doctype appears only when
    # the effective scope reaches it, and inside each definition fields the
    # role cannot see are removed (`visible_tags`) and named actions are cut
    # to the ones the effective scope grants. The payload never carries
    # `client_id`, `redirect_uris`, `allowed_origins`, or any secret.
    #
    # See `doc/backend/app-system.md` → Discovery for the endpoint contract.
    module Discovery
      # Builds the discovery payload as `JSON::Any`.
      #
      # - `effective` — the resolved grant ∩ role (`GrantResolver.resolve`).
      # - `role` — the active role the scope was resolved against; supplies
      #   the field mask (`visible_tags`) and the payload's `role` reference.
      # - `app_id` / `app_content` — the `app.App` projection; supplies the
      #   `app` block and the declared grants.
      #
      # The caller has already gated the call (the launcher predicate
      # `role_usable?`, the `active` status, a non-empty effective scope);
      # this module builds, it does not decide access.
      def self.build(
        db : DB::Connection,
        effective : RBAC::EffectiveScope,
        role : RBAC::ActiveRole,
        app_id : String,
        app_content : JSON::Any,
      ) : JSON::Any
        manifest = IAM::Helpers.build_effective_manifest(effective)
        doctype_actions = reached_doctypes(db, effective, role.permissions)

        doctypes = {} of String => JSON::Any
        doctype_actions.each do |doctype_id, actions|
          definition = Doctype::DefinitionStore.fetch(db, doctype_id)
          next if definition.nil?

          fields_filter = field_filter_for(role, definition)
          action_filter = ->(name : String) { actions.includes?(name) }
          parts = Doctype::SchemaJson.build(definition, fields_filter, action_filter)
          payload = {
            "description" => JSON::Any.new(definition.description),
            "fields"      => parts.fields,
            "actions"     => parts.actions,
            "children"    => parts.children,
            "member_of"   => JSON::Any.new(parts.member_of),
            "sidecars"    => parts.sidecars,
            "scopes"      => parts.scopes,
          } of String => JSON::Any
          doctypes[doctype_id] = JSON::Any.new(payload)
        end

        perms_json = manifest[:permissions].try do |perms|
          h = {} of String => JSON::Any
          perms.each do |key, actions|
            h[key] = JSON::Any.new(actions.map { |a| JSON::Any.new(a) })
          end
          JSON::Any.new(h)
        end
        scopes_json = manifest[:scopes].try do |scopes|
          sh = {} of String => JSON::Any
          scopes.each do |key, action_map|
            am = {} of String => JSON::Any
            action_map.each do |action, aliases|
              am[action] = JSON::Any.new(aliases.map { |a| JSON::Any.new(a) })
            end
            sh[key] = JSON::Any.new(am)
          end
          JSON::Any.new(sh)
        end

        h = {
          "app"      => app_block(app_id, app_content),
          "role"     => JSON::Any.new(role.stored_role_id || "iam.Roles.#{role.role_id}"),
          "grants"   => grants_json(app_id, app_content, effective),
          "doctypes" => JSON::Any.new(doctypes),
        } of String => JSON::Any
        h["permissions"] = perms_json if perms_json
        h["scopes"] = scopes_json if scopes_json
        JSON::Any.new(h)
      end

      # ── Internals ───────────────────────────────────────────────────────

      # Builds the field filter for one role against one doctype. `nil`
      # means no filter — a role whose effective tag set for the doctype
      # carries the wildcard tag sees every field, so `SchemaJson` runs its
      # exact unfiltered walk. Any other role filters through the shared
      # `FieldVisibility` tag-subset rule (untagged fields resolve to
      # `["default"]`, fail closed).
      private def self.field_filter_for(role : RBAC::ActiveRole, definition : Doctype::DoctypeDefinition) : Proc(Doctype::FieldDefinition, Bool)?
        tags = role.tags_for(definition.domain, [definition.doctype])
        return nil if tags.includes?(RBAC::VisibleTags::WILDCARD_TAG)
        ->(field : Doctype::FieldDefinition) { RBAC::FieldVisibility.field_visible?(field, tags) }
      end

      # The doctypes the effective scope reaches, each carrying the union of
      # the effective actions granted on it: definition id → action set.
      #
      # Per entry (the resolver's output coordinates are concrete), the
      # fold mirrors `IAM::Helpers.build_effective_manifest`: the matching
      # role lines' `except` lists fold to their intersection per action; a
      # fold that covers the entry's own path removes the action entirely,
      # the same carve-out rule the manifest applies per key. A wildcard
      # entry (`domain.*`, the collapse of a wildcard grant with a wildcard
      # role line) expands to every live definition of the domain, minus the
      # doctypes a fold covers — enforcement denies a carved doctype at the
      # role line before the grant is ever consulted. Wildcard and concrete
      # entries share one reachability rule: flat calls need the leaf action
      # and ancestor read access; child create keeps the per-level action rule.
      private def self.reached_doctypes(
        db : DB::Connection,
        effective : RBAC::EffectiveScope,
        role_permissions : Array(RBAC::Permission),
      ) : Hash(String, Set(String))
        reached = {} of String => Set(String)

        effective.entries.each do |entry|
          surviving = surviving_actions(entry)
          next if surviving.empty?

          if entry.path.empty? || entry.path == [RBAC::Permission::WILDCARD_DOCTYPE]
            live_definitions(db, entry.domain).each do |doctype_id, doctype_name|
              if path = composition_path(db, entry.domain, [doctype_name])
                granted = surviving.select do |action, folded|
                  !except_covers?(folded, entry.domain, [doctype_name]) &&
                    reachable_path?(effective, role_permissions, action, entry.domain, path)
                end
                next if granted.empty?
                set = reached[doctype_id] ||= Set(String).new
                granted.each_key { |action| set << action }
              end
            end
          else
            if path = composition_path(db, entry.domain, entry.path)
              roots = surviving.keys.select do |action|
                reachable_path?(effective, role_permissions, action, entry.domain, path)
              end.to_set
              next if roots.empty?
              add_reached(reached, db, effective, role_permissions, entry.domain, path, roots)
            end
          end
        end

        reached
      end

      # Adds the definition at `path`, then walks its composition children.
      # Each child uses the same route reachability rule as the entry root.
      # A carve-out subtracts at the level it names. Composition is a tree, so
      # a leaf id never repeats inside one entry's walk.
      private def self.add_reached(
        reached : Hash(String, Set(String)),
        db : DB::Connection,
        effective : RBAC::EffectiveScope,
        role_permissions : Array(RBAC::Permission),
        domain : String,
        path : Array(String),
        granted : Set(String),
      ) : Nil
        doctype_id = "#{domain}.#{path.last}"
        set = reached[doctype_id] ||= Set(String).new
        granted.each { |action| set << action }

        definition = Doctype::DefinitionStore.fetch(db, doctype_id)
        return if definition.nil?
        definition.children.each_value do |child|
          child_path = path + [child.doctype]
          child_granted = granted.select do |action|
            reachable_path?(effective, role_permissions, action, domain, child_path)
          end.to_set
          next if child_granted.empty?
          add_reached(reached, db, effective, role_permissions, domain, child_path, child_granted)
        end
      end

      # Returns the full composition path of the entry's leaf definition.
      # Metadata paths and bare view entries keep their existing shape.
      private def self.composition_path(db : DB::Connection, domain : String, path : Array(String)) : Array(String)?
        leaf = path.last
        definition = Doctype::DefinitionStore.fetch(db, "#{domain}.#{leaf}")
        return nil if definition.nil?
        return path if metadata_exception_path?(domain, path)

        if domain == "core" && path.size == 1 &&
           definition.member_of == "DocType" &&
           RBAC::MetadataGate::DEFINITION_CHILDREN.includes?(leaf)
          return path
        end

        RBAC::EnforcerSupport.parent_chain(db, domain, leaf) + [leaf]
      end

      # True for structural metadata and DocType view paths.
      private def self.metadata_exception_path?(domain : String, path : Array(String)) : Bool
        path = RBAC::MetadataGate.permission_path(domain, path)
        RBAC::MetadataGate.metadata_doctype?(domain, path.last) ||
          (domain == "core" && RBAC::MetadataGate.definition_child_path?(path))
      end

      # True when a call can reach the leaf for the action. Flat calls need
      # the action on the leaf and read access on every ancestor, in both the
      # app scope and the role. Child create has no flat route, so it keeps the
      # nested per-level action rule. Other nested calls keep their stricter
      # check in `EnforcerSupport`; discovery lists an action when the flat call
      # can use it. Metadata exceptions keep their existing role check.
      private def self.reachable_path?(
        effective : RBAC::EffectiveScope,
        role_permissions : Array(RBAC::Permission),
        action : String,
        domain : String,
        path : Array(String),
      ) : Bool
        if metadata_exception_path?(domain, path)
          return RBAC::EnforcerSupport.chain_reaches?(role_permissions, action, domain, path)
        end

        action_path = action == "create" ? path : [path.last]
        ancestors = path[0...-1]
        RBAC::EnforcerSupport.app_chain_reaches?(effective, action, domain, action_path) &&
          RBAC::EnforcerSupport.chain_reaches?(role_permissions, action, domain, action_path) &&
          RBAC::EnforcerSupport.app_chain_reaches?(effective, "read", domain, ancestors) &&
          RBAC::EnforcerSupport.chain_reaches?(role_permissions, "read", domain, ancestors)
      end

      # The entry's actions that survive the carve-out fold, each mapped to
      # its folded `except` list. An action dies when every role line that
      # grants it excepts the entry's own path — the manifest then removes
      # the action from the key, and the doctype never surfaces through it.
      private def self.surviving_actions(entry : RBAC::EffectiveScope::Entry) : Hash(String, Array(String))
        surviving = {} of String => Array(String)
        entry.actions.each do |action|
          matching = entry.permissions.select(&.matches_action?(action))
          next if matching.empty?

          folded = matching.map(&.except_paths).reduce { |acc, list| acc & list }.uniq
          next if except_covers?(folded, entry.domain, entry.path)
          surviving[action] = folded
        end
        surviving
      end

      # Mirror of `IAM::Helpers.except_covers_path?`: a carve-out entry
      # covers the target when its domain equals the target's and its path
      # is a prefix of the target path (`Permission#matches_except?`'s
      # prefix rule — an entry on `crm.Contact` also covers
      # `crm.Contact.Comment`).
      private def self.except_covers?(folded : Array(String), domain : String, path : Array(String)) : Bool
        folded.any? do |entry|
          parts = entry.split('.')
          parts[0] == domain &&
            parts[1..].size <= path.size &&
            parts[1..].zip(path).all? { |a, b| a == b }
        end
      end

      # Every live definition of one domain: id and bare doctype name. A
      # draft domain's definitions never surface here — the draft-publish
      # flow serves them through preview mode only, and an app is built
      # against published domains. Mirrors the live-domain query
      # `Hooks::Registry` uses to expand a domain-wide hook.
      private def self.live_definitions(db : DB::Connection, domain : String) : Array({String, String})
        db.query_all(
          <<-SQL,
            SELECT id, content->>'doctype' AS doctype FROM projections
            WHERE domain = 'core' AND doc_type = 'DocType' AND deleted_at IS NULL
              AND content->>'domain' = $1
              AND NOT EXISTS (
                SELECT 1 FROM projections dom
                WHERE dom.domain = 'core' AND dom.doc_type = 'Domain'
                  AND dom.id = $1
                  AND dom.deleted_at IS NULL
                  AND dom.content->>'draft' = 'true'
              )
          SQL
          domain,
          as: {String, String}
        )
      end

      # The `app` block: the launcher's public projection. No `client_id`,
      # no `redirect_uris`, no `allowed_origins` — none of it is needed to
      # build against the app, and none of it may leak.
      private def self.app_block(app_id : String, app_content : JSON::Any) : JSON::Any
        h = app_content.as_h
        JSON::Any.new({
          "id"           => JSON::Any.new(app_id),
          "slug"         => JSON::Any.new(h["slug"]?.try(&.as_s?) || ""),
          "display_name" => JSON::Any.new(h["name"]?.try(&.as_s?) || ""),
          "description"  => JSON::Any.new(h["description"]?.try(&.as_s?)),
        } of String => JSON::Any)
      end

      # The declared grants with their per-role activity. `required` comes
      # from the app content; `active` is true when the effective scope
      # permits the action at the grant's target point — the same prefix
      # rule `AuthContext#app_grant_permits?` applies at enforcement. This
      # tells the agent which optional features are off for this role.
      private def self.grants_json(app_id : String, app_content : JSON::Any, effective : RBAC::EffectiveScope) : JSON::Any
        app_scope = RBAC::AppScope.from_content(app_id, app_content)
        grants = app_scope.grants.map do |grant|
          actions = grant.actions.map do |declared|
            JSON::Any.new({
              "name"     => JSON::Any.new(declared.name),
              "required" => JSON::Any.new(declared.required),
              "active"   => JSON::Any.new(grant_action_active?(effective, grant, declared.name)),
            } of String => JSON::Any)
          end
          JSON::Any.new({
            "target"  => JSON::Any.new(grant.target),
            "actions" => JSON::Any.new(actions),
          } of String => JSON::Any)
        end
        JSON::Any.new(grants)
      end

      # True when some effective entry covers the grant's target point
      # (equal or ancestor path — enforcement's prefix rule) and carries the
      # action. A wildcard grant target covers every doctype in its domain,
      # so any in-domain entry with the action qualifies.
      private def self.grant_action_active?(effective : RBAC::EffectiveScope, grant : RBAC::Grant, action : String) : Bool
        effective.entries.any? do |entry|
          next false unless entry.domain == grant.domain
          next false unless entry.actions.includes?(action)
          next true if grant.wildcard_target?
          entry.path == [RBAC::Permission::WILDCARD_DOCTYPE] ||
            (entry.path.size <= grant.path.size &&
              entry.path.zip(grant.path).all? { |a, b| a == b })
        end
      end
    end
  end
end
