# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "json"
require "../spec_helper"
require "../../src/document"
require "../../src/notifications"
require "../../src/iam/helpers"

# The engine-agnostic mention producer (`src/document/mention.cr`) on a
# doctype that is not `core.Comment`: any doctype with a longtext field
# notifies the accounts named by an `urn:facet:iam.Account.<id>` URN.
describe "Document::Mention" do
  it "scans the account URNs of a body in link and bare form" do
    text = "Ping [A](urn:facet:iam.Account.alice@example.com) and urn:facet:iam.Account.bob@example.com."
    Facet::Document::Mention.mentioned_accounts(text).should eq(
      ["alice@example.com", "bob@example.com"],
    )
  end

  it "notifies a mention in any longtext field of any doctype" do
    with_temp_doctype("mentions") do |db, domain, doctype|
      ensure_domain(db, domain)
      ensure_domain(db, "iam")
      db.exec("TRUNCATE notifications")

      ticket_doctype = %({
        "doctype": "#{doctype}",
        "domain": "#{domain}",
        "fields": {
          "title": {"type": "string"},
          "notes": {"type": "longtext"},
          "summary": {"type": "string"}
        }
      })
      Facet::Document::Create.call(db, "core", "DocType", ticket_doctype, Facet::RBAC::AuthContext.system)
        .should be_a(Facet::Document::Create::Result)

      author = create_test_account(db, email: "author-#{unique_suffix}@example.com", display_name: "Ada Lovelace")
      alice = create_test_account(db, email: "alice-#{unique_suffix}@example.com", display_name: "Alice Chen")

      role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.admin").not_nil!
      auth = Facet::RBAC::AuthContext.authenticated(
        author, Facet::RBAC::ActiveRole.from_projection_content(role_content))

      body = %({"title": "Stuck", "notes": "Please look [@Alice](urn:facet:iam.Account.#{alice})."})
      result = Facet::Document::Create.call(db, domain, doctype, body, auth)
      result.should be_a(Facet::Document::Create::Result)

      titles = db.query_all(
        "SELECT title FROM notifications WHERE account_id = $1", alice, as: String)
      titles.size.should eq(1)
      titles[0].should eq("Ada Lovelace mentioned you on Stuck")
    end
  end
end
