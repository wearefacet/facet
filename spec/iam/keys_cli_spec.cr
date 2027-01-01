# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"

# `facet keys:create <email> --role <role>` — the CLI surface for minting a
# user-owned API key without the browser flow. The command must apply the
# same service rules as `POST /Api/iam/keys` (role assigned, role live, `api`
# connectivity, name and expiry), print the key exactly once, and stamp the
# audit event with `Source=cli`.

# Captures what the command `puts` — fd-level, so it sees the raw writes.

# A role whose connectivity excludes the `api` channel — the sad path the
# seed roles never hit (admin carries every channel, editor/viewer carry
# `api`).
private def create_browser_only_role(db) : Nil
  content = {
    "name"         => "browser_only",
    "level"        => 20,
    "description"  => "Browser-only access.",
    "visible_tags" => ["default"],
    "connectivity" => ["webhook", "assistant"],
    "permissions"  => [{action: "read", on: "*.*"}],
  }.to_json
  Facet::Mutation::Client.create(db, "iam", "Roles", doc_id: "iam.Roles.browser_only",
    content: content, actioner_id: "system")
end

# Re-establishes the group `before_each` contract between inlined scenarios.
private def reset_keys_cli_scenario! : Nil
  reset_spec_state
  with_db do |db|
    %w[core.DocType core.Domain iam.Account].each do |dir|
      domain, doctype = dir.split(".", 2)
      Facet::Doctype::Seed.ensure_doctype(db, domain, doctype)
    end
    ensure_seed_roles_with_dependencies(db)
    Facet::Doctype::DefinitionStore.cache.clear
  end
end

