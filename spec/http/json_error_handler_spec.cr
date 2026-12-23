# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/http/helpers"
require "../../src/mcp"
require "../../src/http/json_error_handler"

# Raises the given exception from a terminal handler placed after the error
# handler — the same shape a route failure takes in production.
private class RaiseExHandler
  include HTTP::Handler

  def initialize(@ex : ::Exception); end

  def call(context : HTTP::Server::Context)
    raise @ex
  end
end

# Drives the handler chain [JsonErrorHandler → RaiseExHandler] on a fresh
# context and returns the raw response.
private def render_through_error_handler(ex : ::Exception) : HTTP::Client::Response
  error_handler = Facet::HTTP::JsonErrorHandler.new
  error_handler.next = RaiseExHandler.new(ex)

  io = IO::Memory.new
  response = HTTP::Server::Response.new(io)
  context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/spec/json_error_handler"), response)
  error_handler.call(context)
  response.close rescue nil
  io.rewind
  HTTP::Client::Response.from_io(io, decompress: false)
end

# Produces a real 23505 on `idx_mutations_doc_id_idx`: row 1 lands at idx 1
# via the trigger, row 2 pins idx 1 through `harness.explicit_mutation_idx`
# and collides with the committed row 1 — the violation the
# concurrent-create race raises.
private def idx_conflict_error : PQ::PQError
  insert_row = <<-SQL
    INSERT INTO mutations (
      domain, doc_type, id, doc_id, action, actioner_id, arguments,
      channel, cause_kind, cause_trace, idx
    )
    VALUES ('spec', 'IdxConflict', $1, $2, 'create', 'spec', '{}',
            'internal', 'request', $1, 1)
  SQL

  doc_id = "spec.idxconflict.#{unique_suffix(8)}"
  raised = nil
  with_db do |db|
    begin
      db.exec(insert_row, Facet::Util::ScriptHelpers.ulid, doc_id)
      db.exec("SELECT set_config('harness.explicit_mutation_idx', '1', false)")
      db.exec(insert_row, Facet::Util::ScriptHelpers.ulid, doc_id)
    rescue ex : PQ::PQError
      raised = ex
    ensure
      # The GUC is session-scoped on a pooled connection — always clear it.
      db.exec("SELECT set_config('harness.explicit_mutation_idx', '', false)")
    end
  end
  raised.not_nil!
end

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

describe Facet::HTTP::JsonErrorHandler do
  describe "mutation write conflict (23505 on idx_mutations_doc_id_idx)", tags: "db" do
    it "renders a 409 with the retry hint" do
      response = render_through_error_handler(idx_conflict_error)
      response.status_code.should eq(409)
      response.headers["Content-Type"]?.try(&.starts_with?("application/json")).should be_true
      parsed = JSON.parse(response.body)
      parsed["error"].as_s.should eq(Facet::HTTP::JsonErrorHandler::MUTATION_CONFLICT_MESSAGE)
    end

    it "sets Cache-Control: no-store" do
      response = render_through_error_handler(idx_conflict_error)
      response.headers["Cache-Control"].should eq("no-store")
    end
  end

  describe "unrelated database errors", tags: "db" do
    it "keeps the generic JSON 500 without the SQL text" do
      ex = begin
        with_db do |db|
          db.exec("SELECT * FROM no_such_table_json_error_handler_spec")
        end
        raise "expected a PQError"
      rescue ex : PQ::PQError
        ex
      end

      response = render_through_error_handler(ex)
      response.status_code.should eq(500)
      parsed = JSON.parse(response.body)
      parsed["error"].as_s.should eq("Internal server error")
      # The SQL/constraint text stays out of the body.
      response.body.should_not contain(ex.message.not_nil!)
    end
  end

  describe "non-database errors" do
    it "keeps the generic JSON 500" do
      response = render_through_error_handler(ArgumentError.new("boom"))
      response.status_code.should eq(500)
      JSON.parse(response.body)["error"].as_s.should eq("Internal server error")
      response.body.should_not contain("boom")
    end

    # Several exception types carry no message (crystal-db's pool errors,
    # `Exception.new` without arguments). The body is generic either way —
    # the class name and message stay in the server log.
    it "renders the generic body when the message is nil" do
      response = render_through_error_handler(Exception.new)
      response.status_code.should eq(500)
      JSON.parse(response.body)["error"].as_s.should eq("Internal server error")
    end
  end

  # F09-01: a connection-level failure of a backing service answers 503
  # with the dependency named, never an opaque 500.
  describe "dependency unavailable" do
    it "maps a Redis connection failure to 503 naming redis" do
      response = render_through_error_handler(Socket::ConnectError.new("Connection refused"))
      response.status_code.should eq(503)
      response.headers["Content-Type"]?.try(&.starts_with?("application/json")).should be_true
      response.headers["Cache-Control"].should eq("no-store")
      body = JSON.parse(response.body)
      body["error"].as_s.should eq(Facet::HTTP::JsonErrorHandler::SERVICE_UNAVAILABLE_MESSAGE)
      body["dependency"].as_s.should eq("redis")
    end

    it "maps an unresolved Redis host (Socket::Addrinfo::Error) to 503 naming redis" do
      response = render_through_error_handler(Socket::Addrinfo::Error.new("no such host"))
      response.status_code.should eq(503)
      JSON.parse(response.body)["dependency"].as_s.should eq("redis")
    end

    it "maps a PostgreSQL connection refusal to 503 naming postgresql" do
      response = render_through_error_handler(DB::ConnectionRefused.new)
      response.status_code.should eq(503)
      JSON.parse(response.body)["dependency"].as_s.should eq("postgresql")
    end

    # F09-N3: a server-reported connection closure (the database going
    # away under an in-flight request) is a dependency outage, never the
    # write-conflict 409.
    it "maps a connection-closure server error (57P01) to 503 naming postgresql" do
      response = render_through_error_handler(admin_shutdown_error)
      response.status_code.should eq(503)
      JSON.parse(response.body)["dependency"].as_s.should eq("postgresql")
    end

    # F09-N3: pool retry exhaustion — every pooled connection the retry
    # window tried was lost (a drain tearing connections down) — is the
    # same dependency outage.
    it "maps pool retry exhaustion to 503 naming postgresql" do
      response = render_through_error_handler(DB::PoolRetryAttemptsExceeded.new)
      response.status_code.should eq(503)
      JSON.parse(response.body)["dependency"].as_s.should eq("postgresql")
    end

    # F09-N4: the dominant drain-window path — the pool checks out a
    # connection that died during the PostgreSQL restart, and the driver
    # raises `DB::ConnectionLost` with no SQLSTATE. Same dependency answer
    # as every other connection-level failure, never the opaque 500.
    it "maps a lost pooled connection (DB::ConnectionLost) to 503 naming postgresql", tags: "db" do
      response = render_through_error_handler(lost_connection_error)
      response.status_code.should eq(503)
      response.headers["Cache-Control"].should eq("no-store")
      body = JSON.parse(response.body)
      body["error"].as_s.should eq(Facet::HTTP::JsonErrorHandler::SERVICE_UNAVAILABLE_MESSAGE)
      body["dependency"].as_s.should eq("postgresql")
    end

    # A generic `Redis::Error` (a protocol/command error, not a connection
    # failure) must not masquerade as an outage.
    it "keeps the generic 500 for a non-connection Redis error" do
      response = render_through_error_handler(Redis::Error.new("WRONGTYPE Operation against a key"))
      response.status_code.should eq(500)
      JSON.parse(response.body)["error"].as_s.should eq("Internal server error")
    end
  end
end
