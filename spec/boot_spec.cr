# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Boot dependency failures (see doc/backend/cli.md → Boot dependency
# failures): when PostgreSQL or Redis is down at boot, the process prints
# a named, actionable fatal on stderr and exits 1 instead of dying on an
# anonymous exception stack. The fatal's parts are pure functions on
# `Facet::Boot`, pinned here: the reason walk (the real failure hides in
# the cause chain — `DB::ConnectionRefused` carries an empty message),
# the credential-free target formatting, and the message assembly.

require "./spec_helper"
require "../src/boot"

describe "Boot dependency fatals" do
  describe "connection_reason" do
    it "walks the cause chain, falls back to the message, and answers nil when empty" do
      # walks the cause chain to the real failure
      refused = Socket::ConnectError.new("Error connecting to '127.0.0.1:1': Connection refused")
      wrapper = Exception.new("Cannot establish connection", cause: refused)
      ex = DB::ConnectionRefused.new(cause: wrapper)
      Facet::Boot.connection_reason(ex)
        .should eq("Error connecting to '127.0.0.1:1': Connection refused")

      # answers the exception message when there is no cause
      ex2 = ::Redis::Error.new("WRONGPASS invalid username-password pair or user is disabled.")
      Facet::Boot.connection_reason(ex2)
        .should eq("WRONGPASS invalid username-password pair or user is disabled.")

      # answers nil when the chain says nothing
      Facet::Boot.connection_reason(DB::ConnectionRefused.new).should be_nil
    end
  end

  describe "connection_target" do
    it "strips credentials and handles default ports and the database index" do
      # strips credentials from the URL
      Facet::Boot.connection_target("postgres://facet:s3cret@db.internal:5433/facet_prod", 5432)
        .should eq("db.internal:5433/facet_prod")

      # uses the default port when the URL carries none
      Facet::Boot.connection_target("redis://:s3cret@cache.internal", 6379)
        .should eq("cache.internal:6379")

      # keeps the Redis database index
      Facet::Boot.connection_target("redis://localhost:6379/0", 6379)
        .should eq("localhost:6379/0")
    end
  end

  describe "unreachable_message" do
    it "names the service, target, reason, and remedy, and skips an empty reason" do
      # names the service, the target, the reason, and the remedy
      message = Facet::Boot.unreachable_message(
        "PostgreSQL",
        "localhost:5432/facet_dev",
        "Error connecting to '127.0.0.1:1': Connection refused",
        "check that PostgreSQL is running and DATABASE_URL is correct",
      )
      message.should contain("cannot connect to PostgreSQL at localhost:5432/facet_dev")
      message.should contain("Error connecting to '127.0.0.1:1': Connection refused")
      message.should contain("check that PostgreSQL is running and DATABASE_URL is correct")

      # skips the reason when the failure says nothing
      message2 = Facet::Boot.unreachable_message("Redis", "localhost:6379", nil, "the remedy")
      message2.should eq("facet: cannot connect to Redis at localhost:6379\nfacet: the remedy")
    end
  end
end
