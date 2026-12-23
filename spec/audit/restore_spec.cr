# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "json"
require "../spec_helper"
require "../../src/audit"
require "../../src/document"
require "../../src/mutation/client"
require "../../src/rbac"

# Specs for `Audit::Restore` target resolution and preflight.
# HTTP status mapping is covered by `spec/http/audit_routes_spec.cr`.
private RESTORE_DOMAIN = "audit"

private def restore_create_doctype(db, doctype : String, scopes_json = "{}") : Nil
  ensure_domain(db, RESTORE_DOMAIN)
  defn = Facet::Doctype::DoctypeDefinition.from_json(%({
    "doctype": "#{doctype}",
    "domain": "#{RESTORE_DOMAIN}",
    "schema_version": 1,
    "fields": {
      "name": {"type": "string"},
      "count": {"type": "integer"},
      "department": {"type": "string"}
    },
    "scopes": #{scopes_json}
  }))
  result = Facet::Document::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system)
  result.should be_a(Facet::Document::Create::Result)
end

private def restore_insert_doc(db, doctype : String, content : String)
  result = Facet::Document::Create.call(db, RESTORE_DOMAIN, doctype, content, Facet::RBAC::AuthContext.system)
  result.should be_a(Facet::Document::Create::Result)
  doc = result.as(Facet::Document::Create::Result)
  {id: doc.projection.id, mut_id: doc.mutation_id}
end

private def restore_create_doc(db, doctype = "RTarget", content = %({"name": "initial", "count": 0}), scopes_json = "{}")
  restore_create_doctype(db, doctype, scopes_json)
  restore_insert_doc(db, doctype, content)
end

private def restore_update_doc(db, doctype, doc_id, patch)
  result = Facet::Document::Update.call(db, RESTORE_DOMAIN, doctype, doc_id, patch, Facet::RBAC::AuthContext.system)
  result.should be_a(Facet::Document::Update::Result)
  result.as(Facet::Document::Update::Result).mutation_id
end

private def restore_delete_doc(db, doctype, doc_id)
  result = Facet::Document::Delete.call(db, RESTORE_DOMAIN, doctype, doc_id, Facet::RBAC::AuthContext.system)
  result.should be_a(Facet::Document::Delete::Result)
  result.as(Facet::Document::Delete::Result).mutation_id
end

