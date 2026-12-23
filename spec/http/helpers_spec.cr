# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/http/server"
require "../../src/http/helpers"
require "../support/http_helper"

HTTPTest.init

# A server-shaped connection-closure error (SQLSTATE 57P01,
# `admin_shutdown`) with no constraint fields, built from the wire fields
# the server sends. Terminating a live backend to produce the error is a
# kernel race — the socket can close before the client reads the error
# frame, and the pool then answers `DB::PoolRetryAttemptsExceeded` — so
# the classification specs build the error directly.
private def admin_shutdown_error : PQ::PQError
  PQ::PQError.new([
    PQ::Frame::ErrorResponse::Field.new(:severity, "FATAL", 'S'.ord.to_u8),
    PQ::Frame::ErrorResponse::Field.new(:code, "57P01", 'C'.ord.to_u8),
    PQ::Frame::ErrorResponse::Field.new(:message, "terminating connection due to administrator command", 'M'.ord.to_u8),
  ])
end

# A real `DB::ConnectionLost` — the class the driver raises when a pooled
# connection dies mid-statement (the server restarted under the request).
# It wraps the socket `IO::Error` and carries no SQLSTATE. Built on a
# throwaway standalone connection so the singleton spec pool is untouched:
# the constructor closes the connection it wraps, and the pool discards a
# closed resource on release.
private def lost_connection_error : DB::ConnectionLost
  raised = nil
  db = db_open
  begin
    db.using_connection do |conn|
      raised = DB::ConnectionLost.new(conn, cause: IO::EOFError.new("connection lost"))
    end
  ensure
    db.close
  end
  raised.not_nil!
end

