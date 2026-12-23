# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/document"
require "json"
require "../../src/rbac"
require "../support/composition_helper"

private def delete_composition_tree(
  db : DB::Connection,
  domain : String,
  root : String,
  child : String,
  grand : String,
  child_owner : String = "alice",
) : {String, String, String}
  ensure_domain(db, domain)
  composition_define_trio(db, domain, root, child, grand)
  root_id = composition_create_root(db, domain, root)
  child_id = composition_create_child(db, domain, child, root_id, owner: child_owner)
  grand_id = composition_create_grand_id(db, domain, grand, child_id)
  {root_id, child_id, grand_id}
end

private def delete_broken_chain_tree(
  db : DB::Connection,
  domain : String,
  root : String,
  child : String,
  grand : String,
) : {String, String, String}
  ids = delete_composition_tree(db, domain, root, child, grand)
  db.exec(
    "UPDATE projections SET meta = jsonb_set(meta, '{parent_id}', '\"ghost-root\"'::jsonb) WHERE id = $1",
    ids[1],
  )
  ids
end

describe Facet::Document::Delete, tags: "db" do
  it "enforces the document delete lifecycle and tombstone visibility" do
    # Case: soft-deletes a document
    with_temp_doctype("deletetest") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"title": {"type": "string"}}})
      result = Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system)
      expect_create_success(result)

      doc_body = %({"title": "ToDelete"})
      doc_res = Facet::Document::Create.call(db, domain, doctype, doc_body, Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id

      result = Facet::Document::Delete.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::Document::Delete::Result)

      proj = Facet::Mutation::Client.fetch_projection(db, domain, doctype, doc_id)
      proj.deleted_at.should_not be_nil
    end

    # Case: returns error for non-existent document
    with_temp_doctype("deletenotfound") do |db, domain, doctype|
      ensure_domain(db, domain)
      result = Facet::Document::Delete.call(db, domain, doctype, "nonexistent", Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(404)
    end

    # Case: rejects deleting an already-deleted document
    with_temp_doctype("deletetwice") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"title": {"type": "string"}}})
      result = Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system)
      expect_create_success(result)

      doc_body = %({"title": "DoubleDelete"})
      doc_res = Facet::Document::Create.call(db, domain, doctype, doc_body, Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id

      Facet::Document::Delete.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)

      result = Facet::Document::Delete.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(410)
      err.message.should contain("was already deleted")
    end

    # Case: returns 410 only when a scoped caller can see the tombstone
    with_temp_doctype("deletetombstonescope") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"owner_id": {"type": "string"}}, "scopes": {"mine": {"where": {"owner_id": "$self"}}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      doc_res = Facet::Document::Create.call(db, domain, doctype, %({"owner_id": "alice"}), Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id
      Facet::Document::Delete.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)

      role = rbac_role([rbac_perm("delete", "#{domain}.#{doctype}", ["$mine"])])
      visible = Facet::Document::Delete.call(
        db, domain, doctype, doc_id, Facet::RBAC::AuthContext.authenticated("alice", role)
      )
      visible.should be_a(Facet::ServiceError)
      visible.as(Facet::ServiceError).status.should eq(410)

      hidden = Facet::Document::Delete.call(
        db, domain, doctype, doc_id, Facet::RBAC::AuthContext.authenticated("bob", role)
      )
      hidden.should be_a(Facet::ServiceError)
      hidden.as(Facet::ServiceError).status.should eq(404)
    end
    # ── Lua delete lifecycle hook ──────────────────────────────────────

    # enforces the Lua delete lifecycle
    # Case: runs the Lua delete hook when the doctype has a script
    with_temp_doctype("luadel1") do |db, domain, doctype|
      ensure_domain(db, domain)
      script = <<-LUA
        local export = {}
        function export.delete(ctx)
          ctx.root.deleted_note = "deleted by " .. ctx.actor_id
        end
        return export
      LUA
      fields = %({"title": {"type": "string"}, "deleted_note": {"type": "string"}})
      defn = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": #{fields}, "script": #{script.to_json}})
      Facet::Document::Create.call(db, "core", "DocType", defn, Facet::RBAC::AuthContext.system)

      doc_res = Facet::Document::Create.call(db, domain, doctype, %({"title": "ToDelete"}), Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id

      result = Facet::Document::Delete.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::Document::Delete::Result)

      proj = Facet::Mutation::Client.fetch_projection(db, domain, doctype, doc_id)
      proj.deleted_at.should_not be_nil
    end

    # Case: rejects delete when the Lua delete hook calls ctx.error()
    with_temp_doctype("luadel2") do |db, domain, doctype|
      ensure_domain(db, domain)
      script = <<-LUA
        local export = {}
        function export.delete(ctx)
          if ctx.root.status == 'protected' then
            ctx.error('cannot delete protected documents')
          end
        end
        return export
      LUA
      fields = %({"title": {"type": "string"}, "status": {"type": "string"}})
      defn = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": #{fields}, "script": #{script.to_json}})
      Facet::Document::Create.call(db, "core", "DocType", defn, Facet::RBAC::AuthContext.system)

      doc_res = Facet::Document::Create.call(db, domain, doctype, %({"title": "Protected", "status": "protected"}), Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id

      result = Facet::Document::Delete.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(422)
      err.message.should eq("Script validation failed")
      err.details.not_nil!.map(&.message).should contain("cannot delete protected documents")
    end

    # Case: skips the Lua delete hook when the doctype has no script
    with_temp_doctype("luadel3") do |db, domain, doctype|
      ensure_domain(db, domain)
      defn = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"title": {"type": "string"}}})
      Facet::Document::Create.call(db, "core", "DocType", defn, Facet::RBAC::AuthContext.system)

      doc_res = Facet::Document::Create.call(db, domain, doctype, %({"title": "ToDelete"}), Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id

      result = Facet::Document::Delete.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::Document::Delete::Result)

      proj = Facet::Mutation::Client.fetch_projection(db, domain, doctype, doc_id)
      proj.deleted_at.should_not be_nil
    end
  end

  # ── core.Domain is not deletable through the generic path ───────────
  # Tombstoning only the core.Domain document would orphan the domain's
  # doctype definitions, data, views, and index rows. Domain deletion goes
  # through `Domain::Drop` (POST /Api/core/Domain/:id/drop), which tears
  # down the whole owned surface and records the audit mutation. Covered
  # end to end by spec/http/domain_drop_http_spec.cr.
  describe "core.Domain refusal" do
    it "refuses to delete a core.Domain document with 422" do
      with_db do |db|
        restore_seeded_baseline(db)

        domain_name = "cascade#{unique_suffix(6)}"
        ensure_domain(db, domain_name)

        result = Facet::Document::Delete.call(db, "core", "Domain", domain_name, Facet::RBAC::AuthContext.system)
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.status.should eq(422)
        err.message.should contain("/Api/core/Domain/:id/drop")

        # The domain document is untouched.
        proj = Facet::Mutation::Client.fetch_projection(db, "core", "Domain", domain_name)
        proj.deleted_at.should be_nil
      end
    end
  end

  # ── Cascade: owned child documents (member_of) ──────────────────
  # Deleting a parent document soft-deletes every owned child document —
  # children whose doctype declares member_of equal to the parent's
  # doctype, linked via meta.parent_id. This is the composition-tree
  # cascade path exercised by Document::Delete#cascade_delete_children.
  describe "owned child cascade" do
    it "enforces system and class-grant owned child cascades" do
      # Case: deleting a parent document tombstones its owned child documents
      with_temp_doctype("delcasc") do |db, domain, doctype|
        ensure_domain(db, domain)

        child_dt = "#{doctype}Child"
        parent_defn = %({"doctype": "#{doctype}", "domain": "#{domain}", "aggregate_root": true, "search": "{{ display_name }}", "fields": {"name": {"type": "string"}}, "children": {"items": {"doctype": "#{child_dt}", "collection": true}}})
        Facet::Document::Create.call(db, "core", "DocType", parent_defn, Facet::RBAC::AuthContext.system)
        child_defn = %({"doctype": "#{child_dt}", "domain": "#{domain}", "member_of": "#{doctype}", "fields": {"label": {"type": "string"}}})
        Facet::Document::Create.call(db, "core", "DocType", child_defn, Facet::RBAC::AuthContext.system)

        cwc = Facet::Document::Create.call(
          db, domain, doctype,
          %({"name": "Parent"}),
          Facet::RBAC::AuthContext.system,
        )
        cwc.should be_a(Facet::Document::Create::Result)
        parent_id = cwc.as(Facet::Document::Create::Result).projection.id

        # Owned children carry meta.parent_id — the composition link the
        # cascade walks (`owned_child_ids` filters on meta->>'parent_id').
        child_ids = ["Cog A", "Cog B"].map do |label|
          cres = Facet::Document::Create.call(
            db, domain, child_dt,
            %({"label": "#{label}"}),
            Facet::RBAC::AuthContext.system,
            meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
          )
          cres.should be_a(Facet::Document::Create::Result)
          cres.as(Facet::Document::Create::Result).projection.id
        end

        result = Facet::Document::Delete.call(db, domain, doctype, parent_id, Facet::RBAC::AuthContext.system)
        result.should be_a(Facet::Document::Delete::Result)

        # Cascade: every owned child document must be tombstoned.
        child_ids.each do |child_id|
          child = Facet::Mutation::Client.fetch_projection(db, domain, child_dt, child_id)
          child.deleted_at.should_not be_nil
        end
      end

      # Case: aborts the whole cascade delete when one owned child is denied
      with_temp_doctype("delcascdeny") do |db, domain, doctype|
        ensure_domain(db, domain)
        child_dt = "#{doctype}Child"
        parent_defn = %({"doctype": "#{doctype}", "domain": "#{domain}", "aggregate_root": true, "search": "{{ display_name }}", "fields": {"name": {"type": "string"}}, "children": {"items": {"doctype": "#{child_dt}", "collection": true}}})
        Facet::Document::Create.call(db, "core", "DocType", parent_defn, Facet::RBAC::AuthContext.system)
        child_defn = %({"doctype": "#{child_dt}", "domain": "#{domain}", "member_of": "#{doctype}", "fields": {"label": {"type": "string"}}})
        Facet::Document::Create.call(db, "core", "DocType", child_defn, Facet::RBAC::AuthContext.system)

        parent_res = Facet::Document::Create.call(db, domain, doctype, %({"name": "Parent"}), Facet::RBAC::AuthContext.system)
        parent_id = expect_create_success(parent_res).projection.id
        child_ids = ["Cog A", "Cog B"].map do |label|
          cres = Facet::Document::Create.call(
            db, domain, child_dt, %({"label": "#{label}"}),
            Facet::RBAC::AuthContext.system,
            meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
          )
          expect_create_success(cres).projection.id
        end

        # The role may delete the parent but holds no delete line on the child.
        role = rbac_role([rbac_perm("delete", "#{domain}.#{doctype}")])
        ctx = Facet::RBAC::AuthContext.authenticated("cascade_deleter", role)

        result = Facet::Document::Delete.call(db, domain, doctype, parent_id, ctx)
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(403)

        # Nothing was tombstoned: the parent and every child stay live.
        Facet::Mutation::Client.fetch_projection(db, domain, doctype, parent_id).deleted_at.should be_nil
        child_ids.each do |child_id|
          Facet::Mutation::Client.fetch_projection(db, domain, child_dt, child_id).deleted_at.should be_nil
        end
      end

      # enforces row-scope and app-grant owned child cascades
      # Case: aborts the cascade delete when an owned child fails its row scope
      with_temp_doctype("delcascscope") do |db, domain, doctype|
        ensure_domain(db, domain)
        child_dt = "#{doctype}Child"
        parent_defn = %({"doctype": "#{doctype}", "domain": "#{domain}", "aggregate_root": true, "search": "{{ display_name }}", "fields": {"name": {"type": "string"}}, "children": {"items": {"doctype": "#{child_dt}", "collection": true}}})
        Facet::Document::Create.call(db, "core", "DocType", parent_defn, Facet::RBAC::AuthContext.system)
        child_defn = %({"doctype": "#{child_dt}", "domain": "#{domain}", "member_of": "#{doctype}", "fields": {"label": {"type": "string"}, "kind": {"type": "string"}}, "scopes": {"allowed": {"where": {"kind": "ok"}}}})
        Facet::Document::Create.call(db, "core", "DocType", child_defn, Facet::RBAC::AuthContext.system)

        parent_res = Facet::Document::Create.call(db, domain, doctype, %({"name": "Parent"}), Facet::RBAC::AuthContext.system)
        parent_id = expect_create_success(parent_res).projection.id
        allowed_res = Facet::Document::Create.call(
          db, domain, child_dt, %({"label": "Allowed", "kind": "ok"}),
          Facet::RBAC::AuthContext.system,
          meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
        )
        allowed_id = expect_create_success(allowed_res).projection.id
        denied_res = Facet::Document::Create.call(
          db, domain, child_dt, %({"label": "Denied", "kind": "blocked"}),
          Facet::RBAC::AuthContext.system,
          meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
        )
        denied_id = expect_create_success(denied_res).projection.id

        role = rbac_role([
          rbac_perm("read", "#{domain}.#{doctype}"),
          rbac_perm("delete", "#{domain}.#{doctype}"),
          rbac_perm("delete", "#{domain}.#{child_dt}", ["allowed"]),
        ])
        ctx = Facet::RBAC::AuthContext.authenticated("scoped_deleter", role)

        result = Facet::Document::Delete.call(db, domain, doctype, parent_id, ctx)
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(404)

        # The preflight aborted before any write.
        Facet::Mutation::Client.fetch_projection(db, domain, doctype, parent_id).deleted_at.should be_nil
        Facet::Mutation::Client.fetch_projection(db, domain, child_dt, allowed_id).deleted_at.should be_nil
        Facet::Mutation::Client.fetch_projection(db, domain, child_dt, denied_id).deleted_at.should be_nil
      end

      # Case: aborts the cascade delete when the app grant omits the child doctype
      with_temp_doctype("delcascgrant") do |db, domain, doctype|
        ensure_domain(db, domain)
        child_dt = "#{doctype}Child"
        parent_defn = %({"doctype": "#{doctype}", "domain": "#{domain}", "aggregate_root": true, "search": "{{ display_name }}", "fields": {"name": {"type": "string"}}, "children": {"items": {"doctype": "#{child_dt}", "collection": true}}})
        Facet::Document::Create.call(db, "core", "DocType", parent_defn, Facet::RBAC::AuthContext.system)
        child_defn = %({"doctype": "#{child_dt}", "domain": "#{domain}", "member_of": "#{doctype}", "fields": {"label": {"type": "string"}}})
        Facet::Document::Create.call(db, "core", "DocType", child_defn, Facet::RBAC::AuthContext.system)

        parent_res = Facet::Document::Create.call(db, domain, doctype, %({"name": "Parent"}), Facet::RBAC::AuthContext.system)
        parent_id = expect_create_success(parent_res).projection.id
        child_res = Facet::Document::Create.call(
          db, domain, child_dt, %({"label": "Cog"}),
          Facet::RBAC::AuthContext.system,
          meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
        )
        child_id = expect_create_success(child_res).projection.id

        role = rbac_role([
          rbac_perm("delete", "#{domain}.#{doctype}"),
          rbac_perm("delete", "#{domain}.#{child_dt}"),
        ])
        grants = JSON.parse(%({"grants": [{"target": "#{domain}.#{doctype}", "actions": [{"name": "delete", "required": true}]}]}))
        app = Facet::RBAC::AppScope.from_content("app_del", grants)
        effective = Facet::RBAC::GrantResolver.resolve(app, role)
        ctx = Facet::RBAC::AuthContext.app_scoped("app_deleter", role, effective, "app_del")

        result = Facet::Document::Delete.call(db, domain, doctype, parent_id, ctx)
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(403)

        Facet::Mutation::Client.fetch_projection(db, domain, doctype, parent_id).deleted_at.should be_nil
        Facet::Mutation::Client.fetch_projection(db, domain, child_dt, child_id).deleted_at.should be_nil
      end

      # Case: cascades the delete when the caller may delete the parent and every child
      with_temp_doctype("delcascallow") do |db, domain, doctype|
        ensure_domain(db, domain)
        child_dt = "#{doctype}Child"
        parent_defn = %({"doctype": "#{doctype}", "domain": "#{domain}", "aggregate_root": true, "search": "{{ display_name }}", "fields": {"name": {"type": "string"}}, "children": {"items": {"doctype": "#{child_dt}", "collection": true}}})
        Facet::Document::Create.call(db, "core", "DocType", parent_defn, Facet::RBAC::AuthContext.system)
        child_defn = %({"doctype": "#{child_dt}", "domain": "#{domain}", "member_of": "#{doctype}", "fields": {"label": {"type": "string"}}})
        Facet::Document::Create.call(db, "core", "DocType", child_defn, Facet::RBAC::AuthContext.system)

        parent_res = Facet::Document::Create.call(db, domain, doctype, %({"name": "Parent"}), Facet::RBAC::AuthContext.system)
        parent_id = expect_create_success(parent_res).projection.id
        child_res = Facet::Document::Create.call(
          db, domain, child_dt, %({"label": "Cog"}),
          Facet::RBAC::AuthContext.system,
          meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
        )
        child_id = expect_create_success(child_res).projection.id

        role = rbac_role([
          rbac_perm("read", "#{domain}.#{doctype}"),
          rbac_perm("delete", "#{domain}.#{doctype}"),
          rbac_perm("delete", "#{domain}.#{child_dt}"),
        ])
        ctx = Facet::RBAC::AuthContext.authenticated("full_deleter", role)

        result = Facet::Document::Delete.call(db, domain, doctype, parent_id, ctx)
        result.should be_a(Facet::Document::Delete::Result)

        Facet::Mutation::Client.fetch_projection(db, domain, doctype, parent_id).deleted_at.should_not be_nil
        Facet::Mutation::Client.fetch_projection(db, domain, child_dt, child_id).deleted_at.should_not be_nil
      end
    end
  end

  describe "deep composition chains" do
    it "tombstones a three-level tree when every ancestor is readable and every delete level is allowed" do
      with_temp_doctype("cascok") do |db, domain, root|
        child = "#{root}Child"
        grand = "#{root}Note"
        root_id, child_id, grand_id = delete_composition_tree(db, domain, root, child, grand)
        ctx = composition_ctx([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("read", "#{domain}.#{child}"),
          rbac_perm("delete", "#{domain}.#{root}"),
          rbac_perm("delete", "#{domain}.#{child}"),
          rbac_perm("delete", "#{domain}.#{grand}"),
        ])

        result = Facet::Document::Delete.call(db, domain, root, root_id, ctx)
        result.should be_a(Facet::Document::Delete::Result)
        composition_live?(db, domain, root, root_id).should be_false
        composition_live?(db, domain, child, child_id).should be_false
        composition_live?(db, domain, grand, grand_id).should be_false
      end
      # aborts the cascade before any write when an ancestor lacks read access
      with_temp_doctype("cascnoread") do |db, domain, root|
        child = "#{root}Child"
        grand = "#{root}Note"
        root_id, child_id, grand_id = delete_composition_tree(db, domain, root, child, grand)
        ctx = composition_ctx([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("delete", "#{domain}.#{root}"),
          rbac_perm("delete", "#{domain}.#{child}"),
          rbac_perm("delete", "#{domain}.#{grand}"),
        ])

        result = Facet::Document::Delete.call(db, domain, root, root_id, ctx)
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(404)
        composition_live?(db, domain, root, root_id).should be_true
        composition_live?(db, domain, child, child_id).should be_true
        composition_live?(db, domain, grand, grand_id).should be_true
      end
      # aborts the cascade before any write when an ancestor row is out of scope
      with_temp_doctype("cascscope") do |db, domain, root|
        child = "#{root}Child"
        grand = "#{root}Note"
        root_id, child_id, grand_id = delete_composition_tree(db, domain, root, child, grand, child_owner: "bob")
        ctx = composition_ctx([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("read", "#{domain}.#{child}", ["$mine"]),
          rbac_perm("delete", "#{domain}.#{root}"),
          rbac_perm("delete", "#{domain}.#{child}"),
          rbac_perm("delete", "#{domain}.#{grand}"),
        ])

        result = Facet::Document::Delete.call(db, domain, root, root_id, ctx)
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(404)
        composition_live?(db, domain, root, root_id).should be_true
        composition_live?(db, domain, child, child_id).should be_true
        composition_live?(db, domain, grand, grand_id).should be_true
      end
      # applies the per-level app-grant ceiling to a cascade child
      with_temp_doctype("cascapp") do |db, domain, root|
        child = "#{root}Child"
        grand = "#{root}Note"
        root_id, child_id, grand_id = delete_composition_tree(db, domain, root, child, grand)
        role = rbac_role([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("read", "#{domain}.#{child}"),
          rbac_perm("delete", "#{domain}.#{root}"),
          rbac_perm("delete", "#{domain}.#{child}"),
          rbac_perm("delete", "#{domain}.#{grand}"),
        ], "composition_delete_app_role")
        ctx = composition_app_ctx(role, %([
          {"target": "#{domain}.#{root}", "actions": [{"name": "read", "required": true}, {"name": "delete", "required": true}]},
          {"target": "#{domain}.#{child}", "actions": [{"name": "read", "required": true}, {"name": "delete", "required": true}]},
          {"target": "#{domain}.#{grand}", "actions": [{"name": "read", "required": true}]}
        ]))

        result = Facet::Document::Delete.call(db, domain, root, root_id, ctx)
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(403)
        composition_live?(db, domain, root, root_id).should be_true
        composition_live?(db, domain, child, child_id).should be_true
        composition_live?(db, domain, grand, grand_id).should be_true
      end
      # allows a system cascade delete across a broken stored parent link
      with_temp_doctype("cascbroken") do |db, domain, root|
        child = "#{root}Item"
        grand = "#{root}Note"
        root_id, child_id, grand_id = delete_broken_chain_tree(db, domain, root, child, grand)

        result = Facet::Document::Delete.call(db, domain, child, child_id, composition_system)
        result.should be_a(Facet::Document::Delete::Result)
        Facet::Mutation::Client.fetch_projection(db, domain, child, child_id).deleted_at.should_not be_nil
        Facet::Mutation::Client.fetch_projection(db, domain, grand, grand_id).deleted_at.should_not be_nil
        Facet::Mutation::Client.fetch_projection(db, domain, root, root_id).deleted_at.should be_nil
      end
      # denies a direct delete across a broken stored parent link
      with_temp_doctype("cascdeny") do |db, domain, root|
        child = "#{root}Item"
        grand = "#{root}Note"
        root_id, child_id, grand_id = delete_broken_chain_tree(db, domain, root, child, grand)
        ctx = composition_ctx([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("read", "#{domain}.#{child}"),
          rbac_perm("delete", "#{domain}.#{root}"),
          rbac_perm("delete", "#{domain}.#{child}"),
          rbac_perm("delete", "#{domain}.#{grand}"),
        ])

        result = Facet::Document::Delete.call(db, domain, child, child_id, ctx)
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(404)
        Facet::Mutation::Client.fetch_projection(db, domain, root, root_id).deleted_at.should be_nil
        Facet::Mutation::Client.fetch_projection(db, domain, child, child_id).deleted_at.should be_nil
        Facet::Mutation::Client.fetch_projection(db, domain, grand, grand_id).deleted_at.should be_nil
      end
    end
  end

  # ── Reentrant delete (hook → event → hook gate) ────────────────────
  # A hook that calls `document.delete` runs under the Hooks::Executor,
  # which registers the Lua helpers with `reentrant: true`. The resulting
  # `deleted` events must carry the `reentrant` header so the downstream
  # hook / replication / webhook handlers skip them (one-hop cycle gate).

  it "marks the deleted event reentrant when requested" do
    with_temp_doctype("delreent") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"title": {"type": "string"}}})
      Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system)

      doc_res = Facet::Document::Create.call(db, domain, doctype, %({"title": "Hooked"}), Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id

      manager = Facet::Event::Publisher.manager.as(Facet::Event::InProcessManager)
      manager.clear!

      result = Facet::Document::Delete.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system, reentrant: true)
      result.should be_a(Facet::Document::Delete::Result)
      Facet::Event::Publisher.flush

      events = manager.events_for("FACET:RESOURCE:#{domain}:#{doctype}")
      deleted = events.select { |m| m.headers["event"]?.try(&.as_s?) == "deleted" }
      deleted.empty?.should be_false
      deleted.all? { |m| m.headers["reentrant"]?.try(&.as_bool?) == true }.should be_true
    end
    # leaves the deleted event non-reentrant by default
    with_temp_doctype("delnoreent") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"title": {"type": "string"}}})
      Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system)

      doc_res = Facet::Document::Create.call(db, domain, doctype, %({"title": "Plain"}), Facet::RBAC::AuthContext.system)
      doc_id = expect_create_success(doc_res).projection.id

      manager = Facet::Event::Publisher.manager.as(Facet::Event::InProcessManager)
      manager.clear!

      result = Facet::Document::Delete.call(db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::Document::Delete::Result)
      Facet::Event::Publisher.flush

      events = manager.events_for("FACET:RESOURCE:#{domain}:#{doctype}")
      deleted = events.select { |m| m.headers["event"]?.try(&.as_s?) == "deleted" }
      deleted.empty?.should be_false
      deleted.all? { |m| m.headers["reentrant"]?.nil? }.should be_true
    end
  end
end
