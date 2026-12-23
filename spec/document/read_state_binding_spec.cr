# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/rbac"
require "../../src/mutation/client"
require "../../src/document"
require "../support/rbac_helper"

private def read_state_binding_scoped_ctx : Facet::RBAC::AuthContext
  role = rbac_role([rbac_perm("read", "crm.Project", ["$mine"])], "read_state_scoped")
  Facet::RBAC::AuthContext.authenticated("alice", role)
end

private def read_state_binding_unscoped_ctx : Facet::RBAC::AuthContext
  role = rbac_role([rbac_perm("read", "crm.Project")], "read_state_unscoped")
  Facet::RBAC::AuthContext.authenticated("alice", role)
end

describe "Read state binding", tags: "db" do
  before_each do
    with_db do |db|
      ensure_domain(db, "crm")
      create_rbac_project_doctype(db)
    end
  end

  it "binds EnforcerSupport and ReadEnforcer authorization to the projection state" do
    # binds EnforcerSupport.row_authorized? to the projection state
    with_db do |db|
      doc_id = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "alice"})
      state = Facet::Mutation::Client.fetch_projection(db, "crm", "Project", doc_id).state
      scoped = read_state_binding_scoped_ctx
      unscoped = read_state_binding_unscoped_ctx

      Facet::RBAC::EnforcerSupport.row_authorized?(db, "read", "crm", "Project", doc_id, scoped, expected_state: state).should be_true
      Facet::RBAC::EnforcerSupport.row_authorized?(db, "read", "crm", "Project", doc_id, scoped, expected_state: "stale-state").should be_false

      Facet::RBAC::EnforcerSupport.row_authorized?(db, "read", "crm", "Project", doc_id, unscoped, expected_state: state).should be_true
      Facet::RBAC::EnforcerSupport.row_authorized?(db, "read", "crm", "Project", doc_id, unscoped, expected_state: "stale-state").should be_false
    end

    # binds ReadEnforcer.authorized? to the projection state
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_db do |db|
      ensure_domain(db, "crm")
      create_rbac_project_doctype(db)
    end
    with_db do |db|
      doc_id = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "alice"})
      state = Facet::Mutation::Client.fetch_projection(db, "crm", "Project", doc_id).state
      scoped = read_state_binding_scoped_ctx

      Facet::RBAC::ReadEnforcer.authorized?(db, "crm", "Project", doc_id, scoped, expected_state: state).should be_true
      Facet::RBAC::ReadEnforcer.authorized?(db, "crm", "Project", doc_id, scoped, expected_state: "stale-state").should be_false
    end
  end
end