describe Facet::HTTP::Helpers do
  describe ".json_error" do
    it "returns a JSON string with error message" do
      json = Facet::HTTP::Helpers.json_error(422, "Bad request")
      parsed = JSON.parse(json)
      parsed["error"].as_s.should eq("Bad request")
    end

    it "includes details when provided" do
      details = [
        Facet::ValidationError.new(message: "field x is required", field: "x", code: "required"),
        Facet::ValidationError.new(message: "field y is invalid", field: "y", code: "invalid_type"),
      ]
      json = Facet::HTTP::Helpers.json_error(422, "Bad request", details)
      parsed = JSON.parse(json)
      parsed["error"].as_s.should eq("Bad request")
      parsed["details"].as_a.size.should eq(2)
      parsed["details"].as_a[0]["message"].as_s.should eq("field x is required")
      parsed["details"].as_a[0]["field"].as_s.should eq("x")
      parsed["details"].as_a[0]["code"].as_s.should eq("required")
      parsed["details"].as_a[1]["message"].as_s.should eq("field y is invalid")
    end

    it "omits details when the array is empty" do
      json = Facet::HTTP::Helpers.json_error(404, "Not found", [] of Facet::ValidationError)
      parsed = JSON.parse(json)
      parsed["error"].as_s.should eq("Not found")
      parsed["details"]?.should be_nil
    end

    it "omits details when nil" do
      json = Facet::HTTP::Helpers.json_error(404, "Not found")
      parsed = JSON.parse(json)
      parsed["details"]?.should be_nil
    end

    it "serializes params next to field, message, and code when stamped" do
      details = [
        Facet::ValidationError.new(
          message: "has invalid enum value 'archived' (allowed: active, inactive)",
          field: "status",
          code: "invalid_format",
          params: {"value" => "archived", "allowed" => "active, inactive", "format" => "one of: active, inactive"},
        ),
      ]
      json = Facet::HTTP::Helpers.json_error(422, "Document validation failed", details)
      parsed = JSON.parse(json)
      detail = parsed["details"].as_a[0]
      detail["params"]["value"].as_s.should eq("archived")
      detail["params"]["allowed"].as_s.should eq("active, inactive")
      detail["params"]["format"].as_s.should eq("one of: active, inactive")
      detail["message"].as_s.should eq("has invalid enum value 'archived' (allowed: active, inactive)")
    end

    it "omits params when not stamped" do
      details = [
        Facet::ValidationError.new(message: "is missing", field: "subject", code: "required"),
      ]
      json = Facet::HTTP::Helpers.json_error(422, "Document validation failed", details)
      parsed = JSON.parse(json)
      detail = parsed["details"].as_a[0]
      detail["params"]?.should be_nil
      detail["code"].as_s.should eq("required")
    end
  end

  describe ".canonical_doc_id", tags: "db" do
    it "returns a bare id without checking out a primary connection" do
      cluster = Facet::Database::ClusterConfig.new(
        databases: [
          Facet::Database::ClusterDatabase.new(
            name: "spec_main",
            url: ENV.fetch("DATABASE_URL"),
            resources: ["*"],
            initial_pool_size: 1,
            max_pool_size: 1,
            checkout_timeout_s: 0.05,
          ),
        ],
      )
      Facet::Database.init(cluster)
      primary = nil
      Facet::Database.each_pool do |_database, role, pool|
        primary = pool if role == "rw"
      end
      held = primary.as(DB::Database).checkout
      begin
        raw_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
        Facet::HTTP::Helpers.canonical_doc_id("crm", "Contact", raw_id).should eq(raw_id)
      ensure
        held.release
        init_suite_database_pool
      end
    end
  end

  describe ".lock_chain", tags: "db" do
    it "uses the stored parent id and locks the parent and child" do
      with_temp_doctype("hr") do |db, domain, parent_dt|
        child_dt = "C#{unique_suffix(8)}"
        ensure_domain(db, domain)

        parent_defn_json = %({
          "doctype": "#{parent_dt}",
          "domain": "#{domain}",
          "schema_version": 1,
          "aggregate_root": true,
          "search": "{{ display_name }}",
          "fields": {
            "name": { "type": "string", "required": true }
          }
        })
        parent_result = Facet::Document::Create.call(db, "core", "DocType", parent_defn_json, Facet::RBAC::AuthContext.system)
        expect_create_success(parent_result)

        child_defn_json = %({
          "doctype": "#{child_dt}",
          "domain": "#{domain}",
          "schema_version": 1,
          "aggregate_root": false,
          "member_of": "#{parent_dt}",
          "fields": {
            "label": { "type": "string", "required": true }
          }
        })
        child_result = Facet::Document::Create.call(db, "core", "DocType", child_defn_json, Facet::RBAC::AuthContext.system)
        expect_create_success(child_result)

        parent1 = Facet::Document::Create.call(db, domain, parent_dt, %({"name": "parent-one"}), Facet::RBAC::AuthContext.system)
        parent1_id = expect_create_success(parent1).projection.id
        parent2 = Facet::Document::Create.call(db, domain, parent_dt, %({"name": "parent-two"}), Facet::RBAC::AuthContext.system)
        parent2_id = expect_create_success(parent2).projection.id
        child = Facet::Document::Create.call(
          db, domain, child_dt, %({"label": "child"}), Facet::RBAC::AuthContext.system,
          meta_overrides: {"parent_id" => JSON::Any.new(parent1_id)},
        )
        child_id = expect_create_success(child).projection.id

        probe_db = db_open
        begin
          Facet::Database.with_transaction do |txn|
            locked = Facet::Document::RowAccess.lock_chain(txn, domain, child_dt, child_id)
            locked.should be_a(Facet::Document::RowAccess::Chain)
            chain = locked.as(Facet::Document::RowAccess::Chain)
            chain.ancestors.map(&.id).should eq([parent1_id])
            chain.target.try(&.id).should eq(child_id)

            expect_raises(PQ::PQError) do
              probe_db.exec("SELECT id FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 FOR UPDATE NOWAIT", domain, parent_dt, parent1_id)
            end
            expect_raises(PQ::PQError) do
              probe_db.exec("SELECT id FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 FOR UPDATE NOWAIT", domain, child_dt, child_id)
            end
            probe_db.exec("SELECT id FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 FOR UPDATE NOWAIT", domain, parent_dt, parent2_id)
          end
        ensure
          probe_db.close
        end
      end
    end
  end

  describe ".mutation_write_conflict?" do
    # Inserts one `create` mutation row. `idx` rides the statement, but the
    # BEFORE trigger recomputes it unless `harness.explicit_mutation_idx` is
    # set — so the caller controls whether the supplied idx is honored.
    insert_row = <<-SQL
      INSERT INTO mutations (
        domain, doc_type, id, doc_id, action, actioner_id, arguments,
        channel, cause_kind, cause_trace, idx
      )
      VALUES ('spec', 'IdxConflict', $1, $2, 'create', 'spec', '{}',
              'internal', 'request', $1, 1)
    SQL

    it "is true for a real 23505 on idx_mutations_doc_id_idx", tags: "db" do
      doc_id = "spec.idxconflict.#{unique_suffix(8)}"
      raised = nil
      with_db do |db|
        begin
          # Row 1 lands via the normal trigger path (MAX(idx) is NULL → 1).
          db.exec(insert_row, Facet::Util::ScriptHelpers.ulid, doc_id)

          # Pin idx = 1 for row 2 (the same slot row 1 took). The unique
          # index rejects it at once — the committed row 1 conflicts. This
          # is the same violation the concurrent-create race produces.
          db.exec("SELECT set_config('harness.explicit_mutation_idx', '1', false)")
          db.exec(insert_row, Facet::Util::ScriptHelpers.ulid, doc_id)
        rescue ex : PQ::PQError
          raised = ex
        ensure
          # The GUC is session-scoped on a pooled connection — always clear it.
          db.exec("SELECT set_config('harness.explicit_mutation_idx', '', false)")
        end
      end

      ex = raised.not_nil!
      Facet::Util::PgError.sqlstate(ex).should eq("23505")
      Facet::Util::PgError.constraint_name(ex).should eq("idx_mutations_doc_id_idx")
      Facet::HTTP::Helpers.mutation_write_conflict?(ex).should be_true
    end

    it "is false for a 23505 on a different constraint", tags: "db" do
      fixed_id = Facet::Util::ScriptHelpers.ulid
      doc_id = "spec.pkeyconflict.#{unique_suffix(8)}"
      raised = nil
      with_db do |db|
        begin
          db.exec(insert_row, fixed_id, doc_id)
          # Same mutation id → PRIMARY KEY (domain, doc_type, id) violation.
          db.exec(insert_row, fixed_id, doc_id)
        rescue ex : PQ::PQError
          raised = ex
        end
      end

      ex = raised.not_nil!
      Facet::Util::PgError.sqlstate(ex).should eq("23505")
      Facet::Util::PgError.constraint_name(ex).should_not eq("idx_mutations_doc_id_idx")
      Facet::HTTP::Helpers.mutation_write_conflict?(ex).should be_false
    end

    it "is false for a non-database error" do
      Facet::HTTP::Helpers.mutation_write_conflict?(ArgumentError.new("nope")).should be_false
    end

    # F09-N3: a connection-closure error (the database going away under an
    # in-flight request) carries no server verdict, so it can never be the
    # concurrent-write race — the 503 dependency branch answers it.
    it "is false for a connection-closure error (57P01 admin shutdown)" do
      ex = admin_shutdown_error
      Facet::Util::PgError.sqlstate(ex).should eq("57P01")
      Facet::HTTP::Helpers.mutation_write_conflict?(ex).should be_false
    end
  end

  describe ".connection_closed_sqlstate?" do
    it "is true for the connection-exception class (08) and admin shutdown (57P01)" do
      Facet::HTTP::Helpers.connection_closed_sqlstate?("08000").should be_true
      Facet::HTTP::Helpers.connection_closed_sqlstate?("08006").should be_true
      Facet::HTTP::Helpers.connection_closed_sqlstate?("57P01").should be_true
    end

    it "is false for other sqlstates and for nil" do
      Facet::HTTP::Helpers.connection_closed_sqlstate?("23505").should be_false
      Facet::HTTP::Helpers.connection_closed_sqlstate?("57014").should be_false
      Facet::HTTP::Helpers.connection_closed_sqlstate?(nil).should be_false
    end
  end

  describe ".dependency_unavailable?" do
    # F09-N3: a server-reported connection closure names the dependency,
    # whatever the request was doing.
    it "maps a connection-closure server error (57P01) to postgresql" do
      Facet::HTTP::Helpers.dependency_unavailable?(admin_shutdown_error).should eq("postgresql")
    end

    it "maps a refused PostgreSQL pool to postgresql" do
      Facet::HTTP::Helpers.dependency_unavailable?(DB::ConnectionRefused.new("pool refused")).should eq("postgresql")
    end

    it "maps pool retry exhaustion to postgresql" do
      Facet::HTTP::Helpers.dependency_unavailable?(DB::PoolRetryAttemptsExceeded.new).should eq("postgresql")
    end

    # F09-N4: a pooled connection that died mid-statement carries no
    # SQLSTATE, so only the exception class names the outage.
    it "maps a lost pooled connection (DB::ConnectionLost) to postgresql", tags: "db" do
      Facet::HTTP::Helpers.dependency_unavailable?(lost_connection_error).should eq("postgresql")
    end

    it "maps a refused socket to redis" do
      Facet::HTTP::Helpers.dependency_unavailable?(Socket::ConnectError.new("Connection refused")).should eq("redis")
    end

    it "returns nil for an unrelated error" do
      Facet::HTTP::Helpers.dependency_unavailable?(ArgumentError.new("nope")).should be_nil
    end
  end
end
