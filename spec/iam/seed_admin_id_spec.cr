# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"

# UI-PAPERCUT-01: `facet seed:admin` and `facet accounts:create` must report
# the same id shape for an `iam.Account`. The document pipeline derives the id
# from the lowercased email (`Document::Create.resolve_account_id`); the seed
# path must derive it the same way instead of minting a ULID.
describe "Facet::IAM::Seed admin id", tags: "db" do
  before_each do
    # The global per-test TRUNCATE wipes the seeded core doctypes. Re-ensure
    # the definitions the seed and the pipeline read (idempotent, ~10 ms).
    with_db do |db|
      %w[core.DocType core.Domain iam.Account].each do |dir|
        domain, doctype = dir.split(".", 2)
        Facet::Doctype::Seed.ensure_doctype(db, domain, doctype)
      end
      ensure_seed_roles_with_dependencies(db)
      Facet::Doctype::DefinitionStore.cache.clear
    end
  end

  it "uses the lowercased email as the account id" do
    with_db do |db|
      admin = Facet::IAM::Seed.seed_admin(db, "Bootstrap@Example.COM").not_nil!

      admin.id.should eq("bootstrap@example.com")

      # The projection row carries the id, and the stored email takes the
      # same form — the id and the content agree, like the pipeline path.
      content = db.query_one(
        "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'Account' AND id = $1 AND deleted_at IS NULL",
        admin.id,
        as: JSON::Any
      )
      content["email"].as_s.should eq("bootstrap@example.com")

      # The password slot is keyed on the document id.
      Facet::Secrets.verify(db, "iam.Account.#{admin.id}", "password", admin.password).should be_true
    end
  end

  it "derives the same id as the document pipeline" do
    with_db do |db|
      seeded = Facet::IAM::Seed.seed_admin(db, "bootstrap@example.com").not_nil!

      # The pipeline path (`accounts:create`, REST, UI) resolves the same
      # id, so a second create for the email answers 409 instead of
      # minting a second account.
      duplicate = Facet::Document::Create.call(
        db, "iam", "Account",
        %({"email": "BOOTSTRAP@example.com", "name": "Duplicate"}),
        Facet::RBAC::AuthContext.system,
      )
      err = expect_create_error(duplicate, status: 409)
      err.message.should contain(seeded.id)
    end
  end
end
