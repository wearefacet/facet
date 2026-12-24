# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../config"
require "../database"
require "../error"
require "../http/helpers"
require "../util/script_helpers"
require "./manager"
require "./queries"

module Facet
  module Jobs
    # Shared helpers for the HTTP routes that enqueue and read background
    # jobs: the enqueue shim, the `202` body, the expected-failure result
    # split, the terminal-status test, the stored authorization fingerprint,
    # the error writer, and the upload spooler.
    #
    # Route modules use `extend Jobs::RouteSupport` so the helpers read as
    # local module methods.
    module RouteSupport
      # One upload spooled to a temp file. The caller owns the file and
      # deletes it when it is done.
      record Spooled, path : String, size : Int64

      # Enqueues through the jobs manager when the subsystem is up (the
      # manager inserts the row and wakes the running worker when one
      # exists) and falls back to a direct row insert in enqueue-only
      # mode — in test contexts without a manager the job row must still
      # exist, because the status route reads it. `max_attempts: 1`: a
      # job runs once, the caller fixes the input and submits again.
      def enqueue_job(kind : String, payload : JSON::Any) : String
        lease_ttl_s = Config.instance.jobs.long_lease_ttl_s

        if mgr = Jobs::Manager.instance
          mgr.enqueue(kind, payload,
            max_attempts: 1,
            backoff: [] of Int32,
            lease_ttl_s: lease_ttl_s,
          )
        else
          Database.with_db do |db|
            id = Util::ScriptHelpers.ulid
            Jobs::Queries.insert(
              db, id, kind, payload,
              max_attempts: 1,
              backoff: [] of Int32,
              lease_ttl_s: lease_ttl_s,
            )
            id
          end
        end
      end

      def enqueue_body(env, job_id : String, status_url : String, row_count : Int32? = nil) : String
        if row_count.nil?
          Facet::HTTP::Helpers.write_json(env, 202, {job_id: job_id, status_url: status_url})
        else
          Facet::HTTP::Helpers.write_json(env, 202, {job_id: job_id, row_count: row_count, status_url: status_url})
        end
      end

      # Splits the stored job result into the caller-facing `result` and
      # the `details` list. The `expected` marker and the embedded
      # `details` array are internal — a client that saw the marker could
      # forge a `422` mapping, and the array already answers under its
      # own key.
      def split_result(result : JSON::Any?) : {JSON::Any?, JSON::Any?}
        hash = result.try(&.as_h?)
        return {result, nil} unless hash && hash.has_key?("expected")

        hash.delete("expected")
        details = hash.delete("details")
        # Nothing but the marker and the details were stored — no
        # caller-facing result remains.
        return {nil, details} if hash.empty?

        {JSON.parse(hash.to_json), details}
      end

      def terminal?(status : String) : Bool
        status == "succeeded" || status == "failed"
      end

      # The stored authorization binding of an export result. A result
      # without one (a legacy job) is rejected: the route fails closed
      # rather than serving an unbound artifact.
      def authorization_fingerprint_of(result : JSON::Any?) : String?
        value = result.try(&.as_h?).try(&.["authorization_fingerprint"]?).try(&.as_s?)
        value.nil? || value.empty? ? nil : value
      end

      def error(env, status : Int32, message : String) : String
        Facet::HTTP::Helpers.error_response(env, status, message)
      end

      # Writes a `Facet::ServiceError` through the shared error adapter,
      # keeping its optional `details` and `meta`.
      def error(env, error : Facet::ServiceError) : String
        Facet::HTTP::Helpers.write_service_error(env, error)
      end

      # Spools the request body to a temp file. `413` when the upload
      # exceeds *max_bytes*; the cap is checked per chunk, before the whole
      # body ever sits in memory.
      #
      # Once the cap is crossed the body is drained and discarded up to a
      # hard ceiling before the 413 is written. Answering while the client
      # is still writing makes the edge (Caddy) see a half-read upstream
      # exchange and report 502 instead of relaying the 413 — the drain
      # keeps the status reliable. A body past the hard ceiling is not
      # drained: the connection closes and the caller reads a transport
      # error, which is the correct signal for an upload far past the cap.
      #
      # *operation* names the refused upload in the missing-body message;
      # *prefix* names the temp file.
      def spool_upload(
        env,
        *,
        max_bytes : Int64,
        prefix : String,
        operation : String,
      ) : Spooled | Facet::ServiceError
        hard_ceiling = max_bytes * 2

        io = env.request.body
        return Facet::ServiceError.new(422, "#{operation} requires a request body") if io.nil?
        body = io

        path = File.tempname(prefix)
        begin
          spooled = spool_body(body, path, max_bytes, hard_ceiling)
          # The spooled bytes die with the request unless the caller
          # took ownership (the Spooled result): both cap refusals and
          # any mid-spool failure delete the temp file.
          File.delete?(path) unless spooled.is_a?(Spooled)
          spooled
        rescue ex
          File.delete?(path)
          raise ex
        end
      end

      # The per-chunk spool loop behind `spool_upload`. `413` once the
      # body passes `max_bytes` — past the hard ceiling without draining,
      # otherwise after the drain (the caller deletes the spooled file on
      # both refusals, and on any exception the spool raises).
      private def spool_body(body : IO, path : String, max_bytes : Int64, hard_ceiling : Int64) : Spooled | Facet::ServiceError
        total = 0_i64
        over_cap = false
        File.open(path, "wb") do |f|
          buf = Bytes.new(65_536)
          loop do
            read = body.read(buf)
            break if read == 0
            total += read
            if total > max_bytes
              over_cap = true
              return Facet::ServiceError.new(413, "Upload exceeds the maximum allowed size (#{max_bytes} bytes)") if total > hard_ceiling
              next
            end
            f.write(buf[0, read])
          end
        end

        if over_cap
          return Facet::ServiceError.new(413, "Upload exceeds the maximum allowed size (#{max_bytes} bytes)")
        end

        Spooled.new(path: path, size: total)
      end
    end
  end
end
