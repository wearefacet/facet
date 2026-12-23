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

  it "notifies mentions on any doctype and carries app origin for app-scoped writes", tags: "db" do
    # notifies a mention in any longtext field of any doctype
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

      # A Facet write: the `app_id` column is NULL (the queryable signal) and
      # no origin is staged.
      row = db.query_one(
        "SELECT app_id, data FROM notifications WHERE account_id = $1", alice,
        as: {String?, JSON::Any})
      row[0].should be_nil
      row[1]["origin"]?.should be_nil
    end

    # names the app on the origin when an app writes the mention
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_temp_doctype("mentionsapp") do |db, domain, doctype|
      ensure_domain(db, domain)
      ensure_domain(db, "iam")
      db.exec("TRUNCATE notifications")

      ticket_doctype = %({
        "doctype": "#{doctype}",
        "domain": "#{domain}",
        "fields": {"title": {"type": "string"}, "notes": {"type": "longtext"}}
      })
      Facet::Document::Create.call(db, "core", "DocType", ticket_doctype, Facet::RBAC::AuthContext.system)
        .should be_a(Facet::Document::Create::Result)

      app_id = "01JAPP#{Random.rand(100_000_000).to_s.rjust(7, '0')}"
      seed_app_doctypes(db)
      Facet::Document::Create.call(db, "app", "App",
        %({"name": "Intake", "slug": "intake", "grants": [{"target": "#{domain}.#{doctype}", "actions": [{"name": "read"}, {"name": "create"}, {"name": "update"}]}]}),
        Facet::RBAC::AuthContext.system, doc_id: app_id)
        .should be_a(Facet::Document::Create::Result)

      author = create_test_account(db, email: "app-author-#{unique_suffix}@example.com", display_name: "Intake Bot")
      alice = create_test_account(db, email: "app-alice-#{unique_suffix}@example.com", display_name: "Alice Chen")

      role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.admin").not_nil!
      role = Facet::RBAC::ActiveRole.from_projection_content(role_content)
      app_content = Facet::Mutation::Client.fetch_content(db, "app", "App", app_id)
      app_scope = Facet::RBAC::AppScope.from_content(app_id, app_content)
      auth = Facet::RBAC::AuthContext.app_scoped(
        author, role, Facet::RBAC::GrantResolver.resolve(app_scope, role), app_id)

      body = %({"title": "Stuck", "notes": "Please look [@Alice](urn:facet:iam.Account.#{alice})."})
      result = Facet::Document::Create.call(db, domain, doctype, body, auth)
      result.should be_a(Facet::Document::Create::Result)

      # The `app_id` column is the queryable signal (an app lists its own
      # notifications); `data.origin` carries the label for the chip.
      row = db.query_one(
        "SELECT app_id, data->'origin' FROM notifications WHERE account_id = $1", alice,
        as: {String?, JSON::Any})
      row[0].should eq(app_id)
      origin = row[1]
      origin["app_id"].as_s.should eq(app_id)
      origin["app_name"].as_s.should eq("Intake")

      # The list filter answers "this app's notifications" from the column.
      items, count, _more = Facet::Notification::List.list(db, alice, app_id: app_id)
      count.should eq(1)
      items[0].app_id.should eq(app_id)
      Facet::Notification::List.list(db, alice, app_id: "01JOTHERAPP00000000000000")[1].should eq(0)
    end
  end
end
