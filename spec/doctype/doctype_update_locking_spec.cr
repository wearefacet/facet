# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/http/server"
require "../support/http_helper"

HTTPTest.init

private DOCTYPE_PUT_LOCK_WAIT_TIMEOUT    = 10.seconds
private DOCTYPE_PUT_LOCK_OUTCOME_TIMEOUT = 20.seconds

private def doctype_put_lock_body(domain : String, doctype : String, description : String) : String
  %({"doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1,
     "aggregate_root": true, "search": "{{ display_name }}",
     "description": #{description.to_json},
     "fields": {"title": {"type": "string"}}})
end

private def doctype_put_lock_waiting?(db : DB::Connection, app_name : String) : Bool
  db.query_one(
    "SELECT count(*) FROM pg_stat_activity
     WHERE datname = current_database() AND application_name = $1
       AND wait_event_type = 'Lock'",
    app_name, as: Int64) > 0
end

private def doctype_put_lock_wait_for_waiter(
  db : DB::Connection,
  app_name : String,
  done : Channel(String),
  description : String,
) : Nil
  deadline = Time.utc + DOCTYPE_PUT_LOCK_WAIT_TIMEOUT
  loop do
    return if doctype_put_lock_waiting?(db, app_name)
    select
    when outcome = done.receive
      raise "#{description}: the worker finished before its lock wait: #{outcome}"
    when timeout 10.milliseconds
    end
    raise "Timed out waiting for #{description}" if Time.utc >= deadline
  end
end

private def doctype_put_lock_receive(done : Channel(String), description : String) : String
  select
  when outcome = done.receive
    outcome
  when timeout DOCTYPE_PUT_LOCK_OUTCOME_TIMEOUT
    raise "Timed out waiting for #{description}"
  end
end

private def doctype_put_lock_suite_timeout_ms : Int32
  Facet::Database.statement_timeout_ms || 0
end

private def doctype_put_lock_pid(db : DB::Connection, app_name : String) : Int32
  db.query_one(
    "SELECT pid FROM pg_stat_activity
     WHERE datname = current_database() AND application_name = $1
       AND wait_event_type = 'Lock'",
    app_name, as: Int32)
end

private def doctype_put_lock_blocked_by?(
  db : DB::Connection,
  app_name : String,
  blocker_pid : Int32,
) : Bool
  db.query_one(
    "SELECT count(*) FROM pg_stat_activity a,
       unnest(pg_blocking_pids(a.pid)) AS blocker
     WHERE a.datname = current_database()
       AND a.application_name = $1 AND blocker = $2",
    app_name, blocker_pid, as: Int64) > 0
end

private def doctype_put_lock_update_outcome(
  result : Facet::Doctype::Update::Result | Facet::ServiceError,
) : String
  case result
  in Facet::Doctype::Update::Result
    "status 200"
  in Facet::ServiceError
    "status #{result.status}: #{result.message}"
  end
end

private def doctype_put_lock_publish_outcome(
  result : Facet::Domain::Publish::Result | Facet::ServiceError,
) : String
  case result
  in Facet::Domain::Publish::Result
    "published"
  in Facet::ServiceError
    "status #{result.status}: #{result.message}"
  end
end

private def doctype_put_lock_spawn_publish(
  draft_id : String,
  target : String,
  app_name : String,
  done : Channel(String),
) : Nil
  spawn do
    outcome = "exception: no outcome"
    begin
      Facet::Database.with_db(:read_write) do |conn|
        conn.exec("SET statement_timeout = 0")
        begin
          conn.exec("SELECT set_config('application_name', $1, false)", app_name)
          result = Facet::Database.with_transaction(conn) do |txn|
            Facet::Domain::Publish.call(txn, draft_id, target, actioner_id: "system:test")
          end
          outcome = doctype_put_lock_publish_outcome(result)
        ensure
          conn.exec("SET statement_timeout = #{doctype_put_lock_suite_timeout_ms}")
        end
      end
    rescue ex
      outcome = "exception #{ex.class}: #{ex.message}"
    end
    done.send(outcome)
  end
end

