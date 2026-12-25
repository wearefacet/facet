# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"
require "../support/composition_helper"

private WRITE_LOCK_DOMAIN = "writelock"

private def write_lock_define_version(db, doctype, version) : Nil
  script = <<-LUA
    local export = {}
    function export.create(ctx) end
    function export.migrate_from_1(ctx) ctx.root.priority = "normal" end
    function export.boost(ctx, args) ctx.root.status = args.status end
    return export
  LUA
  migrations = version > 1 ? %("migrations": {"1": "migrate_from_1"},) : ""
  actions = %("actions": {"boost": {"args": {"status": {"type": "string", "required": true}}}},)
  body = %({"doctype": "#{doctype}", "domain": "#{WRITE_LOCK_DOMAIN}", "schema_version": #{version}, #{migrations} #{actions} "fields": {"title": {"type": "string"}, "priority": {"type": "string"}, "status": {"type": "string"}}, "script": #{script.to_json}})
  system = Facet::RBAC::AuthContext.system
  if version == 1
    ensure_domain(db, WRITE_LOCK_DOMAIN)
    Facet::Doctype::Create.call(db, "core", "DocType", body, system).should be_a(Facet::Doctype::Create::Result)
  else
    Facet::Doctype::Update.call(db, "#{WRITE_LOCK_DOMAIN}.#{doctype}", body, system).should be_a(Facet::Doctype::Update::Result)
  end
end

private def write_lock_stale_document : {String, String}
  doctype = "T#{unique_suffix}"
  with_db do |db|
    write_lock_define_version(db, doctype, 1)
    created = Facet::Document::Create.call(
      db, WRITE_LOCK_DOMAIN, doctype, %({"title": "original"}), Facet::RBAC::AuthContext.system,
    )
    created.should be_a(Facet::Document::Create::Result)
    id = created.as(Facet::Document::Create::Result).projection.id
    write_lock_define_version(db, doctype, 2)
    {doctype, id}
  end
end

private def write_lock_during_slow_migration(
  doctype : String,
  id : String,
  &block : DB::Connection -> WriteLockOutcome
) : {String, WriteLockOutcome}
  with_db do |admin|
    suffix = unique_suffix
    function = "spec_write_lock_slow_migration_#{suffix}"
    trigger = "aaa_spec_write_lock_slow_migration_#{suffix}"
    # The migration's snapshot insert waits on a transaction advisory lock
    # instead of sleeping for a fixed time. The gate owner commits once the
    # concurrent write is queued behind the migration's row lock, so the
    # ordering is the same without paying 0.8 s of real sleeps per scenario.
    admin.exec("CREATE OR REPLACE FUNCTION #{function}() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN PERFORM pg_advisory_xact_lock(#{WRITE_LOCK_GATE_KEY}); RETURN NEW; END $f$")
    admin.exec("CREATE TRIGGER #{trigger} BEFORE INSERT ON mutations FOR EACH ROW WHEN (NEW.cause_kind = 'migration') EXECUTE FUNCTION #{function}()")
    gate_pool, gate = write_lock_checkout_gate
    migrated = Channel(String).new(1)
    write_outcome = Channel(WriteLockOutcome).new(1)
    begin
      spawn do
        state = begin
          Facet::Database.with_db(:read_write) do |db|
            db.exec("SELECT set_config('application_name', $1, false)", "write-lock-migration")
            begin
              result = Facet::Document::Read.call(db, WRITE_LOCK_DOMAIN, doctype, id, Facet::RBAC::AuthContext.system)
              result.is_a?(Facet::ServiceError) ? "error: #{result.message}" : "ok"
            ensure
              write_lock_reset_worker_connection(db)
            end
          end
        rescue ex
          "exception: #{ex.class}: #{ex.message}"
        end
        migrated.send(state)
      end
      write_lock_wait_for_waiter(admin, "write-lock-migration", migrated, "the migration trigger gate", wait_event: "advisory")

      write_lock_spawn("write-lock-direct", write_outcome) do |conn|
        block.call(conn)
      end
      write_lock_wait_for_waiter(admin, "write-lock-direct", write_outcome, "the direct write lock")

      gate.exec("COMMIT")
      {migrated.receive, write_lock_receive(write_outcome, "the direct write")}
    ensure
      (gate.exec("ROLLBACK") rescue nil)
      gate.close
      gate_pool.close
      admin.exec("DROP TRIGGER IF EXISTS #{trigger} ON mutations")
      admin.exec("DROP FUNCTION IF EXISTS #{function}()")
    end
  end
end

private alias WriteLockOutcome = Facet::Document::Create::Result | Facet::Document::Update::Result | Facet::Document::Delete::Result | Facet::Document::Action::Result | Facet::ServiceError | Exception

private WRITE_LOCK_GATE_KEY        = 73191_i64
private WRITE_LOCK_WAIT_TIMEOUT    = 10.seconds
private WRITE_LOCK_OUTCOME_TIMEOUT = 20.seconds

private record WriteLockFixture,
  domain : String,
  root : String,
  child : String,
  grand : String,
  root_id : String,
  child_id : String

# Defines a three-level composition with computed summaries at both parent levels.
private def write_lock_define_trio(db, domain, root, child, grand) : Nil
  root_script = <<-LUA
    local export = {}
    function export.compute_root_summary(ctx)
      local labels = {}
      for _, item in ipairs((ctx.children or {}).items or {}) do
        table.insert(labels, item.label or "")
      end
      return table.concat(labels, ",")
    end
    return export
  LUA
  child_script = <<-LUA
    local export = {}
    function export.compute_child_summary(ctx)
      local bodies = {}
      for _, note in ipairs((ctx.children or {}).notes or {}) do
        table.insert(bodies, note.body or "")
      end
      return table.concat(bodies, ",")
    end
    return export
  LUA
  grand_script = <<-LUA
    local export = {}
    function export.mark(ctx, args) ctx.root.status = args.status end
    return export
  LUA

  root_body = {
    "doctype"        => root,
    "domain"         => domain,
    "aggregate_root" => true,
    "search"         => "{{ display_name }}",
    "fields"         => JSON.parse(%({"name": {"type": "string"}, "owner_id": {"type": "string"}, "summary": {"type": "data", "compute": "root_summary", "compute_when": ["items"]}})),
    "children"       => JSON.parse(%({"items": {"doctype": "#{child}", "collection": true}})),
    "script"         => root_script,
  }.to_json
  child_body = {
    "doctype"        => child,
    "domain"         => domain,
    "aggregate_root" => false,
    "member_of"      => root,
    "fields"         => JSON.parse(%({"label": {"type": "string"}, "owner_id": {"type": "string"}, "summary": {"type": "data", "compute": "child_summary", "compute_when": ["notes"]}})),
    "children"       => JSON.parse(%({"notes": {"doctype": "#{grand}", "collection": true}})),
    "script"         => child_script,
  }.to_json
  grand_body = {
    "doctype"        => grand,
    "domain"         => domain,
    "aggregate_root" => false,
    "member_of"      => child,
    "fields"         => JSON.parse(%({"body": {"type": "string"}, "status": {"type": "string"}})),
    "actions"        => JSON.parse(%({"mark": {"args": {"status": {"type": "string", "required": true}}}})),
    "script"         => grand_script,
  }.to_json

  {
    {root_body, root},
    {child_body, child},
    {grand_body, grand},
  }.each do |definition, doctype|
    Facet::Doctype::DefinitionStore.invalidate("#{domain}.#{doctype}")
    expect_create_success(Facet::Document::Create.call(db, "core", "DocType", definition, composition_system))
  end
end

private def write_lock_setup_fixture(db, domain, root) : WriteLockFixture
  ensure_domain(db, domain)
  child = "#{root}Item"
  grand = "#{root}Note"
  write_lock_define_trio(db, domain, root, child, grand)
  root_id = composition_create_root(db, domain, root)
  child_id = composition_create_child(db, domain, child, root_id)
  WriteLockFixture.new(
    domain: domain,
    root: root,
    child: child,
    grand: grand,
    root_id: root_id,
    child_id: child_id,
  )
end

private def write_lock_reset_worker_connection(db : DB::Connection) : Nil
  db.exec("RESET application_name")
  db.exec("RESET lock_timeout")
  db.exec("SET statement_timeout = #{Facet::Database.statement_timeout_ms || 0}")
end

# Runs one writer with a named connection and bounded database waits.
private def write_lock_spawn(name : String, done : Channel(WriteLockOutcome), &block : DB::Connection -> _) : Nil
  spawn(name: name) do
    outcome : WriteLockOutcome? = nil
    begin
      with_db do |db|
        db.exec("SELECT set_config('application_name', $1, false)", name)
        db.exec("SET lock_timeout = '10s'")
        db.exec("SET statement_timeout = '15s'")
        begin
          outcome = block.call(db)
        ensure
          write_lock_reset_worker_connection(db)
        end
      end
    rescue ex
      outcome = ex
    end
    done.send(outcome.as(WriteLockOutcome))
  end
end

private def write_lock_receive(done : Channel(WriteLockOutcome), description : String) : WriteLockOutcome
  select
  when outcome = done.receive
    outcome
  when timeout WRITE_LOCK_OUTCOME_TIMEOUT
    raise "Timed out waiting for #{description}"
  end
end

private def write_lock_waiting?(db : DB::Connection, app_name : String, wait_event : String? = nil) : Bool
  count = if event = wait_event
            db.query_one(
              "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND application_name = $1 AND wait_event_type = 'Lock' AND wait_event = $2",
              app_name, event, as: Int64)
          else
            db.query_one(
              "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND application_name = $1 AND wait_event_type = 'Lock'",
              app_name, as: Int64)
          end
  count > 0
end

# Waits for a specific worker lock. An early outcome fails the example.
private def write_lock_wait_for_waiter(
  db : DB::Connection,
  app_name : String,
  done : Channel(T),
  description : String,
  wait_event : String? = nil,
) : Nil forall T
  deadline = Time.utc + WRITE_LOCK_WAIT_TIMEOUT
  loop do
    return if write_lock_waiting?(db, app_name, wait_event)
    select
    when outcome = done.receive
      raise "#{description}: the worker finished before its lock wait: #{outcome.inspect}"
    when timeout 10.milliseconds
    end
    raise "Timed out waiting for #{description}" if Time.utc >= deadline
  end
end

private def write_lock_assert_pending(done : Channel(WriteLockOutcome), description : String) : Nil
  select
  when outcome = done.receive
    raise "#{description}: the worker completed while its ancestor was locked: #{outcome.inspect}"
  when timeout 100.milliseconds
  end
end

private def write_lock_lock_row(db : DB::Connection, domain : String, doc_type : String, doc_id : String) : Nil
  db.query_one(
    "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 FOR UPDATE",
    domain, doc_type, doc_id, as: Int32).should eq(1)
end

private def write_lock_lock_row_nowait(db : DB::Connection, domain : String, doc_type : String, doc_id : String) : Nil
  db.query_one(
    "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 FOR UPDATE NOWAIT",
    domain, doc_type, doc_id, as: Int32).should eq(1)
end

private def write_lock_wait_until_row_locked(
  db : DB::Connection,
  domain : String,
  doc_type : String,
  doc_id : String,
  done : Channel(WriteLockOutcome),
  description : String,
) : Nil
  deadline = Time.utc + WRITE_LOCK_WAIT_TIMEOUT
  loop do
    begin
      write_lock_lock_row_nowait(db, domain, doc_type, doc_id)
    rescue PQ::PQError
      return
    end
    select
    when outcome = done.receive
      raise "#{description}: the worker completed instead of waiting for the next ancestor: #{outcome.inspect}"
    when timeout 10.milliseconds
    end
    raise "Timed out waiting for #{description}" if Time.utc >= deadline
  end
end

# Installs a one-row mutation gate. The transaction advisory lock has no session leak.
private def write_lock_install_gate(db : DB::Connection, doc_type : String, doc_id : String) : {String, String}
  suffix = unique_suffix
  function = "spec_write_lock_gate_#{suffix}"
  trigger = "aaa_spec_write_lock_gate_#{suffix}"
  db.exec("CREATE FUNCTION #{function}() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN PERFORM pg_advisory_xact_lock(#{WRITE_LOCK_GATE_KEY}); RETURN NEW; END $f$")
  db.exec("CREATE TRIGGER #{trigger} BEFORE INSERT ON mutations FOR EACH ROW WHEN (NEW.doc_type = '#{doc_type}' AND NEW.doc_id = '#{doc_id}' AND NEW.cause_kind = 'request') EXECUTE FUNCTION #{function}()")
  {trigger, function}
end

private def write_lock_drop_gate(db : DB::Connection, names : {String, String}) : Nil
  trigger, function = names
  db.exec("SET lock_timeout = '10s'")
  begin
    db.exec("DROP TRIGGER IF EXISTS #{trigger} ON mutations")
    db.exec("DROP FUNCTION IF EXISTS #{function}()")
  ensure
    db.exec("RESET lock_timeout")
  end
end

private def write_lock_checkout_gate : {DB::Database, DB::Connection}
  pool = db_open
  connection = pool.checkout
  begin
    connection.exec("SET lock_timeout = '10s'")
    connection.exec("BEGIN")
    connection.query_one("SELECT pg_try_advisory_xact_lock($1)", WRITE_LOCK_GATE_KEY, as: Bool).should be_true
    {pool, connection}
  rescue ex
    (connection.exec("ROLLBACK") rescue nil)
    connection.close
    pool.close
    raise ex
  end
end

# Holds the first child update before recompute, then starts a grandchild create.
private def write_lock_run_grand_create_race(db : DB::Connection, fixture : WriteLockFixture) : {WriteLockOutcome, WriteLockOutcome}
  gate_names = write_lock_install_gate(db, fixture.child, fixture.child_id)
  gate_pool, gate = write_lock_checkout_gate
  update_done = Channel(WriteLockOutcome).new(1)
  create_done = Channel(WriteLockOutcome).new(1)
  begin
    write_lock_spawn("write-lock-child", update_done) do |conn|
      Facet::Document::Update.call(
        conn, fixture.domain, fixture.child, fixture.child_id,
        %({"label": "changed"}), composition_system,
      )
    end
    write_lock_wait_for_waiter(db, "write-lock-child", update_done, "the child update gate", wait_event: "advisory")

    write_lock_spawn("write-lock-create", create_done) do |conn|
      composition_create_grand(conn, fixture.domain, fixture.grand, fixture.child_id)
    end
    write_lock_wait_for_waiter(db, "write-lock-create", create_done, "the grandchild create lock")

    gate.exec("COMMIT")
    update_outcome = write_lock_receive(update_done, "the child update")
    create_outcome = write_lock_receive(create_done, "the grandchild create")
    {update_outcome, create_outcome}
  ensure
    (gate.exec("ROLLBACK") rescue nil)
    gate.close
    gate_pool.close
    write_lock_drop_gate(db, gate_names)
  end
end

# Holds the first update before recompute. The second update must wait for the root.
private def write_lock_run_update_pair(
  db : DB::Connection,
  fixture : WriteLockFixture,
  gate_doctype : String,
  gate_doc_id : String,
  first_doctype : String,
  first_id : String,
  first_body : String,
  second_doctype : String,
  second_id : String,
  second_body : String,
) : {WriteLockOutcome, WriteLockOutcome}
  gate_names = write_lock_install_gate(db, gate_doctype, gate_doc_id)
  gate_pool, gate = write_lock_checkout_gate
  first_done = Channel(WriteLockOutcome).new(1)
  second_done = Channel(WriteLockOutcome).new(1)
  begin
    write_lock_spawn("write-lock-first", first_done) do |conn|
      Facet::Document::Update.call(conn, fixture.domain, first_doctype, first_id, first_body, composition_system)
    end
    write_lock_wait_for_waiter(db, "write-lock-first", first_done, "the first update gate", wait_event: "advisory")

    write_lock_spawn("write-lock-second", second_done) do |conn|
      Facet::Document::Update.call(conn, fixture.domain, second_doctype, second_id, second_body, composition_system)
    end
    write_lock_wait_for_waiter(db, "write-lock-second", second_done, "the second update lock")

    gate.exec("COMMIT")
    first_outcome = write_lock_receive(first_done, "the first update")
    second_outcome = write_lock_receive(second_done, "the second update")
    {first_outcome, second_outcome}
  ensure
    (gate.exec("ROLLBACK") rescue nil)
    gate.close
    gate_pool.close
    write_lock_drop_gate(db, gate_names)
  end
end

private def write_lock_direct_call(
  db : DB::Connection,
  fixture : WriteLockFixture,
  grand_id : String,
  operation : String,
) : WriteLockOutcome
  parents = [
    Facet::Document::RowAccess::ParentRef.new(fixture.root, fixture.root_id),
    Facet::Document::RowAccess::ParentRef.new(fixture.child, fixture.child_id),
  ]
  path = [fixture.root, fixture.child, fixture.grand]
  case operation
  when "update"
    Facet::Document::Update.call(
      db, fixture.domain, fixture.grand, grand_id, %({"body": "updated"}), composition_system,
      expected_parents: parents, authorize_path: path,
    )
  when "delete"
    Facet::Document::Delete.call(
      db, fixture.domain, fixture.grand, grand_id, composition_system,
      expected_parents: parents, authorize_path: path,
    )
  when "action"
    Facet::Document::Action.call(
      db, fixture.domain, fixture.grand, grand_id, "mark", %({"status": "acted"}), composition_system,
      expected_parents: parents, authorize_path: path,
    )
  else
    raise "Unknown direct write operation: #{operation}"
  end
end

# Proves root -> child -> target lock order with two independent lock holders.
private def write_lock_check_direct_lock_order(operation : String) : Nil
  with_temp_doctype("lock") do |db, domain, root|
    fixture = write_lock_setup_fixture(db, domain, root)
    grand_id = composition_create_grand_id(db, domain, fixture.grand, fixture.child_id)
    root_pool = db_open
    root_lock = root_pool.checkout
    child_pool = db_open
    child_lock = child_pool.checkout
    done = Channel(WriteLockOutcome).new(1)
    app_name = "write-lock-#{operation}"
    begin
      root_lock.exec("BEGIN")
      write_lock_lock_row(root_lock, domain, fixture.root, fixture.root_id)
      child_lock.exec("BEGIN")
      write_lock_lock_row(child_lock, domain, fixture.child, fixture.child_id)

      write_lock_spawn(app_name, done) do |conn|
        write_lock_direct_call(conn, fixture, grand_id, operation)
      end
      write_lock_wait_for_waiter(db, app_name, done, "the #{operation} root lock")
      write_lock_lock_row_nowait(db, domain, fixture.grand, grand_id)

      root_lock.exec("COMMIT")
      write_lock_wait_until_row_locked(db, domain, fixture.root, fixture.root_id, done, "the #{operation} root acquisition")
      expect_raises(PQ::PQError) do
        write_lock_lock_row_nowait(db, domain, fixture.root, fixture.root_id)
      end
      write_lock_lock_row_nowait(db, domain, fixture.grand, grand_id)
      write_lock_assert_pending(done, "the #{operation} child lock")

      child_lock.exec("COMMIT")
      outcome = write_lock_receive(done, "the direct #{operation}")
      case operation
      when "update"
        outcome.should be_a(Facet::Document::Update::Result)
        outcome.as(Facet::Document::Update::Result).projection.content["body"].as_s.should eq("updated")
      when "delete"
        outcome.should be_a(Facet::Document::Delete::Result)
        composition_live?(db, domain, fixture.grand, grand_id).should be_false
      when "action"
        outcome.should be_a(Facet::Document::Action::Result)
        outcome.as(Facet::Document::Action::Result).projection.content["status"].as_s.should eq("acted")
      end
    ensure
      (root_lock.exec("ROLLBACK") rescue nil)
      (child_lock.exec("ROLLBACK") rescue nil)
      root_lock.close
      root_pool.close
      child_lock.close
      child_pool.close
    end
  end
end

describe "Document write locking", tags: "db" do
  it "completes direct writes and outer transactions while lazy migration runs and locks root first" do
    doctype, id = write_lock_stale_document
    migration_state, result = write_lock_during_slow_migration(doctype, id) do |db|
      Facet::Document::Delete.call(db, WRITE_LOCK_DOMAIN, doctype, id, Facet::RBAC::AuthContext.system)
    end

    migration_state.should eq("ok")
    result.should be_a(Facet::Document::Delete::Result)
    with_db do |db|
      proj = Facet::Mutation::Client.fetch_projection(db, WRITE_LOCK_DOMAIN, doctype, id)
      proj.deleted_at.should_not be_nil
      proj.content["priority"].as_s.should eq("normal")
    end

    # completes a direct action while lazy migration runs
    doctype, id = write_lock_stale_document
    migration_state, result = write_lock_during_slow_migration(doctype, id) do |db|
      Facet::Document::Action.call(
        db, WRITE_LOCK_DOMAIN, doctype, id, "boost",
        %({"status": "boosted"}), Facet::RBAC::AuthContext.system,
      )
    end

    migration_state.should eq("ok")
    result.should be_a(Facet::Document::Action::Result)
    proj = result.as(Facet::Document::Action::Result).projection
    proj.content["priority"].as_s.should eq("normal")
    proj.content["status"].as_s.should eq("boosted")

    # joins an outer transaction for action and delete
    doctype, id = write_lock_stale_document
    with_db do |db|
      Facet::Database.with_transaction(db) do |txn|
        acted = Facet::Document::Action.call(
          txn, WRITE_LOCK_DOMAIN, doctype, id, "boost",
          %({"status": "outer"}), Facet::RBAC::AuthContext.system,
        )
        acted.should be_a(Facet::Document::Action::Result)

        deleted = Facet::Document::Delete.call(
          txn, WRITE_LOCK_DOMAIN, doctype, id, Facet::RBAC::AuthContext.system,
        )
        deleted.should be_a(Facet::Document::Delete::Result)
      end

      proj = Facet::Mutation::Client.fetch_projection(db, WRITE_LOCK_DOMAIN, doctype, id)
      proj.deleted_at.should_not be_nil
    end

    # locks the root ancestor before the immediate parent during child create
    with_temp_domain_doctype("lock") do |db, domain, root|
      child = "#{root}Item"
      grand = "#{root}Note"
      composition_define_trio(db, domain, root, child, grand)

      root_id = composition_create_root(db, domain, root)
      child_id = composition_create_child(db, domain, child, root_id)

      locker_db = db_open
      locker = locker_db.checkout
      done = Channel(WriteLockOutcome).new(1)
      begin
        locker.exec("BEGIN")
        locker.exec("SELECT 1 FROM projections WHERE id = $1 FOR UPDATE", child_id)

        write_lock_spawn("write-lock-create", done) do |conn|
          composition_create_grand(conn, domain, grand, child_id)
        end

        with_db do |conn|
          write_lock_wait_for_waiter(conn, "write-lock-create", done, "the create lock wait")
          expect_raises(PQ::PQError) do
            conn.query_one("SELECT 1 FROM projections WHERE id = $1 FOR UPDATE NOWAIT", root_id, as: Int32)
          end
        end

        locker.exec("COMMIT")
        outcome = write_lock_receive(done, "the create lock wait")
        outcome.should be_a(Facet::Document::Create::Result)
      ensure
        (locker.exec("ROLLBACK") rescue nil)
        locker.close
        locker_db.close
      end
    end
  end
end

describe "Document root-first write locking", tags: "db" do
  it "locks chains root-first, serializes writers and rejects reparented nested updates" do
    with_temp_doctype("lock") do |db, domain, root|
      fixture = write_lock_setup_fixture(db, domain, root)
      grand_id = composition_create_grand_id(db, domain, fixture.grand, fixture.child_id)

      Facet::Database.with_transaction(db) do |txn|
        result = Facet::Document::RowAccess.lock_chain(txn, domain, fixture.grand, grand_id)
        result.should be_a(Facet::Document::RowAccess::Chain)
        chain = result.as(Facet::Document::RowAccess::Chain)
        chain.complete.should be_true

        target = chain.target.as(Facet::Document::RowAccess::Row)
        target.doc_type.should eq(fixture.grand)
        target.id.should eq(grand_id)
        target.parent_id.should eq(fixture.child_id)
        target.deleted.should be_false

        chain.ancestors.map(&.doc_type).should eq([fixture.root, fixture.child])
        chain.ancestors.map(&.id).should eq([fixture.root_id, fixture.child_id])
        chain.ancestors.map(&.parent_id).should eq([nil, fixture.root_id])
        chain.ancestors.map(&.deleted).should eq([false, false])
      end
    end

    # locks multiple chains in one root-first lock set
    with_temp_doctype("lock") do |db, domain, root|
      fixture = write_lock_setup_fixture(db, domain, root)
      child_one = composition_create_child(db, domain, fixture.child, fixture.root_id)
      child_two = composition_create_child(db, domain, fixture.child, fixture.root_id)
      grand_id = composition_create_grand_id(db, domain, fixture.grand, fixture.child_id)

      Facet::Database.with_transaction(db) do |txn|
        keys = [
          {domain, fixture.child, child_one},
          {domain, fixture.child, child_two},
          {domain, fixture.grand, grand_id},
          {domain, fixture.root, fixture.root_id},
        ]
        locked = Facet::Document::RowAccess.lock_chains(txn, keys)
        locked.should be_a(Array(Facet::Document::RowAccess::Chain))
        chains = locked.as(Array(Facet::Document::RowAccess::Chain))
        chains.size.should eq(4)
        chains.all?(&.complete).should be_true
        chains[0].ancestors.map(&.id).should eq([fixture.root_id])
        chains[1].ancestors.map(&.id).should eq([fixture.root_id])
        chains[2].ancestors.map(&.id).should eq([fixture.root_id, fixture.child_id])
        chains[3].target.try(&.id).should eq(fixture.root_id)
      end
    end

    # does not deadlock a grandchild create against a child writer that recomputes the root
    with_temp_doctype("lock") do |db, domain, root|
      fixture = write_lock_setup_fixture(db, domain, root)
      update_outcome, create_outcome = write_lock_run_grand_create_race(db, fixture)

      update_outcome.should be_a(Facet::Document::Update::Result)
      create_outcome.should be_a(Facet::Document::Create::Result)
      root_proj = Facet::Mutation::Client.fetch_projection(db, domain, fixture.root, fixture.root_id)
      child_proj = Facet::Mutation::Client.fetch_projection(db, domain, fixture.child, fixture.child_id)
      root_proj.content["summary"].as_s.should eq("changed")
      child_proj.content["summary"].as_s.should eq("Note")
      composition_count(db, domain, fixture.grand).should eq(1)
    end

    # does not deadlock when two grandchild writes recompute their shared parent
    with_temp_doctype("lock") do |db, domain, root|
      fixture = write_lock_setup_fixture(db, domain, root)
      first_id = composition_create_grand_id(db, domain, fixture.grand, fixture.child_id)
      second_id = composition_create_grand_id(db, domain, fixture.grand, fixture.child_id)

      first_outcome, second_outcome = write_lock_run_update_pair(
        db, fixture,
        fixture.grand, first_id,
        fixture.grand, first_id, %({"body": "A"}),
        fixture.grand, second_id, %({"body": "B"}),
      )

      first_outcome.should be_a(Facet::Document::Update::Result)
      second_outcome.should be_a(Facet::Document::Update::Result)
      child_proj = Facet::Mutation::Client.fetch_projection(db, domain, fixture.child, fixture.child_id)
      child_proj.content["summary"].as_s.split(',').sort!.should eq(["A", "B"])
    end

    # serializes writes to different children of one root and then succeeds
    with_temp_doctype("lock") do |db, domain, root|
      fixture = write_lock_setup_fixture(db, domain, root)
      first_id = composition_create_child(db, domain, fixture.child, fixture.root_id)
      second_id = composition_create_child(db, domain, fixture.child, fixture.root_id)

      first_outcome, second_outcome = write_lock_run_update_pair(
        db, fixture,
        fixture.child, first_id,
        fixture.child, first_id, %({"label": "A"}),
        fixture.child, second_id, %({"label": "B"}),
      )

      first_outcome.should be_a(Facet::Document::Update::Result)
      second_outcome.should be_a(Facet::Document::Update::Result)
      root_proj = Facet::Mutation::Client.fetch_projection(db, domain, fixture.root, fixture.root_id)
      root_proj.content["summary"].as_s.split(',').sort!.should eq(["A", "B", "Child"])
    end

    # locks real ancestors root-first before the target during update
    write_lock_check_direct_lock_order("update")

    # locks real ancestors root-first before the target during delete
    write_lock_check_direct_lock_order("delete")

    # locks real ancestors root-first before the target during action
    write_lock_check_direct_lock_order("action")

    # locks rows in byte order regardless of the database collation
    with_temp_doctype("lock") do |db, domain, doctype|
      %w[a B].each do |doc_id|
        db.exec(
          "INSERT INTO projections (domain, doc_type, id, content, state, updated_at, created_at) " \
          "VALUES ($1, $2, $3, '{}', 'state', now(), now())",
          domain, doctype, doc_id,
        )
      end

      holder_pool = db_open
      holder = holder_pool.checkout
      worker_pool = db_open
      worker = worker_pool.checkout
      probe_pool = db_open
      probe = probe_pool.checkout
      done = Channel(String).new(1)
      app_name = "write-lock-collation-#{unique_suffix(6)}"
      begin
        holder.exec("BEGIN")
        holder.query_one(
          "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = $2 AND id = 'a' FOR UPDATE",
          domain, doctype, as: Int32)

        spawn do
          outcome = begin
            worker.exec("SELECT set_config('application_name', $1, false)", app_name)
            result = Facet::Document::RowAccess.lock_chains(worker, [
              {domain, doctype, "a"},
              {domain, doctype, "B"},
            ])
            result.is_a?(Facet::ServiceError) ? "error: #{result.message}" : "ok"
          rescue ex
            "exception: #{ex.class}: #{ex.message}"
          end
          done.send(outcome)
        end

        deadline = Time.utc + WRITE_LOCK_WAIT_TIMEOUT
        loop do
          break if write_lock_waiting?(db, app_name)
          select
          when outcome = done.receive
            raise "the byte-order lock worker finished before its lock wait: #{outcome}"
          when timeout 10.milliseconds
          end
          raise "Timed out waiting for the byte-order lock wait" if Time.utc >= deadline
        end

        probe.exec("BEGIN")
        b_locked = begin
          probe.query_one(
            "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = $2 AND id = 'B' FOR UPDATE NOWAIT",
            domain, doctype, as: Int32)
          false
        rescue PQ::PQError
          true
        end
        probe.exec("ROLLBACK")
        b_locked.should be_true

        holder.exec("COMMIT")
        outcome = select
        when value = done.receive
          value
        when timeout 20.seconds
          raise "Timed out waiting for the byte-order lock worker"
        end
        outcome.should eq("ok")
      ensure
        (holder.exec("ROLLBACK") rescue nil)
        (holder.close rescue nil)
        (holder_pool.close rescue nil)
        (worker.close rescue nil)
        (worker_pool.close rescue nil)
        (probe.exec("ROLLBACK") rescue nil)
        probe.close
        probe_pool.close
      end
    end

    # keeps a live-row lock-order index matching the keyset lock order
    with_db do |db|
      definition = db.query_one?(
        "SELECT indexdef FROM pg_indexes WHERE schemaname = 'public' " \
        "AND tablename = 'projections' AND indexname = 'idx_projections_live_lock_order'",
        as: String?,
      )
      definition.to_s.should contain("COLLATE \"C\"")
      definition.to_s.should contain("deleted_at IS NULL")
    end

    # rejects a nested update when the parent link changes while it waits
    with_temp_doctype("lock") do |db, domain, root|
      fixture = write_lock_setup_fixture(db, domain, root)
      grand_id = composition_create_grand_id(db, domain, fixture.grand, fixture.child_id)
      other_root_id = composition_create_root(db, domain, fixture.root)
      racer_pool = db_open
      racer = racer_pool.checkout
      done = Channel(WriteLockOutcome).new(1)
      begin
        racer.exec("BEGIN")
        write_lock_lock_row(racer, domain, fixture.child, fixture.child_id)
        write_lock_spawn("write-lock-reparent", done) do |conn|
          write_lock_direct_call(conn, fixture, grand_id, "update")
        end
        write_lock_wait_for_waiter(db, "write-lock-reparent", done, "the nested update child lock")

        racer.exec(
          "UPDATE projections SET meta = jsonb_set(meta, '{parent_id}', to_jsonb($1::text), false) " \
          "WHERE domain = $2 AND doc_type = $3 AND id = $4",
          other_root_id, domain, fixture.child, fixture.child_id,
        )
        racer.exec("COMMIT")

        outcome = write_lock_receive(done, "the reparented nested update")
        expect_service_error(outcome, 404)
        projection = Facet::Mutation::Client.fetch_projection(db, domain, fixture.grand, grand_id)
        projection.content["body"].as_s.should eq("Note")
      ensure
        (racer.exec("ROLLBACK") rescue nil)
        racer.close
        racer_pool.close
      end
    end
  end
end
