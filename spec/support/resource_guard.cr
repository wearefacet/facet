# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "concurrent"
require "db"
require "pg"
require "redis"
require "../../src/database"
require "./resource_context"

# Guard pool construction for both block and non-block DB.open calls.
module DB
  private def self.build_database(connection_string : String)
    SpecResourceContext.guard_database!
    previous_def
  end

  private def self.build_database(uri : URI)
    SpecResourceContext.guard_database!
    previous_def
  end

  private def self.build_connection(connection_string : String)
    SpecResourceContext.guard_database!
    previous_def
  end

  private def self.build_connection(uri : URI)
    SpecResourceContext.guard_database!
    previous_def
  end
end

class DB::Pool(T)
  # Cover callers that bypass DB::Database and use its raw pool directly.
  def checkout : T
    {% if T <= DB::Connection %}
      SpecResourceContext.guard_database!
    {% end %}
    previous_def
  end
end

class DB::Database
  # Cover direct checkout and using_connection, including an old pool.
  def checkout
    SpecResourceContext.guard_database!
    previous_def
  end
end

class DB::Statement
  # Cover a reused connection before any SQL statement runs.
  def_around_query_or_exec do |_args|
    SpecResourceContext.guard_database!
    yield
  end
end

class PQ::Connection
  @spec_resource_closing = false

  # Check before the socket opens and before a later session starts.
  def initialize(conninfo : PQ::ConnInfo)
    SpecResourceContext.guard_database!
    previous_def
  end

  def connect(*, replication : String? = nil)
    SpecResourceContext.guard_database!
    previous_def
  end

  def startup(args : Array(String))
    SpecResourceContext.guard_database!
    previous_def
  end

  # Every protocol command starts with this byte. Only close may send Terminate.
  private def write_chr(chr : Char)
    SpecResourceContext.guard_database! unless @spec_resource_closing
    previous_def
  end

  def close
    @spec_resource_closing = true
    previous_def
  ensure
    @spec_resource_closing = false
  end

  # Do not expose the raw socket for unguarded reads or writes.
  def soc
    SpecResourceContext.guard_database! unless @spec_resource_closing
    previous_def
  end

  # Cover reads on a connection that was opened by an earlier context.
  def read
    SpecResourceContext.guard_database!
    previous_def
  end

  def read(frame_type)
    SpecResourceContext.guard_database!
    previous_def
  end

  private def read_one_frame(frame_type)
    SpecResourceContext.guard_database!
    previous_def
  end
end

class PG::Connection
  # Do not expose the raw protocol connection without the same permission.
  def wire_connection : PQ::Connection
    SpecResourceContext.guard_database!
    previous_def
  end
end

module Facet::Database
  # Check before a fresh checkout or a reused fiber pin is yielded.
  private def self.with_pinned(mode : Mode, resource : String, & : (DB::Connection, Pin) -> T) : T forall T
    SpecResourceContext.guard_database!
    previous_def(mode, resource) do |connection, pin|
      yield connection, pin
    end
  end

  # Cover the resource-specific reuse path before it yields a pin.
  def self.with_resource_connection(mode : Mode = Mode::ReadWrite, resource : String = "*", & : DB::Connection -> T) : T forall T
    SpecResourceContext.guard_database!
    previous_def(mode, resource) do |connection|
      yield connection
    end
  end

  # Cover the independent checkout entry before route resolution.
  def self.with_independent_connection(mode : Mode = Mode::ReadWrite, resource : String = "*", & : DB::Connection -> T) : T forall T
    SpecResourceContext.guard_database!
    previous_def(mode, resource) do |connection|
      yield connection
    end
  end
end

class Redis::Client
  # Check before the client pool can open its first connection.
  def initialize(uri = URI.parse(ENV.fetch("REDIS_URL", "redis:///")), log = Log)
    SpecResourceContext.guard_redis!
    previous_def(uri, log)
  end

  # Check again for a long-lived client used by a later example.
  def run(command)
    SpecResourceContext.guard_redis!
    previous_def
  end
end

class Redis::Connection
  # Check before TCPSocket.new and before reconnects.
  def initialize(uri = URI.parse(ENV.fetch("REDIS_URL", "redis:///")), log = Log)
    SpecResourceContext.guard_redis!
    previous_def(uri, log)
  end

  def run(command, retries = 5)
    SpecResourceContext.guard_redis!
    previous_def
  end

  # Pub/Sub and pipelines write through flush. Cover that path too.
  def flush
    SpecResourceContext.guard_redis!
    previous_def
  end

  def encode(command)
    SpecResourceContext.guard_redis!
    previous_def
  end

  def read
    SpecResourceContext.guard_redis!
    previous_def
  end

  def read?
    SpecResourceContext.guard_redis!
    previous_def
  end
end

# Capture the owner context when any project fiber starts.
# A child that outlives its owner fails the active-context check later.
def spawn(*, name : String? = nil, same_thread = false, &block)
  context = SpecResourceContext.current
  previous_def(name: name, same_thread: same_thread) do
    SpecResourceContext.with_child(context) { block.call }
  end
end