private def doctype_put_lock_spawn_update(
  doctype_id : String,
  definition_domain : String,
  app_name : String,
  done : Channel(String),
) : Nil
  body = %({"doctype": "Widget", "domain": #{definition_domain.to_json}, "schema_version": 1,
            "search": "{{ name }}", "fields": {"name": {"type": "string"}, "note": {"type": "string"}}})
  spawn do
    outcome = "exception: no outcome"
    begin
      Facet::Database.with_db(:read_write) do |conn|
        conn.exec("SET statement_timeout = 0")
        begin
          conn.exec("SELECT set_config('application_name', $1, false)", app_name)
          result = Facet::Doctype::Update.call(conn, doctype_id, body, Facet::RBAC::AuthContext.system)
          outcome = doctype_put_lock_update_outcome(result)
        ensure
          conn.exec("SET statement_timeout = #{doctype_put_lock_suite_timeout_ms}")
        end
      end
    rescue ex
      outcome = "exception #{ex.class}: #{ex.message}"
    end
    done.send(outcome)
  end
end

private def doctype_put_lock_seed_draft(db : DB::Connection) : {String, String, String}
  draft = Facet::Domain::Draft.create(db, "{}", "system:test")
  draft.should be_a(Facet::Domain::Draft::Result)
  draft_id = draft.as(Facet::Domain::Draft::Result).projection.id
  doctype_id = "#{draft_id}.Widget"
  content = %({"doctype": "Widget", "domain": #{draft_id.to_json}, "schema_version": 1,
               "search": "{{ name }}", "fields": {"name": {"type": "string"}}})
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: doctype_id,
    content: content,
    meta: %({"parent_id": #{draft_id.to_json}}),
    actioner_id: "system:test",
  )
  Facet::Doctype::DefinitionStore.invalidate(doctype_id)
  {draft_id, doctype_id, "pub#{unique_suffix}"}
end

describe "Doctype PUT locking", tags: "db" do
  it "locks the domain row before the definition row" do
    with_temp_doctype("doctypeputlock") do |db, domain, doctype|
      restore_seeded_baseline(db)
      ensure_domain(db, domain)
      doctype_id = "#{domain}.#{doctype}"
      system = Facet::RBAC::AuthContext.system
      created = Facet::Doctype::Create.call(
        db, "core", "DocType",
        doctype_put_lock_body(domain, doctype, "original"), system,
      )
      created.should be_a(Facet::Doctype::Create::Result)

      request = HTTP::Request.new(
        "PUT", "/Api/core/DocType/#{doctype_id}",
        body: doctype_put_lock_body(domain, doctype, "from PUT"),
      )
      lock_pool = db_open
      locker = lock_pool.checkout
      put_done = Channel(String).new(1)
      write_done = Channel(String).new(1)
      put_app = "doctype-put-#{unique_suffix(6)}"
      write_app = "doctype-write-#{unique_suffix(6)}"
      write_result : String? = nil

      begin
        locker.exec("BEGIN")
        locker.query_one(
          "SELECT 1 FROM projections
           WHERE domain = 'core' AND doc_type = 'Domain' AND id = $1
           FOR UPDATE",
          domain, as: Int32).should eq(1)

        spawn do
          begin
            Facet::Database.with_db(:read_write) do |conn|
              conn.exec("SELECT set_config('application_name', $1, false)", put_app)
              response = call_api_as(request, system)
              put_done.send("status #{response.status_code}: #{response.body}")
            end
          rescue ex
            put_done.send("exception #{ex.class}: #{ex.message}")
          end
        end
        doctype_put_lock_wait_for_waiter(db, put_app, put_done, "the PUT domain lock")

        # The PUT waits on the domain lock and does not hold the definition
        # lock, so a direct write on core.DocType completes first.
        spawn do
          begin
            Facet::Database.with_db(:read_write) do |conn|
              conn.exec("SELECT set_config('application_name', $1, false)", write_app)
              Facet::Database.with_transaction(conn) do |txn|
                txn.exec(
                  "UPDATE projections
                   SET content = jsonb_set(content, '{description}', $1::jsonb)
                   WHERE domain = 'core' AND doc_type = 'DocType' AND id = $2",
                  %("concurrent"), doctype_id,
                )
              end
              write_done.send("ok")
            end
          rescue ex
            write_done.send("exception #{ex.class}: #{ex.message}")
          end
        end

        deadline = Time.utc + DOCTYPE_PUT_LOCK_WAIT_TIMEOUT
        until write_result
          select
          when outcome = write_done.receive
            write_result = outcome
          when timeout 10.milliseconds
          end
          raise "Timed out waiting for the concurrent definition write" if Time.utc >= deadline
        end
        write_result.should eq("ok")

        locker.exec("COMMIT")
        put_result = doctype_put_lock_receive(put_done, "the PUT response")

        put_result.starts_with?("status 200").should be_true, put_result
        stored_description = db.query_one(
          "SELECT content->>'description' FROM projections
           WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1",
          doctype_id, as: String)
        stored_description.should eq("from PUT")
      ensure
        (locker.exec("ROLLBACK") rescue nil)
        locker.close
        lock_pool.close
      end
    end
  end

  it "serializes Doctype::Update and Domain::Publish on one draft in Domain-first order" do
    with_db do |db|
      restore_seeded_baseline(db)
      draft_id, doctype_id, target = doctype_put_lock_seed_draft(db)

      racer_pool = DB.open(ENV.fetch("DATABASE_URL"))
      racer = racer_pool.checkout
      publish_done = Channel(String).new(1)
      update_done = Channel(String).new(1)
      publish_app = "doctype-publish-#{unique_suffix(6)}"
      update_app = "doctype-update-#{unique_suffix(6)}"

      begin
        racer.exec("SET statement_timeout = 0")
        racer.exec("BEGIN")
        racer.query_one(
          "SELECT 1 FROM projections
           WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1
           FOR UPDATE",
          doctype_id, as: Int32).should eq(1)

        doctype_put_lock_spawn_publish(draft_id, target, publish_app, publish_done)
        doctype_put_lock_wait_for_waiter(db, publish_app, publish_done, "the publish teardown lock")
        publish_pid = doctype_put_lock_pid(db, publish_app)

        doctype_put_lock_spawn_update(doctype_id, draft_id, update_app, update_done)
        doctype_put_lock_wait_for_waiter(db, update_app, update_done, "the update domain lock")

        # Publish holds the domain row lock; the update waits on that lock,
        # not on the definition row lock held by the racer.
        doctype_put_lock_blocked_by?(db, update_app, publish_pid).should be_true

        racer.exec("ROLLBACK")

        publish_result = doctype_put_lock_receive(publish_done, "the publish response")
        update_result = doctype_put_lock_receive(update_done, "the update response")

        publish_result.should eq("published")
        update_result.should start_with("status 410")
      ensure
        (racer.exec("ROLLBACK") rescue nil)
        racer.release
        racer_pool.close
      end
    end
  end
end

describe "Doctype::Update access answers", tags: "db" do
  it "answers 404 for missing and out-of-scope definitions, and 403 for class denial" do
    with_db do |db|
      restore_seeded_baseline(db)
      account_id = "acc_#{unique_suffix}"
      ensure_iam_account(db, account_id)
      seed_test_roles(db)
      editor_role = Facet::RBAC::ActiveRole.from_projection_content(
        Facet::Mutation::Client.fetch_content(db, "iam", "Roles", "iam.Roles.editor")
      )
      scoped_ctx = Facet::RBAC::AuthContext.authenticated(account_id, editor_role)

      domain = "scoped#{unique_suffix}"
      ensure_domain(db, domain)
      doctype_id = "#{domain}.Widget"
      body = %({"doctype": "Widget", "domain": #{domain.to_json}, "schema_version": 1,
                "search": "{{ name }}", "fields": {"name": {"type": "string"}, "note": {"type": "string"}}})
      created = Facet::Doctype::Create.call(db, "core", "DocType", body, Facet::RBAC::AuthContext.system)
      created.should be_a(Facet::Doctype::Create::Result)

      [doctype_id, "#{domain}.Ghost"].each do |target_id|
        result = Facet::Doctype::Update.call(db, target_id, body, scoped_ctx)
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(404)
      end

      no_update_ctx = Facet::RBAC::AuthContext.authenticated(
        "acc_no_update", rbac_role([] of Facet::RBAC::Permission),
      )
      [doctype_id, "#{domain}.Ghost"].each do |target_id|
        result = Facet::Doctype::Update.call(db, target_id, body, no_update_ctx)
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(403)
      end
    end
  end
end
