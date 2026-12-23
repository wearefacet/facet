# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/rbac"
require "../../src/mutation/client"
require "../../src/document"
require "../../src/cron/tombstone_content_prune"
require "../support/rbac_helper"

# A pruned tombstone has lost its payload. A content-based scope over an
# absent field (here `global` = `{owner_id: $null}`) must keep failing
# closed after the prune, for the target row and for its ancestors.
private def tps_reader(role_id : String, account_id : String, perms : Array(Facet::RBAC::Permission)) : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.authenticated(account_id, rbac_role(perms, role_id))
end

private def tps_age_and_prune(db : DB::Connection, ids : Array(String)) : Nil
  db.exec(
    "UPDATE projections SET deleted_at = now() - make_interval(days => 31) WHERE id = ANY($1)",
    ids,
  )
  Facet::Cron::TombstoneContentPrune.prune(db, retention_days: 30)
end

private def tps_create_child_doctype(db : DB::Connection) : Nil
  defn_json = %({
    "doctype": "ProjectTask",
    "domain": "crm",
    "schema_version": 1,
    "aggregate_root": false,
    "member_of": "Project",
    "search": "{{ display_name }}",
    "fields": {
      "title": {"type": "string"}
    }
  })
  result = Facet::Document::Create.call(
    db, "core", "DocType", defn_json, Facet::RBAC::AuthContext.system
  )
  raise "ProjectTask doctype create failed: #{result}" unless result.is_a?(Facet::Document::Create::Result)
end

private def tps_create_child(db : DB::Connection, doc_id : String, parent_id : String) : Nil
  Facet::Mutation::Client.create(
    db, "crm", "ProjectTask",
    doc_id: doc_id,
    content: %({"title": "#{doc_id}"}),
    meta: %({"parent_id": "#{parent_id}"}),
    actioner_id: "system",
  )
end

module Facet::RBAC
  describe "ReadEnforcer pruned tombstone scope", tags: "db" do
    before_each do
      with_db do |db|
        ensure_domain(db, "crm")
        create_rbac_project_doctype(db)
      end
    end

    it "keeps a deleted document hidden from an absent-field scope after prune" do
      with_db do |db|
        doc_id = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "someone_else"})
        Mutation::Client.delete(db, "crm", "Project", doc_id, "system")
        ctx = tps_reader("global_reader", "acc_global", [rbac_perm("read", "crm.Project", ["$global"])])

        # Before the prune the owner field is present, so the `$null` scope
        # does not match and the tombstone is not visible.
        ReadEnforcer.authorized?(db, "crm", "Project", doc_id, ctx, include_deleted: true).should be_false

        tps_age_and_prune(db, [doc_id])

        # After the prune the content is `{}`; the `$null` scope must not
        # match the deleted row. Without the guard this returns true.
        ReadEnforcer.authorized?(db, "crm", "Project", doc_id, ctx, include_deleted: true).should be_false

        listed = Facet::Document::List.call(
          db, "crm", "Project",
          filters: {} of String => JSON::Any,
          sort: ["id"],
          page: 1,
          items_per_page: 100,
          auth_context: ctx,
          include_deleted: true,
        )
        listed.as(Facet::Document::List::Result).items.map(&.id).should_not contain(doc_id)
      end
    end

    it "keeps the tombstone visible to an unscoped reader after prune" do
      with_db do |db|
        doc_id = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "someone_else"})
        Mutation::Client.delete(db, "crm", "Project", doc_id, "system")
        ctx = tps_reader("open_reader", "acc_open", [rbac_perm("read", "crm.Project")])

        tps_age_and_prune(db, [doc_id])

        ReadEnforcer.authorized?(db, "crm", "Project", doc_id, ctx, include_deleted: true).should be_true
      end
    end

    it "keeps a deleted empty document visible to a null-field scope before prune" do
      with_db do |db|
        doc_id = "empty_#{Facet::Util::ScriptHelpers.ulid.tr("-", "")[0..12]}"
        Mutation::Client.create(db, "crm", "Project", doc_id: doc_id, content: "{}", actioner_id: "system")
        Mutation::Client.delete(db, "crm", "Project", doc_id, "system")
        ctx = tps_reader("empty_global_reader", "acc_empty_global", [rbac_perm("read", "crm.Project", ["$global"])])

        ReadEnforcer.authorized?(db, "crm", "Project", doc_id, ctx, include_deleted: true).should be_true
      end
    end

    it "keeps a legacy empty tombstone without the marker hidden from a null-field scope" do
      with_db do |db|
        doc_id = "legacy_#{Facet::Util::ScriptHelpers.ulid.tr("-", "")[0..12]}"
        Mutation::Client.create(db, "crm", "Project", doc_id: doc_id, content: "{}", actioner_id: "system")
        Mutation::Client.delete(db, "crm", "Project", doc_id, "system")
        db.exec(
          "UPDATE projections SET meta = meta - 'payload_pruned' " \
          "WHERE domain = 'crm' AND doc_type = 'Project' AND id = $1",
          doc_id,
        )
        ctx = tps_reader("legacy_global_reader", "acc_legacy_global", [rbac_perm("read", "crm.Project", ["$global"])])

        ReadEnforcer.authorized?(db, "crm", "Project", doc_id, ctx, include_deleted: true).should be_false
      end
    end

    it "keeps a pruned empty tombstone hidden from a null-field scope" do
      with_db do |db|
        doc_id = "pruned_empty_#{Facet::Util::ScriptHelpers.ulid.tr("-", "")[0..12]}"
        Mutation::Client.create(db, "crm", "Project", doc_id: doc_id, content: "{}", actioner_id: "system")
        Mutation::Client.delete(db, "crm", "Project", doc_id, "system")
        db.exec(
          "UPDATE projections SET meta = COALESCE(meta, '{}'::jsonb) || '{\"payload_pruned\": true}'::jsonb " \
          "WHERE domain = 'crm' AND doc_type = 'Project' AND id = $1",
          doc_id,
        )
        ctx = tps_reader("pruned_empty_global_reader", "acc_pruned_empty_global", [rbac_perm("read", "crm.Project", ["$global"])])

        ReadEnforcer.authorized?(db, "crm", "Project", doc_id, ctx, include_deleted: true).should be_false
      end
    end

    it "keeps a deleted child hidden when its pruned ancestor fails a content scope" do
      with_db do |db|
        tps_create_child_doctype(db)
        parent_id = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "someone_else"})
        tps_create_child(db, "child_pruned", parent_id)
        Mutation::Client.delete(db, "crm", "ProjectTask", "child_pruned", "system")
        Mutation::Client.delete(db, "crm", "Project", parent_id, "system")

        ctx = tps_reader("child_global_reader", "acc_child_global", [
          rbac_perm("read", "crm.Project", ["$global"]),
          rbac_perm("read", "crm.ProjectTask"),
        ])

        # Before the prune the parent's owner field is present.
        ReadEnforcer.authorized?(db, "crm", "ProjectTask", "child_pruned", ctx, include_deleted: true).should be_false

        tps_age_and_prune(db, [parent_id, "child_pruned"])

        # The pruned parent's content is `{}`; the ancestor `$null` scope
        # must not match it and authorize the child tombstone.
        ReadEnforcer.authorized?(db, "crm", "ProjectTask", "child_pruned", ctx, include_deleted: true).should be_false
      end
    end
  end
end
