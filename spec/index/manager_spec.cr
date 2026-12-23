# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/index"
require "../../src/doctype"
require "../../src/document"
require "../../src/mutation/client"

# Helper: creates a simple field definition for testing. The `operators`
# argument is the *legacy* operator-string list (e.g. `["eq", "gte"]`);
# it is translated to `FilterCapability` values via `caps_for` so existing
# call sites stay readable.
private def make_field(type_name : String, operators : Array(String)? = nil, unique : Bool = false, write_only : Bool = false, read_only : Bool = false)
  type = Facet::Doctype::FieldType.parse(type_name)
  caps = operators.try { |arr| caps_for(type.type_name, arr) }
  Facet::Doctype::FieldDefinition.new(
    type: type,
    filters: caps,
    unique: unique,
    write_only: write_only,
    read_only: read_only,
  )
end

# Translates a legacy operator-string list into `FilterCapability` values
# for the given field type. Mirrors the rules in
# `tmp/migrate_operators_to_filters.rb` (kept here so spec fixtures can
# stay written in the concise operator form).
private def caps_for(type_name : String, ops : Array(String)) : Array(Facet::Doctype::FilterCapability)?
  range_ops = !(ops & ["gt", "gte", "lt", "lte", "between"]).empty?
  has = ->(op : String) { ops.includes?(op) }
  any_of = ->(list : Array(String)) { !(ops & list).empty? }
  chars = [] of Facet::Doctype::FilterCapability
  if type_name == "period" || type_name == "dateperiod"
    chars << Facet::Doctype::FilterCapability::Equality if has.call("eq")
    chars << Facet::Doctype::FilterCapability::Interval if any_of.call(["contains", "overlaps", "within"])
  elsif type_name == "money"
    caps_for_money(chars, range_ops, has)
  elsif type_name == "array"
    chars << Facet::Doctype::FilterCapability::Membership if any_of.call(["eq", "contains", "overlaps"])
  else
    caps_for_scalar(chars, range_ops, has)
  end
  chars.empty? ? nil : chars
end

# Value part of the `money` branch of `caps_for`, split out to keep the
# cyclomatic complexity of both methods low.
private def caps_for_money(chars : Array(Facet::Doctype::FilterCapability), range_ops : Bool, has : (String -> Bool)) : Nil
  if has.call("eq") || range_ops
    chars << (range_ops ? Facet::Doctype::FilterCapability::Comparison : Facet::Doctype::FilterCapability::Equality)
  end
  chars << Facet::Doctype::FilterCapability::Currency if has.call("currency")
end

# Value part of the default branch of `caps_for`, split out to keep the
# cyclomatic complexity of both methods low.
private def caps_for_scalar(chars : Array(Facet::Doctype::FilterCapability), range_ops : Bool, has : (String -> Bool)) : Nil
  chars << Facet::Doctype::FilterCapability::Comparison if range_ops
  chars << Facet::Doctype::FilterCapability::Equality if !range_ops && has.call("eq")
  chars << Facet::Doctype::FilterCapability::TextSearch if has.call("match")
end

# Counts granted advisory locks that make up the DDL gate's single-bigint
# key. `pg_locks` stores the key split into `classid` (high 32 bits) and
# `objid` (low 32 bits, `objsubid` 1) — the full key does not fit `objid`'s
# oid type. `session: false` counts across all backends (leak checks).
private def ddl_gate_lock_count(db, session : Bool = true)
  key = Facet::Index::Manager::DDL_LOCK_KEY
  db.query_one(
    "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND granted " \
    "AND classid = $1::oid AND objid = $2::oid AND objsubid = 1 " \
    "AND (NOT $3 OR pid = pg_backend_pid())",
    (key >> 32) & 0xFFFFFFFF, key & 0xFFFFFFFF, session,
    as: Int64,
  )
end

private def index_manager_register_definition(db, domain : String, doctype : String, field : String)
  definition = Facet::Doctype::DoctypeDefinition.new(
    doctype: doctype,
    domain: domain,
    fields: {field => make_field("string", ["eq"])},
  )
  Facet::Database.with_transaction(db) do |txn|
    Facet::Mutation::Client.create(
      txn, "core", "DocType",
      doc_id: "#{domain}.#{doctype}",
      content: definition.to_json,
      actioner_id: "spec",
    )
  end
  Facet::Doctype::DefinitionStore.invalidate("#{domain}.#{doctype}")
end

