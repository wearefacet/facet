# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/iam/live_principal"

describe Facet::IAM::LivePrincipal, tags: "db" do
  it "admits anonymous fallback and rejects disabled, statusless or missing accounts" do
    # admits the anonymous fallback only for a roleless account
    with_db do |db|
      create_test_role(db, "anonymous", [] of NamedTuple(action: String, on: String), 10,
        connectivity: [] of String)

      roleless_id = create_test_account(db, email: "live-roleless@example.com",
        roles: [] of String, default_role: nil)
      roleless = Facet::IAM::LivePrincipal.session_context(
        db, roleless_id, Facet::IAM::ANONYMOUS_ROLE_ID)
      roleless.should_not be_nil
      roleless.not_nil!.principal.as(Facet::RBAC::Principal::Real).active_role.role_id.should eq("anonymous")

      # An account that holds a role cannot fall back to the anonymous role.
      holder_id = create_test_account(db, email: "live-holder@example.com",
        roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      Facet::IAM::LivePrincipal.session_context(
        db, holder_id, Facet::IAM::ANONYMOUS_ROLE_ID).should be_nil
      expect_raises(Facet::IAM::LivePrincipal::Invalid, /no longer assigned/) do
        Facet::IAM::LivePrincipal.session_context!(
          db, holder_id, Facet::IAM::ANONYMOUS_ROLE_ID)
      end
    end

    # rejects a disabled account and an account with no status
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_db do |db|
      disabled_id = create_test_account(db, email: "live-disabled@example.com",
        status: "disabled", roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      expect_raises(Facet::IAM::LivePrincipal::Invalid, /not active/) do
        Facet::IAM::LivePrincipal.live_account!(db, disabled_id)
      end
      Facet::IAM::LivePrincipal.session_context(
        db, disabled_id, "iam.Roles.editor").should be_nil

      missing_status_id = create_test_account(db, email: "live-no-status@example.com",
        roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")
      db.exec("UPDATE projections SET content = content - 'status' " \
              "WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1", missing_status_id)
      expect_raises(Facet::IAM::LivePrincipal::Invalid, /not active/) do
        Facet::IAM::LivePrincipal.live_account!(db, missing_status_id)
      end
      Facet::IAM::LivePrincipal.session_context(
        db, missing_status_id, "iam.Roles.editor").should be_nil
    end

    # rejects a missing account
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_db do |db|
      expect_raises(Facet::IAM::LivePrincipal::Invalid, /no longer exists/) do
        Facet::IAM::LivePrincipal.live_account!(db, "account_missing")
      end
      Facet::IAM::LivePrincipal.session_context(
        db, "account_missing", "iam.Roles.editor").should be_nil
    end
  end
end
