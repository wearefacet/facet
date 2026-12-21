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

describe "Doctype PUT locking" do
  it "locks the definition before its first read and before the domain lock" do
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

        # A direct row write isolates the definition lock from the domain
        # lock in Doctype::Update. It must move after the PUT, not before it.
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
        until write_result || doctype_put_lock_waiting?(db, write_app)
          select
          when outcome = write_done.receive
            write_result = outcome
          when timeout 10.milliseconds
          end
          raise "Timed out waiting for the concurrent definition write" if Time.utc >= deadline
        end

        locker.exec("COMMIT")
        put_result = doctype_put_lock_receive(put_done, "the PUT response")
        final_write_result = write_result || doctype_put_lock_receive(write_done, "the concurrent definition write")

        put_result.starts_with?("status 200").should be_true, put_result
        final_write_result.should eq("ok")
        stored_description = db.query_one(
          "SELECT content->>'description' FROM projections
           WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1",
          doctype_id, as: String)
        stored_description.should eq("concurrent")
      ensure
        (locker.exec("ROLLBACK") rescue nil)
        locker.close
        lock_pool.close
      end
    end
  end
end
