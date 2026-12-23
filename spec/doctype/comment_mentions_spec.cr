# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "json"
require "../spec_helper"
require "../../src/doctype/seed"
require "../../src/document"
require "../../src/notifications"
require "../../src/iam/helpers"

# The `comment_mention` producer (`src/document/mention.cr`).
#
# Mentions are engine-agnostic: `Document::Mention` scans every longtext
# field of any doctype on create and update and notifies the accounts named
# by an `urn:facet:iam.Account.<id>` URN. The `core.Comment` hook no longer
# carries the scan; these examples drive the generic `core.Comment` doctype
# through `Document::Create` / `Document::Update` with an authenticated actor
# context and assert on real `notifications` rows.

# The author's account grant reaches the host label read on a comment about
# an `iam.Account`. The mention producer reads no cross-domain label itself:
# the actor label is a same-`iam` projection read and the host label is the
# mutated document's own content.
private def upsert_account_grant(db) : Nil
  upsert_grant(db, "iam", "core", %([{"doctype": "Account", "tags": ["default"]}]))
end

private def mention_actor_ctx(db, account_id : String) : Facet::RBAC::AuthContext
  role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.admin").not_nil!
  active_role = Facet::RBAC::ActiveRole.from_projection_content(role_content)
  Facet::RBAC::AuthContext.authenticated(account_id, active_role)
end