describe Facet::IAM::KeysCLI, tags: "db" do
  before_each do
    # The global per-test TRUNCATE wipes the seeded core doctypes; the CLI
    # resolves accounts and roles through the projection pipeline.
    with_db do |db|
      %w[core.DocType core.Domain iam.Account].each do |dir|
        domain, doctype = dir.split(".", 2)
        Facet::Doctype::Seed.ensure_doctype(db, domain, doctype)
      end
      ensure_seed_roles_with_dependencies(db)
      Facet::Doctype::DefinitionStore.cache.clear
    end
  end

  describe ".create_key" do
    it "issues keys with role, JSON and expiry options and prints the key once" do
      # issues a key for a bare role name and prints it once
      with_db do |db|
        account_id = create_test_account(db, email: "mint@example.com", roles: ["iam.Roles.editor"],
          default_role: "iam.Roles.editor")

        code = 0
        output = capture_stdout do
          code = Facet::IAM::KeysCLI.create_key(["mint@example.com", "--role", "editor"])
        end
        code.should eq(0)

        raw_key = output.split("\n")[0]
        raw_key.should start_with("fct_")

        # The row exists, is pinned to the account and the qualified role,
        # and verifies through the standard bearer-token path.
        row = db.query_one(
          "SELECT id, account_id, role_id, name, revoked_at FROM api_keys WHERE secret_hash = $1",
          Facet::Util::ScriptHelpers.sha256(raw_key),
          as: {String, String, String, String, Time?}
        )
        row[1].should eq(account_id)
        row[2].should eq("iam.Roles.editor")
        row[3].should eq("facet-cli")
        row[4].should be_nil

        verified = Facet::IAM::ApiKey.verify(db, raw_key)
        verified.should_not be_nil
        verified.not_nil!.account_id.should eq(account_id)

        # The audit trail names the account and the CLI stamp.
        login_events(db).should contain("api_key_created")
        detail = db.query_one(
          "SELECT content->>'details' FROM projections WHERE domain = 'iam' AND doc_type = 'LoginEvent' " \
          "AND content->>'event' = 'api_key_created' AND deleted_at IS NULL ORDER BY id DESC LIMIT 1",
          as: String?
        )
        detail.to_s.should contain("Source=cli")
        output.should contain("This key is shown once.")
      end

      reset_keys_cli_scenario!

      # accepts a qualified role id
      with_db do |db|
        create_test_account(db, email: "qualified@example.com", roles: ["iam.Roles.viewer"],
          default_role: "iam.Roles.viewer")

        code = 0
        silence_stdout do
          code = Facet::IAM::KeysCLI.create_key(["qualified@example.com", "--role", "iam.Roles.viewer"])
        end
        code.should eq(0)

        role_id = db.query_one(
          "SELECT role_id FROM api_keys ORDER BY created_at DESC LIMIT 1",
          as: String
        )
        role_id.should eq("iam.Roles.viewer")
      end

      reset_keys_cli_scenario!

      # prints one JSON object with --json and nothing else
      with_db do |db|
        create_test_account(db, email: "json@example.com", roles: ["iam.Roles.editor"],
          default_role: "iam.Roles.editor")

        payload = JSON.parse(capture_stdout do
          Facet::IAM::KeysCLI.create_key(["json@example.com", "--role", "editor", "--json"])
        end)
        payload["key"].as_s.should start_with("fct_")
        payload["role"].as_s.should eq("iam.Roles.editor")
        payload["display_prefix"].as_s.should eq(payload["key"].as_s[0, 10])
        payload["id"].as_s.should_not be_empty
        payload["expires_at"].raw.should be_nil
      end

      reset_keys_cli_scenario!

      # honours --expires Nd and --expires ISO-8601
      with_db do |db|
        create_test_account(db, email: "expiry@example.com", roles: ["iam.Roles.editor"],
          default_role: "iam.Roles.editor")

        silence_stdout do
          Facet::IAM::KeysCLI.create_key(["expiry@example.com", "--role", "editor", "--expires", "30d"]).should eq(0)
        end
        stored = db.query_one(
          "SELECT expires_at FROM api_keys ORDER BY created_at DESC LIMIT 1",
          as: Time?
        )
        stored.should_not be_nil
        (stored.not_nil! - Time.utc).should be_close(30.days, 1.minute)

        silence_stdout do
          Facet::IAM::KeysCLI.create_key(["expiry@example.com", "--role", "editor",
                                          "--expires", "2030-01-01T00:00:00Z"]).should eq(0)
        end
        stored = db.query_one(
          "SELECT expires_at FROM api_keys ORDER BY created_at DESC LIMIT 1",
          as: Time?
        )
        stored.not_nil!.year.should eq(2030)
      end
    end

    it "refuses invalid accounts, roles, connectivity and options" do
      # refuses an unknown email
      with_db do |_db|
        code = 0
        silence_stdout do
          code = Facet::IAM::KeysCLI.create_key(["nobody@example.com", "--role", "editor"])
        end
        code.should eq(1)
      end

      reset_keys_cli_scenario!

      # refuses an inactive account
      with_db do |db|
        account_id = create_test_account(db, email: "paused@example.com", status: "pending",
          roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")

        code = 0
        silence_stdout do
          code = Facet::IAM::KeysCLI.create_key(["paused@example.com", "--role", "editor"])
        end
        code.should eq(1)

        count = db.query_one("SELECT count(*) FROM api_keys WHERE account_id = $1", account_id, as: Int64)
        count.should eq(0)
      end

      reset_keys_cli_scenario!

      # refuses an unknown role
      with_db do |db|
        account_id = create_test_account(db, email: "norole@example.com")

        code = 0
        silence_stdout do
          code = Facet::IAM::KeysCLI.create_key(["norole@example.com", "--role", "nosuchrole"])
        end
        code.should eq(1)

        count = db.query_one("SELECT count(*) FROM api_keys WHERE account_id = $1", account_id, as: Int64)
        count.should eq(0)
      end

      reset_keys_cli_scenario!

      # refuses a role the account does not hold, with the route's message
      with_db do |db|
        create_test_account(db, email: "holder@example.com", roles: ["iam.Roles.viewer"],
          default_role: "iam.Roles.viewer")

        code = 0
        message = capture_stdout do
          code = Facet::IAM::KeysCLI.create_key(["holder@example.com", "--role", "editor"])
        end
        code.should eq(1)
        message.should contain("is not assigned to this account")
      end

      reset_keys_cli_scenario!

      # refuses a role whose connectivity excludes api, with the route's message
      with_db do |db|
        create_browser_only_role(db)
        create_test_account(db, email: "browser@example.com", roles: ["iam.Roles.browser_only"],
          default_role: "iam.Roles.browser_only")

        code = 0
        message = capture_stdout do
          code = Facet::IAM::KeysCLI.create_key(["browser@example.com", "--role", "browser_only"])
        end
        code.should eq(1)
        message.should contain("excludes the 'api' channel")
      end

      reset_keys_cli_scenario!

      # refuses a bad name and a past expiry
      with_db do |db|
        account_id = create_test_account(db, email: "named@example.com")

        silence_stdout do
          Facet::IAM::KeysCLI.create_key(["named@example.com", "--role", "admin", "--name", ""]).should eq(1)
          Facet::IAM::KeysCLI.create_key(["named@example.com", "--role", "admin", "--expires", "2020-01-01T00:00:00Z"]).should eq(1)
          Facet::IAM::KeysCLI.create_key(["named@example.com", "--role", "admin", "--expires", "nonsense"]).should eq(1)
        end

        count = db.query_one("SELECT count(*) FROM api_keys WHERE account_id = $1", account_id, as: Int64)
        count.should eq(0)
      end

      reset_keys_cli_scenario!

      # requires --role
      with_db do |db|
        create_test_account(db, email: "noarg@example.com")

        code = 0
        silence_stdout do
          code = Facet::IAM::KeysCLI.create_key(["noarg@example.com"])
        end
        code.should eq(1)
      end
    end

    it "refuses a service account and names the operator key route" do
      with_db do |db|
        service_id = create_service_account(db, "svc-cli@example.com")

        code = 0
        output = capture_stdout do
          code = Facet::IAM::KeysCLI.create_key(["svc-cli@example.com", "--role", "admin"])
        end
        code.should eq(1)
        output.should contain("operator-managed")
        output.should contain("POST /Api/iam/accounts/:id/keys")

        count = db.query_one("SELECT count(*) FROM api_keys WHERE account_id = $1", service_id, as: Int64)
        count.should eq(0)
      end
    end
  end
end