private def restore_role(db, role_id : String, permissions_json : String) : Facet::RBAC::AuthContext
  content = %({"name": "#{role_id}", "visible_tags": ["default"], "permissions": [#{permissions_json}]})
  Facet::Mutation::Client.create(db, "iam", "Role", doc_id: role_id, content: content, actioner_id: "system")
  role = Facet::RBAC::ActiveRole.from_projection_content(
    Facet::Mutation::Client.fetch_content(db, "iam", "Role", role_id)
  )
  Facet::RBAC::AuthContext.authenticated(role_id, role)
end

describe Facet::Audit::Restore, tags: "db" do
  describe ".resolve_target" do
    it "returns the mutation immediately before the delete (prior history)" do
      with_db do |db|
        doc = restore_create_doc(db, "RTargetHist")
        mut2 = restore_update_doc(db, "RTargetHist", doc[:id], %({"name": "updated", "count": 1}))
        restore_delete_doc(db, "RTargetHist", doc[:id])

        result = Facet::Audit::Restore.resolve_target(db, RESTORE_DOMAIN, "RTargetHist", doc[:id])
        result.should eq(mut2)
      end
    end

    it "returns the create mutation id when the only preceding mutation is the create" do
      with_db do |db|
        doc = restore_create_doc(db, "RTargetCreate")
        restore_delete_doc(db, "RTargetCreate", doc[:id])

        result = Facet::Audit::Restore.resolve_target(db, RESTORE_DOMAIN, "RTargetCreate", doc[:id])
        result.should eq(doc[:mut_id])
      end
    end

    it "returns the prior restore snapshot when the delete follows a restore" do
      with_db do |db|
        doc = restore_create_doc(db, "RTargetLoop")
        restore_delete_doc(db, "RTargetLoop", doc[:id])

        # Restore once — the rollback writes a `snapshot` mutation.
        target = Facet::Audit::Restore.resolve_target(db, RESTORE_DOMAIN, "RTargetLoop", doc[:id])
        rb = Facet::Audit::Rollback.call(db, target.as(String), Facet::RBAC::AuthContext.system)
        rb.should be_a(Facet::Audit::Rollback::Result)
        restore_mut_id = rb.as(Facet::Audit::Rollback::Result).mutation_id

        # Delete again — the resolver must now pick the restore snapshot,
        # so iterative delete/restore loops stay reachable.
        restore_delete_doc(db, "RTargetLoop", doc[:id])
        result = Facet::Audit::Restore.resolve_target(db, RESTORE_DOMAIN, "RTargetLoop", doc[:id])
        result.should eq(restore_mut_id)
      end
    end

    it "returns 409 on a live document" do
      with_db do |db|
        doc = restore_create_doc(db, "RTargetLive")
        result = Facet::Audit::Restore.resolve_target(db, RESTORE_DOMAIN, "RTargetLive", doc[:id])
        result.as(Facet::ServiceError).status.should eq 409
      end
    end

    it "returns 404 on a document with no mutations" do
      with_db do |db|
        result = Facet::Audit::Restore.resolve_target(db, RESTORE_DOMAIN, "RTargetNone", "01NOSUCHDOCUMENTID")
        result.as(Facet::ServiceError).status.should eq 404
      end
    end

    it "returns 422 when the only mutation is a delete with no preceding mutation" do
      with_db do |db|
        ensure_domain(db, RESTORE_DOMAIN)
        # Degenerate history: a delete mutation with no create before it.
        # Unreachable through the normal mutation flow; inserted directly so
        # the guard is exercised.
        doc_id = "deg_01DELETEONLYDOCID"
        db.exec(
          "INSERT INTO mutations (domain, doc_type, doc_id, idx, action, actioner_id, arguments, channel, cause_kind, cause_trace) VALUES ($1, $2, $3, 1, 'delete', 'system', '{}', 'internal', 'request', $3)",
          RESTORE_DOMAIN, "RTargetDeg", doc_id
        )

        result = Facet::Audit::Restore.resolve_target(db, RESTORE_DOMAIN, "RTargetDeg", doc_id)
        result.as(Facet::ServiceError).status.should eq 422
      end
    end
  end

  describe ".preflight" do
    it "denies live, tombstoned, and missing targets before history resolution without update permission" do
      with_db do |db|
        doctype = "RTargetClassDenied"
        live = restore_create_doc(db, doctype)
        tomb = restore_insert_doc(db, doctype, %({"name": "tomb", "count": 0}))
        restore_delete_doc(db, doctype, tomb[:id])
        auth = restore_role(db, "restore_no_update", %({"action": "read", "on": "audit.#{doctype}"}))

        [live[:id], tomb[:id], "01NOSUCHRESTORETARGET000"].each do |doc_id|
          error = Facet::Audit::Restore.preflight(db, RESTORE_DOMAIN, doctype, doc_id, auth).as(Facet::ServiceError)
          error.status.should eq 403
        end
      end
    end

    it "returns one non-disclosing 404 before history resolution for out-of-scope targets" do
      with_db do |db|
        doctype = "RTargetScopeDenied"
        scopes = %({"eng": {"where": {"department": "eng"}}})
        content = %({"name": "doc", "count": 0, "department": "sales"})
        live = restore_create_doc(db, doctype, content, scopes)
        tomb = restore_insert_doc(db, doctype, content)
        restore_delete_doc(db, doctype, tomb[:id])
        auth = restore_role(db, "restore_scoped_update",
          %({"action": "update", "on": "audit.#{doctype}", "scope": "$eng"}))

        errors = [live[:id], tomb[:id], "01NOSUCHRESTORETARGET001"].map do |doc_id|
          Facet::Audit::Restore.preflight(db, RESTORE_DOMAIN, doctype, doc_id, auth).as(Facet::ServiceError)
        end
        errors.map(&.status).uniq!.should eq [404]
        errors.map(&.message).uniq!.size.should eq 1

        still_tombstoned = db.query_one?(
          "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NOT NULL",
          RESTORE_DOMAIN, doctype, tomb[:id],
          as: Int32,
        )
        still_tombstoned.should_not be_nil
      end
    end
  end
end