private def create_mention_comment(db, auth, target : String, body : String) : Facet::Document::Create::Result
  result = Facet::Document::Create.call(
    db, "core", "Comment",
    %({"target": #{target.to_json}, "body": #{body.to_json}}),
    auth, allow_system_writes: true, skip_authorization: true)
  result.should be_a(Facet::Document::Create::Result)
  result.as(Facet::Document::Create::Result)
end

private def update_mention_comment(db, auth, comment_id : String, body : String) : Nil
  result = Facet::Document::Update.call(
    db, "core", "Comment", comment_id, %({"body": #{body.to_json}}), auth, skip_authorization: true)
  result.should be_a(Facet::Document::Update::Result)
end

# One tuple per notification, oldest first:
# {account_id, kind, icon, title, domain, doc_type, doc_id}.
private def mention_notification_rows(db) : Array(Tuple(String, String, String?, String, String, String, String))
  db.query_all(
    "SELECT account_id, kind, icon, title, domain, doc_type, doc_id " \
    "FROM notifications ORDER BY created_at, id",
  ) do |rs|
    {
      rs.read(String), rs.read(String), rs.read(String?), rs.read(String),
      rs.read(String), rs.read(String), rs.read(String),
    }
  end
end

private def mention_rows_for(rows, account_id : String)
  rows.select { |row| row[0] == account_id }
end

describe "core.Comment mention notifications", tags: "db" do
  before_each do
    with_db do |db|
      # `notifications` is not in the global truncation list.
      db.exec("TRUNCATE notifications")
      ensure_domain(db, "core")
      ensure_domain(db, "iam")
      Facet::Doctype::Seed.ensure_doctype(db, "core", "Comment")
    end
  end

  it "notifies mentioned accounts, dedupes, skips author and system, and tracks net-new mentions on update" do
    with_db do |db|
      upsert_account_grant(db)
      author = create_test_account(db, email: "author-#{unique_suffix}@example.com", display_name: "Ada Lovelace")
      alice = create_test_account(db, email: "alice-#{unique_suffix}@example.com", display_name: "Alice Chen")
      bob = create_test_account(db, email: "bob-#{unique_suffix}@example.com", display_name: "Bob Ferris")
      host = create_test_account(db, email: "host-#{unique_suffix}@example.com", display_name: "Host Record")

      create_mention_comment(
        db, mention_actor_ctx(db, author), "iam.Account.#{host}",
        "Ping [Alice](urn:facet:iam.Account.#{alice}) and [Bob](urn:facet:iam.Account.#{bob}).",
      )

      rows = mention_notification_rows(db)
      rows.size.should eq(2)

      alice_rows = mention_rows_for(rows, alice)
      alice_rows.size.should eq(1)
      alice_rows[0][1].should eq("comment_mention")
      alice_rows[0][2].should eq("at-sign")
      alice_rows[0][3].should eq("Ada Lovelace mentioned you")
      # The notification points at the comment, the document being mutated.
      alice_rows[0][4].should eq("core")
      alice_rows[0][5].should eq("Comment")

      bob_rows = mention_rows_for(rows, bob)
      bob_rows.size.should eq(1)
      bob_rows[0][3].should eq("Ada Lovelace mentioned you")

      # skips the author's own mention
      db.exec("TRUNCATE notifications")
      upsert_account_grant(db)
      author = create_test_account(db, email: "self-#{unique_suffix}@example.com", display_name: "Ada Lovelace")
      bob = create_test_account(db, email: "bob-#{unique_suffix}@example.com", display_name: "Bob Ferris")
      host = create_test_account(db, email: "host-#{unique_suffix}@example.com", display_name: "Host Record")

      create_mention_comment(
        db, mention_actor_ctx(db, author), "iam.Account.#{host}",
        "Note to [myself](urn:facet:iam.Account.#{author}) and [Bob](urn:facet:iam.Account.#{bob}).",
      )

      rows = mention_notification_rows(db)
      mention_rows_for(rows, author).size.should eq(0)
      mention_rows_for(rows, bob).size.should eq(1)

      # keeps the comment when a mention names an unknown account
      db.exec("TRUNCATE notifications")
      author = create_test_account(db, email: "ghost-#{unique_suffix}@example.com", display_name: "Ada Lovelace")
      host = create_test_account(db, email: "host-#{unique_suffix}@example.com", display_name: "Host Record")
      ghost = Facet::Util::ScriptHelpers.ulid

      result = create_mention_comment(
        db, mention_actor_ctx(db, author), "iam.Account.#{host}",
        "Ping [Ghost](urn:facet:iam.Account.#{ghost}).",
      )

      # The enqueue-time account check refused the send — the comment
      # persisted and no notification row exists.
      result.projection.id.should_not be_empty
      mention_notification_rows(db).size.should eq(0)

      # dedupes repeated mentions in one body (link and bare form)
      db.exec("TRUNCATE notifications")
      upsert_account_grant(db)
      author = create_test_account(db, email: "dup-#{unique_suffix}@example.com", display_name: "Ada Lovelace")
      alice = create_test_account(db, email: "alice-#{unique_suffix}@example.com", display_name: "Alice Chen")
      host = create_test_account(db, email: "host-#{unique_suffix}@example.com", display_name: "Host Record")

      create_mention_comment(
        db, mention_actor_ctx(db, author), "iam.Account.#{host}",
        "Twice [Alice](urn:facet:iam.Account.#{alice}) and again urn:facet:iam.Account.#{alice} bare.",
      )

      rows = mention_notification_rows(db)
      mention_rows_for(rows, alice).size.should eq(1)

      # degrades the title when the actor label is unreadable
      db.exec("TRUNCATE notifications")
      author = create_test_account(db, email: "degraded-#{unique_suffix}@example.com", display_name: "Ada Lovelace")
      alice = create_test_account(db, email: "alice-#{unique_suffix}@example.com", display_name: "Alice Chen")
      host = create_test_account(db, email: "host-#{unique_suffix}@example.com", display_name: "Host Record")

      create_mention_comment(
        db, mention_actor_ctx(db, author), "iam.Account.#{host}",
        "Ping [Alice](urn:facet:iam.Account.#{alice}).",
      )

      rows = mention_notification_rows(db)
      rows.size.should eq(1)
      rows[0][0].should eq(alice)
      rows[0][3].should eq("Ada Lovelace mentioned you")

      # notifies nothing for a system-context create
      db.exec("TRUNCATE notifications")
      create_test_account(db, email: "author-#{unique_suffix}@example.com", display_name: "Ada Lovelace")
      alice = create_test_account(db, email: "alice-#{unique_suffix}@example.com", display_name: "Alice Chen")
      host = create_test_account(db, email: "host-#{unique_suffix}@example.com", display_name: "Host Record")

      result = Facet::Document::Create.call(
        db, "core", "Comment",
        %({"target": "iam.Account.#{host}", "body": "Ping [Alice](urn:facet:iam.Account.#{alice})."}),
        Facet::RBAC::AuthContext.system, allow_system_writes: true, skip_authorization: true)
      result.should be_a(Facet::Document::Create::Result)

      mention_notification_rows(db).size.should eq(0)

      # notifies net-new mentions only on update
      db.exec("TRUNCATE notifications")
      upsert_account_grant(db)
      author = create_test_account(db, email: "editor-#{unique_suffix}@example.com", display_name: "Ada Lovelace")
      alice = create_test_account(db, email: "alice-#{unique_suffix}@example.com", display_name: "Alice Chen")
      bob = create_test_account(db, email: "bob-#{unique_suffix}@example.com", display_name: "Bob Ferris")
      host = create_test_account(db, email: "host-#{unique_suffix}@example.com", display_name: "Host Record")

      comment = create_mention_comment(
        db, mention_actor_ctx(db, author), "iam.Account.#{host}",
        "Ping [Alice](urn:facet:iam.Account.#{alice}).",
      )

      # Bob joins; Alice stays. Alice must not hear again — one row total.
      update_mention_comment(
        db, mention_actor_ctx(db, author), comment.projection.id,
        "Ping [Alice](urn:facet:iam.Account.#{alice}) and [Bob](urn:facet:iam.Account.#{bob}).",
      )

      rows = mention_notification_rows(db)
      mention_rows_for(rows, alice).size.should eq(1)
      mention_rows_for(rows, bob).size.should eq(1)

      # keeps a resubmitted body silent
      db.exec("TRUNCATE notifications")
      upsert_account_grant(db)
      author = create_test_account(db, email: "same-#{unique_suffix}@example.com", display_name: "Ada Lovelace")
      alice = create_test_account(db, email: "alice-#{unique_suffix}@example.com", display_name: "Alice Chen")
      host = create_test_account(db, email: "host-#{unique_suffix}@example.com", display_name: "Host Record")

      body = "Ping [Alice](urn:facet:iam.Account.#{alice})."
      comment = create_mention_comment(db, mention_actor_ctx(db, author), "iam.Account.#{host}", body)
      update_mention_comment(db, mention_actor_ctx(db, author), comment.projection.id, body)

      mention_rows_for(mention_notification_rows(db), alice).size.should eq(1)

      # re-notifies a mention removed and re-added
      db.exec("TRUNCATE notifications")
      upsert_account_grant(db)
      author = create_test_account(db, email: "readd-#{unique_suffix}@example.com", display_name: "Ada Lovelace")
      alice = create_test_account(db, email: "alice-#{unique_suffix}@example.com", display_name: "Alice Chen")
      host = create_test_account(db, email: "host-#{unique_suffix}@example.com", display_name: "Host Record")

      comment_id = create_mention_comment(
        db, mention_actor_ctx(db, author), "iam.Account.#{host}", "No mentions yet.",
      ).projection.id

      # Add — net-new, notifies.
      update_mention_comment(
        db, mention_actor_ctx(db, author), comment_id,
        "Ping [Alice](urn:facet:iam.Account.#{alice}).",
      )
      mention_rows_for(mention_notification_rows(db), alice).size.should eq(1)

      # Remove — no notification.
      update_mention_comment(db, mention_actor_ctx(db, author), comment_id, "Mention removed.")
      mention_rows_for(mention_notification_rows(db), alice).size.should eq(1)

      # Re-add — net-new again against the mention-free old body.
      update_mention_comment(
        db, mention_actor_ctx(db, author), comment_id,
        "Back: [Alice](urn:facet:iam.Account.#{alice}).",
      )
      mention_rows_for(mention_notification_rows(db), alice).size.should eq(2)

      # notifies a mention whose account id is the account's email
      db.exec("TRUNCATE notifications")
      upsert_account_grant(db)
      author = create_test_account(db, email: "author-#{unique_suffix}@example.com", display_name: "Ada Lovelace")
      jean = create_test_account(
        db, email: "jean-#{unique_suffix}@amplitude-solutions.com",
        display_name: "Jean Emmanuel Wattier",
        doc_id: "jean-#{unique_suffix}@amplitude-solutions.com",
      )
      host = create_test_account(db, email: "host-#{unique_suffix}@example.com", display_name: "Host Record")

      # Link form (what the composer inserts) and bare form closed by a
      # sentence period — the trailing dot is prose, not the id.
      create_mention_comment(
        db, mention_actor_ctx(db, author), "iam.Account.#{host}",
        "Hey [@Jean](urn:facet:iam.Account.#{jean}) and again urn:facet:iam.Account.#{jean}.",
      )

      rows = mention_rows_for(mention_notification_rows(db), jean)
      rows.size.should eq(1)
      rows[0][1].should eq("comment_mention")
      rows[0][3].should eq("Ada Lovelace mentioned you")
    end
  end
end
