# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../database"

module Facet
  module OAuth
    # Durable registry of dynamically registered OAuth public clients
    # (RFC 7591, `POST /OAuth/register`).
    #
    # Registration is no longer stateless: the MCP authorize branch reads the
    # stored `redirect_uris` for the presented `client_id` and requires the
    # request's redirect target to match one of them. Only public client
    # metadata is stored — there is no client secret.
    #
    # The registry is bounded: a registration keeps at most `MAX_CLIENTS`
    # rows and evicts the oldest registration first when the cap is reached.
    module ClientStore
      # Maximum number of dynamically registered clients kept in
      # `oauth_clients`. A new registration evicts the oldest rows so the
      # table cannot grow without limit.
      MAX_CLIENTS = 1_000

      # One registered client as the authorize flow reads it.
      record Client,
        client_id : String,
        redirect_uris : Array(String),
        client_name : String?,
        issued_at : Time

      # Persists a freshly minted public client. Evicts the oldest
      # registrations first when the table is at capacity, so the insert and
      # the eviction run in one transaction. Raises on a database error.
      def self.create(
        db : DB::Connection,
        client_id : String,
        redirect_uris : Array(String),
        client_name : String?,
        issued_at : Time,
      ) : Nil
        Database.with_transaction(db, ignore_if_set: true) do |txn|
          trim_to_capacity(txn, MAX_CLIENTS - 1)
          txn.exec(
            <<-SQL,
              INSERT INTO oauth_clients (client_id, redirect_uris, client_name, issued_at)
              VALUES ($1, $2::jsonb, $3, $4)
            SQL
            client_id,
            redirect_uris.to_json,
            client_name,
            issued_at,
          )
        end
      end

      # Looks up one registered client by its public `client_id`. Returns nil
      # when no registration exists.
      def self.find(db : DB::Connection, client_id : String) : Client?
        row = db.query_one?(
          <<-SQL,
            SELECT client_id, redirect_uris, client_name, issued_at
            FROM oauth_clients
            WHERE client_id = $1
          SQL
          client_id,
        ) do |rs|
          {rs.read(String), rs.read(JSON::Any), rs.read(String?), rs.read(Time)}
        end
        return nil unless row

        redirect_uris = row[1].as_a?.try(&.compact_map(&.as_s?)) || [] of String
        Client.new(
          client_id: row[0],
          redirect_uris: redirect_uris,
          client_name: row[2],
          issued_at: row[3],
        )
      end

      # Keeps at most `keep` rows and deletes the oldest registrations. The
      # tie-break on `client_id` keeps the result deterministic when two rows
      # share the same `issued_at`.
      private def self.trim_to_capacity(db : DB::Connection, keep : Int32) : Nil
        db.exec(
          <<-SQL,
            DELETE FROM oauth_clients
            WHERE client_id IN (
              SELECT client_id FROM oauth_clients
              ORDER BY issued_at DESC, client_id DESC
              OFFSET $1
            )
          SQL
          keep,
        )
      end
    end
  end
end