describe Facet::Index::Manager, tags: "db" do
  describe ".sync" do
    it "inserts rows into doctype_indexes and synchronously builds the index" do
      with_db do |db|
        defn = Facet::Doctype::DoctypeDefinition.new(
          doctype: "SyncDoc", domain: "test",
          fields: {"email" => make_field("string", ["eq"])}
        )

        # spec_helper sets `Index::Manager.synchronous = true` before the
        # suite starts, so this `sync` call runs `CREATE INDEX` inline
        # (no `CONCURRENTLY`, no background fiber). The row lands in `active`
        # status by the time `sync` returns; the actual PG index exists on
        # `projections` and can be looked up in `pg_indexes`.
        Facet::Index::Manager.sync(db, defn)

        rows = db.query_all(
          "SELECT field_name, index_type, status FROM doctype_indexes WHERE domain = 'test' AND doc_type = 'SyncDoc'",
          as: {String, String, String}
        )
        rows.size.should eq(1)
        row = rows.first
        row[0].should eq("email")
        row[1].should eq("btree")
        row[2].should eq("active")

        # The actual PG index exists.
        index_name = Facet::Index::Naming.index_name("test", "SyncDoc", "email", "btree")
        pg_index = db.query_one?(
          "SELECT 1 FROM pg_indexes WHERE tablename = 'projections' AND indexname = $1",
          index_name,
          as: Int32
        )
        pg_index.should_not be_nil
      end
    end

    it "builds a claimed index only after the caller transaction commits" do
      with_db do |db|
        doctype = "CommitSync#{unique_suffix(6)}"
        defn = Facet::Doctype::DoctypeDefinition.new(
          doctype: doctype, domain: "test",
          fields: {"email" => make_field("string", ["eq"])},
        )
        index_name = Facet::Index::Naming.index_name("test", doctype, "email", "btree")

        Facet::Database.with_transaction(db) do |txn|
          Facet::Index::Manager.sync(txn, defn)
          db.query_one("SELECT to_regclass($1) IS NULL", index_name, as: Bool).should be_true
          db.query_one(
            "SELECT status FROM doctype_indexes WHERE domain = 'test' AND doc_type = $1",
            doctype, as: String).should eq("pending")
        end

        db.query_one("SELECT to_regclass($1) IS NOT NULL", index_name, as: Bool).should be_true
        db.query_one(
          "SELECT status FROM doctype_indexes WHERE domain = 'test' AND doc_type = $1",
          doctype, as: String).should eq("active")
      end
    end

    it "does not build an index when the caller transaction rolls back" do
      with_db do |db|
        doctype = "RollbackSync#{unique_suffix(6)}"
        defn = Facet::Doctype::DoctypeDefinition.new(
          doctype: doctype, domain: "test",
          fields: {"email" => make_field("string", ["eq"])},
        )
        index_name = Facet::Index::Naming.index_name("test", doctype, "email", "btree")

        result = Facet::Database.with_transaction(db) do |txn|
          Facet::Index::Manager.sync(txn, defn)
          Facet::ServiceError.new(422, "roll back")
        end
        result.should be_a(Facet::ServiceError)
        db.query_one("SELECT to_regclass($1) IS NULL", index_name, as: Bool).should be_true
        db.query_one(
          "SELECT COUNT(*) FROM doctype_indexes WHERE domain = 'test' AND doc_type = $1",
          doctype, as: Int64).should eq(0)
      end
    end

    it "defers an index removal until the caller transaction commits" do
      with_db do |db|
        doctype = "RemoveCommit#{unique_suffix(6)}"
        full = Facet::Doctype::DoctypeDefinition.new(
          doctype: doctype, domain: "test",
          fields: {"email" => make_field("string", ["eq"])},
        )
        empty = Facet::Doctype::DoctypeDefinition.new(
          doctype: doctype, domain: "test",
          fields: {} of String => Facet::Doctype::FieldDefinition,
        )
        Facet::Index::Manager.sync(db, full)
        index_name = Facet::Index::Naming.index_name("test", doctype, "email", "btree")

        inside_present = false
        Facet::Database.with_transaction(db) do |txn|
          Facet::Index::Manager.sync(txn, empty)
          inside_present = txn.query_one("SELECT to_regclass($1) IS NOT NULL", index_name, as: Bool)
        end

        inside_present.should be_true
        db.query_one("SELECT to_regclass($1) IS NOT NULL", index_name, as: Bool).should be_false
        db.query_one(
          "SELECT status FROM doctype_indexes WHERE domain = 'test' AND doc_type = $1 AND field_name = 'email'",
          doctype, as: String).should eq("dropped")
      end
    end

    it "keeps the index when the transaction that removed it rolls back" do
      with_db do |db|
        doctype = "RemoveRollback#{unique_suffix(6)}"
        full = Facet::Doctype::DoctypeDefinition.new(
          doctype: doctype, domain: "test",
          fields: {"email" => make_field("string", ["eq"])},
        )
        empty = Facet::Doctype::DoctypeDefinition.new(
          doctype: doctype, domain: "test",
          fields: {} of String => Facet::Doctype::FieldDefinition,
        )
        Facet::Index::Manager.sync(db, full)
        index_name = Facet::Index::Naming.index_name("test", doctype, "email", "btree")

        result = Facet::Database.with_transaction(db) do |txn|
          Facet::Index::Manager.sync(txn, empty)
          Facet::ServiceError.new(422, "roll back")
        end
        result.should be_a(Facet::ServiceError)
        db.query_one("SELECT to_regclass($1) IS NOT NULL", index_name, as: Bool).should be_true
        db.query_one(
          "SELECT status FROM doctype_indexes WHERE domain = 'test' AND doc_type = $1 AND field_name = 'email'",
          doctype, as: String).should eq("active")
      end
    end

    it "keeps an index that the committed definition still requires" do
      with_db do |db|
        domain = "spec_remove_guard"
        doctype = "GuardDoc#{unique_suffix(6)}"
        field = "email"
        index_manager_register_definition(db, domain, doctype, field)
        definition = Facet::Doctype::DoctypeDefinition.new(
          doctype: doctype, domain: domain,
          fields: {field => make_field("string", ["eq"])},
        )
        empty = Facet::Doctype::DoctypeDefinition.new(
          doctype: doctype, domain: domain,
          fields: {} of String => Facet::Doctype::FieldDefinition,
        )
        Facet::Index::Manager.sync(db, definition)
        index_name = Facet::Index::Naming.index_name(domain, doctype, field, "btree")
        db.query_one("SELECT to_regclass($1) IS NOT NULL", index_name, as: Bool).should be_true

        Facet::Index::Manager.sync(db, empty)

        db.query_one("SELECT to_regclass($1) IS NOT NULL", index_name, as: Bool).should be_true
        db.query_one(
          "SELECT status FROM doctype_indexes WHERE domain = $1 AND doc_type = $2 AND field_name = $3",
          domain, doctype, field, as: String).should eq("active")
      end
    end

    it "creates the field's extended statistics object with the btree index" do
      with_db do |db|
        defn = Facet::Doctype::DoctypeDefinition.new(
          doctype: "StatsDoc", domain: "test",
          fields: {"number" => make_field("string", ["eq"])}
        )

        Facet::Index::Manager.sync(db, defn)

        stats_name = Facet::Index::Naming.statistics_name("test", "StatsDoc", "number")
        exists = db.query_one?(
          "SELECT 1 FROM pg_statistic_ext WHERE stxname = $1",
          stats_name,
          as: Int32
        )
        exists.should_not be_nil
      end
    end

    it "drops the statistics object with the last btree variant of a field" do
      with_db do |db|
        full = Facet::Doctype::DoctypeDefinition.new(
          doctype: "StatsDropDoc", domain: "test",
          fields: {"number" => make_field("string", ["eq"])}
        )
        Facet::Index::Manager.sync(db, full)

        stats_name = Facet::Index::Naming.statistics_name("test", "StatsDropDoc", "number")
        db.query_one?("SELECT 1 FROM pg_statistic_ext WHERE stxname = $1", stats_name, as: Int32).should_not be_nil

        # Removing the field from the definition drops its btree index and
        # with it the statistics object.
        empty = Facet::Doctype::DoctypeDefinition.new(
          doctype: "StatsDropDoc", domain: "test",
          fields: {} of String => Facet::Doctype::FieldDefinition,
        )
        Facet::Index::Manager.sync(db, empty)

        db.query_one?("SELECT 1 FROM pg_statistic_ext WHERE stxname = $1", stats_name, as: Int32).should be_nil
      end
    end

    it "is idempotent — calling sync twice does not create duplicate rows" do
      with_db do |db|
        defn = Facet::Doctype::DoctypeDefinition.new(
          doctype: "IdempotentDoc", domain: "test",
          fields: {"email" => make_field("string", ["eq"])}
        )

        Facet::Index::Manager.sync(db, defn)
        Facet::Index::Manager.sync(db, defn)

        rows = db.query_all(
          "SELECT field_name, index_type FROM doctype_indexes WHERE domain = 'test' AND doc_type = 'IdempotentDoc'",
          as: {String, String}
        )
        rows.size.should eq(1)
      end
    end

    it "handles multiple fields with mixed operators" do
      with_db do |db|
        defn = Facet::Doctype::DoctypeDefinition.new(
          doctype: "MixedDoc", domain: "test",
          fields: {
            "email" => make_field("string", ["eq"]),
            "name"  => make_field("string", ["eq", "match"]),
            "tags"  => make_field("array", ["eq"]),
          }
        )

        Facet::Index::Manager.sync(db, defn)

        rows = db.query_all(
          "SELECT field_name, index_type FROM doctype_indexes WHERE domain = 'test' AND doc_type = 'MixedDoc' ORDER BY field_name, index_type",
          as: {String, String}
        )
        rows.size.should eq(4) # email btree, name btree, name gin_trgm, tags gin_jsonb
      end
    end

    # Domains containing characters that are not valid in a PostgreSQL
    # unquoted identifier (e.g. `new-crm`) must be sanitised — the emitted
    # `CREATE INDEX` / `DROP INDEX` SQL embeds the identifier unquoted.
    # This test exercises the full sync (CREATE INDEX) and
    # `drop_one_index` (DROP INDEX) paths to guard the end-to-end DDL.
    it "succeeds for a hyphenated domain name (regression for new-crm)" do
      with_db do |db|
        defn = Facet::Doctype::DoctypeDefinition.new(
          doctype: "Deal", domain: "new-crm",
          fields: {"expected_close_date" => make_field("datetime", ["eq", "gte", "lte"])}
        )

        # No exception should escape `sync`.
        Facet::Index::Manager.sync(db, defn)

        rows = db.query_all(
          "SELECT field_name, index_type, status FROM doctype_indexes WHERE domain = 'new-crm' AND doc_type = 'Deal'",
          as: {String, String, String}
        )
        rows.size.should eq(1)
        row = rows.first
        row[0].should eq("expected_close_date")
        row[1].should eq("btree")
        row[2].should eq("active")

        index_name = Facet::Index::Naming.index_name("new-crm", "Deal", "expected_close_date", "btree")
        index_name.should_not match(/-/)
        pg_index = db.query_one?(
          "SELECT 1 FROM pg_indexes WHERE tablename = 'projections' AND indexname = $1",
          index_name,
          as: Int32
        )
        pg_index.should_not be_nil

        # DROP INDEX must also succeed without choking on a `-`. Schedule a
        # drop by syncing an empty field set; `drop_one_index` runs the
        # configured (synchronous) DROP path.
        empty_defn = Facet::Doctype::DoctypeDefinition.new(
          doctype: "Deal", domain: "new-crm",
          fields: {} of String => Facet::Doctype::FieldDefinition
        )
        Facet::Index::Manager.sync(db, empty_defn)

        dropped = db.query_one?(
          "SELECT status FROM doctype_indexes WHERE index_name = $1",
          index_name,
          as: String
        )
        dropped.should eq("dropped")
        pg_index_after = db.query_one?(
          "SELECT 1 FROM pg_indexes WHERE tablename = 'projections' AND indexname = $1",
          index_name,
          as: Int32
        )
        pg_index_after.should be_nil
      end
    end

    # A money field carrying a stale `btree_numeric` row must drop that row
    # when `sync` recomputes the desired set to `btree_money` /
    # `btree_money_currency`. The manager's diff logic (`compute_desired`
    # vs `fetch_current`) emits a DROP for the removed index_type
    # (`doc/backend/index-management.md`).
    it "drops a stale btree_numeric row when a money field now wants btree_money" do
      with_db do |db|
        # Seed a money-typed doctype; sync creates the btree_money pair.
        defn = Facet::Doctype::DoctypeDefinition.new(
          doctype: "RevampDoc", domain: "test",
          fields: {"price" => make_field("money", ["gte"])}
        )
        Facet::Index::Manager.sync(db, defn)

        # Inject a stale `btree_numeric` row directly — an index_type the
        # desired set no longer includes.
        stale_name = Facet::Index::Naming.index_name("test", "RevampDoc", "price", "btree_numeric")
        db.exec(
          "INSERT INTO doctype_indexes (domain, doc_type, field_name, index_type, index_name, status) " \
          "VALUES ($1, $2, $3, $4, $5, 'active') " \
          "ON CONFLICT (domain, doc_type, field_name, index_type) DO NOTHING",
          "test", "RevampDoc", "price", "btree_numeric", stale_name
        )

        # Re-sync: the desired set no longer includes `btree_numeric`; the
        # manager must DROP the stale row.
        Facet::Index::Manager.sync(db, defn)

        stale_status = db.query_one?(
          "SELECT status FROM doctype_indexes " \
          "WHERE domain = $1 AND doc_type = $2 AND field_name = $3 AND index_type = $4",
          "test", "RevampDoc", "price", "btree_numeric",
          as: String
        )
        stale_status.should eq("dropped")

        # The new money indexes are active.
        active = db.query_all(
          "SELECT index_type FROM doctype_indexes " \
          "WHERE domain = $1 AND doc_type = $2 AND field_name = $3 AND status = 'active'",
          "test", "RevampDoc", "price",
          as: String
        ).to_set
        active.should contain("btree_money")
        active.should contain("btree_money_currency")
      end
    end

    it "rebuilds an invalid physical index before marking a revived row active" do
      with_db do |db|
        domain = "test"
        doctype = "InvalidIndexDoc"
        field = "code"
        defn = Facet::Doctype::DoctypeDefinition.new(
          doctype: doctype, domain: domain,
          fields: {field => make_field("string", ["eq"])}
        )
        index_name = Facet::Index::Naming.index_name(domain, doctype, field, "btree")

        %w[doc-1 doc-2].each do |doc_id|
          db.exec(
            "INSERT INTO projections (domain, doc_type, id, content, state, updated_at, created_at) " \
            "VALUES ($1, $2, $3, $4, $5, now(), now())",
            domain, doctype, doc_id, %({"code":"dup"}), "state",
          )
        end

        # A failed concurrent build leaves an INVALID index with the managed
        # name; CREATE INDEX IF NOT EXISTS would skip it.
        expect_raises(PQ::PQError) do
          db.exec(
            "CREATE UNIQUE INDEX CONCURRENTLY #{index_name} ON projections ((content->>'code')) " \
            "WHERE #{Facet::Index::Naming.where_clause(domain, doctype)}",
          )
        end
        db.query_one(
          "SELECT i.indisvalid FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = $1",
          index_name, as: Bool).should be_false

        db.exec(
          "INSERT INTO doctype_indexes (domain, doc_type, field_name, index_type, index_name, status, disposal_pending) " \
          "VALUES ($1, $2, $3, $4, $5, 'dropped', true)",
          domain, doctype, field, "btree", index_name,
        )

        Facet::Index::Manager.sync(db, defn)

        db.query_one(
          "SELECT i.indisvalid FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = $1",
          index_name, as: Bool).should be_true
        row = db.query_one(
          "SELECT status, disposal_pending FROM doctype_indexes WHERE index_name = $1",
          index_name, as: {String, Bool})
        row.should eq({"active", false})
      end
    end
  end

  describe ".enqueue_retry" do
    it "refuses HTTP retry for a row owned by a domain disposal" do
      with_db do |db|
        row_id = db.query_one(
          "INSERT INTO doctype_indexes (domain, doc_type, field_name, index_type, index_name, status, error_message, disposal_pending) " \
          "VALUES ('spec_retry_disposal', 'DisposalDoc', 'email', 'btree', 'idx_spec_retry_disposal', 'error', 'drop failed', true) " \
          "RETURNING id",
          as: String,
        )

        request = Facet::Index::Manager.enqueue_retry(db, row_id)
        request.outcome.should eq(Facet::Index::Manager::RetryOutcome::NotRetryable)
        request.status.should eq("error")
        Facet::Index::Manager.claim_retry(db, row_id).should be_nil
        row = db.query_one(
          "SELECT status, error_message, disposal_pending FROM doctype_indexes WHERE id = $1",
          row_id, as: {String, String?, Bool})
        row.should eq({"error", "drop failed", true})
      end
    end

    it "keeps the row and index when the definition becomes unreadable before removal" do
      with_db do |db|
        domain = "spec_retry_unreadable"
        doctype = "UnreadableDoc#{unique_suffix(6)}"
        field = "email"
        index_manager_register_definition(db, domain, doctype, field)
        index_name = Facet::Index::Naming.index_name(domain, doctype, field, "btree")
        db.exec(Facet::Index::Naming.create_index_sql(domain, doctype, field, "btree", concurrent: false))
        row_id = db.query_one(
          "INSERT INTO doctype_indexes (domain, doc_type, field_name, index_type, index_name, status) " \
          "VALUES ($1, $2, $3, $4, $5, 'error') RETURNING id",
          domain, doctype, field, "btree", index_name, as: String)

        gate_pool = db_open
        gate = gate_pool.checkout
        begin
          gate.exec("SELECT pg_advisory_lock($1)", Facet::Index::Manager::DDL_LOCK_KEY)
          request = Facet::Index::Manager.enqueue_retry(db, row_id)
          request.outcome.should eq(Facet::Index::Manager::RetryOutcome::Enqueued)

          db.exec(
            "UPDATE projections SET content = $1::jsonb " \
            "WHERE domain = 'core' AND doc_type = 'DocType' AND id = $2",
            %({"doctype": 42}), "#{domain}.#{doctype}",
          )
          Facet::Doctype::DefinitionStore.invalidate("#{domain}.#{doctype}")
          gate.exec("SELECT pg_advisory_unlock($1)", Facet::Index::Manager::DDL_LOCK_KEY)
          Facet::Index::Manager.wait_for_pending_fibers(timeout: 30.seconds).should be_true

          db.query_one("SELECT to_regclass($1) IS NOT NULL", index_name, as: Bool).should be_true
          row = db.query_one(
            "SELECT status, disposal_pending, error_message IS NOT NULL FROM doctype_indexes WHERE id = $1",
            row_id, as: {String, Bool, Bool})
          row.should eq({"error", false, true})
        ensure
          (gate.exec("SELECT pg_advisory_unlock($1)", Facet::Index::Manager::DDL_LOCK_KEY) rescue nil)
          (gate.close rescue nil)
          (gate_pool.close rescue nil)
        end
      end
    end

    it "skips a queued retry rebuild whose row changed while it waited for the gate" do
      with_db do |db|
        domain = "spec_retry_claim"
        doctype = "RetryClaimDoc"
        field = "email"
        index_manager_register_definition(db, domain, doctype, field)
        index_name = Facet::Index::Naming.index_name(domain, doctype, field, "btree")
        row_id = db.query_one(
          "INSERT INTO doctype_indexes (domain, doc_type, field_name, index_type, index_name, status) " \
          "VALUES ($1, $2, $3, $4, $5, 'error') RETURNING id",
          domain, doctype, field, "btree", index_name, as: String)

        gate_pool = db_open
        gate = gate_pool.checkout
        begin
          gate.exec("SELECT pg_advisory_lock($1)", Facet::Index::Manager::DDL_LOCK_KEY)
          request = Facet::Index::Manager.enqueue_retry(db, row_id)
          request.outcome.should eq(Facet::Index::Manager::RetryOutcome::Enqueued)

          db.exec(
            "UPDATE doctype_indexes SET status = 'dropped', disposal_pending = true, updated_at = now() WHERE id = $1",
            row_id,
          )
          gate.exec("SELECT pg_advisory_unlock($1)", Facet::Index::Manager::DDL_LOCK_KEY)
          Facet::Index::Manager.wait_for_pending_fibers(timeout: 30.seconds).should be_true

          db.query_one("SELECT to_regclass($1) IS NOT NULL", index_name, as: Bool).should be_false
          row = db.query_one(
            "SELECT status, disposal_pending FROM doctype_indexes WHERE id = $1",
            row_id, as: {String, Bool})
          row.should eq({"dropped", true})
        ensure
          (gate.exec("SELECT pg_advisory_unlock($1)", Facet::Index::Manager::DDL_LOCK_KEY) rescue nil)
          (gate.close rescue nil)
          (gate_pool.close rescue nil)
        end
      end
    end
  end

  describe "concurrent build claim" do
    it "rebuilds when the definition starts requiring the index before the gate" do
      with_db do |db|
        domain = "spec_retry_recheck"
        doctype = "RecheckDoc#{unique_suffix(6)}"
        field = "email"
        definition = Facet::Doctype::DoctypeDefinition.new(
          doctype: doctype, domain: domain,
          fields: {field => Facet::Doctype::FieldDefinition.new(type: Facet::Doctype::FieldType.parse("string"))},
        )
        Facet::Database.with_transaction(db) do |txn|
          Facet::Mutation::Client.create(
            txn, "core", "DocType",
            doc_id: "#{domain}.#{doctype}",
            content: definition.to_json,
            actioner_id: "spec",
          )
        end
        Facet::Doctype::DefinitionStore.invalidate("#{domain}.#{doctype}")

        index_name = Facet::Index::Naming.index_name(domain, doctype, field, "btree")
        db.exec(Facet::Index::Naming.create_index_sql(domain, doctype, field, "btree", concurrent: false))
        row_id = db.query_one(
          "INSERT INTO doctype_indexes (domain, doc_type, field_name, index_type, index_name, status) " \
          "VALUES ($1, $2, $3, $4, $5, 'error') RETURNING id",
          domain, doctype, field, "btree", index_name, as: String)

        gate_pool = db_open
        gate = gate_pool.checkout
        begin
          gate.exec("SELECT pg_advisory_lock($1)", Facet::Index::Manager::DDL_LOCK_KEY)
          request = Facet::Index::Manager.enqueue_retry(db, row_id)
          request.outcome.should eq(Facet::Index::Manager::RetryOutcome::Enqueued)

          wanted = Facet::Doctype::DoctypeDefinition.new(
            doctype: doctype, domain: domain,
            fields: {field => make_field("string", ["eq"])},
          )
          db.exec(
            "UPDATE projections SET content = $1::jsonb " \
            "WHERE domain = 'core' AND doc_type = 'DocType' AND id = $2",
            wanted.to_json, "#{domain}.#{doctype}",
          )
          Facet::Doctype::DefinitionStore.invalidate("#{domain}.#{doctype}")

          gate.exec("SELECT pg_advisory_unlock($1)", Facet::Index::Manager::DDL_LOCK_KEY)
          Facet::Index::Manager.wait_for_pending_fibers(timeout: 30.seconds).should be_true

          db.query_one("SELECT to_regclass($1) IS NOT NULL", index_name, as: Bool).should be_true
          db.query_one(
            "SELECT status FROM doctype_indexes WHERE id = $1",
            row_id, as: String).should eq("active")
        ensure
          (gate.exec("SELECT pg_advisory_unlock($1)", Facet::Index::Manager::DDL_LOCK_KEY) rescue nil)
          (gate.close rescue nil)
          (gate_pool.close rescue nil)
        end
      end
    end
    it "skips a queued build whose tracking row changed before the gate" do
      previous = Facet::Index::Manager.synchronous?
      Facet::Index::Manager.synchronous = false
      begin
        with_db do |db|
          defn = Facet::Doctype::DoctypeDefinition.new(
            doctype: "QueuedClaimDoc", domain: "test",
            fields: {"email" => make_field("string", ["eq"])},
          )
          index_name = Facet::Index::Naming.index_name("test", "QueuedClaimDoc", "email", "btree")

          gate_pool = db_open
          gate = gate_pool.checkout
          begin
            gate.exec("SELECT pg_advisory_lock($1)", Facet::Index::Manager::DDL_LOCK_KEY)
            Facet::Index::Manager.sync(db, defn)
            row_id = db.query_one(
              "SELECT id FROM doctype_indexes WHERE domain = 'test' AND doc_type = 'QueuedClaimDoc'",
              as: String,
            )
            db.exec(
              "UPDATE doctype_indexes SET status = 'dropped', disposal_pending = true, updated_at = now() WHERE id = $1",
              row_id,
            )
            gate.exec("SELECT pg_advisory_unlock($1)", Facet::Index::Manager::DDL_LOCK_KEY)
            Facet::Index::Manager.wait_for_pending_fibers(timeout: 30.seconds).should be_true

            db.query_one("SELECT to_regclass($1) IS NOT NULL", index_name, as: Bool).should be_false
            row = db.query_one(
              "SELECT status, disposal_pending FROM doctype_indexes WHERE id = $1",
              row_id, as: {String, Bool})
            row.should eq({"dropped", true})
          ensure
            (gate.exec("SELECT pg_advisory_unlock($1)", Facet::Index::Manager::DDL_LOCK_KEY) rescue nil)
            (gate.close rescue nil)
            (gate_pool.close rescue nil)
          end
        end
      ensure
        Facet::Index::Manager.synchronous = previous
      end
    end
  end

  describe ".dispose_pending_row" do
    it "drops the statistics object when only a non-statistics sibling remains" do
      with_db do |db|
        defn = Facet::Doctype::DoctypeDefinition.new(
          doctype: "StatsSiblingDoc", domain: "test",
          fields: {"code" => make_field("string", ["eq", "match"])}
        )
        Facet::Index::Manager.sync(db, defn)

        rows = db.query_all(
          "SELECT id, field_name, index_type, index_name FROM doctype_indexes " \
          "WHERE domain = 'test' AND doc_type = 'StatsSiblingDoc'",
          as: {String, String, String, String},
        )
        rows.size.should eq(2)
        btree = rows.find! { |row| row[2] == "btree" }
        gin = rows.find! { |row| row[2] == "gin_trgm" }
        stats_name = Facet::Index::Naming.statistics_name("test", "StatsSiblingDoc", "code")
        db.exec(
          "UPDATE doctype_indexes SET status = 'dropped', disposal_pending = true " \
          "WHERE domain = 'test' AND doc_type = 'StatsSiblingDoc'",
        )

        btree_row = Facet::Index::Manager::DisposalRow.new(
          btree[0], "test", "StatsSiblingDoc", btree[1], btree[2], btree[3])
        Facet::Index::Manager.dispose_pending_row(db, btree_row, concurrent: false).should be_nil
        db.query_one?("SELECT 1 FROM pg_statistic_ext WHERE stxname = $1", stats_name, as: Int32).should be_nil

        gin_row = Facet::Index::Manager::DisposalRow.new(
          gin[0], "test", "StatsSiblingDoc", gin[1], gin[2], gin[3])
        Facet::Index::Manager.dispose_pending_row(db, gin_row, concurrent: false).should be_nil
        db.query_one?("SELECT 1 FROM pg_statistic_ext WHERE stxname = $1", stats_name, as: Int32).should be_nil
        db.query_one(
          "SELECT COUNT(*) FROM doctype_indexes WHERE domain = 'test' AND doc_type = 'StatsSiblingDoc'",
          as: Int64,
        ).should eq(0)
      end
    end

    it "keeps a revived index when ownership changes before the gate is released" do
      with_db do |db|
        domain = "spec_dispose_race"
        doctype = "RaceDoc"
        field = "email"
        index_name = Facet::Index::Naming.index_name(domain, doctype, field, "btree")
        db.exec(Facet::Index::Naming.create_index_sql(domain, doctype, field, "btree", concurrent: false))
        row_id = db.query_one(
          "INSERT INTO doctype_indexes (domain, doc_type, field_name, index_type, index_name, status, disposal_pending) " \
          "VALUES ($1, $2, $3, $4, $5, 'dropped', true) RETURNING id",
          domain, doctype, field, "btree", index_name, as: String)
        row = Facet::Index::Manager::DisposalRow.new(row_id, domain, doctype, field, "btree", index_name)

        gate_pool = db_open
        gate = gate_pool.checkout
        done = Channel(Exception?).new(1)
        begin
          gate.exec("SELECT pg_advisory_lock($1)", Facet::Index::Manager::DDL_LOCK_KEY)
          refusals_before = Facet::Index::Manager.gate_refusals

          spawn do
            outcome = begin
              Facet::Database.with_db(:read_write) do |conn|
                Facet::Index::Manager.dispose_pending_row(conn, row)
              end
              nil
            rescue ex
              ex
            end
            done.send(outcome)
          end

          deadline = Time.utc + 10.seconds
          while Facet::Index::Manager.gate_refusals <= refusals_before
            raise "Timed out waiting for the disposal gate poll" if Time.utc >= deadline
            sleep 10.milliseconds
          end

          # A re-created definition owns the key and built its index while
          # the retry was waiting for the gate.
          db.exec(
            "UPDATE doctype_indexes SET status = 'active', disposal_pending = false, updated_at = now() WHERE id = $1",
            row_id,
          )

          gate.exec("SELECT pg_advisory_unlock($1)", Facet::Index::Manager::DDL_LOCK_KEY)
          outcome = select
          when value = done.receive
            value
          when timeout 20.seconds
            raise "Timed out waiting for the disposal result"
          end
          outcome.should be_nil

          db.query_one("SELECT to_regclass($1) IS NOT NULL", index_name, as: Bool).should be_true
          row_state = db.query_one(
            "SELECT status, disposal_pending FROM doctype_indexes WHERE id = $1",
            row_id, as: {String, Bool})
          row_state.should eq({"active", false})
        ensure
          (gate.exec("SELECT pg_advisory_unlock($1)", Facet::Index::Manager::DDL_LOCK_KEY) rescue nil)
          gate.close
          gate_pool.close
        end
      end
    end
  end

  # Exercises the production concurrent path (`synchronous? = false` →
  # `run_batch` with `async: true` in a background fiber with `CREATE INDEX
  # CONCURRENTLY`). The spec suite sets `synchronous = true` in
  # `spec_helper.cr`'s `before_suite`, so this block explicitly opts back
  # into the production path for the duration of each example and restores
  # the test default in `ensure`. Run in isolation, these tests pay the
  # `CREATE INDEX CONCURRENTLY` cost the rest of the suite is bypassing.
  describe "concurrent mode" do
    it "spawns a background fiber and marks rows active after the fiber drains" do
      previous = Facet::Index::Manager.synchronous?
      Facet::Index::Manager.synchronous = false
      begin
        with_db do |db|
          defn = Facet::Doctype::DoctypeDefinition.new(
            doctype: "ConcurrentDoc", domain: "test",
            fields: {"email" => make_field("string", ["eq"])}
          )

          # Spawning increments the pending-fiber counter before the fiber
          # actually runs, so the counter is non-zero immediately after
          # `sync` returns even though the DDL has not necessarily finished.
          Facet::Index::Manager.pending_fibers.should eq(0)
          Facet::Index::Manager.sync(db, defn)
          Facet::Index::Manager.pending_fibers.should be > 0

          # Drain the fiber. On success the row reaches `active` and the
          # actual PG index exists on `projections`.
          drained = Facet::Index::Manager.wait_for_pending_fibers(timeout: 30.seconds)
          drained.should be_true
          Facet::Index::Manager.pending_fibers.should eq(0)

          rows = db.query_all(
            "SELECT field_name, index_type, status FROM doctype_indexes WHERE domain = 'test' AND doc_type = 'ConcurrentDoc'",
            as: {String, String, String}
          )
          rows.size.should eq(1)
          rows.first[2].should eq("active")

          index_name = Facet::Index::Naming.index_name("test", "ConcurrentDoc", "email", "btree")
          pg_index = db.query_one?("SELECT 1 FROM pg_indexes WHERE tablename = 'projections' AND indexname = $1",
            index_name,
            as: Int32
          )
          pg_index.should_not be_nil
        end
      ensure
        Facet::Index::Manager.synchronous = previous
      end
    end
  end

  # The DDL gate serialises every managed-index DDL unit across fibers and
  # processes (session-level advisory lock taken by `pg_try_advisory_lock`
  # polling, see `with_ddl_gate`). Two concurrent `CREATE`/`DROP INDEX
  # CONCURRENTLY` statements on `projections` deadlock against each other —
  # PG aborts one with 40P01 — which is what the gate prevents.
  describe "DDL gate" do
    # B-46 regression: a session blocked on `pg_advisory_lock` holds an
    # open (implicit) transaction, and the gate-holder's `CREATE INDEX
    # CONCURRENTLY` snapshot-wait collects concurrent transactions —
    # including that waiter's — and waits for its virtual xid while the
    # waiter waits for the gate. PG kills the queued fiber and its
    # tracking row stayed `pending` forever behind a successful publish.
    # The try-lock poll never blocks in the database, so no ungranted
    # advisory lock may ever exist while a waiter is polling.
    it "polls without ever leaving a blocked advisory waiter" do
      holder_ready = Channel(Nil).new(1)
      release = Channel(Nil).new(1)
      holder_done = Channel(Nil).new(1)

      spawn do
        Facet::Database.with_db do |db|
          Facet::Index::Manager.with_ddl_gate(db) do
            holder_ready.send(nil)
            release.receive
          end
        end
        holder_done.send(nil)
      end

      holder_ready.receive

      entered = Channel(Nil).new(1)
      waiter_done = Channel(Nil).new(1)
      spawn do
        begin
          Facet::Database.with_db do |db|
            Facet::Index::Manager.with_ddl_gate(db) do
              entered.send(nil)
            end
          end
        ensure
          waiter_done.send(nil)
        end
      end

      # Wait for proof the waiter polled and was refused while the holder
      # kept the gate: the refusal counter moves only on a failed
      # `pg_try_advisory_lock`. A blocking acquire (the B-46 regression)
      # would never be refused — it would park inside `pg_advisory_lock`,
      # the counter would stay flat, and this wait would time out.
      baseline = Facet::Index::Manager.gate_refusals
      assert_eventually { Facet::Index::Manager.gate_refusals > baseline }

      # With the try-lock poll the waiter never holds a waiting transaction:
      # no ungranted advisory lock may exist. One deterministic sample at a
      # proven-refused instant replaces the old sampled window.
      with_db do |db|
        blocked = db.query_one(
          "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted " \
          "AND database = (SELECT oid FROM pg_database WHERE datname = current_database())",
          as: Int64
        )
        blocked.should eq(0)
      end

      # The waiter still converges into the gate once the holder leaves.
      release.send(nil)
      entered.receive
      waiter_done.receive
      holder_done.receive
    end

    it "admits one DDL holder at a time across fibers" do
      in_flight = Atomic.new(0)
      max_seen = Atomic.new(0)
      done = Channel(Nil).new(2)

      2.times do
        spawn do
          begin
            Facet::Database.with_db do |db|
              20.times do
                Facet::Index::Manager.with_ddl_gate(db) do
                  current = in_flight.add(1) + 1
                  max_seen.max(current)
                  # Yield while holding the gate — a broken gate would let
                  # the other fiber enter and push `max_seen` above 1.
                  Fiber.yield
                  in_flight.add(-1)
                end
              end
            end
          ensure
            done.send(nil)
          end
        end
      end

      2.times { done.receive }
      max_seen.get.should eq(1)
    end

    # The session-scope gate wraps whole transactions that run managed DDL
    # inline (the disposal paths). Inside the block the advisory lock must
    # be visible on the session; after the block it must be gone — a leaked
    # session lock would stall every later DDL unit for the connection's
    # lifetime in the pool.
    it "holds the gate for the block and releases it afterwards" do
      with_db do |db|
        ddl_gate_lock_count(db).should eq(0)
        Facet::Index::Manager.with_ddl_gate_session(db) do
          ddl_gate_lock_count(db).should eq(1)
        end
        ddl_gate_lock_count(db).should eq(0)
      end
    end

    # A nested session wrap on the same connection (a transaction opener
    # under an outer wrapper that already holds the gate — e.g. `Drop.call`
    # inside the drop route) must stack: PG counts one grant per
    # acquisition, and the inner unlock removes only the inner grant.
    it "stacks on the same connection and survives a nested wrap" do
      with_db do |db|
        Facet::Index::Manager.with_ddl_gate_session(db) do
          # pg_locks shows one row per lock key, so the stacked re-acquisition
          # (an inner wrap under an outer holder — e.g. `Drop.call` inside the
          # drop route) does not add a row; the release count is what stacks:
          # the inner unlock must not free the outer hold.
          Facet::Index::Manager.with_ddl_gate_session(db) do
            ddl_gate_lock_count(db).should eq(1)
          end
          ddl_gate_lock_count(db).should eq(1)
        end
        ddl_gate_lock_count(db).should eq(0)
      end
    end

    it "releases the gate when the block raises" do
      with_db do |db|
        expect_raises(Exception, "boom") do
          Facet::Index::Manager.with_ddl_gate_session(db) do
            raise Exception.new("boom")
          end
        end

        ddl_gate_lock_count(db).should eq(0)
      end
    end

    it "re-raises non-deadlock PG errors without retrying" do
      with_db do |db|
        expect_raises(PQ::PQError) do
          # Syntax error on an unknown index type — SQLSTATE 42603/42703
          # family, not 40P01, so the helper must surface it immediately.
          Facet::Index::Manager.exec_ddl_with_deadlock_retry(
            db,
            "CREATE INDEX idx_env_spec_gate_probe ON projections USING btree ((no_such_column))",
          )
        end
      end
    end

    # A deadlock aborts the transaction it happens in. Inside an ambient
    # transaction — the non-concurrent disposal path, which runs in the dev
    # watcher's sync transaction — the retry ran in the aborted transaction
    # and failed with `25P02` instead of retrying the DDL. The per-attempt
    # savepoint rolls the abort back, so the retry is meaningful and the
    # caller's transaction stays usable.
    it "retries a deadlock inside a transaction and keeps it usable" do
      ready = Channel(Nil).new(1)
      lock_now = Channel(Nil).new(1)

      # The blocker holds `projections` and then waits on `doctype_indexes`,
      # which the unit already holds — the classic two-lock cycle. Its long
      # `deadlock_timeout` keeps it out of PG's detector, so the unit is the
      # one PG aborts.
      spawn do
        blocker_db = db_open
        blocker = blocker_db.checkout
        begin
          blocker.exec("SET deadlock_timeout = '10s'")
          blocker.exec("BEGIN")
          blocker.exec("LOCK TABLE projections IN ACCESS EXCLUSIVE MODE")
          ready.send(nil)
          lock_now.receive
          blocker.exec("LOCK TABLE doctype_indexes IN ACCESS EXCLUSIVE MODE")
        ensure
          begin
            blocker.exec("ROLLBACK")
          rescue
          end
          blocker.close
          blocker_db.close
        end
      end

      with_db do |db|
        # A short timeout makes the unit detect the cycle first, so it is
        # the victim and the retry path is exercised.
        db.exec("SET deadlock_timeout = '100ms'")
        begin
          Facet::Database.with_transaction(db) do |txn|
            txn.exec("LOCK TABLE doctype_indexes IN ACCESS EXCLUSIVE MODE")
            ready.receive
            lock_now.send(nil)

            begin
              Facet::Index::Manager.exec_ddl_with_deadlock_retry(
                txn, "LOCK TABLE projections IN ACCESS EXCLUSIVE MODE",
              )
            rescue ex : PQ::PQError
              # A deadlock, never `25P02`: an aborted transaction surfaces as
              # `wrong_transaction_state`, which is what the bug produced.
              Facet::Util::PgError.sqlstate(ex).should eq("40P01")
            end

            txn.query_one("SELECT 1", as: Int32).should eq(1)
          end
        ensure
          db.exec("SET deadlock_timeout = '1s'")
        end
      end
    end
  end

  # The server process installs an interactive `statement_timeout` on every
  # pooled connection (`database.statement_timeout_ms`, applied by the
  # `Database.init` setup hook). A `CREATE INDEX CONCURRENTLY` can wait for
  # long concurrent transactions in its snapshot-wait phase, so the budget
  # would kill the build mid-flight (57014). Each DDL unit lifts the
  # timeout for its run and restores the captured value afterwards.
  describe "statement_timeout" do
    it "lifts the timeout for the DDL unit and restores it afterwards" do
      with_db do |db|
        previous = db.query_one("SELECT current_setting('statement_timeout')", as: String)
        begin
          db.exec("SET statement_timeout = '100ms'")

          # Without the lift, a 300 ms statement would die at 100 ms with
          # `canceling statement due to statement timeout` (57014).
          Facet::Index::Manager.exec_ddl_with_deadlock_retry(db, "SELECT pg_sleep(0.3)")

          db.query_one("SELECT current_setting('statement_timeout')", as: String).should eq("100ms")
        ensure
          db.exec("SELECT set_config('statement_timeout', $1, false)", previous)
        end
      end
    end

    it "keeps the timeout when lift_timeout is false" do
      with_db do |db|
        previous = db.query_one("SELECT current_setting('statement_timeout')", as: String)
        begin
          db.exec("SET statement_timeout = '100ms'")

          ex = expect_raises(PQ::PQError) do
            Facet::Index::Manager.exec_ddl_with_deadlock_retry(
              db, "SELECT pg_sleep(0.3)", lift_timeout: false)
          end
          ex.message.not_nil!.should contain("statement timeout")

          db.query_one("SELECT current_setting('statement_timeout')", as: String).should eq("100ms")
        ensure
          db.exec("SELECT set_config('statement_timeout', $1, false)", previous)
        end
      end
    end
  end
end
